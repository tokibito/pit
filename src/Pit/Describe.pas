unit Pit.Describe;

// Names commits after the references near them (git-describe, git-name-rev).

interface

uses
  Pit.Base,
  Pit.Oid,
  Pit.Repo,
  System.SysUtils;

type
  TDescribeOptions = record
    // Also tags without an object, and any reference
    AllTags, AllRefs: Boolean;
    Long: Boolean;
    // -1 for the default
    Abbrev: Integer;
    Candidates: Integer;
    FirstParent: Boolean;
    // Shows the name of the commit when there is nothing better
    Always: Boolean;
    Match, Exclude: TArray<string>;
    class function Default: TDescribeOptions; static;
    // The part of `%(describe:TEXT)`
    class function TryParse(
      const Text: string;
      out Options: TDescribeOptions;
      out Unknown: string
    ): Boolean; static;
  end;

// The name git describe gives to the commit. Raises when there is none.
function DescribeOf(const Repo: TRepo; const Id: TOid; const Options: TDescribeOptions): string;

// The nearest name of any kind, also of a tag that comes later, as `submodule status` shows it.
// Empty when the commit is missing.
function NameOfCommit(const Repo: TRepo; const Id: TOid): string;

procedure RegisterDescribe;

implementation

uses
  Pit.Changes,
  Pit.Command,
  Pit.Config,
  Pit.Files,
  Pit.History,
  Pit.Index,
  Pit.Input,
  Pit.Objects,
  Pit.Output,
  Pit.Pack,
  Pit.Refs,
  Pit.Revisions,
  Pit.Wild,
  Pit.WorkTree,
  System.Generics.Collections,
  System.Math;

class function TDescribeOptions.TryParse(
  const Text: string;
  out Options: TDescribeOptions;
  out Unknown: string
): Boolean;
begin
  Options := TDescribeOptions.Default;
  Unknown := '';
  for var Part in Text.Split([',']) do
  begin
    var Flag: Boolean;
    if Part = 'tags' then
      Options.AllTags := True
    else if Part.StartsWith('tags=') and ParseConfigBool(Part.Substring(5), Flag) then
      Options.AllTags := Flag
    else if Part.StartsWith('abbrev=') and TryStrToInt(Part.Substring(7), Options.Abbrev) then
      Continue
    else if Part.StartsWith('match=') then
      Options.Match := Options.Match + [Part.Substring(6)]
    else if Part.StartsWith('exclude=') then
      Options.Exclude := Options.Exclude + [Part.Substring(8)]
    else if Part <> '' then
    begin
      Unknown := Part;
      Exit(False);
    end;
  end;
  Result := True;
end;

class function TDescribeOptions.Default: TDescribeOptions;
begin
  Result := System.Default(TDescribeOptions);
  Result.Abbrev := -1;
  Result.Candidates := 10;
end;

{ describe }

type
  TRefName = record
    Name: string;
    // 2 for a tag with an object, 1 for one without, 0 for other references
    Rank: Integer;
    Time: Int64;
  end;

  TCandidate = record
    Name: TRefName;
    // Commits the tag does not reach
    Depth: Integer;
    // Its bit in the marks of the commits
    Bit: Integer;
  end;

function MatchesAny(const Patterns: TArray<string>; const Name: string): Boolean;
begin
  for var Pattern in Patterns do
    if WildMatch(Pattern, Name, False) then
      Exit(True);
  Result := False;
end;

// The time of a tag, or of the commit
function TimeOf(const Repo: TRepo; const Id: TOid; out IsTag: Boolean): Int64;
begin
  Result := 0;
  var Item := Repo.Objects.Read(Id);
  IsTag := Item.Kind = TObjectKind.Tag;
  if IsTag then
  begin
    var Name: string;
    var Email: string;
    var Zone: string;
    SplitIdent(ParseTag(Item.Data).Tagger, Name, Email, Result, Zone);
  end
  else if Item.Kind = TObjectKind.Commit then
    Result := Repo.Objects.ReadCommit(Id).Time;
end;

function LoadNames(const Repo: TRepo; const Options: TDescribeOptions): TDictionary<
  TOid,
  TRefName
>;
begin
  Result := TDictionary<TOid, TRefName>.Create;
  for var Item in Repo.Refs.List do
  begin
    var IsTagRef := Item.Name.StartsWith('refs/tags/');
    if not IsTagRef and not Options.AllRefs then
      Continue;
    if (Length(Options.Match) > 0) or (Length(Options.Exclude) > 0) then
    begin
      // The patterns are for the names of tags and, with --all, of branches
      var Short := '';
      for var Prefix in ['refs/tags/', 'refs/heads/', 'refs/remotes/'] do
        if Item.Name.StartsWith(Prefix) then
          Short := Item.Name.Substring(Length(Prefix));
      if Short = '' then
        Continue;
      if MatchesAny(Options.Exclude, Short) or
          (Length(Options.Match) > 0) and not MatchesAny(Options.Match, Short) then
        Continue;
    end;
    var Target: TOid;
    if not Repo.Objects.TryPeel(Item.Id, TObjectKind.Unknown, Target) then
      Continue;
    var IsTag: Boolean;
    var New := Default(TRefName);
    New.Time := TimeOf(Repo, Item.Id, IsTag);
    New.Name := Item.Name.Substring(5);
    if IsTagRef then
    begin
      New.Rank := 1 + Ord(IsTag);
      if not Options.AllRefs then
        New.Name := Item.Name.Substring(10);
    end;
    var Old: TRefName;
    if Result.TryGetValue(Target, Old) and
        ((Old.Rank > New.Rank) or
        (Old.Rank = New.Rank) and
        ((New.Rank < 2) or (Old.Time >= New.Time))) then
      Continue;
    Result.AddOrSetValue(Target, New);
  end;
end;

function WithSuffix(
  const Repo: TRepo;
  const Name: string;
  Depth: Integer;
  const Id: TOid;
  Abbrev: Integer
): string;
begin
  Result := Name;
  if Abbrev = 0 then
    Exit;
  var Digits := Abbrev;
  if Digits < 0 then
    Digits := 7;
  Result := Result + '-' + Depth.ToString + '-g' + Repo.Objects.Abbreviate(Id, Digits);
end;

function DescribeOf(const Repo: TRepo; const Id: TOid; const Options: TDescribeOptions): string;
const
  // One for each bit of a mark
  MaxCandidates = 62;
begin
  var MinRank := 2;
  if Options.AllRefs then
    MinRank := 0
  else if Options.AllTags then
    MinRank := 1;
  var Names := LoadNames(Repo, Options);
  var Marks := TDictionary<TOid, Int64>.Create;
  var Seen := THashSet<TOid>.Create;
  try
    if (Names.Count = 0) and not Options.Always then
      raise EPit.Create('No names found, cannot describe anything.');
    var Exact: TRefName;
    if Names.TryGetValue(Id, Exact) and (Exact.Rank >= MinRank) then
    begin
      if Options.Long then
        Exit(WithSuffix(Repo, Exact.Name, 0, Id, Options.Abbrev));
      Exit(Exact.Name);
    end;
    if Options.Candidates <= 0 then
      raise EPit.CreateFmt('no tag exactly matches ''%s''', [Id.ToHex]);

    // From new to old commits. Each one carries the candidates that reach it
    var Found: TArray<TCandidate> := [];
    var Limit := Min(Options.Candidates, MaxCandidates);
    var HasLightweight := False;
    var IsFull := False;
    var Chosen := 0;
    var Queue := TCommitQueue.Create;
    Queue.Push(Repo.Objects.ReadCommit(Id));
    Seen.Add(Id);
    var Visited := 0;
    var InQueue := TDictionary<TOid, Boolean>.Create;
    try
      InQueue.Add(Id, True);
      while Queue.Count > 0 do
      begin
        var Commit := Queue.Pop;
        InQueue.Remove(Commit.Id);
        var Mark: Int64 := 0;
        if not Marks.TryGetValue(Commit.Id, Mark) then
          Mark := 0;
        var Name: TRefName;
        if not IsFull and Names.TryGetValue(Commit.Id, Name) then
          if Name.Rank < MinRank then
            HasLightweight := True
          else if Length(Found) < Limit then
          begin
            var Item := Default(TCandidate);
            Item.Name := Name;
            Item.Depth := Visited;
            Item.Bit := Length(Found);
            Found := Found + [Item];
            Mark := Mark or (Int64(1) shl Item.Bit);
          end
          else
          begin
            // The nearest one so far is taken, and only its depth is counted on
            IsFull := True;
            for var I := 1 to High(Found) do
              if Found[I].Depth < Found[Chosen].Depth then
                Chosen := I;
          end;
        if IsFull and ((Mark shr Found[Chosen].Bit) and 1 <> 0) then
        begin
          var IsDone := True;
          for var Other in InQueue.Keys.ToArray do
          begin
            var OtherMark: Int64;
            IsDone := IsDone and Marks.TryGetValue(Other, OtherMark) and
                ((OtherMark shr Found[Chosen].Bit) and 1 <> 0);
          end;
          if IsDone then
            Break;
        end;
        Inc(Visited);
        for var I := 0 to High(Found) do
          if (Mark shr Found[I].Bit) and 1 = 0 then
            Inc(Found[I].Depth);
        // What all candidates reach does not change their depths any more
        var Everything := (Int64(1) shl Length(Found)) - 1;
        if not IsFull and (Length(Found) = Limit) and (Mark = Everything) then
        begin
          var IsDone := True;
          for var Other in InQueue.Keys.ToArray do
          begin
            var OtherMark: Int64;
            IsDone := IsDone and Marks.TryGetValue(Other, OtherMark) and (OtherMark = Everything);
          end;
          if IsDone then
            Break;
        end;
        var Parents := Commit.Parents;
        if Options.FirstParent then
          Parents := Copy(Parents, 0, 1);
        for var Parent in Parents do
        begin
          var Old: Int64;
          if not Marks.TryGetValue(Parent, Old) then
            Old := 0;
          Marks.AddOrSetValue(Parent, Old or Mark);
          if Seen.Add(Parent) then
          begin
            Queue.Push(Repo.Objects.ReadCommit(Parent));
            InQueue.Add(Parent, True);
          end;
        end;
      end;
    finally
      InQueue.Free;
    end;

    if Length(Found) = 0 then
    begin
      if Options.Always then
      begin
        var Digits := Options.Abbrev;
        if Digits < 0 then
          Digits := 7;
        if Digits = 0 then
          Exit(Id.ToHex);
        Exit(Repo.Objects.Abbreviate(Id, Digits));
      end;
      if HasLightweight then
        raise EPit.CreateFmt(
          'No annotated tags can describe ''%s''.'#10 +
              'However, there were unannotated tags: try --tags.',
          [Id.ToHex]
        );
      raise EPit.CreateFmt(
        'No tags can describe ''%s''.'#10'Try --always, or create some tags.',
        [Id.ToHex]
      );
    end;
    var Best := Found[0];
    if IsFull then
      Best := Found[Chosen]
    else
      for var Item in Found do
        if Item.Depth < Best.Depth then
          Best := Item;
    Result := WithSuffix(Repo, Best.Name.Name, Best.Depth, Id, Options.Abbrev);
  finally
    Names.Free;
    Marks.Free;
    Seen.Free;
  end;
end;

// Whether tracked files are not as in HEAD. Broken is set when that cannot be found out.
function IsDirty(const Repo: TRepo): Boolean;
begin
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
  Result := Index.HasConflicts or
      (Length(DiffTreeIndex(Repo.Objects, Repo.HeadTree, Index)) > 0) or
      (Length(TWorkTree.Create(Repo).Changes(Index, nil, True)) > 0);
end;

{ name-rev }

type
  TRevName = record
    Tip: string;
    // Of a tag with an object: `^0` when it is the commit itself
    IsPeeled: Boolean;
    IsTag: Boolean;
    Time: Int64;
    // First parents since the last merge, or the tip
    Generation: Integer;
    // How far it is from the tip
    Distance: Int64;
  end;

  TNamer = class(TRefObject)
  private
    FRepo: TRepo;
    FNames: TDictionary<TOid, TRevName>;
    FTags: TDictionary<TOid, string>;
    // Older commits need no names
    FOldest: Int64;
    function IsBetter(const New, Old: TRevName): Boolean;
    procedure Follow(const Tip: TOid; const Start: TRevName);
  public
    constructor Create(const ARepo: TRepo; const Oldest: Int64);
    destructor Destroy; override;
    procedure AddRefs(
      OnlyTags: Boolean;
      const Match, Exclude: TArray<string>;
      ShortTags: Boolean
    );
    // An empty string when there is no name
    function NameOf(const Id: TOid): string;
    function Named: TArray<TOid>;
  end;

constructor TNamer.Create(const ARepo: TRepo; const Oldest: Int64);
begin
  inherited Create;
  FRepo := ARepo;
  FOldest := Oldest;
  FNames := TDictionary<TOid, TRevName>.Create;
  FTags := TDictionary<TOid, string>.Create;
end;

destructor TNamer.Destroy;
begin
  FNames.Free;
  FTags.Free;
  inherited Destroy;
end;

const
  // A step to another parent than the first makes a name much worse
  MergeCost = 65535;

function TNamer.IsBetter(const New, Old: TRevName): Boolean;
begin
  if New.IsTag <> Old.IsTag then
    Exit(New.IsTag);
  // A name that ends with a number of first parents is about as bad as one with one more merge
  var NewCost := New.Distance + Ord(New.Generation > 0) * Int64(MergeCost);
  var OldCost := Old.Distance + Ord(Old.Generation > 0) * Int64(MergeCost);
  Result := NewCost < OldCost;
end;

procedure TNamer.Follow(const Tip: TOid; const Start: TRevName);
begin
  var Ids := TVec<TOid>.Create;
  var Names := TVec<TRevName>.Create;
  var Add: TProc<TOid, TRevName> :=
      procedure(Id: TOid; Name: TRevName)
      begin
        var Old: TRevName;
        if FNames.TryGetValue(Id, Old) and not IsBetter(Name, Old) then
          Exit;
        FNames.AddOrSetValue(Id, Name);
        Ids.Add(Id);
        Names.Add(Name);
      end;
  Add(Tip, Start);
  while Ids.Count > 0 do
  begin
    var Id := Ids.Pop;
    var Name := Names.Pop;
    var Commit := FRepo.Objects.ReadCommit(Id);
    for var I := High(Commit.Parents) downto 0 do
    begin
      var Parent := Commit.Parents[I];
      if FRepo.Objects.ReadCommit(Parent).Time < FOldest then
        Continue;
      var Next := Name;
      Next.IsPeeled := False;
      if I = 0 then
      begin
        Inc(Next.Generation);
        Inc(Next.Distance);
      end
      else
      begin
        if Name.Generation > 0 then
          Next.Tip := Next.Tip + '~' + Name.Generation.ToString;
        Next.Tip := Next.Tip + '^' + (I + 1).ToString;
        Next.Generation := 0;
        Inc(Next.Distance, MergeCost);
      end;
      Add(Parent, Next);
    end;
  end;
end;

// The first part of the name from a `/` on that matches, or an empty string
function MatchPart(const Pattern, Name: string): string;
begin
  Result := Name;
  while True do
  begin
    if WildMatch(Pattern, Result, False) then
      Exit;
    var Slash := Result.IndexOf('/');
    if Slash < 0 then
      Exit('');
    Result := Result.Substring(Slash + 1);
  end;
end;

procedure TNamer.AddRefs(
  OnlyTags: Boolean;
  const Match, Exclude: TArray<string>;
  ShortTags: Boolean
);
begin
  var Tips := TVec<TRevName>.Create;
  var Ids := TVec<TOid>.Create;
  for var Item in FRepo.Refs.List do
  begin
    var IsTagRef := Item.Name.StartsWith('refs/tags/');
    if OnlyTags and not IsTagRef then
      Continue;
    var IsExcluded := False;
    for var Pattern in Exclude do
      IsExcluded := IsExcluded or (MatchPart(Pattern, Item.Name) <> '');
    if IsExcluded then
      Continue;
    var CanShorten := ShortTags and OnlyTags;
    if Length(Match) > 0 then
    begin
      var IsWanted := False;
      for var Pattern in Match do
      begin
        var Part := MatchPart(Pattern, Item.Name);
        IsWanted := IsWanted or (Part <> '');
        // A pattern without `refs/` stands for the short name
        CanShorten := CanShorten or (Part <> '') and (Part <> Item.Name);
      end;
      if not IsWanted then
        Continue;
    end;
    var Id: TOid;
    if not FRepo.Objects.TryPeel(Item.Id, TObjectKind.Commit, Id) then
      Continue;
    var Name := Default(TRevName);
    Name.Tip := Item.Name.Substring(5);
    if CanShorten then
      Name.Tip := ShortRefName(Item.Name)
    else if Item.Name.StartsWith('refs/heads/') then
      Name.Tip := Item.Name.Substring(11);
    Name.IsTag := IsTagRef;
    Name.Time := TimeOf(FRepo, Item.Id, Name.IsPeeled);
    if Item.Id <> Id then
      FTags.AddOrSetValue(Item.Id, Name.Tip);
    Tips.Add(Name);
    Ids.Add(Id);
  end;
  // Tags before other references, and older ones first: of names that are equally good the first
  // one stays. The keys end with the position, which is the order of the names.
  var Keys: TArray<string> := [];
  for var I := 0 to Tips.Count - 1 do
    Keys := Keys +
        [
          Ord(not Tips[I].IsTag).ToString +
              (Tips[I].Time + (Int64(1) shl 60)).ToString.PadLeft(20, '0') +
              PadNumber(I, 9)
        ];
  TArray.Sort<string>(Keys);
  for var Key in Keys do
  begin
    var I := StrToInt(Key.Substring(Length(Key) - 9));
    if FRepo.Objects.ReadCommit(Ids[I]).Time >= FOldest then
      Follow(Ids[I], Tips[I]);
  end;
end;

function TNamer.NameOf(const Id: TOid): string;
begin
  if FTags.TryGetValue(Id, Result) then
    Exit;
  var Name: TRevName;
  if not FNames.TryGetValue(Id, Name) then
    Exit('');
  Result := Name.Tip;
  if Name.IsPeeled then
    Result := Result + '^0'
  else if Name.Generation > 0 then
    Result := Result + '~' + Name.Generation.ToString;
end;

function TNamer.Named: TArray<TOid>;
begin
  Result := FNames.Keys.ToArray;
end;

const
  // Clocks are not all right
  DaySeconds = 86400;

// Puts names after the full names of commits in a text
procedure Annotate(const Repo: TRepo; const Namer: TNamer; OnlyName: Boolean);
begin
  var Line: string;
  while ReadInputLine(Line) do
  begin
    var Target := '';
    var At := 1;
    while At <= Length(Line) do
    begin
      if not CharInSet(Line[At], ['0'..'9', 'a'..'f', 'A'..'F']) then
      begin
        Target := Target + Line[At];
        Inc(At);
        Continue;
      end;
      var Stop := At;
      while (Stop <= Length(Line)) and
          CharInSet(Line[Stop], ['0'..'9', 'a'..'f', 'A'..'F']) do
        Inc(Stop);
      var Word := Copy(Line, At, Stop - At);
      At := Stop;
      var Id: TOid;
      var Name := '';
      if (Length(Word) = HexSize) and TOid.TryParse(Word, Id) then
        Name := Namer.NameOf(Id);
      if Name = '' then
        Target := Target + Word
      else if OnlyName then
        Target := Target + Name
      else
        Target := Target + Word + ' (' + Name + ')';
    end;
    EmitLine(Target);
  end;
end;

function RunNameRev(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'tags name-only refs= exclude= all annotate-stdin stdin undefined no-undefined always'
  );
  var Repo := Context.Repo;
  var FromInput := Args.Has('annotate-stdin') or Args.Has('stdin');
  if Args.Has('stdin') then
    Note(
      'warning: --stdin is deprecated. Please use --annotate-stdin instead, which is ' +
          'functionally equivalent.'#10'This option will be removed in a future release.'
    );
  var Names := Args.All;
  if FromInput and (Args.Has('all') or (Length(Names) > 0)) or
      Args.Has('all') and (Length(Names) > 0) then
    raise EPit.CreateError('Specify either a list, or --all, not both!', 129);
  var Oldest := High(Int64);
  var Ids: TArray<TOid> := [];
  var Shown: TArray<string> := [];
  for var Name in Names do
  begin
    var Id: TOid;
    if not TryResolve(Repo, Name, Id) then
    begin
      Note('Could not get sha1 for ' + Name + '. Skipping.');
      Continue;
    end;
    Ids := Ids + [Id];
    Shown := Shown + [Name];
    var Commit: TOid;
    if Repo.Objects.TryPeel(Id, TObjectKind.Commit, Commit) then
      Oldest := Min(Oldest, Repo.Objects.ReadCommit(Commit).Time - DaySeconds);
  end;
  if FromInput or Args.Has('all') then
    Oldest := Low(Int64);
  var Namer := TNamer.Create(Repo, Oldest);
  Namer.AddRefs(
    Args.Has('tags'),
    Args.GetAll('refs'),
    Args.GetAll('exclude'),
    Args.Has('name-only')
  );
  Result := 0;
  if FromInput then
  begin
    Annotate(Repo, Namer, Args.Has('name-only'));
    Exit;
  end;
  if Args.Has('all') then
  begin
    var Lines: TArray<string> := [];
    for var Id in Namer.Named do
      if Args.Has('name-only') then
        Lines := Lines + [Namer.NameOf(Id)]
      else
        Lines := Lines + [Id.ToHex + ' ' + Namer.NameOf(Id)];
    TArray.Sort<string>(Lines);
    for var Line in Lines do
      EmitLine(Line);
    Exit;
  end;
  for var I := 0 to High(Ids) do
  begin
    if not Args.Has('name-only') then
      Emit(Shown[I] + ' ');
    var Name := Namer.NameOf(Ids[I]);
    if Name = '' then
      if Args.Has('no-undefined') then
        raise EPit.CreateFmt('cannot describe ''%s''', [Ids[I].ToHex])
      else if Args.Has('always') and Args.Has('name-only') then
        Name := Repo.Objects.Abbreviate(Ids[I])
      else
        Name := 'undefined';
    EmitLine(Name);
  end;
end;

function RunDescribe(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'contains debug all tags long first-parent abbrev=? no-abbrev exact-match candidates= ' +
        'match= exclude= always dirty=? broken=?'
  );
  var Repo := Context.Repo;
  var Names := Args.All;
  if Args.Has('contains') then
  begin
    var Rest: TArray<string> := ['--name-only'];
    if Args.Has('always') then
      Rest := Rest + ['--always']
    else
      Rest := Rest + ['--no-undefined'];
    var Prefix := '';
    if not Args.Has('all') then
    begin
      Rest := Rest + ['--tags'];
      Prefix := 'refs/tags/';
    end;
    for var Pattern in Args.GetAll('match') do
      Rest := Rest + ['--refs=' + Prefix + Pattern];
    for var Pattern in Args.GetAll('exclude') do
      Rest := Rest + ['--exclude=' + Prefix + Pattern];
    if Length(Names) = 0 then
      Names := ['HEAD'];
    Context.Arguments := Rest + Names;
    Exit(RunNameRev(Context));
  end;
  var Options := TDescribeOptions.Default;
  Options.AllRefs := Args.Has('all');
  Options.AllTags := Args.Has('tags');
  Options.Long := Args.Has('long');
  Options.FirstParent := Args.Has('first-parent');
  Options.Always := Args.Has('always');
  Options.Match := Args.GetAll('match');
  Options.Exclude := Args.GetAll('exclude');
  if Args.Has('no-abbrev') then
    Options.Abbrev := 0
  else if Args.Get('abbrev') <> '' then
  begin
    Options.Abbrev := Args.GetInt('abbrev', 7);
    // Shorter names than of 4 digits are not made
    if Options.Abbrev > 0 then
      Options.Abbrev := EnsureRange(Options.Abbrev, 4, HexSize);
  end;
  Options.Candidates := Args.GetInt('candidates', 10);
  if Args.Has('exact-match') then
    Options.Candidates := 0;
  if Options.Long and (Options.Abbrev = 0) then
    raise EPit.Create('options ''--long'' and ''--abbrev=0'' cannot be used together');
  var Suffix := '';
  if Length(Names) > 0 then
  begin
    for var Name in ['dirty', 'broken'] do
      if Args.Has(Name) then
        raise EPit.CreateFmt(
          'option ''--%s'' and commit-ishes cannot be used together',
          [Name]
        );
  end
  else
  begin
    Names := ['HEAD'];
    if Args.Has('dirty') or Args.Has('broken') then
    begin
      var Mark := Args.Get('dirty');
      if Mark = '' then
        Mark := '-dirty';
      try
        if IsDirty(Repo) then
          Suffix := Mark;
      except
        on E: EPit do
        begin
          if not Args.Has('broken') then
            raise;
          Suffix := Args.Get('broken');
          if Suffix = '' then
            Suffix := '-broken';
        end;
      end;
    end;
  end;
  for var Name in Names do
  begin
    var Id: TOid;
    if not TryResolve(Repo, Name, Id) then
      if (Length(Args.All) = 0) and (Length(Repo.Refs.List('refs/tags/')) = 0) then
        raise EPit.Create('No names found, cannot describe anything.')
      else
        raise EPit.CreateFmt('Not a valid object name %s', [Name]);
    var Commit: TOid;
    if Repo.Objects.TryPeel(Id, TObjectKind.Commit, Commit) then
    begin
      EmitLine(DescribeOf(Repo, Commit, Options) + Suffix);
      Continue;
    end;
    if Repo.Objects.Read(Id).Kind <> TObjectKind.Blob then
      raise EPit.CreateFmt('%s is neither a commit nor blob', [Name]);
    // The first commit from the start of the history that has the file, and its path there
    var Walk := Default(TWalkOptions);
    Walk.Reversed := True;
    var Path := '';
    for var Item in WalkCommits(Repo.Objects, [Repo.HeadCommit], [], Walk) do
    begin
      for var Entry in FlattenTree(Repo.Objects, Item.Tree) do
        if Entry.Id = Id then
        begin
          Path := Entry.Path;
          Break;
        end;
      if Path <> '' then
      begin
        EmitLine(DescribeOf(Repo, Item.Id, Options) + ':' + Path);
        Break;
      end;
    end;
    if Path = '' then
      EmitLine('');
  end;
  Result := 0;
end;

function NameOfCommit(const Repo: TRepo; const Id: TOid): string;
begin
  if not Repo.Objects.Exists(Id) then
    Exit('');
  var Options := TDescribeOptions.Default;
  for var Round := 1 to 3 do
  begin
    if Round = 3 then
    begin
      // After the tags that come later, any reference will do
      var Namer := TNamer.Create(Repo, Repo.Objects.ReadCommit(Id).Time - DaySeconds);
      Namer.AddRefs(True, [], [], True);
      Result := Namer.NameOf(Id);
      if Result <> '' then
        Exit;
      Options.AllRefs := True;
      Options.Always := True;
    end;
    try
      Exit(DescribeOf(Repo, Id, Options));
    except
      on EPit do
        Options.AllTags := True;
    end;
  end;
  Result := Repo.Objects.Abbreviate(Id);
end;

procedure RegisterDescribe;
begin
  RegisterCommand('describe', 'Name a commit after a tag before it', RunDescribe);
  RegisterCommand('name-rev', 'Name commits after references after them', RunNameRev);
end;

end.
