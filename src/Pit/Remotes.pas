unit Pit.Remotes;

// The commands for other repositories: clone, fetch, pull, push, remote and ls-remote.

interface

procedure RegisterRemotes;

implementation

uses
  Pit.Base,
  Pit.Branches,
  Pit.Checkout,
  Pit.Command,
  Pit.Config,
  Pit.Files,
  Pit.History,
  Pit.Index,
  Pit.Merging,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.PackWriter,
  Pit.Platform,
  Pit.Refs,
  Pit.Repo,
  Pit.Revisions,
  Pit.SubmoduleCommands,
  Pit.Transport,
  Pit.Wild,
  Pit.Worktrees,
  System.Generics.Collections,
  System.SysUtils;

type
  // `+SOURCE:TARGET`
  TRefSpec = record
    Force: Boolean;
    Source, Target: string;
    HasTarget: Boolean;
    // The name for one that matches, or an empty string
    function Map(const Name: string): string;
  end;

function TRefSpec.Map(const Name: string): string;
begin
  if not Source.EndsWith('*') then
  begin
    if Name = Source then
      Exit(Target);
    Exit('');
  end;
  var Head := Source.Substring(0, Length(Source) - 1);
  if not Name.StartsWith(Head) or not Target.EndsWith('*') then
    Exit('');
  Result := Target.Substring(0, Length(Target) - 1) + Name.Substring(Length(Head));
end;

function ParseRefSpec(const Text: string): TRefSpec;
begin
  Result := Default(TRefSpec);
  var Rest := Text;
  if Rest.StartsWith('+') then
  begin
    Result.Force := True;
    Rest := Rest.Substring(1);
  end;
  var Colon := Rest.IndexOf(':');
  Result.HasTarget := Colon >= 0;
  if Colon >= 0 then
  begin
    Result.Source := Rest.Substring(0, Colon);
    Result.Target := Rest.Substring(Colon + 1);
  end
  else
    Result.Source := Rest;
end;

function RemoteUrl(const Repo: TRepo; const Name: string; ForPush: Boolean): string;
begin
  if ForPush then
  begin
    Result := Repo.Config.Get('remote.' + Name + '.pushurl');
    if Result <> '' then
      Exit;
  end;
  // The name can be a URL itself
  Result := Repo.Config.Get('remote.' + Name + '.url', Name);
end;

function DefaultRemote(const Repo: TRepo): string;
begin
  Result := '';
  if Repo.Refs.HeadBranch <> '' then
    Result := Repo.Config.Get('branch.' + ShortRefName(Repo.Refs.HeadBranch) + '.remote');
  if (Result = '') or (Result = '.') then
    Result := 'origin';
end;

// The URL as `From` and FETCH_HEAD show it
function ShortFrom(const Url: string): string;
begin
  Result := PublicUrl(Url);
  while Result.EndsWith('/') do
    Result := Result.Substring(0, Length(Result) - 1);
  if Result.EndsWith('.git') then
    Result := Result.Substring(0, Length(Result) - 4);
end;

{ fetch }

type
  TFetchOptions = record
    Remote: string;
    Specs: TArray<string>;
    // How the log calls the command
    Action: string;
    Force: Boolean;
    Prune: Boolean;
    // all, none, or empty for the tags of what is fetched
    Tags: string;
    Quiet: Boolean;
    DryRun: Boolean;
  end;

  // What FETCH_HEAD says about one reference
  TFetched = record
    Id: TOid;
    Name: string;
    ForMerge: Boolean;
  end;

// Commits the other side may have, the newest first
function HavesOf(const Repo: TRepo): TArray<TOid>;
const
  MaxHaves = 1024;
begin
  var Tips: TArray<TOid> := [];
  for var Item in Repo.Refs.List do
  begin
    var Id: TOid;
    if Repo.Objects.TryPeel(Item.Id, TObjectKind.Commit, Id) then
      Tips := Tips + [Id];
  end;
  if not Repo.HeadCommit.IsZero then
    Tips := Tips + [Repo.HeadCommit];
  var Options := Default(TWalkOptions);
  Options.MaxCount := MaxHaves;
  Result := [];
  for var Commit in WalkCommits(Repo.Objects, Tips, [], Options) do
    Result := Result + [Commit.Id];
end;

// Gets what is missing for the wanted objects
procedure Download(const Repo: TRepo; const Remote: TRemote; const Wanted: TArray<TOid>);
begin
  var Missing: TArray<TOid> := [];
  var Seen := THashSet<TOid>.Create;
  try
    for var Id in Wanted do
      if Seen.Add(Id) and not Repo.Objects.Exists(Id) then
        Missing := Missing + [Id];
  finally
    Seen.Free;
  end;
  if Length(Missing) = 0 then
    Exit;
  var Pack := Remote.Fetch(Missing, HavesOf(Repo));
  SavePack(Repo.Objects, IndexPack(Repo.Objects, Pack));
  for var Id in Missing do
    if not Repo.Objects.Exists(Id) then
      raise EPit.CreateFmt('the remote did not send all necessary objects: %s', [Id.ToHex]);
end;

function RefLine(Mark: Char; const Summary, Source, Target, Extra: string; Width: Integer): string;
begin
  Result := ' ' + Mark + ' ' + Summary.PadRight(17) + ' ' + Source.PadRight(Width) + ' -> ' +
      Target;
  if Extra <> '' then
    Result := Result + '  (' + Extra + ')';
end;

function RemoteWords(const Name, Url: string): string;
begin
  if Name = 'HEAD' then
    Result := Url
  else if Name.StartsWith('refs/heads/') then
    Result := 'branch ''' + ShortRefName(Name) + ''' of ' + Url
  else if Name.StartsWith('refs/tags/') then
    Result := 'tag ''' + ShortRefName(Name) + ''' of ' + Url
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
    'refs/remotes/' + Name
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

function DoFetch(const Repo: TRepo; const Directory: string; const Options: TFetchOptions): Integer;
begin
  Result := 0;
  var Tags := Options.Tags;
  if Tags = '' then
    case Repo.Config.Get('remote.' + Options.Remote + '.tagopt') of
      '--no-tags': Tags := 'none';
      '--tags': Tags := 'all';
    end;
  var Url := RemoteUrl(Repo, Options.Remote, False);
  var Remote := OpenRemote(Url, Directory, Repo.Config);
  var Refs := Remote.ListRefs(False);
  var Specs: TArray<TRefSpec> := [];
  for var Text in Repo.Config.GetAll('remote.' + Options.Remote + '.fetch') do
    Specs := Specs + [ParseRefSpec(Text)];

  // The branch of the configuration is for a merge
  var MergeName := '';
  if (Repo.Refs.HeadBranch <> '') and
      (Repo.Config.Get('branch.' + ShortRefName(Repo.Refs.HeadBranch) + '.remote') =
      Options.Remote) then
    MergeName := Repo.Config.Get('branch.' + ShortRefName(Repo.Refs.HeadBranch) + '.merge');

  // Source, target and whether it may be forced, in the order in which they are shown
  var Fetched := TVec<TFetched>.Create;
  var Sources := TVec<TRemoteRef>.Create;
  var Targets := TVec<string>.Create;
  var Forced := TVec<Boolean>.Create;
  var AddTarget: TProc<TRemoteRef, string, Boolean> :=
      procedure(Source: TRemoteRef; Target: string; Force: Boolean)
      begin
        for var Known in Targets.ToArray do
          if (Known <> '') and (Known = Target) then
            Exit;
        Sources.Add(Source);
        Targets.Add(Target);
        Forced.Add(Force);
      end;
  if Length(Options.Specs) > 0 then
  begin
    for var Text in Options.Specs do
    begin
      var Spec := ParseRefSpec(Text);
      if Spec.Source.EndsWith('*') then
      begin
        for var Item in Refs do
          if Spec.Map(Item.Name) <> '' then
            AddTarget(Item, Spec.Map(Item.Name), Spec.Force);
        Continue;
      end;
      var Found: TRemoteRef;
      if Spec.Source = '' then
        Spec.Source := 'HEAD';
      if not FindRemoteRef(Refs, Spec.Source, Found) then
        raise EPit.CreateFmt('couldn''t find remote ref %s', [Spec.Source]);
      var Target := Spec.Target;
      if Target <> '' then
        if not Target.StartsWith('refs/') then
          if Found.Name.StartsWith('refs/tags/') then
            Target := 'refs/tags/' + Target
          else
            Target := 'refs/heads/' + Target;
      var Entry := Default(TFetched);
      Entry.Id := Found.Id;
      Entry.Name := Found.Name;
      Entry.ForMerge := True;
      Fetched.Add(Entry);
      AddTarget(Found, Target, Spec.Force);
      // The tracking reference follows
      for var Other in Specs do
        if Other.Map(Found.Name) <> '' then
          AddTarget(Found, Other.Map(Found.Name), Other.Force);
    end;
  end
  else if Length(Specs) = 0 then
  begin
    var Found: TRemoteRef;
    if not FindRemoteRef(Refs, 'HEAD', Found) then
      raise EPit.Create('couldn''t find remote ref HEAD');
    var Entry := Default(TFetched);
    Entry.Id := Found.Id;
    Entry.Name := 'HEAD';
    Entry.ForMerge := True;
    Fetched.Add(Entry);
    AddTarget(Found, '', False);
  end
  else
  begin
    var Merge := TVec<TFetched>.Create;
    var Rest := TVec<TFetched>.Create;
    for var Spec in Specs do
      for var Item in Refs do
      begin
        var Target := Spec.Map(Item.Name);
        if Target = '' then
          Continue;
        AddTarget(Item, Target, Spec.Force);
        var Entry := Default(TFetched);
        Entry.Id := Item.Id;
        Entry.Name := Item.Name;
        Entry.ForMerge := Item.Name = MergeName;
        if Entry.ForMerge then
          Merge.Add(Entry)
        else
          Rest.Add(Entry);
      end;
    Fetched.AddRange(Merge.ToArray);
    Fetched.AddRange(Rest.ToArray);
  end;

  for var Target in Targets.ToArray do
  begin
    var User: string;
    if Target.StartsWith('refs/heads/') and FindBranchUser(Repo, Target, True, User) then
      raise EPit.CreateFmt(
        'refusing to fetch into branch ''%s'' checked out at ''%s''',
        [Target, User]
      );
  end;
  var Wanted: TArray<TOid> := [];
  for var Item in Sources.ToArray do
    Wanted := Wanted + [Item.Id];
  if Tags = 'all' then
    for var Item in Refs do
      if Item.Name.StartsWith('refs/tags/') then
        Wanted := Wanted + [Item.Id];
  Download(Repo, Remote, Wanted);

  // Tags of commits that are here now come along
  var HasTracking := False;
  for var Target in Targets.ToArray do
    HasTracking := HasTracking or (Target <> '');
  if (Tags = 'all') or (Tags = '') and HasTracking then
  begin
    var TagIds: TArray<TOid> := [];
    for var Item in Refs do
      if Item.Name.StartsWith('refs/tags/') and
          (not Repo.Refs.Exists(Item.Name) or (Tags = 'all')) then
      begin
        var Object_ := Item.Id;
        if not Item.Peeled.IsZero then
          Object_ := Item.Peeled;
        if (Tags <> 'all') and not Repo.Objects.Exists(Object_) then
          Continue;
        TagIds := TagIds + [Item.Id];
        AddTarget(Item, Item.Name, False);
        var Entry := Default(TFetched);
        Entry.Id := Item.Id;
        Entry.Name := Item.Name;
        Fetched.Add(Entry);
      end;
    Download(Repo, Remote, TagIds);
  end;

  var Lines: TArray<string> := [];
  var Width := 10;
  for var Item in Sources.ToArray do
    if Length(ShortRefName(Item.Name)) > Width then
      Width := Length(ShortRefName(Item.Name));
  Repo.Refs.BeginBatch;
  try
    if Options.Prune then
      for var Spec in Specs do
      begin
        if not Spec.Target.EndsWith('*') then
          Continue;
        for var Local in Repo.Refs.List(Spec.Target.Substring(0, Length(Spec.Target) - 1)) do
        begin
          if Repo.Refs.SymbolicTarget(Local.Name) <> '' then
            Continue;
          var IsAlive := False;
          for var Item in Refs do
            IsAlive := IsAlive or (Spec.Map(Item.Name) = Local.Name);
          if IsAlive then
            Continue;
          if not Options.DryRun then
            Repo.Refs.Delete(Local.Name);
          Lines := Lines +
              [RefLine('-', '[deleted]', '(none)', ShortRefName(Local.Name), '', Width)];
        end;
      end;
    for var I := 0 to Targets.Count - 1 do
    begin
      var Source := Sources[I];
      var Target := Targets[I];
      var Name := ShortRefName(Source.Name);
      if Target = '' then
      begin
        Lines := Lines +
            [
              RefLine(
                '*',
                IfThen(Source.Name.StartsWith('refs/tags/'), 'tag', 'branch'),
                Name,
                'FETCH_HEAD',
                '',
                Width
              )
            ];
        Continue;
      end;
      var OldId: TOid;
      if not Repo.Refs.TryRead(Target, OldId) then
        OldId := TOid.Zero;
      if OldId = Source.Id then
        Continue;
      var Mark := ' ';
      var Summary := '';
      var Extra := '';
      var Reason := '';
      var IsTag := Target.StartsWith('refs/tags/');
      if OldId.IsZero then
      begin
        Mark := '*';
        Reason := 'storing head';
        if IsTag then
        begin
          Summary := '[new tag]';
          Reason := 'storing tag';
        end
        else if Source.Name.StartsWith('refs/heads/') then
          Summary := '[new branch]'
        else
        begin
          Summary := '[new ref]';
          Reason := 'storing ref';
        end;
      end
      else if IsTag then
      begin
        if not (Options.Force or Forced[I]) then
        begin
          Lines := Lines +
              [
                RefLine(
                  '!',
                  '[rejected]',
                  Name,
                  ShortRefName(Target),
                  'would clobber existing tag',
                  Width
                )
              ];
          Result := 1;
          Continue;
        end;
        Mark := 't';
        Summary := '[tag update]';
        Reason := 'updating tag';
      end
      else
      begin
        var OldCommit: TOid;
        var NewCommit: TOid;
        var Short := Repo.Objects.Abbreviate(OldId);
        if Repo.Objects.TryPeel(OldId, TObjectKind.Commit, OldCommit) and
            Repo.Objects.TryPeel(Source.Id, TObjectKind.Commit, NewCommit) and
            IsAncestor(Repo.Objects, OldCommit, NewCommit) then
        begin
          Summary := Short + '..' + Repo.Objects.Abbreviate(Source.Id);
          Reason := 'fast-forward';
        end
        else if Options.Force or Forced[I] then
        begin
          Mark := '+';
          Summary := Short + '...' + Repo.Objects.Abbreviate(Source.Id);
          Extra := 'forced update';
          Reason := 'forced-update';
        end
        else
        begin
          Lines := Lines +
              [
                RefLine('!', '[rejected]', Name, ShortRefName(Target), 'non-fast-forward', Width)
              ];
          Result := 1;
          Continue;
        end;
      end;
      if not Options.DryRun then
        try
          Repo.Refs.UpdateFrom(Target, OldId, Source.Id, Options.Action + ': ' + Reason);
        except
          on EPit do
          begin
            // Another process may have fetched the same
            var Current: TOid;
            if not Repo.Refs.TryRead(Target, Current) or (Current <> Source.Id) then
              raise;
          end;
        end;
      Lines := Lines + [RefLine(Mark, Summary, Name, ShortRefName(Target), Extra, Width)];
    end;
  finally
    Repo.Refs.EndBatch;
  end;
  if (Length(Lines) > 0) and not Options.Quiet then
  begin
    Note('From ' + ShortFrom(Url));
    for var Line in Lines do
      Note(Line);
  end;

  if Options.DryRun then
    Exit;
  var Text := '';
  for var Entry in Fetched.ToArray do
  begin
    var Mark := 'not-for-merge';
    if Entry.ForMerge then
      Mark := '';
    Text := Text + Entry.Id.ToHex + #9 + Mark + #9 + RemoteWords(Entry.Name, ShortFrom(Url)) +
        NewLine;
  end;
  WriteText(Repo.GitPath('FETCH_HEAD'), Text);
end;

const
  FetchFlags = 'p|prune t|tags no-tags f|force q|quiet n v|verbose all dry-run ' +
      'recurse-submodules=? no-recurse-submodules j|jobs= ';

// Splits the arguments into the name of the remote and the refspecs
function FetchOptionsOf(
  const Repo: TRepo;
  const Args: TArgs;
  const Arguments: TArray<string>;
  const Action: string
): TFetchOptions;
begin
  Result := Default(TFetchOptions);
  Result.Remote := DefaultRemote(Repo);
  if Length(Args.All) > 0 then
  begin
    Result.Remote := Args.All[0];
    Result.Specs := Copy(Args.All, 1, Length(Args.All));
  end;
  Result.Force := Args.Has('force');
  Result.Prune := Args.Has('prune') or Repo.Config.GetBool('fetch.prune', False);
  Result.Quiet := Args.Has('quiet');
  Result.DryRun := Args.Has('dry-run');
  if Args.Has('tags') then
    Result.Tags := 'all';
  for var Text in Arguments do
    if (Text = '--no-tags') or (Text = '-n') then
      Result.Tags := 'none';
  Result.Action := (Action + ' ' + string.Join(' ', Arguments)).Trim;
end;

// What all references stand for
function TipsOf(const Repo: TRepo): TArray<TOid>;
begin
  Result := [];
  var Id: TOid;
  for var Item in Repo.Refs.List do
    if Repo.Objects.TryPeel(Item.Id, TObjectKind.Commit, Id) then
      Result := Result + [Id];
  if not Repo.HeadCommit.IsZero then
    Result := Result + [Repo.HeadCommit];
end;

function RunFetch(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, FetchFlags);
  var Repo := Context.Repo;
  var Known := TipsOf(Repo);
  if Args.Has('all') then
  begin
    Result := 0;
    for var Name in Repo.Config.Subsections('remote') do
    begin
      var Options := FetchOptionsOf(Repo, Args, Context.Arguments, 'fetch');
      Options.Remote := Name;
      Result := Result or DoFetch(Repo, Context.Directory, Options);
    end;
  end
  else
    Result := DoFetch(
      Repo,
      Context.Directory,
      FetchOptionsOf(Repo, Args, Context.Arguments, 'fetch')
    );
  if (Result = 0) and not Args.Has('dry-run') then
    Result := FetchSubmodules(
      Context,
      RecursionOption(Args),
      TipsOf(Repo),
      Known,
      Args.Has('quiet')
    );
end;

function RunPull(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    FetchFlags + 'r|rebase no-rebase ff ff-only no-ff no-edit e|edit'
  );
  var Repo := Context.Repo;
  Repo.NeedWorkTree;
  var Options := FetchOptionsOf(Repo, Args, Context.Arguments, 'pull');
  var Action := Options.Action;
  var Known := TipsOf(Repo);
  Result := DoFetch(Repo, Context.Directory, Options);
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
  var WantsRebase := Args.Has('rebase') or not Args.Has('no-rebase') and (Setting = 'true');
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
    Exit(UpdateSubmodules(RebaseForPull(Context, Target, Action)));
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
    Args.Has('quiet')
  );
  Result := UpdateSubmodules(Result);
end;

{ clone }

function NameFromUrl(const Url: string): string;
begin
  Result := Url;
  while Result.EndsWith('/') do
    Result := Result.Substring(0, Length(Result) - 1);
  if Result.EndsWith('/.git') then
    Result := Result.Substring(0, Length(Result) - 5);
  Result := NameOf(Result);
  if Result.EndsWith('.git') then
    Result := Result.Substring(0, Length(Result) - 4);
  if Result = '' then
    raise EPit.CreateFmt('could not guess a directory name from ''%s''', [Url]);
end;

function RunClone(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'q|quiet bare n|no-checkout b|branch= o|origin= no-local l|local tags v|verbose ' +
        'depth= no-single-branch mirror progress c|config= ref-format= ' +
        'recurse-submodules|recursive=? shallow-submodules no-shallow-submodules ' +
        'remote-submodules no-remote-submodules j|jobs='
  );
  if Args.Has('depth') or Args.Has('mirror') then
    raise EPit.CreateError('--depth and --mirror are not supported', 129);
  var Names := Args.All;
  if (Length(Names) = 0) or (Length(Names) > 2) then
    raise EPit.Create('You must specify a repository to clone.');
  var Url := Names[0];
  if not Url.Contains('://') then
    Url := AbsolutePath(Context.FullPath(Url));
  var IsBare := Args.Has('bare');
  var Target := '';
  if Length(Names) = 2 then
    Target := Names[1]
  else
  begin
    Target := NameFromUrl(Names[0]);
    if IsBare then
      Target := Target + '.git';
  end;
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
  if not Args.Has('quiet') then
    if IsBare then
      Note('Cloning into bare repository ''' + Shown + '''...')
    else
      Note('Cloning into ''' + Shown + '''...');
  var GitDir := Target;
  if not IsBare then
    GitDir := Target + '/.git';
  Result := 0;
  try
    var Global := TConfig.Create;
    Global.LoadAll('');
    var Remote := OpenRemote(Url, Context.Directory, Global);
    var Refs := Remote.ListRefs(False);
    var OriginName := Args.Get('origin', Global.Get('clone.defaultremotename', 'origin'));
    var HeadBranch := Remote.HeadTarget;
    var HeadId := TOid.Zero;
    for var Item in Refs do
      if Item.Name = 'HEAD' then
        HeadId := Item.Id;
    // An old server does not say which branch HEAD is: one with the same commit
    if (HeadBranch = '') and not HeadId.IsZero then
      for var Item in Refs do
        if Item.Name.StartsWith('refs/heads/') and (Item.Id = HeadId) and (HeadBranch = '') then
          HeadBranch := Item.Name;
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
    var ConfigPath := GitDir + '/config';
    for var Pattern in Args.GetAll('recursive') do
      SetConfigValue(ConfigPath, 'submodule.active', IfThen(Pattern = '', '.', Pattern), True);
    SetConfigValue(ConfigPath, 'remote.' + OriginName + '.url', Url);
    if not IsBare then
      SetConfigValue(
        ConfigPath,
        'remote.' + OriginName + '.fetch',
        '+refs/heads/*:refs/remotes/' + OriginName + '/*'
      );
    var NoTags := False;
    for var Text in Context.Arguments do
      NoTags := NoTags or (Text = '--no-tags');
    if NoTags then
      SetConfigValue(ConfigPath, 'remote.' + OriginName + '.tagOpt', '--no-tags');
    for var Text in Args.GetAll('config') do
      SetConfigValue(
        ConfigPath,
        Text.Substring(0, Text.IndexOf('=')),
        Text.Substring(Text.IndexOf('=') + 1)
      );
    Context.Directory := Target;
    Context.Reopen;
    var Repo := Context.Repo;

    var Wanted: TArray<TOid> := [];
    var Local := TVec<TRef>.Create;
    for var Item in Refs do
    begin
      var Ref := Default(TRef);
      Ref.Id := Item.Id;
      if Item.Name.StartsWith('refs/heads/') then
        if IsBare then
          Ref.Name := Item.Name
        else
          Ref.Name := 'refs/remotes/' + OriginName + '/' + ShortRefName(Item.Name)
      else if Item.Name.StartsWith('refs/tags/') and not NoTags then
        Ref.Name := Item.Name
      else if Item.Name <> 'HEAD' then
        Continue;
      Wanted := Wanted + [Item.Id];
      if Ref.Name <> '' then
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
      Exit;
    end;
    Download(Repo, Remote, Wanted);
    Repo.Refs.BeginBatch;
    try
      Repo.Refs.StorePacked(Local.ToArray);
      var Reason := 'clone: from ' + PublicUrl(Url);
      if IsBare then
      begin
        if not HeadBranch.StartsWith('refs/heads/') and not HeadId.IsZero then
          Repo.Refs.UpdateDirect('HEAD', Repo.Objects.Peel(HeadId, TObjectKind.Commit), '');
        Exit;
      end;
      var TrackedHead := 'refs/remotes/' + OriginName + '/HEAD';
      if Remote.HeadTarget.StartsWith('refs/heads/') then
      begin
        var Tracking := 'refs/remotes/' + OriginName + '/' + ShortRefName(Remote.HeadTarget);
        var Id: TOid;
        if Repo.Refs.TryRead(Tracking, Id) then
        begin
          Repo.Refs.SetSymbolic(TrackedHead, Tracking);
          Repo.Refs.LogOnly(TrackedHead, TOid.Zero, Id, Reason);
        end;
      end;
      if HeadId.IsZero then
      begin
        Note('warning: remote HEAD refers to nonexistent ref, unable to checkout.');
        Exit;
      end;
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
      TCheckout.Create(Repo, Index).Force(Repo.HeadTree);
      Index.Save;
      if Args.Has('recursive') then
      begin
        var Options: TArray<string> := [];
        if Args.Has('quiet') then
          Options := Options + ['--quiet'];
        if Args.Has('shallow-submodules') then
          Options := Options + ['--depth', '1'];
        if Args.Has('remote-submodules') then
          Options := Options + ['--remote', '--no-fetch'];
        Result := CloneSubmodules(Context, Options);
      end;
    end;
  except
    // Nothing is left of a clone that has failed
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

function RunPush(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'f|force d|delete u|set-upstream all branches tags n|dry-run q|quiet v|verbose ' +
        'force-with-lease=? progress recurse-submodules= no-recurse-submodules'
  );
  var Repo := Context.Repo;
  var Names := Args.All;
  var RemoteName := DefaultRemote(Repo);
  if Length(Names) > 0 then
  begin
    RemoteName := Names[0];
    Names := Copy(Names, 1, Length(Names));
  end;
  var Url := RemoteUrl(Repo, RemoteName, True);
  var Branch := Repo.Refs.HeadBranch;
  if (Length(Names) = 0) and not Args.Has('all') and not Args.Has('branches') and
      not Args.Has('tags') then
  begin
    if Args.Has('delete') then
      raise EPit.Create('--delete doesn''t make sense without any refs');
    if Branch = '' then
      raise EPit.Create(
        'You are not currently on a branch.'#10 +
            'To push the history leading to the current (detached HEAD)'#10 +
            'state now, use'#10#10'    git push ' + RemoteName + ' HEAD:<name-of-remote-branch>'#10
      );
    var Short := ShortRefName(Branch);
    var Merge := Repo.Config.Get('branch.' + Short + '.merge');
    var Default_ := Repo.Config.Get('push.default', 'simple');
    if Args.Has('set-upstream') or (Default_ = 'current') then
      Names := [Branch + ':' + Branch]
    else if (Merge = '') or (Repo.Config.Get('branch.' + Short + '.remote') <> RemoteName) then
      raise EPit.Create(
        'The current branch ' + Short + ' has no upstream branch.'#10 +
            'To push the current branch and set the remote as upstream, use'#10#10 +
            '    git push --set-upstream ' + RemoteName + ' ' + Short + NewLine
      )
    else if (Merge <> Branch) and (Default_ = 'simple') then
      raise EPit.Create(
        'The upstream branch of your current branch does not match'#10 +
            'the name of your current branch.'
      )
    else
      Names := [Branch + ':' + Merge];
  end;
  if Args.Has('all') or Args.Has('branches') then
    for var Item in Repo.Refs.List('refs/heads/') do
      Names := Names + [Item.Name + ':' + Item.Name];
  if Args.Has('tags') then
    for var Item in Repo.Refs.List('refs/tags/') do
      Names := Names + [Item.Name + ':' + Item.Name];

  var Remote := OpenRemote(Url, Context.Directory, Repo.Config);
  var Refs := Remote.ListRefs(True);
  var Updates: TArray<TRefUpdate> := [];
  var Lines: TArray<string> := [];
  var Shown: TArray<string> := [];
  var Marks: TArray<string> := [];
  var Upstreams: TArray<string> := [];
  Result := 0;
  var Rejected := False;
  for var Text in Names do
  begin
    var Spec := ParseRefSpec(Text);
    if Args.Has('delete') then
    begin
      Spec.Target := Spec.Source;
      Spec.Source := '';
      Spec.HasTarget := True;
    end;
    var Item := Default(TRefUpdate);
    var SourceName := '';
    if Spec.Source <> '' then
    begin
      SourceName := FullRefName(Repo, Spec.Source);
      if not TryResolve(Repo, Spec.Source, Item.NewId) then
      begin
        Note('error: src refspec ' + Spec.Source + ' does not match any');
        raise EPit.CreateError('failed to push some refs to ''' + PublicUrl(Url) + '''');
      end;
    end;
    var Target := Spec.Target;
    if not Spec.HasTarget then
    begin
      Target := Repo.Refs.FinalName(SourceName);
      if not Target.StartsWith('refs/') then
        raise EPit.CreateFmt(
          'The destination refspec neither matches an existing ref nor begins with refs/: %s',
          [Spec.Source]
        );
    end;
    var Found: TRemoteRef;
    if FindRemoteRef(Refs, Target, Found) then
    begin
      Target := Found.Name;
      Item.OldId := Found.Id;
    end
    else if Spec.Source = '' then
    begin
      Note('error: unable to delete ''' + Target + ''': remote ref does not exist');
      Rejected := True;
      Continue;
    end
    else if not Target.StartsWith('refs/') then
      if SourceName.StartsWith('refs/tags/') then
        Target := 'refs/tags/' + Target
      else if (SourceName <> '') and
          (Repo.Refs.FinalName(SourceName).StartsWith('refs/heads/')) then
        Target := 'refs/heads/' + Target
      else
        raise EPit.CreateError(
          'The destination you provided is not a full refname (i.e.,'#10 +
              'starting with "refs/").'#10'error: failed to push some refs to ''' +
              PublicUrl(Url) + ''''
        );
    Item.Name := Target;
    var SourceText := ShortRefName(Spec.Source);
    var TargetText := ShortRefName(Target);
    if Args.Has('set-upstream') and (Spec.Source <> '') and
        SourceName.StartsWith('refs/') or (Args.Has('set-upstream') and (SourceName = 'HEAD')) then
      Upstreams := Upstreams + [Repo.Refs.FinalName(SourceName) + ':' + Target];
    if Item.OldId = Item.NewId then
      Continue;
    var Mark := '';
    if Spec.Source = '' then
      Mark := ' - ' + '[deleted]'.PadRight(17) + ' ' + TargetText
    else if Item.OldId.IsZero then
    begin
      var Kind := '[new branch]';
      if Target.StartsWith('refs/tags/') then
        Kind := '[new tag]'
      else if not Target.StartsWith('refs/heads/') then
        Kind := '[new reference]';
      Mark := ' * ' + Kind.PadRight(17) + ' ' + SourceText + ' -> ' + TargetText;
    end
    else
    begin
      var OldCommit: TOid;
      var NewCommit: TOid;
      var IsKnown := Repo.Objects.TryPeel(Item.OldId, TObjectKind.Commit, OldCommit);
      var IsForward := IsKnown and
          Repo.Objects.TryPeel(Item.NewId, TObjectKind.Commit, NewCommit) and
          IsAncestor(Repo.Objects, OldCommit, NewCommit) and not Target.StartsWith('refs/tags/');
      var Short := Repo.Objects.Abbreviate(Item.OldId);
      if IsForward then
        Mark := '   ' + Short + '..' + Repo.Objects.Abbreviate(Item.NewId) + '  ' + SourceText +
            ' -> ' + TargetText
      else
      begin
        var CanForce := Args.Has('force') or Spec.Force;
        if Args.Has('force-with-lease') then
        begin
          // Only when the other side is as the tracking reference says
          var Tracked := TOid.Zero;
          for var Other in Repo.Config.GetAll('remote.' + RemoteName + '.fetch') do
          begin
            var Name := ParseRefSpec(Other).Map(Target);
            if Name <> '' then
              Repo.Refs.TryRead(Name, Tracked);
          end;
          CanForce := Tracked = Item.OldId;
        end;
        if not CanForce then
        begin
          var Why := 'fetch first';
          if Target.StartsWith('refs/tags/') then
            Why := 'already exists'
          else if Args.Has('force-with-lease') then
            Why := 'stale info'
          else if IsKnown then
            Why := 'non-fast-forward';
          Lines := Lines +
              [
                ' ! ' + '[rejected]'.PadRight(17) + ' ' + SourceText + ' -> ' + TargetText + ' (' +
                    Why + ')'
              ];
          Rejected := True;
          Continue;
        end;
        Mark := ' + ' + Short + '...' + Repo.Objects.Abbreviate(Item.NewId) + ' ' + SourceText +
            ' -> ' + TargetText + ' (forced update)';
      end;
    end;
    Updates := Updates + [Item];
    Marks := Marks + [Mark];
    Shown := Shown + [SourceText + ' -> ' + TargetText];
  end;

  var Recursion := RecursionOption(Args);
  if Recursion = '' then
    Recursion := Repo.Config.Get(
      'push.recursesubmodules',
      IfThen(Repo.Config.GetBool('submodule.recurse', False), 'on-demand', 'no')
    );
  if (Length(Updates) > 0) and not Args.Has('dry-run') then
  begin
    var Tips: TArray<TOid> := [];
    for var Item in Updates do
      if not Item.NewId.IsZero then
        Tips := Tips + [Item.NewId];
    var Theirs: TArray<TOid> := [];
    for var Item in Refs do
    begin
      var Id: TOid;
      if Repo.Objects.TryPeel(Item.Id, TObjectKind.Commit, Id) then
        Theirs := Theirs + [Id];
    end;
    var Commits: TArray<TOid> := [];
    for var Tip in Tips do
    begin
      var Id: TOid;
      if Repo.Objects.TryPeel(Tip, TObjectKind.Commit, Id) then
        Commits := Commits + [Id];
    end;
    PushSubmodules(Context, Recursion, Commits, Theirs, RemoteName, Args.Has('quiet'));
    if Recursion = 'only' then
      Exit;
    var Pack: TBytes := [];
    if Length(Tips) > 0 then
    begin
      var Hidden: TArray<TOid> := [];
      for var Item in Refs do
        if Repo.Objects.Exists(Item.Id) then
          Hidden := Hidden + [Item.Id];
      Pack := WritePack(
        Repo.Objects,
        CollectObjects(Repo.Objects, Tips, Hidden),
        TPackSettings.Default
      ).Pack;
    end;
    Remote.Push(Updates, Pack);
  end;
  for var I := 0 to High(Updates) do
  begin
    if Updates[I].Failure <> '' then
    begin
      Lines := Lines +
          [
            ' ! ' + '[remote rejected]'.PadRight(17) + ' ' + Shown[I] + ' (' + Updates[I].Failure +
                ')'
          ];
      Rejected := True;
      Continue;
    end;
    Lines := Lines + [Marks[I]];
    if Args.Has('dry-run') then
      Continue;
    for var Text in Repo.Config.GetAll('remote.' + RemoteName + '.fetch') do
    begin
      var Tracking := ParseRefSpec(Text).Map(Updates[I].Name);
      if Tracking = '' then
        Continue;
      if not Updates[I].NewId.IsZero then
        Repo.Refs.Update(Tracking, Updates[I].NewId, 'update by push')
      else if Repo.Refs.Exists(Tracking) then
        Repo.Refs.Delete(Tracking);
    end;
  end;
  if not Args.Has('quiet') or Rejected then
    if Length(Lines) > 0 then
    begin
      Note('To ' + PublicUrl(Url));
      for var Line in Lines do
        Note(Line);
    end
    else if not Rejected then
      Note('Everything up-to-date');
  if not Args.Has('dry-run') then
    for var Pair in Upstreams do
    begin
      var Parts := Pair.Split([':']);
      if not Parts[0].StartsWith('refs/heads/') then
        Continue;
      var Name := ShortRefName(Parts[0]);
      SetConfigValue(Repo.GitPath('config'), 'branch.' + Name + '.remote', RemoteName);
      SetConfigValue(Repo.GitPath('config'), 'branch.' + Name + '.merge', Parts[1]);
      if not Args.Has('quiet') then
        EmitLine(
          'branch ''' + Name + ''' set up to track ''' + RemoteName + '/' + ShortRefName(Parts[1]) +
              '''.'
        );
    end;
  if Rejected then
  begin
    Note('error: failed to push some refs to ''' + PublicUrl(Url) + '''');
    Result := 1;
  end;
end;

{ remote, ls-remote }

function RunRemote(const Context: TContext): Integer;
begin
  var Arguments := Context.Arguments;
  var Repo := Context.Repo;
  var Path := Repo.GitPath('config');
  Result := 0;
  var Verb := '';
  if (Length(Arguments) > 0) and not Arguments[0].StartsWith('-') then
  begin
    Verb := Arguments[0];
    Arguments := Copy(Arguments, 1, Length(Arguments));
  end;
  var Args := TArgs.Create(Arguments, 'v|verbose push all');
  var Names := Args.All;
  var Need: TProc<Integer> :=
      procedure(Count: Integer)
      begin
        if Length(Names) <> Count then
          raise EPit.CreateError('usage: pit remote ' + Verb + ' <arguments>', 129);
        if (Verb <> 'add') and (Length(Repo.Config.GetAll('remote.' + Names[0] + '.url')) = 0) then
          raise EPit.CreateError('No such remote ''' + Names[0] + '''', 2);
      end;
  case Verb of
    '':
    begin
      var Sorted := Repo.Config.Subsections('remote');
      TArray.Sort<string>(Sorted);
      for var Name in Sorted do
        if Args.Has('verbose') then
        begin
          EmitLine(Name + #9 + RemoteUrl(Repo, Name, False) + ' (fetch)');
          EmitLine(Name + #9 + RemoteUrl(Repo, Name, True) + ' (push)');
        end
        else
          EmitLine(Name);
    end;
    'add':
    begin
      Need(2);
      if not IsValidRefName('refs/remotes/' + Names[0] + '/x') then
        raise EPit.CreateFmt('''%s'' is not a valid remote name', [Names[0]]);
      if Length(Repo.Config.GetAll('remote.' + Names[0] + '.url')) > 0 then
        raise EPit.CreateError('remote ' + Names[0] + ' already exists.', 3);
      SetConfigValue(Path, 'remote.' + Names[0] + '.url', Names[1]);
      SetConfigValue(
        Path,
        'remote.' + Names[0] + '.fetch',
        '+refs/heads/*:refs/remotes/' + Names[0] + '/*'
      );
    end;
    'remove', 'rm':
    begin
      Need(1);
      RemoveConfigSection(Path, 'remote.' + Names[0]);
      for var Branch in Repo.Config.Subsections('branch') do
        if Repo.Config.Get('branch.' + Branch + '.remote') = Names[0] then
        begin
          UnsetConfigValue(Path, 'branch.' + Branch + '.remote');
          UnsetConfigValue(Path, 'branch.' + Branch + '.merge');
        end;
      for var Item in Repo.Refs.List('refs/remotes/' + Names[0] + '/') do
        Repo.Refs.Delete(Item.Name);
    end;
    'get-url':
    begin
      Need(1);
      EmitLine(RemoteUrl(Repo, Names[0], Args.Has('push')));
    end;
    'set-url':
    begin
      Need(2);
      if Args.Has('push') then
        SetConfigValue(Path, 'remote.' + Names[0] + '.pushurl', Names[1])
      else
        SetConfigValue(Path, 'remote.' + Names[0] + '.url', Names[1]);
    end;
  else
    raise EPit.CreateError('unknown subcommand: `' + Verb + '''', 129);
  end;
end;

function RunLsRemote(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'h|heads|branches t|tags refs q|quiet symref exit-code'
  );
  var Url := '';
  var Config := TConfig.Create;
  var Names := Args.All;
  if (Length(Names) > 0) and (Names[0].Contains('/') or Names[0].Contains(':')) then
  begin
    Url := Names[0];
    Config.LoadAll('');
  end
  else
  begin
    Config := Context.Repo.Config;
    var Name := DefaultRemote(Context.Repo);
    if Length(Names) > 0 then
      Name := Names[0];
    Url := RemoteUrl(Context.Repo, Name, False);
    if (Length(Names) = 0) and not Args.Has('quiet') then
      Note('From ' + PublicUrl(Url));
  end;
  Result := 0;
  var Shown := 0;
  for var Item in OpenRemote(Url, Context.Directory, Config).ListRefs(False) do
  begin
    var IsHead := Item.Name.StartsWith('refs/heads/');
    var IsTag := Item.Name.StartsWith('refs/tags/');
    if (Args.Has('branches') or Args.Has('tags')) and not (Args.Has('branches') and IsHead) and
        not (Args.Has('tags') and IsTag) or Args.Has('refs') and (Item.Name = 'HEAD') then
      Continue;
    var Wanted := Length(Names) < 2;
    for var Pattern in Copy(Names, 1, Length(Names)) do
      Wanted := Wanted or WildMatch('*/' + Pattern, '/' + Item.Name, False);
    if not Wanted then
      Continue;
    Inc(Shown);
    if Args.Has('symref') and (Item.Target <> '') then
      EmitLine('ref: ' + Item.Target + #9 + Item.Name);
    EmitLine(Item.Id.ToHex + #9 + Item.Name);
    if not Item.Peeled.IsZero and not Args.Has('refs') then
      EmitLine(Item.Peeled.ToHex + #9 + Item.Name + '^{}');
  end;
  if Args.Has('exit-code') and (Shown = 0) then
    Result := 2;
end;

procedure RegisterRemotes;
begin
  RegisterCommand('clone', 'Copy another repository', RunClone);
  RegisterCommand('fetch', 'Get objects and references of another repository', RunFetch);
  RegisterCommand('pull', 'Fetch, and join the result to the current branch', RunPull);
  RegisterCommand('push', 'Send objects and references to another repository', RunPush);
  RegisterCommand('remote', 'List and change the known repositories', RunRemote);
  RegisterCommand('ls-remote', 'List the references of another repository', RunLsRemote);
end;

end.
