unit Pit.Remotes;

// The commands that exchange objects with other repositories: clone, fetch, pull and push.

interface

procedure RegisterRemotes;

implementation

uses
  Pit.Base,
  Pit.Branches,
  Pit.Checkout,
  Pit.Command,
  Pit.Config,
  Pit.Fetching,
  Pit.Files,
  Pit.Filters,
  Pit.GraphWriter,
  Pit.History,
  Pit.Hooks,
  Pit.Index,
  Pit.Merging,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.PackWriter,
  Pit.Platform,
  Pit.Rebase,
  Pit.Refs,
  Pit.RefSpecs,
  Pit.Repacking,
  Pit.Repo,
  Pit.Revisions,
  Pit.Sparse,
  Pit.SparseCheckout,
  Pit.SubmoduleCommands,
  Pit.Transport,
  Pit.Urls,
  Pit.Worktrees,
  System.Generics.Collections,
  System.IOUtils,
  System.Math,
  System.SysUtils;

{ Lines about references }

type
  // ` * [new branch]      main       -> origin/main  (forced update)`
  TReportLine = record
    Mark: Char;
    Summary, Source, Target, Extra: string;
    // For --porcelain
    OldId, NewId: TOid;
    Name: string;
  end;

function LineOf(Mark: Char; const Summary, Source, Target, Extra: string): TReportLine;
begin
  Result := Default(TReportLine);
  Result.Mark := Mark;
  Result.Summary := Summary;
  Result.Source := Source;
  Result.Target := Target;
  Result.Extra := Extra;
end;

function FormatLines(const Lines: TArray<TReportLine>): TArray<string>;
const
  MinWidth = 10;
  // Of a terminal, without what is around the names
  Room = 55;
begin
  var Width := MinWidth;
  var SummaryWidth := 2 * 7 + 3;
  for var Line in Lines do
  begin
    // Names that are too long do not count
    if Length(Line.Source) + Length(Line.Target) < Room then
      Width := Max(Width, Length(Line.Source));
    SummaryWidth := Max(SummaryWidth, Length(Line.Summary));
  end;
  Result := [];
  for var Line in Lines do
  begin
    var Text := ' ' + Line.Mark + ' ' + Line.Summary.PadRight(SummaryWidth) + ' ' +
        Line.Source.PadRight(Width) + ' -> ' + Line.Target;
    if Line.Extra <> '' then
      Text := Text + '  (' + Line.Extra + ')';
    Result := Result + [Text];
  end;
end;

// The URL as `From` and FETCH_HEAD show it
function ShortFrom(const Url: string): string;
begin
  Result := PublicUrl(Url);
  while Result.EndsWith('/') do
    Result := Result.Substring(0, Length(Result) - 1);
  if Result.EndsWith('.git') and (Length(Result) > 4) then
    Result := Result.Substring(0, Length(Result) - 4);
end;

{ fetch }

type
  TFetchOptions = record
    Settings: TRemoteSettings;
    Specs: TArray<string>;
    // How the log calls the command
    Action: string;
    Force: Boolean;
    Prune: Boolean;
    PruneTags: Boolean;
    // all, none, or empty for the tags of what is fetched
    Tags: string;
    Quiet: Boolean;
    Verbose: Boolean;
    DryRun: Boolean;
    Append: Boolean;
    Atomic: Boolean;
    Porcelain: Boolean;
    // --write-fetch-head
    WritesHead: Boolean;
    // Also the branch that is checked out
    UpdatesHead: Boolean;
    UpdatesShallow: Boolean;
    SetsUpstream: Boolean;
    // --refmap
    HasRefMap: Boolean;
    RefMap: TArray<string>;
    Limit: TDepthLimit;
    Filter: string;
    IsFresh: Boolean;
    Keeps: Boolean;
    Tips: TArray<string>;
  end;

  // What FETCH_HEAD says about one reference
  TFetched = record
    Id: TOid;
    Name: string;
    ForMerge: Boolean;
  end;

  // One reference to get, and where it goes
  TFetchPair = record
    Source: TRemoteRef;
    // Empty for FETCH_HEAD only
    Target: string;
    Force: Boolean;
  end;

function RemoteWords(const Name, Url: string): string;
begin
  if Name = 'HEAD' then
    Result := Url
  else if Name.StartsWith('refs/heads/') then
    Result := 'branch ''' + ShortRefName(Name) + ''' of ' + Url
  else if Name.StartsWith('refs/tags/') then
    Result := 'tag ''' + ShortRefName(Name) + ''' of ' + Url
  else if Name.StartsWith('refs/remotes/') then
    Result := 'remote-tracking branch ''' + ShortRefName(Name) + ''' of ' + Url
  else
    Result := '''' + Name + ''' of ' + Url;
end;

// The full name on the other side that an argument stands for
function FindRemoteRef(
  const Refs: TArray<TRemoteRef>;
  const Name: string;
  out Found: TRemoteRef
): Boolean;
begin
  Found := Default(TRemoteRef);
  var Candidates: TArray<string> := [
    Name,
    'refs/' + Name,
    'refs/tags/' + Name,
    'refs/heads/' + Name,
    'refs/remotes/' + Name,
    'refs/remotes/' + Name + '/HEAD'
  ];
  for var Candidate in Candidates do
    for var Item in Refs do
      if Item.Name = Candidate then
      begin
        Found := Item;
        Exit(True);
      end;
  Result := False;
end;

// `tag NAME` is short for `refs/tags/NAME:refs/tags/NAME`
function JoinTagWords(const Specs: TArray<string>): TArray<string>;
begin
  Result := [];
  var I := 0;
  while I <= High(Specs) do
  begin
    if Specs[I] <> 'tag' then
      Result := Result + [Specs[I]]
    else
    begin
      Inc(I);
      if I > High(Specs) then
        raise EPit.Create('you need to specify a tag name');
      Result := Result + ['refs/tags/' + Specs[I] + ':refs/tags/' + Specs[I]];
    end;
    Inc(I);
  end;
end;

// Which references are of interest, so that a server with many does not have to list them all
function PrefixesOf(const Specs: TArray<TRefSpec>; WithTags: Boolean): TArray<string>;
begin
  Result := ['HEAD'];
  if WithTags then
    Result := Result + ['refs/tags/'];
  for var Spec in Specs do
  begin
    if Spec.IsNegative then
      Continue;
    var Star := Spec.Source.IndexOf('*');
    if Star >= 0 then
      Result := Result + [Spec.Source.Substring(0, Star)]
    else if Spec.Source.StartsWith('refs/') then
      Result := Result + [Spec.Source]
    else if Spec.Source <> '' then
      Result := Result +
          [
            Spec.Source,
            'refs/' + Spec.Source,
            'refs/tags/' + Spec.Source,
            'refs/heads/' + Spec.Source,
            'refs/remotes/' + Spec.Source
          ];
  end;
end;

type
  TFetcher = class(TRefObject)
  private
    FRepo: TRepo;
    FOptions: TFetchOptions;
    FRemote: TRemote;
    FRefs: TArray<TRemoteRef>;
    FTags: string;
    FPairs: TVec<TFetchPair>;
    FHeads: TVec<TFetched>;
    FLines: TVec<TReportLine>;
    FRefused: TArray<TOid>;
    FHasFailed: Boolean;
    // A name is in the way of another one
    FHasConflict: Boolean;
    // By target, the name of the source
    FTargets: TDictionary<string, string>;
    FHeadNames: THashSet<string>;
    procedure AddPair(const Source: TRemoteRef; const Target: string; Force: Boolean);
    procedure AddHead(const Source: TRemoteRef; ForMerge: Boolean);
    procedure PlanGiven(const Specs: TArray<TRefSpec>);
    procedure PlanConfigured;
    // The tags that come along: before the download those of commits that are here
    function PlanTags: TArray<TRemoteRef>;
    procedure Load(const Wanted: TArray<TRemoteRef>; const Limit: TDepthLimit);
    procedure PruneRefs(const Specs: TArray<TRefSpec>);
    procedure Update(const Pair: TFetchPair);
    // Changes a reference, unless this is a dry run
    procedure Store(const Name: string; const OldId, NewId: TOid; const Reason: string);
    procedure SetUpstream;
    procedure WriteHeads;
  public
    // For --atomic: what to do when nothing has been refused
    Changes: TVec<TProc>;
    // The same for the hook
    ChangeLines: string;
    constructor Create(
      const ARepo: TRepo;
      const ARemote: TRemote;
      const AOptions: TFetchOptions
    );
    destructor Destroy; override;
    function Run: Integer;
  end;

constructor TFetcher.Create(
  const ARepo: TRepo;
  const ARemote: TRemote;
  const AOptions: TFetchOptions
);
begin
  inherited Create;
  FRepo := ARepo;
  FRemote := ARemote;
  FOptions := AOptions;
  FPairs := TVec<TFetchPair>.Create;
  FHeads := TVec<TFetched>.Create;
  FLines := TVec<TReportLine>.Create;
  Changes := TVec<TProc>.Create;
  FTargets := TDictionary<string, string>.Create;
  FHeadNames := THashSet<string>.Create;
end;

destructor TFetcher.Destroy;
begin
  FTargets.Free;
  FHeadNames.Free;
  inherited Destroy;
end;

procedure TFetcher.AddPair(const Source: TRemoteRef; const Target: string; Force: Boolean);
begin
  if Target <> '' then
  begin
    var Known: string;
    if FTargets.TryGetValue(Target, Known) then
    begin
      if Known <> Source.Name then
        raise EPit.CreateFmt(
          'Cannot fetch both %s and %s to %s',
          [Known, Source.Name, Target]
        );
      Exit;
    end;
    FTargets.Add(Target, Source.Name);
  end;
  var Pair := Default(TFetchPair);
  Pair.Source := Source;
  Pair.Target := Target;
  Pair.Force := Force;
  FPairs.Add(Pair);
end;

procedure TFetcher.AddHead(const Source: TRemoteRef; ForMerge: Boolean);
begin
  if not FHeadNames.Add(Source.Name) then
    Exit;
  var Entry := Default(TFetched);
  Entry.Id := Source.Id;
  Entry.Name := Source.Name;
  Entry.ForMerge := ForMerge;
  FHeads.Add(Entry);
end;

procedure TFetcher.PlanGiven(const Specs: TArray<TRefSpec>);
begin
  var Sources := TVec<TRemoteRef>.Create;
  for var Spec in Specs do
  begin
    if Spec.IsNegative then
      Continue;
    if Spec.IsPattern then
    begin
      for var Item in FRefs do
      begin
        if not Spec.Matches(Item.Name) or IsExcluded(Specs, Item.Name) then
          Continue;
        AddPair(Item, Spec.Map(Item.Name), Spec.Force);
        AddHead(Item, True);
        Sources.Add(Item);
      end;
      Continue;
    end;
    var Source := Spec.Source;
    if Source = '' then
      Source := 'HEAD';
    if Source.IndexOfAny([':', '~', '^', '?', '[', '\']) >= 0 then
      raise EPit.CreateFmt('invalid refspec ''%s''', [Spec.ToString]);
    var Found: TRemoteRef;
    if not FindRemoteRef(FRefs, Source, Found) then
    begin
      // An object by its name
      if not TOid.TryParse(Source, Found.Id) then
        raise EPit.CreateFmt('couldn''t find remote ref %s', [Source]);
      Found.Name := Source;
    end;
    if IsExcluded(Specs, Found.Name) then
      Continue;
    var Target := Spec.Target;
    if (Target <> '') and not Target.StartsWith('refs/') then
      if Target.StartsWith('heads/') or Target.StartsWith('tags/') or
          Target.StartsWith('remotes/') then
        Target := 'refs/' + Target
      else
        Target := 'refs/heads/' + Target;
    if (Target <> '') and not IsValidRefName(Target) then
      raise EPit.CreateFmt('invalid refspec ''%s''', [Spec.ToString]);
    AddPair(Found, Target, Spec.Force);
    AddHead(Found, True);
    Sources.Add(Found);
  end;
  // The tracking references follow
  var Tracking := FOptions.Settings.FetchSpecs;
  if FOptions.HasRefMap then
    Tracking := ParseRefSpecs(FOptions.RefMap);
  for var Source in Sources.ToArray do
    for var Spec in Tracking do
      if (Spec.Map(Source.Name) <> '') and not IsExcluded(Tracking, Source.Name) then
        AddPair(Source, Spec.Map(Source.Name), Spec.Force);
end;

procedure TFetcher.PlanConfigured;
begin
  var Specs := FOptions.Settings.FetchSpecs;
  // The branches of the configuration are for a merge
  var Merges: TArray<string> := [];
  var Branch := FRepo.Refs.HeadBranch;
  if Branch <> '' then
  begin
    var Key := 'branch.' + ShortRefName(Branch);
    if FRepo.Config.Get(Key + '.remote') = FOptions.Settings.Name then
      Merges := FRepo.Config.GetAll(Key + '.merge');
  end;
  if (Length(Specs) = 0) and (Length(Merges) = 0) then
  begin
    var Head: TRemoteRef;
    if not FindRemoteRef(FRefs, 'HEAD', Head) then
      raise EPit.Create('couldn''t find remote ref HEAD');
    AddPair(Head, '', False);
    AddHead(Head, True);
    Exit;
  end;
  // Those for the merge come first
  var ForMerge := TVec<TRemoteRef>.Create;
  var Others := TVec<TRemoteRef>.Create;
  var MergeNames: TArray<string> := [];
  for var Name in Merges do
  begin
    var Found: TRemoteRef;
    if FindRemoteRef(FRefs, Name, Found) then
      MergeNames := MergeNames + [Found.Name];
  end;
  for var Item in FRefs do
    if TArray.Contains<string>(MergeNames, Item.Name) then
      ForMerge.Add(Item)
    else
      Others.Add(Item);
  for var Item in ForMerge.ToArray do
  begin
    if MapRef(Specs, Item.Name) = '' then
      AddPair(Item, '', False);
    AddHead(Item, True);
  end;
  for var Spec in Specs do
  begin
    if Spec.IsNegative then
      Continue;
    if not Spec.IsPattern then
    begin
      var Found: TRemoteRef;
      if not FindRemoteRef(FRefs, Spec.Source, Found) then
        raise EPit.CreateFmt('couldn''t find remote ref %s', [Spec.Source]);
      if IsExcluded(Specs, Found.Name) then
        Continue;
      var Target := Spec.Target;
      if (Target <> '') and not Target.StartsWith('refs/') then
        Target := 'refs/heads/' + Target;
      AddPair(Found, Target, Spec.Force);
      AddHead(Found, False);
      Continue;
    end;
    for var Item in ForMerge.ToArray + Others.ToArray do
    begin
      if not Spec.Matches(Item.Name) or IsExcluded(Specs, Item.Name) then
        Continue;
      AddPair(Item, Spec.Map(Item.Name), Spec.Force);
      AddHead(Item, False);
    end;
  end;
end;

procedure TFetcher.Load(const Wanted: TArray<TRemoteRef>; const Limit: TDepthLimit);
begin
  var Download := Default(TDownload);
  Download.Remote := FRemote;
  Download.Refs := FRefs;
  Download.Wanted := Wanted;
  Download.Limit := Limit;
  Download.Filter := FOptions.Filter;
  Download.IsPromisor := FOptions.Settings.IsPromisor or (FOptions.Filter <> '');
  Download.IsFresh := FOptions.IsFresh;
  Download.KeepsPack := FOptions.Keeps;
  Download.TakesShallow := FOptions.UpdatesShallow;
  Download.Tips := FOptions.Tips;
  Pit.Fetching.Run(FRepo, Download);
  FRefused := FRefused + Download.Refused;
end;

function TFetcher.PlanTags: TArray<TRemoteRef>;
begin
  Result := [];
  if FTags = 'none' then
    Exit;
  if FTags = '' then
  begin
    var HasTracking := False;
    for var Pair in FPairs.ToArray do
      HasTracking := HasTracking or (Pair.Target <> '');
    if not HasTracking then
      Exit;
  end;
  for var Item in FRefs do
  begin
    if not Item.Name.StartsWith('refs/tags/') then
      Continue;
    if FTags <> 'all' then
    begin
      var Commit := Item.Id;
      if not Item.Peeled.IsZero then
        Commit := Item.Peeled;
      if FRepo.Refs.Exists(Item.Name) or not FRepo.Objects.Exists(Commit) then
        Continue;
    end;
    if FTargets.ContainsKey(Item.Name) then
      Continue;
    Result := Result + [Item];
    AddPair(Item, Item.Name, False);
    AddHead(Item, False);
  end;
end;

procedure TFetcher.Store(const Name: string; const OldId, NewId: TOid; const Reason: string);
begin
  if FOptions.DryRun then
    Exit;
  if Name.StartsWith('refs/heads/') and not NewId.IsZero then
  begin
    var Kind: TObjectKind;
    var Size: Integer;
    if not FRepo.Objects.TryHead(NewId, Kind, Size) or (Kind <> TObjectKind.Commit) then
      raise EPit.CreateFmt(
        'cannot update ref ''%s'': trying to write non-commit object %s to branch ''%s''',
        [Name, NewId.ToHex, Name]
      );
  end;
  var Repo := FRepo;
  var Message := FOptions.Action + ': ' + Reason;
  var Change: TProc :=
      procedure
      begin
        try
          if NewId.IsZero then
            Repo.Refs.Delete(Name)
          else
            Repo.Refs.UpdateFrom(Name, OldId, NewId, Message);
        except
          on EPit do
          begin
            // Another process may have fetched the same
            var Current: TOid;
            if not Repo.Refs.TryRead(Name, Current) or (Current <> NewId) then
              raise;
          end;
        end;
      end;
  if FOptions.Atomic then
  begin
    Changes.Add(Change);
    ChangeLines := ChangeLines + OldId.ToHex + ' ' + NewId.ToHex + ' ' + Name + NewLine;
  end
  else
    Change();
end;

procedure TFetcher.PruneRefs(const Specs: TArray<TRefSpec>);
begin
  var Alive := THashSet<string>.Create;
  try
    for var Item in FRefs do
      for var Spec in Specs do
        if Spec.Map(Item.Name) <> '' then
          Alive.Add(Spec.Map(Item.Name));
    for var Local in FRepo.Refs.List do
    begin
      var IsOurs := False;
      for var Spec in Specs do
        IsOurs := IsOurs or (Spec.Unmap(Local.Name) <> '');
      if not IsOurs or Alive.Contains(Local.Name) or
          (FRepo.Refs.SymbolicTarget(Local.Name) <> '') then
        Continue;
      Store(Local.Name, Local.Id, TOid.Zero, 'prune');
      var Line := LineOf('-', '[deleted]', '(none)', ShortRefName(Local.Name), '');
      Line.OldId := Local.Id;
      Line.Name := Local.Name;
      FLines.Add(Line);
    end;
  finally
    Alive.Free;
  end;
end;

procedure TFetcher.Update(const Pair: TFetchPair);
begin
  var Source := Pair.Source;
  var Target := Pair.Target;
  if TArray.Contains<TOid>(FRefused, Source.Id) then
  begin
    Note(
      'warning: rejected ' + IfThen(Target = '', Source.Name, Target) +
          ' because shallow roots are not allowed to be updated'
    );
    Exit;
  end;
  var Line := LineOf(' ', '', ShortRefName(Source.Name), ShortRefName(Target), '');
  Line.NewId := Source.Id;
  Line.Name := Target;
  if Source.Name.StartsWith('refs/tags/') and Target.StartsWith('refs/tags/') then
    Line.Source := ShortRefName(Source.Name);
  if Target = '' then
  begin
    Line.Mark := '*';
    Line.Summary := IfThen(Source.Name.StartsWith('refs/tags/'), 'tag', 'branch');
    Line.Target := 'FETCH_HEAD';
    Line.Name := 'FETCH_HEAD';
    if not FOptions.Porcelain then
      FLines.Add(Line);
    Exit;
  end;
  var OldId: TOid;
  if not FRepo.Refs.TryRead(Target, OldId) then
    OldId := TOid.Zero;
  Line.OldId := OldId;
  var Refuse: TProc<string> :=
      procedure(Reason: string)
      begin
        Line.Mark := '!';
        Line.Summary := '[rejected]';
        Line.Extra := Reason;
        FLines.Add(Line);
        FHasFailed := True;
      end;
  if OldId = Source.Id then
  begin
    if FOptions.Verbose then
    begin
      Line.Mark := '=';
      Line.Summary := '[up to date]';
      FLines.Add(Line);
    end;
    Exit;
  end;
  var Reason := '';
  var IsForced := FOptions.Force or Pair.Force;
  if OldId.IsZero then
  begin
    Line.Mark := '*';
    Reason := 'storing head';
    if Source.Name.StartsWith('refs/tags/') then
    begin
      Line.Summary := '[new tag]';
      Reason := 'storing tag';
    end
    else if Source.Name.StartsWith('refs/heads/') then
      Line.Summary := '[new branch]'
    else
    begin
      Line.Summary := '[new ref]';
      Reason := 'storing ref';
    end;
  end
  else if Target.StartsWith('refs/tags/') then
  begin
    if not IsForced then
    begin
      Refuse('would clobber existing tag');
      Exit;
    end;
    Line.Mark := 't';
    Line.Summary := '[tag update]';
    Reason := 'updating tag';
  end
  else
  begin
    var OldCommit: TOid;
    var NewCommit: TOid;
    var Old := FRepo.Objects.Abbreviate(OldId);
    var New := FRepo.Objects.Abbreviate(Source.Id);
    if FRepo.Objects.TryPeel(OldId, TObjectKind.Commit, OldCommit) and
        FRepo.Objects.TryPeel(Source.Id, TObjectKind.Commit, NewCommit) and
        IsAncestor(FRepo.Objects, OldCommit, NewCommit) then
    begin
      Line.Summary := Old + '..' + New;
      Reason := 'fast-forward';
    end
    else if IsForced then
    begin
      Line.Mark := '+';
      Line.Summary := Old + '...' + New;
      Line.Extra := 'forced update';
      Reason := 'forced-update';
    end
    else
    begin
      Refuse('non-fast-forward');
      Exit;
    end;
  end;
  try
    Store(Target, OldId, Source.Id, Reason);
  except
    on E: EPit do
    begin
      Note('error: ' + E.Message);
      Line.Mark := '!';
      Line.Extra := 'unable to update local ref';
      FHasFailed := True;
      FHasConflict := FHasConflict or E.Message.Contains('cannot create');
    end;
  end;
  FLines.Add(Line);
end;

procedure TFetcher.SetUpstream;
begin
  var Branch := FRepo.Refs.HeadBranch;
  if Branch = '' then
  begin
    Note('warning: could not set upstream of HEAD to a branch: HEAD is detached');
    Exit;
  end;
  var Found := '';
  for var Head in FHeads.ToArray do
    if Head.ForMerge then
      if Found <> '' then
      begin
        Note('warning: multiple branches detected, incompatible with --set-upstream');
        Exit;
      end
      else
        Found := Head.Name;
  if Found = '' then
  begin
    Note(
      'warning: no source branch found;'#10'you need to specify exactly one branch with the ' +
          '--set-upstream option'
    );
    Exit;
  end;
  if not Found.StartsWith('refs/heads/') then
  begin
    Note('warning: not setting upstream for a remote remote-tracking branch');
    Exit;
  end;
  var Key := 'branch.' + ShortRefName(Branch);
  SetConfigValue(FRepo.Config.LocalPath, Key + '.remote', FOptions.Settings.Name);
  SetConfigValue(FRepo.Config.LocalPath, Key + '.merge', Found);
end;

procedure TFetcher.WriteHeads;
begin
  var Url := ShortFrom(FRemote.Url);
  var Text := '';
  for var IsMerge := True downto False do
    for var Entry in FHeads.ToArray do
      if (Entry.ForMerge = IsMerge) and not TArray.Contains<TOid>(FRefused, Entry.Id) then
        Text := Text + Entry.Id.ToHex + #9 + IfThen(IsMerge, '', 'not-for-merge') + #9 +
            RemoteWords(Entry.Name, Url) + NewLine;
  var Path := FRepo.GitPath('FETCH_HEAD');
  if FOptions.Append and IsFile(Path) then
    Text := ReadText(Path) + Text;
  WriteText(Path, Text);
end;

function TFetcher.Run: Integer;
begin
  FTags := FOptions.Tags;
  if FTags = '' then
    case FOptions.Settings.TagOption of
      '--no-tags': FTags := 'none';
      '--tags': FTags := 'all';
    end;
  var Given := ParseRefSpecs(JoinTagWords(FOptions.Specs));
  var Specs := Given;
  if Length(Given) = 0 then
  begin
    if FOptions.PruneTags and FOptions.Prune then
      FOptions.Settings.FetchSpecs := FOptions.Settings.FetchSpecs +
          [TRefSpec.Parse('refs/tags/*:refs/tags/*')];
    Specs := FOptions.Settings.FetchSpecs;
    if FRepo.Refs.HeadBranch <> '' then
      for var Name in FRepo.Config.GetAll(
        'branch.' + ShortRefName(FRepo.Refs.HeadBranch) + '.merge'
      ) do
        Specs := Specs + [TRefSpec.Parse(Name)];
  end;
  var NeedsTags := (FTags <> 'none') or FOptions.PruneTags;
  FRefs := FRemote.ListRefs(False, PrefixesOf(Specs, NeedsTags));
  if FRemote.Options.ShowProgress then
    FlushOutput;
  if Length(Given) > 0 then
    PlanGiven(Given)
  else
    PlanConfigured;
  PlanTags;
  if not FOptions.UpdatesHead then
    for var Pair in FPairs.ToArray do
    begin
      var User: string;
      if Pair.Target.StartsWith('refs/heads/') and
          FindBranchUser(FRepo, Pair.Target, True, User) then
      begin
        // What an earlier fetch has got no longer counts
        if FOptions.WritesHead and not FOptions.Append and not FOptions.DryRun then
          WriteText(FRepo.GitPath('FETCH_HEAD'), '');
        raise EPit.CreateFmt(
          'refusing to fetch into branch ''%s'' checked out at ''%s''',
          [Pair.Target, User]
        );
      end;
    end;
  // What is in the way of new names goes first
  if FOptions.Prune then
  begin
    var Pruned := Given;
    if Length(Given) = 0 then
      Pruned := FOptions.Settings.FetchSpecs;
    FRepo.Refs.BeginBatch;
    try
      PruneRefs(Pruned);
    finally
      FRepo.Refs.EndBatch;
    end;
  end;
  // In the order of the other side, which matters to servers of git that look for a depth
  var Wanted := TVec<TRemoteRef>.Create;
  var Sources := THashSet<string>.Create;
  try
    // A new depth is only for what has changed, or for everything when nothing has
    if FOptions.Limit.IsSet then
      for var Pair in FPairs.ToArray do
      begin
        var Id: TOid;
        if (Pair.Target = '') or not FRepo.Refs.TryRead(Pair.Target, Id) or
            (Id <> Pair.Source.Id) then
          Sources.Add(Pair.Source.Name);
      end;
    if Sources.Count = 0 then
      for var Pair in FPairs.ToArray do
        Sources.Add(Pair.Source.Name);
    for var Item in FRefs do
      if Sources.Remove(Item.Name) then
        Wanted.Add(Item);
    // Objects that were given by their names
    for var Pair in FPairs.ToArray do
      if Sources.Contains(Pair.Source.Name) then
        Wanted.Add(Pair.Source);
  finally
    Sources.Free;
  end;
  Load(Wanted.ToArray, FOptions.Limit);
  if FTags = '' then
    Load(PlanTags, Default(TDepthLimit));
  FRemote.Close;
  FRepo.Refs.BeginBatch;
  try
    for var Pair in FPairs.ToArray do
      Update(Pair);
    if FOptions.Atomic and not FHasFailed and (Changes.Count > 0) then
    begin
      FRepo.Refs.Prepare(ChangeLines);
      var IsDone := False;
      try
        for var Change in Changes.ToArray do
          Change();
        IsDone := True;
      finally
        FRepo.Refs.Finish(ChangeLines, IsDone);
      end;
    end;
  finally
    FRepo.Refs.EndBatch;
  end;

  if FOptions.Porcelain then
  begin
    for var Line in FLines.ToArray do
      if not FOptions.Quiet then
        EmitLine(Line.Mark + ' ' + Line.OldId.ToHex + ' ' + Line.NewId.ToHex + ' ' + Line.Name);
  end
  else if (FLines.Count > 0) and not FOptions.Quiet then
  begin
    Note('From ' + ShortFrom(FRemote.Url));
    for var Line in FormatLines(FLines.ToArray) do
      Note(Line);
  end;
  if FHasConflict then
    Note(
      'error: some local refs could not be updated; try running'#10' ''git remote prune ' +
          FOptions.Settings.Name + ''' to remove any old, conflicting branches'
    );
  if FOptions.WritesHead and not FOptions.DryRun then
    WriteHeads;
  if FOptions.SetsUpstream then
    SetUpstream;
  Result := 0;
  if FHasFailed then
    Result := 1;
end;

const
  FetchFlags = 'p|prune P|prune-tags t|tags n no-tags f|force q|quiet v|verbose all multiple ' +
      'dry-run progress a|append atomic porcelain refmap= upload-pack= o|server-option= ' +
      'k|keep u|update-head-ok update-shallow set-upstream write-fetch-head filter= refetch ' +
      'negotiation-tip= prefetch show-forced-updates auto-gc auto-maintenance write-commit-graph ' +
      'j|jobs= 4|ipv4 6|ipv6 recurse-submodules=? no-recurse-submodules ' + DepthOptions;

// For `--prefetch`: everything goes below refs/prefetch, where it does not get into the way
function PrefetchSpecs(const Specs: TArray<TRefSpec>): TArray<TRefSpec>;
begin
  Result := [];
  for var Item in Specs do
  begin
    var Spec := Item;
    if not Spec.IsNegative then
    begin
      if not Spec.HasTarget or (Spec.Target = '') or Spec.Source.StartsWith('refs/tags/') then
        Continue;
      if Spec.Target.StartsWith('refs/') then
        Spec.Target := Spec.Target.Substring(5);
      Spec.Target := 'refs/prefetch/' + Spec.Target;
      Spec.Force := True;
    end;
    Result := Result + [Spec];
  end;
end;

// What the arguments say, for any remote
function FetchOptionsOf(
  const Repo: TRepo;
  const Args: TArgs;
  const Arguments: TArray<string>;
  const RemoteName, Action: string
): TFetchOptions;
begin
  Result := Default(TFetchOptions);
  Result.Settings := RemoteSettings(Repo.Config, RemoteName);
  Result.Force := Args.Has('force');
  if Args.Has('prefetch') then
    Result.Settings.FetchSpecs := PrefetchSpecs(Result.Settings.FetchSpecs);
  var Key := 'remote.' + RemoteName;
  if RemoteName.Contains(NewLine) then
    raise EPit.CreateFmt('''%s'' is not a valid remote name', [RemoteName]);
  Result.Prune := Repo.Config.GetBool(
    Key + '.prune',
    Repo.Config.GetBool('fetch.prune', False)
  );
  if LastOption(Arguments, 'prune') <> '' then
    Result.Prune := LastOption(Arguments, 'prune') = '--prune';
  if Args.Has('prune') then
    Result.Prune := True;
  Result.PruneTags := Repo.Config.GetBool(
    Key + '.prunetags',
    Repo.Config.GetBool('fetch.prunetags', False)
  );
  if LastOption(Arguments, 'prune-tags') <> '' then
    Result.PruneTags := LastOption(Arguments, 'prune-tags') = '--prune-tags';
  if Args.Has('prune-tags') then
    Result.PruneTags := True;
  Result.Quiet := Args.Has('quiet');
  Result.Verbose := Args.Has('verbose');
  Result.DryRun := Args.Has('dry-run');
  Result.Append := Args.Has('append');
  Result.Atomic := Args.Has('atomic');
  Result.Porcelain := Args.Has('porcelain');
  Result.WritesHead := LastOption(Arguments, 'write-fetch-head') <> '--no-write-fetch-head';
  Result.UpdatesHead := Args.Has('update-head-ok');
  Result.UpdatesShallow := Args.Has('update-shallow');
  Result.SetsUpstream := Args.Has('set-upstream');
  Result.HasRefMap := Args.Has('refmap');
  for var Text in Args.GetAll('refmap') do
    if Text <> '' then
      Result.RefMap := Result.RefMap + [Text];
  if Args.Has('tags') then
    Result.Tags := 'all';
  if Args.Has('n') or (LastOption(Arguments, 'tags') = '--no-tags') then
    Result.Tags := 'none';
  Result.Limit := TDepthLimit.FromArgs(Args, Repo);
  Result.Filter := Result.Settings.Filter;
  if LastOption(Arguments, 'filter') = '--no-filter' then
    Result.Filter := ''
  else if Args.Has('filter') then
    Result.Filter := TObjectFilter.Parse(Args.Get('filter')).Text;
  if not Result.Settings.IsPromisor and not Args.Has('filter') then
    Result.Filter := '';
  Result.IsFresh := Args.Has('refetch');
  Result.Keeps := Args.Has('keep');
  Result.Tips := Args.GetAll('negotiation-tip');
  Result.Action := (Action + ' ' + string.Join(' ', Arguments)).Trim;
end;

function DoFetch(const Context: TContext; const Args: TArgs; const Options: TFetchOptions): Integer;
begin
  var Repo := Context.Repo;
  var Settings := Options.Settings;
  var Remote := OpenForFetch(
    Repo,
    IfThen(Settings.IsConfigured, Repo.StartDirectory, Context.Directory),
    Settings,
    Args
  );
  Remote.Options.ShowProgress := WantsProgress(Args, Context.Arguments);
  // Remembered, so that later fetches leave out the same
  if Args.Has('filter') and Settings.IsConfigured then
  begin
    var Path := Repo.Config.LocalPath;
    var Key := 'remote.' + Settings.Name;
    if Repo.Config.GetInt('core.repositoryformatversion', 0) = 0 then
      SetConfigValue(Path, 'core.repositoryformatversion', '1');
    SetConfigValue(Path, Key + '.promisor', 'true');
    SetConfigValue(Path, Key + '.partialclonefilter', Options.Filter);
  end;
  Result := TFetcher.Create(Repo, Remote, Options).Run;
end;

// git starts itself for each of several remotes, which the logs show
function ActionForMany(const Args: TArgs; const Arguments: TArray<string>): string;
begin
  Result := 'fetch --append --no-auto-gc --no-write-commit-graph';
  if Args.Has('prune') then
    Result := Result + ' --prune'
  else if LastOption(Arguments, 'prune') <> '' then
    Result := Result + ' --no-prune';
  if Args.Has('prune-tags') then
    Result := Result + ' --prune-tags';
  if Args.Has('force') then
    Result := Result + ' --force';
  if Args.Has('n') or (LastOption(Arguments, 'tags') = '--no-tags') then
    Result := Result + ' --no-tags'
  else if Args.Has('tags') then
    Result := Result + ' --tags';
  if Args.Has('keep') then
    Result := Result + ' --keep';
  if Args.Has('update-head-ok') then
    Result := Result + ' --update-head-ok';
  for var Item in Args.GetAll('verbose') do
    Result := Result + ' -v';
  if Args.Has('quiet') then
    Result := Result + ' -q';
  if Args.Has('ipv4') then
    Result := Result + ' --ipv4'
  else if Args.Has('ipv6') then
    Result := Result + ' --ipv6';
end;

// What all references stand for, when there are submodules that this matters to
function TipsOf(const Repo: TRepo): TArray<TOid>;
begin
  Result := [];
  if not IsDirectory(Repo.GitPath('modules')) and not IsFile(Repo.FullPath('.gitmodules')) then
    Exit;
  var Id: TOid;
  for var Item in Repo.Refs.List do
    if Repo.Objects.TryPeel(Item.Id, TObjectKind.Commit, Id) then
      Result := Result + [Id];
  if not Repo.HeadCommit.IsZero then
    Result := Result + [Repo.HeadCommit];
end;

function FetchHere(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, FetchFlags);
  var Repo := Context.Repo;
  var Words := Args.All;
  var Names: TArray<string> := [];
  var IsMany := False;
  if Args.Has('all') then
  begin
    if Length(Words) = 1 then
      raise EPit.Create('fetch --all does not take a repository argument')
    else if Length(Words) > 1 then
      raise EPit.Create('fetch --all does not make sense with refspecs');
    IsMany := True;
    for var Name in RemoteNames(Repo.Config) do
      if not Repo.Config.GetBool(
        'remote.' + Name + '.skipfetchall',
        Repo.Config.GetBool('remote.' + Name + '.skipdefaultupdate', False)
      ) then
        Names := Names + [Name];
  end
  else
  begin
    // A group stands for its members
    for var Word in Words do
    begin
      if not Args.Has('multiple') and (Length(Words) > 1) then
        Break;
      var Members: TArray<string> := [];
      for var Line in Repo.Config.GetAll('remotes.' + Word) do
        for var Member in Line.Split([' ']) do
          if Member <> '' then
            Members := Members + [Member];
      if Length(Members) > 0 then
      begin
        Names := Names + Members;
        IsMany := True;
      end
      else if Args.Has('multiple') then
      begin
        if not RemoteSettings(Repo.Config, Word).IsConfigured then
          raise EPit.CreateFmt('no such remote or remote group: %s', [Word]);
        Names := Names + [Word];
        IsMany := True;
      end;
    end;
  end;
  if IsMany and not Args.Has('multiple') and (Length(Names) = 1) then
  begin
    Words := Names;
    IsMany := False;
  end;
  if not IsMany then
  begin
    var Name := DefaultRemote(Repo);
    if Length(Words) > 0 then
      Name := Words[0];
    var Options := FetchOptionsOf(Repo, Args, Context.Arguments, Name, 'fetch');
    Options.Specs := Copy(Words, 1, Length(Words));
    Exit(DoFetch(Context, Args, Options));
  end;
  Result := 0;
  if not Args.Has('append') and not Args.Has('dry-run') then
    WriteText(Repo.GitPath('FETCH_HEAD'), '');
  var Done: TArray<string> := [];
  for var Name in Names do
  begin
    if TArray.Contains<string>(Done, Name) then
      Continue;
    Done := Done + [Name];
    if not Args.Has('quiet') and not Args.Has('porcelain') then
      EmitLine('Fetching ' + Name);
    try
      var Options := FetchOptionsOf(Repo, Args, Context.Arguments, Name, 'fetch');
      Options.Append := True;
      Options.Action := ActionForMany(Args, Context.Arguments) + ' ' + Name;
      if DoFetch(Context, Args, Options) <> 0 then
        Result := 1;
    except
      // The others are fetched all the same
      on E: EPit do
      begin
        Note(E.Prefix + E.Message);
        Note('error: could not fetch ' + Name);
        Result := 1;
      end;
    end;
  end;
end;

function RunFetch(const Context: TContext): Integer;
begin
  var Known := TipsOf(Context.Repo);
  Result := FetchHere(Context);
  var Args := TArgs.Create(Context.Arguments, FetchFlags);
  if (Result = 0) and not Args.Has('dry-run') then
    Result := FetchSubmodules(
      Context,
      RecursionOption(Args),
      TipsOf(Context.Repo),
      Known,
      Args.Has('quiet')
    );
  if not Args.Has('dry-run') then
    UpdateCommitGraph(Context.Repo, 'fetch.writecommitgraph', False, True);
end;

function RunPull(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    FetchFlags + 'r|rebase=? no-rebase ff ff-only no-ff no-edit e|edit autostash no-autostash'
  );
  var Repo := Context.Repo;
  Repo.NeedWorkTree;
  var Name := DefaultRemote(Repo);
  if Length(Args.All) > 0 then
    Name := Args.All[0];
  var Options := FetchOptionsOf(Repo, Args, Context.Arguments, Name, 'pull');
  Options.Specs := Copy(Args.All, 1, Length(Args.All));
  // The branch that is checked out is moved by the merge
  Options.UpdatesHead := False;
  var Action := Options.Action;
  var Known := TipsOf(Repo);
  Result := DoFetch(Context, Args, Options);
  if Result <> 0 then
    Exit;
  Result := FetchSubmodules(
    Context,
    RecursionOption(Args),
    TipsOf(Repo),
    Known,
    Args.Has('quiet')
  );
  if Result <> 0 then
    Exit;
  // What FETCH_HEAD says is for a merge
  var Target := TOid.Zero;
  var Words := '';
  for var Line in Chomp(ReadText(Repo.GitPath('FETCH_HEAD'))).Split([NewLine]) do
  begin
    var Parts := Line.Split([#9]);
    if (Length(Parts) = 3) and (Parts[1] = '') then
    begin
      if not Target.IsZero then
        raise EPit.Create('pulling more than one branch is not supported');
      Target := TOid.Parse(Parts[0]);
      Words := Parts[2];
    end;
  end;
  if Target.IsZero then
    raise EPit.CreateError(
      'There is no tracking information for the current branch.'#10 +
          'Please specify which branch you want to merge with.'
    );
  Target := Repo.Objects.Peel(Target, TObjectKind.Commit);
  var Head := Repo.HeadCommit;
  var CanForward := Head.IsZero or IsAncestor(Repo.Objects, Head, Target);
  var IsCurrent := not Head.IsZero and IsAncestor(Repo.Objects, Target, Head);
  var Setting := Repo.Config.Get('pull.rebase');
  if Args.Has('rebase') then
    Setting := Args.Get('rebase').ToLower;
  var RebaseOptions: TArray<string> := [];
  case Setting of
    'merges', 'm': RebaseOptions := ['--rebase-merges'];
    'interactive', 'i': RebaseOptions := ['--interactive'];
  end;
  var WantsRebase := (Args.Has('rebase') or not Args.Has('no-rebase')) and
      ((Length(RebaseOptions) > 0) or (Setting = 'true') or
      Args.Has('rebase') and (Setting = ''));
  if Args.Has('quiet') then
    RebaseOptions := RebaseOptions + ['--quiet'];
  if Args.Has('autostash') then
    RebaseOptions := RebaseOptions + ['--autostash']
  else if Args.Has('no-autostash') then
    RebaseOptions := RebaseOptions + ['--no-autostash'];
  var AutoStash := (Args.Has('autostash') or Repo.Config.GetBool('merge.autostash', False)) and
      not Args.Has('no-autostash');
  var OnlyForward := Args.Has('ff-only') or (Repo.Config.Get('pull.ff') = 'only');
  if not CanForward and not IsCurrent then
  begin
    if OnlyForward and not WantsRebase then
      raise EPit.Create('Not possible to fast-forward, aborting.');
    var IsTold := Args.Has('rebase') or (Setting <> '') or Args.Has('no-ff') or Args.Has('ff') or
        (Repo.Config.Get('pull.ff') <> '');
    for var Text in Context.Arguments do
      IsTold := IsTold or (Text = '--no-rebase');
    if not IsTold then
      raise EPit.Create('Need to specify how to reconcile divergent branches.');
  end;
  // Afterwards the submodules get the commits of the new index
  var UpdateSubmodules: TFunc<Integer, Integer> :=
      function(Code: Integer): Integer
      begin
        Result := Code;
        if (Code <> 0) or not WantsRecursion(Repo, RecursionOption(Args)) then
          Exit;
        var Rest: TArray<string> := ['submodule', 'update', '--recursive'];
        if WantsRebase then
          Rest := Rest + ['--rebase'];
        Result := RunInside(Context, Repo.WorkTree, Rest);
      end;
  if WantsRebase and not CanForward then
    Exit(UpdateSubmodules(RebaseForPull(Context, Target, Action, RebaseOptions)));
  var Branch := Repo.Refs.HeadBranch;
  var Message := 'Merge ' + Words;
  if (Branch <> 'refs/heads/main') and (Branch <> 'refs/heads/master') then
    Message := Message + ' into ' + IfThen(Branch = '', 'HEAD', ShortRefName(Branch));
  Result := MergeForPull(
    Repo,
    Target,
    Action,
    Message + NewLine,
    Args.Has('no-ff'),
    Args.Has('quiet'),
    AutoStash
  );
  Result := UpdateSubmodules(Result);
end;

{ clone }

function NameFromUrl(const Url: string): string;
begin
  Result := Url;
  // Without the host: `host:x` and `scheme://host/x`
  if Url.Contains('://') then
    Result := Url.Substring(Url.IndexOf('://') + 3)
  else if LooksLikeUrl(Url) then
    Result := Url.Substring(Url.LastIndexOf(':') + 1);
  while Result.EndsWith('/') do
    Result := Result.Substring(0, Length(Result) - 1);
  if Result.EndsWith('/.git') then
    Result := Result.Substring(0, Length(Result) - 5);
  Result := NameOf(Result);
  if Result.EndsWith('.git') then
    Result := Result.Substring(0, Length(Result) - 4)
  else if Result.EndsWith('.bundle') then
    Result := Result.Substring(0, Length(Result) - 7);
  if Result = '' then
    raise EPit.CreateFmt('could not guess a directory name from ''%s''', [Url]);
end;

// The directory of the objects of a repository of this computer
function ObjectsOf(const Path: string; out Objects: string): Boolean;
begin
  Objects := '';
  var Endings: TArray<string> := ['/.git', '', '.git/.git', '.git'];
  for var Ending in Endings do
  begin
    var Folder := Path + Ending;
    if IsFile(Folder) and ReadText(Folder).StartsWith('gitdir: ') then
      Folder := ReadGitFile(Folder);
    if (Folder <> '') and LooksLikeGitDir(Folder) then
    begin
      // Those of a linked work tree are in the main repository
      Objects := AbsolutePath(CommonDirOf(Folder) + '/objects');
      Exit(True);
    end;
  end;
  Result := False;
end;

procedure AddAlternate(const GitDir, Objects: string);
begin
  AppendText(GitDir + '/objects/info/alternates', Objects + NewLine);
end;

// Copies the files with the objects, as links when that works
procedure CopyObjects(const Source, Target: string; UseLinks: Boolean);
begin
  var CanLink := UseLinks;
  for var Folder in TFileSystem.Host.ListDirectory(Source) do
  begin
    if Folder.Kind <> TFileKind.fkDirectory then
      Continue;
    MakeDirectories(Target + '/' + Folder.Name);
    for var Entry in TFileSystem.Host.ListDirectory(Source + '/' + Folder.Name) do
    begin
      var From := Source + '/' + Folder.Name + '/' + Entry.Name;
      var Into := Target + '/' + Folder.Name + '/' + Entry.Name;
      if (Entry.Kind = TFileKind.fkDirectory) or Entry.Name.StartsWith('tmp_') or
          Entry.Name.EndsWith('.lock') then
        Continue;
      if (Folder.Name = 'info') and (Entry.Name = 'alternates') then
      begin
        // Relative ones start at another place now
        for var Line in ReadText(From).Split([NewLine]) do
          if (Line <> '') and not Line.StartsWith('#') then
            AppendText(Into, AbsolutePath(JoinPath(Source, Line)) + NewLine);
        Continue;
      end;
      if IsFile(Into) then
        Continue;
      if CanLink then
        try
          TFile.CreateHardLink(Into, From);
          Continue;
        except
          // Another file system
          on EInOutError do
            CanLink := False;
        end;
      TFile.Copy(From, Into);
      SetReadOnly(Into);
    end;
  end;
end;

// The files of --template or init.templateDir in place of the usual ones
procedure CopyTemplate(const GitDir, Template: string);
begin
  RemoveFile(GitDir + '/description');
  RemoveFile(GitDir + '/info/exclude');
  if IsDirectory(GitDir + '/hooks') then
    RemoveTree(GitDir + '/hooks');
  if IsDirectory(GitDir + '/info') then
    RemoveTree(GitDir + '/info');
  if Template = '' then
    Exit;
  if not IsDirectory(Template) then
  begin
    Note('warning: templates not found in ' + Template);
    Exit;
  end;
  var Folders := TVec<string>.Create;
  Folders.Add('');
  while Folders.Count > 0 do
  begin
    var Folder := Folders.Pop;
    for var Entry in TFileSystem.Host.ListDirectory(Template + Folder) do
    begin
      var Name := Folder + '/' + Entry.Name;
      if Entry.Name.StartsWith('.') then
        Continue;
      if Entry.Kind = TFileKind.fkDirectory then
      begin
        MakeDirectories(GitDir + Name);
        Folders.Add(Name);
      end
      else if Name = '/config' then
      begin
        // What the new repository says about itself counts more
        var Given := TConfig.Create;
        Given.LoadFile(Template + Name);
        for var Item in Given.Entries do
          if not Item.Key.StartsWith('core.') and not Item.Key.StartsWith('extensions.') then
            SetConfigValue(GitDir + '/config', Item.Key, Item.Value, True);
      end
      else if not StateOf(GitDir + Name).Exists then
        TFile.Copy(Template + Name, GitDir + Name);
    end;
  end;
end;

// The branch that HEAD of the other side stands for, or one with the same commit when it does not
// say so
function GuessHead(
  const Refs: TArray<TRemoteRef>;
  const Remote: TRemote;
  const HeadId: TOid;
  const Preferred: string
): string;
begin
  Result := Remote.HeadTarget;
  if (Result <> '') or HeadId.IsZero then
    Exit;
  var Names: TArray<string> := ['refs/heads/' + Preferred, 'refs/heads/master'];
  for var Name in Names do
    for var Item in Refs do
      if (Item.Name = Name) and (Item.Id = HeadId) then
        Exit(Name);
  for var Item in Refs do
    if Item.Name.StartsWith('refs/heads/') and (Item.Id = HeadId) then
      Exit(Item.Name);
end;

const
  CloneFlags = 'q|quiet bare n|no-checkout b|branch= o|origin= u|upload-pack= l|local tags ' +
      'v|verbose single-branch mirror progress c|config= hardlinks s|shared reference= ' +
      'reference-if-able= dissociate separate-git-dir= template= filter= server-option= ' +
      'reject-shallow j|jobs= 4|ipv4 6|ipv6 ref-format= recurse-submodules|recursive=? ' +
      'shallow-submodules no-shallow-submodules remote-submodules no-remote-submodules ' +
      'also-filter-submodules sparse ' + DepthOptions;

function UsageError(const Message: string): EPit;
begin
  Result := EPit.Create(Message);
  Result.ExitCode := 129;
end;

function RunClone(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, CloneFlags);
  if Args.Has('deepen') or Args.Has('unshallow') then
    raise EPit.CreateError('unknown option `deepen''', 129);
  var Names := Args.All;
  if Length(Names) = 0 then
    raise UsageError('You must specify a repository to clone.');
  if Length(Names) > 2 then
    raise UsageError('Too many arguments.');
  var IsMirror := Args.Has('mirror');
  var IsBare := Args.Has('bare') or IsMirror;
  if IsBare and Args.Has('separate-git-dir') then
    raise EPit.Create('options ''--bare'' and ''--separate-git-dir'' cannot be used together');
  var Global := Context.GlobalConfig;
  var OriginName := Args.Get('origin', Global.Get('clone.defaultremotename', 'origin'));
  if not IsValidRefName('refs/remotes/' + OriginName + '/x') then
    raise EPit.CreateFmt('''%s'' is not a valid remote name', [OriginName]);

  // A path of this computer goes into the configuration as an absolute one
  var Url := Names[0];
  var LocalObjects := '';
  var IsPath := not LooksLikeUrl(Url);
  if IsPath then
  begin
    var Path := AbsolutePath(Context.FullPath(ExpandHome(Url)));
    if not StateOf(Path).Exists and not StateOf(Path + '.git').Exists then
      raise EPit.CreateFmt('repository ''%s'' does not exist', [Url]);
    ObjectsOf(Path, LocalObjects);
    if not StateOf(Path).Exists then
      Path := Path + '.git';
    Url := Path;
  end;
  var Target := '';
  if Length(Names) = 2 then
    Target := Names[1]
  else
  begin
    Target := NameFromUrl(Names[0]);
    if IsBare then
      Target := Target + '.git';
  end;
  while (Length(Target) > 1) and Target.EndsWith('/') do
    Target := Target.Substring(0, Length(Target) - 1);
  var Shown := Target;
  Target := AbsolutePath(Context.FullPath(Target));
  var IsNew := not StateOf(Target).Exists;
  if not IsNew and
      (not IsDirectory(Target) or
      (Length(TFileSystem.Host.ListDirectory(Target)) > 0)) then
    raise EPit.CreateFmt(
      'destination path ''%s'' already exists and is not an empty directory.',
      [Shown]
    );
  var IsQuiet := Args.Has('quiet');
  var Filter := TObjectFilter.Parse(Args.Get('filter')).Text;
  // Remembered also when it has no effect on this command
  var LaterFilter := Filter;
  if not IsQuiet then
    if IsBare then
      Note('Cloning into bare repository ''' + Shown + '''...')
    else
      Note('Cloning into ''' + Shown + '''...');
  var GitDir := Target;
  if not IsBare then
    GitDir := Target + '/.git';
  var SeparateDir := '';
  if Args.Has('separate-git-dir') then
  begin
    SeparateDir := AbsolutePath(Context.FullPath(Args.Get('separate-git-dir')));
    if StateOf(SeparateDir).Exists and
        (not IsDirectory(SeparateDir) or
        (Length(TFileSystem.Host.ListDirectory(SeparateDir)) > 0)) then
      raise EPit.CreateFmt(
        'repository path ''%s'' already exists and is not an empty directory.',
        [Args.Get('separate-git-dir')]
      );
    GitDir := SeparateDir;
  end;
  if Args.Has('also-filter-submodules') then
  begin
    if not Args.Has('filter') then
      raise EPit.Create('the option ''--also-filter-submodules'' requires ''--filter''');
    if not Args.Has('recursive') then
      raise EPit.Create(
        'the option ''--also-filter-submodules'' requires ''--recurse-submodules'''
      );
  end;
  Result := 0;
  var Limit := TDepthLimit.FromArgs(Args, nil);
  // Only a path is taken without the protocol
  var IsLocal := IsPath and (LocalObjects <> '') and
      (LastOption(Context.Arguments, 'local') <> '--no-local');
  // A limited history is one of a single branch, even when the limit is ignored after that
  var IsSingle := Args.Has('single-branch') or
      Limit.IsSet and (LastOption(Context.Arguments, 'single-branch') = '');
  if IsLocal then
  begin
    var Ignored: TArray<string> := ['depth', 'shallow-since', 'shallow-exclude', 'filter'];
    for var Name in Ignored do
      if Args.Has(Name) then
        Note('warning: --' + Name + ' is ignored in local clones; use file:// instead.');
    Limit := Default(TDepthLimit);
    Filter := '';
    if IsFile(ParentOf(LocalObjects) + '/shallow') then
    begin
      if Args.Has('local') then
        Note('warning: source repository is shallow, ignoring --local');
      IsLocal := False;
    end;
  end;
  try
    // Settings for the new repository already count for getting it
    ApplyOverrides(Global, Args.GetAll('config'));
    var Settings := RemoteSettings(Global, OriginName);
    Settings.Urls := [RewriteUrl(Global, Url, False)];
    var Options := DefaultOptions;
    Options.Program_ := Args.Get('upload-pack', Settings.UploadPack);
    Options.Proxy := Settings.Proxy;
    Options.ServerOptions := Args.GetAll('server-option');
    Options.Quiet := IsQuiet;
    Options.ShowProgress := WantsProgress(Args, Context.Arguments);
    var Remote := OpenRemote(Settings.Url, Context.Directory, Global, Options);
    var RefPrefixes: TArray<string> := ['HEAD', 'refs/heads/', 'refs/tags/'];
    if IsMirror or (Length(Settings.FetchSpecs) > 0) then
      RefPrefixes := ['HEAD', 'refs/'];
    var Refs := Remote.ListRefs(False, RefPrefixes);
    var RejectsShallow := Args.Has('reject-shallow') or
        (LastOption(Context.Arguments, 'reject-shallow') = '') and
        Global.GetBool('clone.rejectshallow', False);
    if RejectsShallow and
        ((Length(Remote.ServerShallow) > 0) or
        (LocalObjects <> '') and IsFile(ParentOf(LocalObjects) + '/shallow')) then
      raise EPit.Create('source repository is shallow, reject to clone.');
    var HeadId := TOid.Zero;
    for var Item in Refs do
      if Item.Name = 'HEAD' then
        HeadId := Item.Id;
    var HeadBranch := GuessHead(
      Refs,
      Remote,
      HeadId,
      Global.Get('init.defaultbranch', 'master')
    );
    var RemoteHead := HeadBranch;
    // The other side has no HEAD at all, as a bundle of one branch
    if HeadBranch = '' then
      for var Item in Refs do
        if HeadId.IsZero and
            (Item.Name = 'refs/heads/' + Global.Get('init.defaultbranch', 'master')) then
        begin
          HeadBranch := Item.Name;
          HeadId := Item.Id;
        end;
    if Args.Has('branch') then
    begin
      var Found := False;
      for var Item in Refs do
        if (Item.Name = 'refs/heads/' + Args.Get('branch')) or
            (Item.Name = 'refs/tags/' + Args.Get('branch')) and not Found then
        begin
          Found := True;
          HeadBranch := Item.Name;
          HeadId := Item.Id;
          if not Item.Peeled.IsZero then
            HeadId := Item.Peeled;
        end;
      if not Found then
        raise EPit.CreateFmt(
          'Remote branch %s not found in upstream %s',
          [Args.Get('branch'), OriginName]
        );
    end;
    var DefaultBranch := Global.Get('init.defaultbranch', 'master');
    if HeadBranch.StartsWith('refs/heads/') then
      DefaultBranch := ShortRefName(HeadBranch);
    MakeDirectories(Target);
    InitRepo(GitDir, IsBare, DefaultBranch, ChooseRefFormat(Args.Get('ref-format'), Global));
    if SeparateDir <> '' then
      WriteText(Target + '/.git', 'gitdir: ' + SeparateDir + NewLine);
    var Template := EnvVar('GIT_TEMPLATE_DIR');
    if Template = '' then
      Template := ExpandHome(Global.Get('init.templatedir'));
    if Args.Has('template') then
      CopyTemplate(GitDir, Args.Get('template'))
    else if Template <> '' then
      CopyTemplate(GitDir, Context.FullPath(Template));
    var ConfigPath := GitDir + '/config';
    for var Pattern in Args.GetAll('recursive') do
      SetConfigValue(ConfigPath, 'submodule.active', IfThen(Pattern = '', '.', Pattern), True);
    if Args.Has('recursive') and (Args.Has('reference') or Args.Has('reference-if-able')) then
    begin
      SetConfigValue(ConfigPath, 'submodule.alternatelocation', 'superproject');
      SetConfigValue(
        ConfigPath,
        'submodule.alternateerrorstrategy',
        IfThen(Args.Has('reference'), 'die', 'info')
      );
    end;
    for var Text in Args.GetAll('config') do
      if Text.Contains('=') then
        SetConfigValue(
          ConfigPath,
          Text.Substring(0, Text.IndexOf('=')),
          Text.Substring(Text.IndexOf('=') + 1),
          True
        )
      else
        SetConfigValue(ConfigPath, Text, 'true', True);

    // Which references the new repository has, now and after later fetches
    var Specs: TArray<TRefSpec> := [];
    var Prefix := 'refs/remotes/' + OriginName + '/';
    if IsBare then
      Prefix := 'refs/heads/';
    if IsMirror then
      Specs := [TRefSpec.Parse('+refs/*:refs/*')]
    else if not IsSingle then
      Specs := [TRefSpec.Parse('+refs/heads/*:' + Prefix + '*')]
    else if HeadBranch.StartsWith('refs/heads/') then
      Specs := [
        TRefSpec.Parse('+' + HeadBranch + ':' + Prefix + ShortRefName(HeadBranch))
      ]
    else if HeadBranch.StartsWith('refs/tags/') then
      Specs := [TRefSpec.Parse('+' + HeadBranch + ':' + HeadBranch)];
    var Key := 'remote.' + OriginName;
    SetConfigValue(ConfigPath, Key + '.url', Url);
    var NoTags := LastOption(Context.Arguments, 'tags') = '--no-tags';
    if NoTags then
      SetConfigValue(ConfigPath, Key + '.tagOpt', '--no-tags');
    if IsMirror or not IsBare then
      for var Spec in Specs do
        SetConfigValue(ConfigPath, Key + '.fetch', Spec.ToString, True);
    if IsMirror then
      SetConfigValue(ConfigPath, Key + '.mirror', 'true');
    // With `-c remote.origin.fetch=...`
    Specs := Specs + Settings.FetchSpecs;
    if LaterFilter <> '' then
    begin
      SetConfigValue(ConfigPath, 'core.repositoryformatversion', '1');
      SetConfigValue(ConfigPath, Key + '.promisor', 'true');
      SetConfigValue(ConfigPath, Key + '.partialclonefilter', LaterFilter);
    end;

    // Objects that are taken from elsewhere
    for var IsNeeded := True downto False do
      for var Item in Args.GetAll(IfThen(IsNeeded, 'reference', 'reference-if-able')) do
      begin
        var Other: string;
        if ObjectsOf(AbsolutePath(Context.FullPath(Item)), Other) and
            not IsFile(ParentOf(Other) + '/shallow') then
          AddAlternate(GitDir, Other)
        else if IsNeeded then
          raise EPit.CreateFmt('reference repository ''%s'' is not a local repository.', [Item])
        else
          Note(
            'info: Could not add alternate for ''' + Item + ''': reference repository ''' + Item +
                ''' is not a local repository.'
          );
      end;
    if IsLocal then
      if Args.Has('shared') then
        AddAlternate(GitDir, LocalObjects)
      else
        CopyObjects(
          LocalObjects,
          GitDir + '/objects',
          LastOption(Context.Arguments, 'hardlinks') <> '--no-hardlinks'
        );
    Context.Directory := Target;
    Context.Reopen;
    var Repo := Context.Repo;

    var Wanted: TArray<TRemoteRef> := [];
    var Local := TVec<TRef>.Create;
    var Tags := TVec<TRemoteRef>.Create;
    for var Item in Refs do
    begin
      if Item.Name = 'HEAD' then
      begin
        // It may be on no branch
        if not IsSingle or not HeadBranch.StartsWith('refs/') then
          Wanted := Wanted + [Item];
        Continue;
      end;
      var Ref := Default(TRef);
      Ref.Id := Item.Id;
      Ref.Name := MapRef(Specs, Item.Name);
      if IsMirror and IsSingle and (Item.Name <> HeadBranch) then
        Ref.Name := '';
      if Ref.Name = '' then
      begin
        if not Item.Name.StartsWith('refs/tags/') or NoTags then
          Continue;
        // With one branch only the tags of its commits
        if IsSingle then
        begin
          Tags.Add(Item);
          Continue;
        end;
        Ref.Name := Item.Name;
      end;
      Wanted := Wanted + [Item];
      Local.Add(Ref);
    end;
    if Length(Wanted) = 0 then
    begin
      Note('warning: You appear to have cloned an empty repository.');
      if not IsBare then
      begin
        SetConfigValue(ConfigPath, 'branch.' + DefaultBranch + '.remote', OriginName);
        SetConfigValue(
          ConfigPath,
          'branch.' + DefaultBranch + '.merge',
          'refs/heads/' + DefaultBranch
        );
      end;
      if IsLocal and not IsQuiet then
        Note('done.');
      Exit;
    end;
    var Download := Default(TDownload);
    Download.Remote := Remote;
    Download.Refs := Refs;
    Download.Wanted := Wanted;
    Download.Limit := Limit;
    Download.Filter := Filter;
    Download.IsPromisor := Filter <> '';
    Download.KeepsPack := True;
    Download.TakesShallow := True;
    Download.RejectsShallow := RejectsShallow;
    // A copy of the files is complete when the source is
    if not IsLocal then
      Pit.Fetching.Run(Repo, Download);
    for var Item in Tags.ToArray do
    begin
      var Commit := Item.Id;
      if not Item.Peeled.IsZero then
        Commit := Item.Peeled;
      if not Repo.Objects.Exists(Commit) or not Repo.Objects.Exists(Item.Id) then
        Continue;
      var Ref := Default(TRef);
      Ref.Id := Item.Id;
      Ref.Name := Item.Name;
      Local.Add(Ref);
    end;
    Remote.Close;
    if IsLocal and not IsQuiet then
      Note('done.');
    Repo.Refs.StorePacked(Local.ToArray);
    if Args.Has('dissociate') then
    begin
      Repack(Repo, TPackSettings.Default, False, True);
      RemoveFile(GitDir + '/objects/info/alternates');
      Context.Reopen;
      Repo := Context.Repo;
    end;
    Repo.Refs.BeginBatch;
    try
      var Reason := 'clone: from ' + PublicUrl(Url);
      if IsBare then
      begin
        if not HeadBranch.StartsWith('refs/heads/') and not HeadId.IsZero then
          Repo.Refs.UpdateDirect('HEAD', Repo.Objects.Peel(HeadId, TObjectKind.Commit), '');
        Exit;
      end;
      var TrackedHead := 'refs/remotes/' + OriginName + '/HEAD';
      if RemoteHead.StartsWith('refs/heads/') then
      begin
        var Tracking := 'refs/remotes/' + OriginName + '/' + ShortRefName(RemoteHead);
        var Id: TOid;
        if Repo.Refs.TryRead(Tracking, Id) then
        begin
          Repo.Refs.SetSymbolic(TrackedHead, Tracking);
          Repo.Refs.LogOnly(TrackedHead, TOid.Zero, Id, Reason);
        end;
      end;
      if HeadId.IsZero then
      begin
        Note('warning: remote HEAD refers to nonexistent ref, unable to checkout');
        SetConfigValue(ConfigPath, 'branch.' + DefaultBranch + '.remote', OriginName);
        SetConfigValue(
          ConfigPath,
          'branch.' + DefaultBranch + '.merge',
          'refs/heads/' + DefaultBranch
        );
        Exit;
      end;
      if Args.Has('sparse') then
        StartSparse(Repo);
      var Commit := Repo.Objects.Peel(HeadId, TObjectKind.Commit);
      if HeadBranch.StartsWith('refs/heads/') then
      begin
        Repo.Refs.Update('HEAD', Commit, Reason);
        SetConfigValue(ConfigPath, 'branch.' + DefaultBranch + '.remote', OriginName);
        SetConfigValue(ConfigPath, 'branch.' + DefaultBranch + '.merge', HeadBranch);
      end
      else
        Repo.Refs.UpdateDirect('HEAD', Commit, Reason);
    finally
      Repo.Refs.EndBatch;
    end;
    if not Args.Has('no-checkout') then
    begin
      var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
      var Checkout := TCheckout.Create(Repo, Index);
      if Args.Has('sparse') then
        Checkout.Sparse := TSparse.Create(ConeLines([]), True);
      Checkout.Describe(Repo.Refs.HeadBranch, Repo.HeadCommit);
      Checkout.Force(Repo.HeadTree);
      Index.Save;
      Result := RunPostCheckout(Repo, TOid.Zero, Repo.HeadCommit, True);
      if Args.Has('recursive') then
      begin
        var Rest: TArray<string> := [];
        if IsQuiet then
          Rest := Rest + ['--quiet'];
        if Args.Has('shallow-submodules') then
          Rest := Rest + ['--depth', '1'];
        if Args.Has('remote-submodules') then
          Rest := Rest + ['--remote', '--no-fetch'];
        if Args.Has('also-filter-submodules') then
          Rest := Rest + ['--filter', LaterFilter];
        Result := CloneSubmodules(Context, Rest);
      end;
    end;
  except
    // Nothing is left of a clone that has failed
    if SeparateDir <> '' then
      RemoveTree(SeparateDir);
    if IsNew then
      RemoveTree(Target)
    else
      for var Entry in TFileSystem.Host.ListDirectory(Target) do
        if Entry.Kind = TFileKind.fkDirectory then
          RemoveTree(Target + '/' + Entry.Name)
        else
          RemoveFile(Target + '/' + Entry.Name);
    raise;
  end;
end;

{ push }

type
  TPushOptions = record
    // Asks the hook pre-push
    Verifies: Boolean;
    Settings: TRemoteSettings;
    Specs: TArray<TRefSpec>;
    Force, Delete, Mirror, Prune, FollowTags, Atomic: Boolean;
    DryRun, Quiet, Verbose, Porcelain, SetsUpstream: Boolean;
    // `NAME`, `NAME:VALUE`, or empty for all
    HasLease: Boolean;
    Leases: TArray<string>;
    // --force-if-includes
    ChecksLogs: Boolean;
    PushOptions: TArray<string>;
    Program_: string;
  end;

  TPushItem = record
    // As the user has written it, and its full name if it has one
    SourceText, SourceName: string;
    Update: TRefUpdate;
    Force: Boolean;
    Mark: Char;
    Summary, Extra: string;
    // Refused on this side, or by the other one
    IsRejected, IsSent: Boolean;
    IsUpToDate: Boolean;
  end;

  TPusher = class(TRefObject)
  private
    FRepo: TRepo;
    FOptions: TPushOptions;
    FRemote: TRemote;
    FRefs: TArray<TRemoteRef>;
    FItems: TVec<TPushItem>;
    FUrl: string;
    procedure Fail(const Message: string);
    procedure Add(
      const SourceText, SourceName: string;
      const NewId: TOid;
      const Target: string;
      Force: Boolean
    );
    procedure AddSpec(const Spec: TRefSpec);
    procedure AddMatching(const Spec: TRefSpec);
    procedure AddFollowingTags;
    procedure AddPruned;
    // The value that the reference must have on the other side
    function LeaseFor(const Name: string; out Expected: TOid; out IsTracked: Boolean): Boolean;
    function IsIncluded(const Item: TPushItem): Boolean;
    procedure Judge(var Item: TPushItem);
    procedure Send;
    procedure Report;
    procedure GiveAdvice;
    function TrackingOf(const Name: string): string;
  public
    // Called with the commits that are sent and those of the other side. Returns whether to go on
    BeforeSend: TFunc<TArray<TOid>, TArray<TOid>, Boolean>;
    constructor Create(
      const ARepo: TRepo;
      const ARemote: TRemote;
      const AUrl: string;
      const AOptions: TPushOptions
    );
    function Run: Integer;
  end;

constructor TPusher.Create(
  const ARepo: TRepo;
  const ARemote: TRemote;
  const AUrl: string;
  const AOptions: TPushOptions
);
begin
  inherited Create;
  FRepo := ARepo;
  FRemote := ARemote;
  FUrl := PublicUrl(AUrl);
  FOptions := AOptions;
  FItems := TVec<TPushItem>.Create;
end;

procedure TPusher.Fail(const Message: string);
begin
  if Message <> '' then
    Note('error: ' + Message);
  raise EPit.CreateError('failed to push some refs to ''' + FUrl + '''');
end;

function TPusher.TrackingOf(const Name: string): string;
begin
  Result := MapRef(FOptions.Settings.FetchSpecs, Name);
end;

procedure TPusher.Add(
  const SourceText, SourceName: string;
  const NewId: TOid;
  const Target: string;
  Force: Boolean
);
begin
  for var Known in FItems.ToArray do
    if Known.Update.Name = Target then
    begin
      if Known.Update.NewId = NewId then
        Exit;
      Fail('dst ref ' + Target + ' receives from more than one src');
    end;
  var Item := Default(TPushItem);
  Item.SourceText := SourceText;
  Item.SourceName := SourceName;
  Item.Update.Name := Target;
  Item.Update.NewId := NewId;
  Item.Force := Force;
  for var Ref in FRefs do
    if Ref.Name = Target then
      Item.Update.OldId := Ref.Id;
  FItems.Add(Item);
end;

// The branches or other references that a pattern, `:` or --all stands for
procedure TPusher.AddMatching(const Spec: TRefSpec);
begin
  for var Local in FRepo.Refs.List do
  begin
    if not Spec.Matches(Local.Name) or IsExcluded(FOptions.Specs, Local.Name) then
      Continue;
    var Target := Local.Name;
    if Spec.HasTarget then
      Target := Spec.Map(Local.Name);
    Add(ShortRefName(Local.Name), Local.Name, Local.Id, Target, Spec.Force);
  end;
end;

procedure TPusher.AddSpec(const Spec: TRefSpec);
begin
  if Spec.IsNegative then
    Exit;
  if (Spec.Source = '') and (Spec.Target = '') then
  begin
    // `:`: the branches that both sides have
    for var Ref in FRefs do
    begin
      var Id: TOid;
      if Ref.Name.StartsWith('refs/heads/') and FRepo.Refs.TryRead(Ref.Name, Id) and
          not IsExcluded(FOptions.Specs, Ref.Name) then
        Add(ShortRefName(Ref.Name), Ref.Name, Id, Ref.Name, Spec.Force);
    end;
    Exit;
  end;
  if Spec.IsPattern then
  begin
    AddMatching(Spec);
    Exit;
  end;
  var SourceName := '';
  var NewId := TOid.Zero;
  if Spec.Source <> '' then
  begin
    SourceName := FullRefName(FRepo, Spec.Source);
    if not TryResolve(FRepo, Spec.Source, NewId) then
      Fail('src refspec ' + Spec.Source + ' does not match any');
  end;
  var Target := Spec.Target;
  if not Spec.HasTarget then
  begin
    Target := FRepo.Refs.FinalName(SourceName);
    // remote.NAME.push says where a name goes
    if Target.StartsWith('refs/') and (MapRef(FOptions.Settings.PushSpecs, Target) <> '') then
      Target := MapRef(FOptions.Settings.PushSpecs, Target)
    else if not Target.StartsWith('refs/') then
      Target := Spec.Source;
  end;
  var Found: TRemoteRef;
  if FindRemoteRef(FRefs, Target, Found) and (Found.Name <> 'HEAD') then
    Target := Found.Name
  else if (Spec.Source = '') and not Target.StartsWith('refs/') then
    Fail('unable to delete ''' + Target + ''': remote ref does not exist')
  else if not Target.StartsWith('refs/') then
    if SourceName.StartsWith('refs/tags/') then
      Target := 'refs/tags/' + Target
    else if (SourceName <> '') and
        (FRepo.Refs.FinalName(SourceName).StartsWith('refs/heads/')) then
      Target := 'refs/heads/' + Target
    else
    begin
      Note(
        'error: The destination you provided is not a full refname (i.e.,'#10 +
            'starting with "refs/"). We tried to guess what you meant by:'#10#10 +
            '- Looking for a ref that matches ''' + Target + ''' on the remote side.'#10 +
            '- Checking if the <src> being pushed (''' + Spec.Source + ''')'#10 +
            '  is a ref in "refs/{heads,tags}/". If so we add a corresponding'#10 +
            '  refs/{heads,tags}/ prefix on the remote side.'#10#10 +
            'Neither worked, so we gave up. You must fully qualify the ref.'
      );
      var Kind: TObjectKind;
      var Size: Integer;
      if FRepo.Objects.TryHead(NewId, Kind, Size) then
        case Kind of
          TObjectKind.Commit:
            Note(
              'hint: The <src> part of the refspec is a commit object.'#10 +
                  'hint: Did you mean to create a new branch by pushing to'#10'hint: ''' +
                  Spec.Source + ':refs/heads/' + Target + '''?'
            );
          TObjectKind.Tag:
            Note(
              'hint: The <src> part of the refspec is a tag object.'#10 +
                  'hint: Did you mean to create a new tag by pushing to'#10'hint: ''' +
                  Spec.Source + ':refs/tags/' + Target + '''?'
            );
          TObjectKind.Tree, TObjectKind.Blob:
            Note(
              'hint: The <src> part of the refspec is a ' + KindNames[Kind] +
                  ' object.'#10'hint: Did you mean to tag a new ' + KindNames[Kind] +
                  ' by pushing to'#10'hint: ''' + Spec.Source + ':refs/tags/' + Target + '''?'
            );
        end;
      Fail('');
    end;
  if not IsValidRefName(Target) then
    raise EPit.CreateFmt('invalid refspec ''%s''', [Spec.ToString]);
  Add(Spec.Source, SourceName, NewId, Target, Spec.Force);
end;

// The annotated tags of commits that are pushed
procedure TPusher.AddFollowingTags;
begin
  var Tips: TArray<TOid> := [];
  for var Item in FItems.ToArray do
  begin
    var Commit: TOid;
    if not Item.Update.NewId.IsZero and
        FRepo.Objects.TryPeel(Item.Update.NewId, TObjectKind.Commit, Commit) then
      Tips := Tips + [Commit];
  end;
  if Length(Tips) = 0 then
    Exit;
  var Reached := Reachable(FRepo.Objects, Tips);
  try
    for var Local in FRepo.Refs.List('refs/tags/') do
    begin
      var Kind: TObjectKind;
      var Size: Integer;
      var Commit: TOid;
      if not FRepo.Objects.TryHead(Local.Id, Kind, Size) or (Kind <> TObjectKind.Tag) or
          not FRepo.Objects.TryPeel(Local.Id, TObjectKind.Commit, Commit) or
          not Reached.Contains(Commit) then
        Continue;
      var IsKnown := False;
      for var Ref in FRefs do
        IsKnown := IsKnown or (Ref.Name = Local.Name);
      for var Item in FItems.ToArray do
        IsKnown := IsKnown or (Item.Update.Name = Local.Name);
      if not IsKnown then
        Add(ShortRefName(Local.Name), Local.Name, Local.Id, Local.Name, False);
    end;
  finally
    Reached.Free;
  end;
end;

// Deletes what has no counterpart here
procedure TPusher.AddPruned;
begin
  for var Ref in FRefs do
  begin
    var Source := '';
    for var Spec in FOptions.Specs do
      if Spec.IsNegative then
        Continue
      else if (Spec.Source = '') and (Spec.Target = '') then
      begin
        if Ref.Name.StartsWith('refs/heads/') then
          Source := Ref.Name;
      end
      else if Spec.HasTarget and (Spec.Unmap(Ref.Name) <> '') then
        Source := Spec.Unmap(Ref.Name)
      else if not Spec.HasTarget and Spec.Matches(Ref.Name) then
        Source := Ref.Name;
    var Known := False;
    for var Item in FItems.ToArray do
      Known := Known or (Item.Update.Name = Ref.Name);
    if (Source <> '') and not Known and not FRepo.Refs.Exists(Source) then
      Add('', '', TOid.Zero, Ref.Name, False);
  end;
end;

function TPusher.LeaseFor(
  const Name: string;
  out Expected: TOid;
  out IsTracked: Boolean
): Boolean;
begin
  Expected := TOid.Zero;
  IsTracked := False;
  Result := False;
  if not FOptions.HasLease then
    Exit;
  var UsesTracking := False;
  for var Lease in FOptions.Leases do
  begin
    if Lease = '' then
    begin
      UsesTracking := True;
      Continue;
    end;
    var Colon := Lease.LastIndexOf(':');
    var Given := Lease;
    if Colon >= 0 then
      Given := Lease.Substring(0, Colon);
    if (Given <> Name) and (Given <> ShortRefName(Name)) then
      Continue;
    if Colon < 0 then
    begin
      UsesTracking := True;
      Break;
    end;
    // An empty value: it must not exist
    if Colon < Length(Lease) - 1 then
      Expected := Resolve(FRepo, Lease.Substring(Colon + 1));
    Exit(True);
  end;
  if not UsesTracking then
    Exit;
  IsTracked := True;
  Result := True;
  var Tracking := TrackingOf(Name);
  if (Tracking = '') or not FRepo.Refs.TryRead(Tracking, Expected) then
    // Nothing is known about it, which is not the same as that it does not exist
    Expected := TOid.Parse(StringOfChar('f', HexSize));
end;

// Whether what the tracking reference says was once part of the branch here
function TPusher.IsIncluded(const Item: TPushItem): Boolean;
begin
  var Remote: TOid;
  var Local := FRepo.Refs.FinalName(Item.SourceName);
  if not FRepo.Refs.TryRead(TrackingOf(Item.Update.Name), Remote) then
    Exit(False);
  var Tips: TArray<TOid> := [Item.Update.NewId];
  if Local <> '' then
    for var Entry in FRepo.Refs.ReadLog(Local) do
      if FRepo.Objects.Exists(Entry.NewId) then
        Tips := Tips + [Entry.NewId];
  var Commits: TArray<TOid> := [];
  for var Tip in Tips do
  begin
    var Commit: TOid;
    if FRepo.Objects.TryPeel(Tip, TObjectKind.Commit, Commit) then
      Commits := Commits + [Commit];
  end;
  var Reached := Reachable(FRepo.Objects, Commits);
  try
    Result := Reached.Contains(Remote);
  finally
    Reached.Free;
  end;
end;

// Decides whether the update is sent, and what is said about it
procedure TPusher.Judge(var Item: TPushItem);
begin
  var OldId := Item.Update.OldId;
  var NewId := Item.Update.NewId;
  var Target := Item.Update.Name;
  if (OldId = NewId) and not NewId.IsZero then
  begin
    Item.IsUpToDate := True;
    Item.Mark := '=';
    Item.Summary := '[up to date]';
    Exit;
  end;
  var Refusal := '';
  var IsForced := FOptions.Force or Item.Force;
  var Expected: TOid;
  var IsTracked: Boolean;
  var HasLease := LeaseFor(Target, Expected, IsTracked);
  if HasLease and not IsForced then
    if Expected <> OldId then
      Refusal := 'stale info'
    else if FOptions.ChecksLogs and IsTracked and not NewId.IsZero and not IsIncluded(Item) then
      Refusal := 'remote ref updated since checkout'
    else
      IsForced := True;
  if NewId.IsZero then
  begin
    Item.Mark := '-';
    Item.Summary := '[deleted]';
  end
  else if OldId.IsZero then
  begin
    Item.Mark := '*';
    Item.Summary := '[new reference]';
    if Target.StartsWith('refs/heads/') then
      Item.Summary := '[new branch]'
    else if Target.StartsWith('refs/tags/') then
      Item.Summary := '[new tag]';
  end
  else
  begin
    var OldCommit: TOid;
    var NewCommit: TOid;
    var IsKnown := FRepo.Objects.Exists(OldId);
    var AreCommits := IsKnown and
        FRepo.Objects.TryPeel(OldId, TObjectKind.Commit, OldCommit) and (OldCommit = OldId) and
        FRepo.Objects.TryPeel(NewId, TObjectKind.Commit, NewCommit) and (NewCommit = NewId);
    var Old := FRepo.Objects.Abbreviate(OldId);
    var New := FRepo.Objects.Abbreviate(NewId);
    var Reason := '';
    if Target.StartsWith('refs/tags/') then
      Reason := 'already exists'
    else if not IsKnown then
      Reason := 'fetch first'
    else if not AreCommits then
      Reason := 'needs force'
    else if not IsAncestor(FRepo.Objects, OldId, NewId) then
      Reason := 'non-fast-forward';
    if Reason = '' then
    begin
      Item.Mark := ' ';
      Item.Summary := Old + '..' + New;
    end
    else
    begin
      Item.Mark := '+';
      Item.Summary := Old + '...' + New;
      Item.Extra := 'forced update';
      if not IsForced and (Refusal = '') then
        Refusal := Reason;
    end;
  end;
  if Refusal = '' then
    Exit;
  Item.IsRejected := True;
  Item.Mark := '!';
  Item.Summary := '[rejected]';
  Item.Extra := Refusal;
end;

procedure TPusher.Send;
begin
  var Request := Default(TPushRequest);
  Request.Atomic := FOptions.Atomic;
  Request.Options := FOptions.PushOptions;
  Request.Quiet := FOptions.Quiet;
  var Rejected := '';
  for var Item in FItems.ToArray do
    if Item.IsRejected then
      Rejected := Item.Update.Name;
  if FOptions.Atomic and (Rejected <> '') then
  begin
    Note('error: atomic push failed for ref ' + Rejected);
    for var I := 0 to FItems.Count - 1 do
    begin
      var Item := FItems[I];
      if Item.IsRejected or Item.IsUpToDate then
        Continue;
      Item.IsRejected := True;
      Item.Mark := '!';
      Item.Summary := '[rejected]';
      Item.Extra := 'atomic push failed';
      FItems[I] := Item;
    end;
    Exit;
  end;
  var Tips: TArray<TOid> := [];
  var Places: TArray<Integer> := [];
  // For pre-push
  var HookLines: TArray<string> := [];
  for var I := 0 to FItems.Count - 1 do
  begin
    var Item := FItems[I];
    if Item.IsRejected or Item.IsUpToDate then
      Continue;
    var Source := Item.SourceName;
    if Item.Update.NewId.IsZero then
      Source := '(delete)'
    else if Source = '' then
      Source := Item.SourceText;
    HookLines := HookLines +
        [
          Source + ' ' + Item.Update.NewId.ToHex + ' ' + Item.Update.Name +
              ' ' + Item.Update.OldId.ToHex
        ];
    Request.Updates := Request.Updates + [Item.Update];
    Places := Places + [I];
    if not Item.Update.NewId.IsZero then
      Tips := Tips + [Item.Update.NewId];
  end;
  if FOptions.Verifies and (Rejected = '') and
      not RunPrePush(
        FRepo,
        FOptions.Settings.Name,
        FUrl,
        HookLines
      ) then
    raise EPit.CreateError('failed to push some refs to ''' + FUrl + '''');
  if (Length(Places) = 0) or FOptions.DryRun then
    Exit;
  if Length(Tips) > 0 then
  begin
    var Hidden: TArray<TOid> := [];
    for var Ref in FRefs do
      if FRepo.Objects.Exists(Ref.Id) then
        Hidden := Hidden + [Ref.Id];
    Request.Pack := WritePack(
      FRepo.Objects,
      CollectObjects(FRepo.Objects, Tips, Hidden),
      TPackSettings.Default
    ).Pack;
    Request.Shallow := FRepo.Objects.ShallowIds;
  end;
  FRemote.Push(Request);
  for var I := 0 to High(Places) do
  begin
    var Item := FItems[Places[I]];
    var Failure := Request.Updates[I].Failure;
    Item.IsSent := Failure = '';
    if Failure <> '' then
    begin
      Item.IsRejected := True;
      Item.Mark := '!';
      Item.Summary := '[remote rejected]';
      if Failure = 'remote failed to report status' then
        Item.Summary := '[remote failure]';
      Item.Extra := Failure;
    end;
    FItems[Places[I]] := Item;
  end;
end;

procedure TPusher.Report;
const
  Width = 17;
begin
  // Those that exist there in their order, and then the new ones
  var Sorted := TVec<TPushItem>.Create;
  for var Ref in FRefs do
    for var Item in FItems.ToArray do
      if Item.Update.Name = Ref.Name then
        Sorted.Add(Item);
  for var Item in FItems.ToArray do
    if Item.Update.OldId.IsZero then
    begin
      var IsThere := False;
      for var Ref in FRefs do
        IsThere := IsThere or (Ref.Name = Item.Update.Name);
      if not IsThere then
        Sorted.Add(Item);
    end;
  var Lines: TArray<string> := [];
  // What is as it was, what has changed, and what has failed
  for var Round := 0 to 2 do
    for var Item in Sorted.ToArray do
    begin
      if (Item.IsUpToDate <> (Round = 0)) or (Item.IsRejected <> (Round = 2)) then
        Continue;
      if Item.IsUpToDate and not FOptions.Verbose and not FOptions.Porcelain then
        Continue;
      if FOptions.Quiet and not Item.IsRejected then
        Continue;
      var Text := '';
      if FOptions.Porcelain then
      begin
        var Source := Item.SourceName;
        if Item.Update.NewId.IsZero then
          Source := ''
        else if Source = '' then
          Source := Item.SourceText
        else if Source = 'HEAD' then
          Source := 'HEAD';
        Text := Item.Mark + #9 + Source + ':' + Item.Update.Name + #9 + Item.Summary;
        if Item.Extra <> '' then
          Text := Text + ' (' + Item.Extra + ')';
      end
      else
      begin
        Text := ' ' + Item.Mark + ' ' + Item.Summary.PadRight(Width) + ' ';
        if not Item.Update.NewId.IsZero then
          Text := Text + ShortRefName(Item.SourceText) + ' -> ';
        Text := Text + ShortRefName(Item.Update.Name);
        if Item.Extra <> '' then
          Text := Text + ' (' + Item.Extra + ')';
      end;
      Lines := Lines + [Text];
    end;
  if Length(Lines) = 0 then
    Exit;
  if FOptions.Porcelain then
  begin
    EmitLine('To ' + FUrl);
    for var Line in Lines do
      EmitLine(Line);
    Exit;
  end;
  Note('To ' + FUrl);
  for var Line in Lines do
    Note(Line);
end;

procedure TPusher.GiveAdvice;
begin
  if not FRepo.Config.GetBool('advice.pushupdaterejected', True) then
    Exit;
  var IsCurrent := False;
  var IsOther := False;
  var Exists := False;
  var FetchFirst := False;
  var NeedsForce := False;
  var IsStale := False;
  for var Item in FItems.ToArray do
    if Item.IsRejected and (Item.Summary = '[rejected]') then
      case Item.Extra of
        'non-fast-forward':
          if FRepo.Refs.HeadBranch = Item.Update.Name then
            IsCurrent := True
          else
            IsOther := True;
        'already exists': Exists := True;
        'fetch first': FetchFirst := True;
        'needs force': NeedsForce := True;
        'remote ref updated since checkout': IsStale := True;
      end;
  var Text := '';
  if IsCurrent then
    Text := 'Updates were rejected because the tip of your current branch is behind'#10 +
        'its remote counterpart. If you want to integrate the remote changes,'#10 +
        'use ''git pull'' before pushing again.'#10 +
        'See the ''Note about fast-forwards'' in ''git push --help'' for details.'
  else if IsOther then
    Text := 'Updates were rejected because a pushed branch tip is behind its remote'#10 +
        'counterpart. If you want to integrate the remote changes, use ''git pull'''#10 +
        'before pushing again.'#10 +
        'See the ''Note about fast-forwards'' in ''git push --help'' for details.'
  else if Exists then
    Text := 'Updates were rejected because the tag already exists in the remote.'
  else if FetchFirst then
    Text := 'Updates were rejected because the remote contains work that you do not'#10 +
        'have locally. This is usually caused by another repository pushing to'#10 +
        'the same ref. If you want to integrate the remote changes, use'#10 +
        '''git pull'' before pushing again.'#10 +
        'See the ''Note about fast-forwards'' in ''git push --help'' for details.'
  else if NeedsForce then
    Text := 'You cannot update a remote ref that points at a non-commit object,'#10 +
        'or update a remote ref to make it point at a non-commit object,'#10 +
        'without using the ''--force'' option.'
  else if IsStale then
    Text := 'Updates were rejected because the tip of the remote-tracking branch has'#10 +
        'been updated since the last checkout. If you want to integrate the'#10 +
        'remote changes, use ''git pull'' before pushing again.'#10 +
        'See the ''Note about fast-forwards'' in ''git push --help'' for details.';
  if Text <> '' then
    for var Line in Text.Split([NewLine]) do
      Note('hint: ' + Line);
end;

function TPusher.Run: Integer;
begin
  if FOptions.Verbose then
    Note('Pushing to ' + FUrl);
  FRefs := FRemote.ListRefs(True, nil);
  for var Spec in FOptions.Specs do
    AddSpec(Spec);
  if FOptions.Mirror or FOptions.Prune then
    AddPruned;
  if FOptions.FollowTags then
    AddFollowingTags;
  if FItems.Count = 0 then
  begin
    FRemote.Close;
    if Length(FRefs) = 0 then
    begin
      Note(
        'No refs in common and none specified; doing nothing.'#10 +
            'Perhaps you should specify a branch.'
      );
      if not FOptions.Mirror then
        raise EPit.CreateError('failed to push some refs to ''' + FUrl + '''');
    end
    else if not FOptions.Quiet then
      Note('Everything up-to-date');
    Exit(0);
  end;
  for var I := 0 to FItems.Count - 1 do
  begin
    var Item := FItems[I];
    Judge(Item);
    FItems[I] := Item;
  end;
  if Assigned(BeforeSend) and not FOptions.DryRun then
  begin
    var Commits: TArray<TOid> := [];
    var Theirs: TArray<TOid> := [];
    var IsNeeded := False;
    var Id: TOid;
    for var Item in FItems.ToArray do
    begin
      if Item.IsRejected or Item.IsUpToDate then
        Continue;
      IsNeeded := True;
      if not Item.Update.NewId.IsZero and
          FRepo.Objects.TryPeel(Item.Update.NewId, TObjectKind.Commit, Id) then
        Commits := Commits + [Id];
    end;
    for var Ref in FRefs do
      if FRepo.Objects.Exists(Ref.Id) and
          FRepo.Objects.TryPeel(Ref.Id, TObjectKind.Commit, Id) then
        Theirs := Theirs + [Id];
    if IsNeeded and not BeforeSend(Commits, Theirs) then
    begin
      FRemote.Close;
      Exit(0);
    end;
  end;
  Send;
  FRemote.Close;
  var HasFailed := False;
  var HasChanged := False;
  for var Item in FItems.ToArray do
  begin
    HasFailed := HasFailed or Item.IsRejected;
    HasChanged := HasChanged or Item.IsRejected or not Item.IsUpToDate;
  end;
  Report;
  // The tracking references are now as those of the other side
  FRepo.Refs.BeginBatch;
  if not FOptions.DryRun then
    for var Item in FItems.ToArray do
    begin
      if not Item.IsSent and not Item.IsUpToDate then
        Continue;
      var Tracking := TrackingOf(Item.Update.Name);
      if (Tracking = '') or FOptions.Mirror then
        Continue;
      if FOptions.Verbose then
        Note('updating local tracking ref ''' + Tracking + '''');
      var Old: TOid;
      if not FRepo.Refs.TryRead(Tracking, Old) then
        Old := TOid.Zero;
      if Old = Item.Update.NewId then
        Continue;
      if not Item.Update.NewId.IsZero then
        FRepo.Refs.Update(Tracking, Item.Update.NewId, 'update by push')
      else if not Old.IsZero then
        FRepo.Refs.Delete(Tracking);
    end;
  FRepo.Refs.EndBatch;
  if FOptions.Porcelain then
    EmitLine('Done')
  else if not HasFailed and not HasChanged and not FOptions.Quiet then
    Note('Everything up-to-date');
  if FOptions.SetsUpstream then
    for var Item in FItems.ToArray do
    begin
      if Item.IsRejected then
        Continue;
      var Branch := FRepo.Refs.FinalName(Item.SourceName);
      if not Branch.StartsWith('refs/heads/') or
          not Item.Update.Name.StartsWith('refs/heads/') then
        Continue;
      var Name := ShortRefName(Branch);
      var Merge := ShortRefName(Item.Update.Name);
      if FOptions.DryRun then
      begin
        EmitLine(
          'Would set upstream of ''' + Name + ''' to ''' + Merge + ''' of ''' +
              FOptions.Settings.Name + ''''
        );
        Continue;
      end;
      SetConfigValue(
        FRepo.Config.LocalPath,
        'branch.' + Name + '.remote',
        FOptions.Settings.Name
      );
      SetConfigValue(FRepo.Config.LocalPath, 'branch.' + Name + '.merge', Item.Update.Name);
      if FOptions.Quiet then
        Continue;
      var Tracking := TrackingOf(Item.Update.Name);
      if Tracking <> '' then
        EmitLine('branch ''' + Name + ''' set up to track ''' + ShortRefName(Tracking) + '''.')
      else
        EmitLine('branch ''' + Name + ''' set up to track ''' + Item.Update.Name + '''.');
    end;
  Result := 0;
  if HasFailed then
  begin
    Note('error: failed to push some refs to ''' + FUrl + '''');
    GiveAdvice;
    Result := 1;
  end;
end;

// What a push without arguments does, by push.default
function DefaultSpecs(
  const Repo: TRepo;
  var Options: TPushOptions;
  const RemoteName: string
): TArray<TRefSpec>;
begin
  var Mode := Repo.Config.Get('push.default', 'simple').ToLower;
  if Mode = 'nothing' then
    raise EPit.Create(
      'You didn''t specify any refspecs to push, and push.default is "nothing".'
    );
  if Mode = 'matching' then
    Exit([TRefSpec.Parse(':')]);
  if (Mode = 'tracking') then
    Mode := 'upstream';
  if (Mode <> 'simple') and (Mode <> 'current') and (Mode <> 'upstream') then
    raise EPit.CreateError(
      'malformed value for push.default: ' + Mode +
          #10'error: must be one of nothing, matching, simple, upstream or current',
      128
    );
  var Branch := Repo.Refs.HeadBranch;
  if Branch = '' then
    raise EPit.Create(
      'You are not currently on a branch.'#10 +
          'To push the history leading to the current (detached HEAD)'#10 +
          'state now, use'#10#10'    git push ' + RemoteName + ' HEAD:<name-of-remote-branch>'#10
    );
  var Short := ShortRefName(Branch);
  // Pushing to another remote than one fetches from
  var IsTriangular := (DefaultRemote(Repo) <> RemoteName) and
      RemoteSettings(Repo.Config, DefaultRemote(Repo)).IsConfigured;
  var Merges := Repo.Config.GetAll('branch.' + Short + '.merge');
  var Upstream := '';
  if Length(Merges) > 0 then
    Upstream := Merges[High(Merges)];
  if Repo.Config.Get('branch.' + Short + '.remote') = '' then
    Upstream := '';
  if (Mode = 'current') or (Mode = 'simple') and IsTriangular then
  begin
    if (Upstream = '') and not IsTriangular and
        Repo.Config.GetBool('push.autosetupremote', False) then
      Options.SetsUpstream := True;
    Exit([TRefSpec.Parse(Branch + ':' + Branch)]);
  end;
  if IsTriangular then
    raise EPit.CreateFmt(
      'You are pushing to remote ''%s'', which is not the upstream of'#10 +
          'your current branch ''%s'', without telling me what to push'#10 +
          'to update which remote branch.',
      [RemoteName, Short]
    );
  if Upstream = '' then
  begin
    if Options.SetsUpstream then
      Exit([TRefSpec.Parse(Branch + ':' + Branch)]);
    if Repo.Config.GetBool('push.autosetupremote', False) then
    begin
      Options.SetsUpstream := True;
      Exit([TRefSpec.Parse(Branch + ':' + Branch)]);
    end;
    raise EPit.Create(
      'The current branch ' + Short + ' has no upstream branch.'#10 +
          'To push the current branch and set the remote as upstream, use'#10#10 +
          '    git push --set-upstream ' + RemoteName + ' ' + Short + #10#10 +
          'To have this happen automatically for branches without a tracking'#10 +
          'upstream, see ''push.autoSetupRemote'' in ''git help config''.'#10
    );
  end;
  if Length(Merges) > 1 then
    raise EPit.CreateFmt(
      'The current branch %s has multiple upstream branches, refusing to push.',
      [Short]
    );
  if (Mode = 'simple') and (Upstream <> Branch) then
    raise EPit.Create(
      'The upstream branch of your current branch does not match'#10 +
          'the name of your current branch.  To push to the upstream branch'#10 +
          'on the remote, use'#10#10'    git push ' + RemoteName + ' HEAD:' +
          ShortRefName(Upstream) + #10#10 +
          'To push to the branch of the same name on the remote, use'#10#10'    git push ' +
          RemoteName + ' HEAD'#10#10 +
          'To choose either option permanently, see push.default in ''git help config''.'#10#10 +
          'To avoid automatically configuring an upstream branch when its name'#10 +
          'won''t match the local branch, see option ''simple'' of branch.autoSetupMerge'#10 +
          'in ''git help config''.'#10
    );
  Result := [TRefSpec.Parse(Branch + ':' + Upstream)];
end;

const
  PushFlags =
      'no-verify verify f|force d|delete u|set-upstream all branches tags mirror n|dry-run porcelain ' +
      'q|quiet v|verbose force-with-lease=? force-if-includes atomic prune follow-tags ' +
      'o|push-option= progress repo= receive-pack= exec= thin 4|ipv4 6|ipv6 ' +
      'recurse-submodules= no-recurse-submodules';

function RunPush(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, PushFlags);
  var Repo := Context.Repo;
  var Words := Args.All;
  var RemoteName := Args.Get('repo', DefaultPushRemote(Repo));
  if Length(Words) > 0 then
  begin
    RemoteName := Words[0];
    Words := Copy(Words, 1, Length(Words));
  end;
  if RemoteName = '' then
    raise EPit.CreateFmt('bad repository ''%s''', [RemoteName]);
  var Options := Default(TPushOptions);
  Options.Verifies := not Args.Has('no-verify');
  Options.Settings := RemoteSettings(Repo.Config, RemoteName);
  if not Options.Settings.IsConfigured and (Length(Context.Arguments) = 0) and
      (Length(RemoteNames(Repo.Config)) = 0) then
    raise EPit.Create(
      'No configured push destination.'#10 +
          'Either specify the URL from the command-line or configure a remote repository using'#10 +
          #10'    git remote add <name> <url>'#10#10 +
          'and then push using the remote name'#10#10'    git push <name>'#10
    );
  Options.Force := Args.Has('force');
  Options.Delete := Args.Has('delete');
  Options.Mirror := Args.Has('mirror') or
      Options.Settings.IsMirror and (Length(Words) = 0) and
      (LastOption(Context.Arguments, 'mirror') <> '--no-mirror');
  Options.Prune := Args.Has('prune');
  Options.Atomic := Args.Has('atomic');
  Options.DryRun := Args.Has('dry-run');
  Options.Quiet := Args.Has('quiet');
  Options.Verbose := Args.Has('verbose');
  Options.Porcelain := Args.Has('porcelain');
  Options.SetsUpstream := Args.Has('set-upstream');
  Options.FollowTags := Args.Has('follow-tags') or
      (LastOption(Context.Arguments, 'follow-tags') = '') and
      Repo.Config.GetBool('push.followtags', False);
  Options.HasLease := Args.Has('force-with-lease');
  Options.Leases := Args.GetAll('force-with-lease');
  Options.ChecksLogs := Args.Has('force-if-includes') or
      (LastOption(Context.Arguments, 'force-if-includes') = '') and
      Repo.Config.GetBool('push.useforceifincludes', False);
  Options.PushOptions := Args.GetAll('push-option');
  if Length(Options.PushOptions) = 0 then
    for var Text in Repo.Config.GetAll('push.pushoption') do
      if Text = '' then
        Options.PushOptions := []
      else
        Options.PushOptions := Options.PushOptions + [Text];
  for var Text in Options.PushOptions do
    if Text.Contains(NewLine) then
      raise EPit.Create('push options must not have new line characters');
  Options.Program_ := Args.Get('receive-pack', Args.Get('exec', Options.Settings.ReceivePack));

  var All := Args.Has('all') or Args.Has('branches');
  if Options.Delete and (All or Args.Has('mirror') or Args.Has('tags')) then
    raise EPit.Create(
      'options ''--delete'' and ''--all/--branches/--mirror/--tags'' cannot be used together'
    );
  if Options.Delete and (Length(Words) = 0) then
    raise EPit.Create('--delete doesn''t make sense without any refs');
  if All and Args.Has('tags') then
    raise EPit.Create('options ''--all'' and ''--tags'' cannot be used together');
  if Args.Has('mirror') and Args.Has('tags') then
    raise EPit.Create('options ''--mirror'' and ''--tags'' cannot be used together');
  if Args.Has('mirror') and All then
    raise EPit.Create('options ''--all'' and ''--mirror'' cannot be used together');
  if All and (Length(Words) > 0) then
    raise EPit.Create('--all can''t be combined with refspecs');
  if Args.Has('mirror') and (Length(Words) > 0) then
    raise EPit.Create('--mirror can''t be combined with refspecs');

  if Options.Mirror then
    Options.Specs := [TRefSpec.Parse('+refs/*:refs/*')]
  else if All then
    Options.Specs := [TRefSpec.Parse('refs/heads/*:refs/heads/*')]
  else
  begin
    for var Text in JoinTagWords(Words) do
      if Options.Delete then
      begin
        if Text.Contains(':') then
          raise EPit.Create('--delete only accepts plain target ref names');
        Options.Specs := Options.Specs + [TRefSpec.Parse(':' + Text)];
      end
      else
        Options.Specs := Options.Specs + [TRefSpec.Parse(Text)];
    if (Length(Words) = 0) and not Args.Has('tags') then
      Options.Specs := Options.Settings.PushSpecs;
    if (Length(Options.Specs) = 0) and not Args.Has('tags') then
      Options.Specs := DefaultSpecs(Repo, Options, RemoteName);
    if Args.Has('tags') then
      Options.Specs := Options.Specs + [TRefSpec.Parse('refs/tags/*:refs/tags/*')];
  end;

  Result := 0;
  var Recursion := RecursionOption(Args);
  if Recursion = '' then
    Recursion := Repo.Config.Get(
      'push.recursesubmodules',
      IfThen(Repo.Config.GetBool('submodule.recurse', False), 'on-demand', 'no')
    );
  for var Url in Options.Settings.PushUrls do
  begin
    var Transport := DefaultOptions;
    Transport.Program_ := Options.Program_;
    Transport.Proxy := Options.Settings.Proxy;
    Transport.Quiet := Options.Quiet;
    Transport.ShowProgress := WantsProgress(Args, Context.Arguments);
    if Args.Has('ipv4') then
      Transport.AddressFamily := '-4'
    else if Args.Has('ipv6') then
      Transport.AddressFamily := '-6';
    var Remote := OpenRemote(
      Url,
      IfThen(Options.Settings.IsConfigured, Repo.StartDirectory, Context.Directory),
      Repo.Config,
      Transport
    );
    var Pusher := TPusher.Create(Repo, Remote, Url, Options);
    if Recursion <> 'no' then
      Pusher.BeforeSend :=
          function(Commits, Theirs: TArray<TOid>): Boolean
          begin
            PushSubmodules(Context, Recursion, Commits, Theirs, RemoteName, Options.Quiet);
            Result := Recursion <> 'only';
          end;
    if Pusher.Run <> 0 then
      Result := 1;
  end;
end;

procedure RegisterRemotes;
begin
  RegisterCommand('clone', 'Copy another repository', RunClone);
  RegisterCommand('fetch', 'Get objects and references of another repository', RunFetch);
  RegisterCommand('pull', 'Fetch, and join the result to the current branch', RunPull);
  RegisterCommand('push', 'Send objects and references to another repository', RunPush);
end;

end.
