unit Pit.Branches;

// The commands for branches, tags, the log of references, and for switching between commits.

interface

uses
  Pit.Oid,
  Pit.Repo;

procedure RegisterBranches;

// Moves HEAD, the index and the files to a commit. Branch is a full name, or empty to detach
// HEAD. Given is what the log says the target was.
type
  TCheckoutKind = (Nothing, Files, Branch);

var
  // What the command has done, for post-checkout
  CheckedOut: TCheckoutKind;

procedure SwitchTo(const Repo: TRepo; const Id: TOid; const Branch, Given: string; Force: Boolean);
// `branch 'x' set up to track 'origin/x'.`
procedure SetUpstream(const Repo: TRepo; const Branch, Upstream: string; Quiet: Boolean);
// Makes or, with Force, moves a branch and says so in its log. Track is yes, no or empty for what
// the settings say
procedure CreateBranch(
  const Repo: TRepo;
  const Name, Start: string;
  Force, Quiet: Boolean;
  const Track: string
);
// The one remote-tracking reference with the name of a branch, or an empty string
function GuessRemote(const Repo: TRepo; const Name: string): string;
// The remote and the branch there that a remote-tracking reference stands for
function FindRemoteOf(
  const Repo: TRepo;
  const Tracking: string;
  out Remote, Merge: string
): Boolean;

implementation

uses
  Pit.Attributes,
  Pit.Base,
  Pit.Changes,
  Pit.Checkout,
  Pit.Color,
  Pit.Command,
  Pit.Committing,
  Pit.Config,
  Pit.DiffOptions,
  Pit.Files,
  Pit.Format,
  Pit.History,
  Pit.Hooks,
  Pit.Index,
  Pit.Interactive,
  Pit.Log,
  Pit.Objects,
  Pit.Output,
  Pit.Pack,
  Pit.Pager,
  Pit.PathSpec,
  Pit.RefList,
  Pit.RefLogs,
  Pit.Refs,
  Pit.Revisions,
  Pit.Signing,
  Pit.Status,
  Pit.SubmoduleCommands,
  Pit.Trailers,
  Pit.Wild,
  Pit.WorkTree,
  Pit.Worktrees,
  System.Generics.Collections,
  System.Math,
  System.SysUtils;

{ Switching }

var
  // Whether the submodules go to the commits of the new tree too
  Recursing: Boolean;

procedure ShowLocalChanges(const Repo: TRepo; const Index: TIndex; const Tree: TWorkTree);
begin
  // The submodules are only moved after this
  if Recursing then
    Tree.IgnoreInSubmodules := 'all';
  // One line for each path that differs from the new commit
  var Lines := TDictionary<string, Char>.Create;
  // The modes in the commit
  var Modes := TDictionary<string, Integer>.Create;
  try
    for var Change in DiffTreeIndex(Repo.Objects, Repo.HeadTree, Index) do
    begin
      Lines.AddOrSetValue(Change.Path, Change.Status);
      Modes.AddOrSetValue(Change.Path, Change.OldMode);
    end;
    for var Change in Tree.Changes(Index, nil, False) do
      if (Change.Status = 'D') and Lines.ContainsKey(Change.Path) and
          (Lines[Change.Path] = 'A') then
        // Neither in the commit nor in the work tree
        Lines.Remove(Change.Path)
      else if (Change.Status = 'D') and Index.IsAnnounced(Change.Path) then
        Continue
      else if not Lines.ContainsKey(Change.Path) or (Change.Status = 'D') then
        Lines.AddOrSetValue(Change.Path, Change.Status)
      else if Modes[Change.Path] <> 0 then
        Lines[Change.Path] := StatusOf(Modes[Change.Path], Change.NewMode);
    var Paths := Lines.Keys.ToArray;
    TArray.Sort<string>(Paths);
    for var Path in Paths do
      EmitLine(Lines[Path] + #9 + QuotePath(Path));
  finally
    Lines.Free;
    Modes.Free;
  end;
end;

function HeadName(const Repo: TRepo): string;
begin
  Result := Repo.Refs.HeadBranch;
  if Result <> '' then
    Result := ShortRefName(Result)
  else
    Result := Repo.HeadCommit.ToHex;
end;

procedure CheckNoConflicts(const Index: TIndex);
begin
  if not Index.HasConflicts then
    Exit;
  for var Path in Index.UnmergedPaths do
    EmitLine(Path + ': needs merge');
  raise EPit.CreateError('you need to resolve your current index first');
end;

var
  // Only `switch --discard-changes` does not write over untracked files, --force does
  KeepsUntracked: Boolean;

procedure Discard(const Checkout: TCheckout; const NewTree: TOid);
begin
  if KeepsUntracked then
    Checkout.GoBack(NewTree, TCheckoutReason.ByReset)
  else
    Checkout.Force(NewTree);
end;

procedure SwitchTo(const Repo: TRepo; const Id: TOid; const Branch, Given: string; Force: Boolean);
begin
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
  if not Force then
    CheckNoConflicts(Index);
  var OldName := HeadName(Repo);
  var OldId := Repo.HeadCommit;
  var NewTree := Repo.Objects.ReadCommit(Id).Tree;
  if Recursing then
    PrepareSubmodules(Repo, NewTree, Force);
  var Checkout := TCheckout.Create(Repo, Index);
  Checkout.Describe(Branch, Id);
  if Force then
    Discard(Checkout, NewTree)
  else
    Checkout.Move(Repo.HeadTree, NewTree);
  Index.Save;
  if Branch <> '' then
  begin
    Repo.Refs.SetSymbolic('HEAD', Branch);
    Repo.Refs.LogOnly('HEAD', OldId, Id, 'checkout: moving from ' + OldName + ' to ' + Given);
  end
  else if (Repo.Refs.HeadBranch <> '') or (Id <> OldId) then
    Repo.Refs.UpdateDirect('HEAD', Id, 'checkout: moving from ' + OldName + ' to ' + Given);
  if Force or (CurrentOperation(Repo) <> TOperation.Rebasing) then
    ClearOperation(Repo);
  CheckedOut := TCheckoutKind.Branch;
end;

function FindRemoteOf(
  const Repo: TRepo;
  const Tracking: string;
  out Remote, Merge: string
): Boolean;
begin
  Remote := '';
  Merge := '';
  for var Name in Repo.Config.Subsections('remote') do
    for var Spec in Repo.Config.GetAll('remote.' + Name + '.fetch') do
    begin
      var Text := Spec;
      if Text.StartsWith('+') then
        Text := Text.Substring(1);
      var Parts := Text.Split([':']);
      if (Length(Parts) <> 2) or not Parts[0].EndsWith('*') or not Parts[1].EndsWith('*') then
        Continue;
      var Local := Parts[1].Substring(0, Length(Parts[1]) - 1);
      if Tracking.StartsWith(Local) then
      begin
        Remote := Name;
        Merge := Parts[0].Substring(0, Length(Parts[0]) - 1) + Tracking.Substring(Length(Local));
        Exit(True);
      end;
    end;
  Result := False;
end;

procedure SetUpstream(const Repo: TRepo; const Branch, Upstream: string; Quiet: Boolean);
begin
  var Remote: string;
  var Merge: string;
  if Upstream.StartsWith('refs/heads/') then
  begin
    Remote := '.';
    Merge := Upstream;
  end
  else if not FindRemoteOf(Repo, Upstream, Remote, Merge) then
    raise EPit.Create('cannot set up tracking information; starting point is not a branch');
  SetConfigValue(Repo.GitPath('config'), 'branch.' + Branch + '.remote', Remote);
  SetConfigValue(Repo.GitPath('config'), 'branch.' + Branch + '.merge', Merge);
  if not Quiet then
    EmitLine('branch ''' + Branch + ''' set up to track ''' + ShortRefName(Upstream) + '''.');
end;

procedure CreateBranch(
  const Repo: TRepo;
  const Name, Start: string;
  Force, Quiet: Boolean;
  const Track: string
);
begin
  var Full := 'refs/heads/' + Name;
  if not IsValidRefName(Full) or Name.StartsWith('-') or (Name = 'HEAD') then
    raise EPit.CreateFmt('''%s'' is not a valid branch name', [Name]);
  var Exists := Repo.Refs.Exists(Full);
  if Exists and not Force then
    raise EPit.CreateFmt('a branch named ''%s'' already exists', [Name]);
  var Id: TOid;
  if not TryResolveCommit(Repo, Start, Id) then
  begin
    if (Start = 'HEAD') and Repo.HeadCommit.IsZero then
      raise EPit.CreateFmt('not a valid object name: ''%s''', [ShortRefName(Repo.Refs.HeadBranch)]);
    raise EPit.CreateFmt('not a valid object name: ''%s''', [Start]);
  end;
  if Exists then
    Repo.Refs.Update(Full, Id, 'branch: Reset to ' + Start)
  else
    Repo.Refs.UpdateFrom(Full, TOid.Zero, Id, 'branch: Created from ' + Start);
  var Source := FullRefName(Repo, Start);
  var Wanted := Repo.Config.Get('branch.autosetupmerge', 'true');
  if Track = 'no' then
    Exit;
  if (Track = 'yes') and (Source <> '') then
    SetUpstream(Repo, Name, Repo.Refs.FinalName(Source), Quiet)
  else if (Wanted <> 'false') and Source.StartsWith('refs/remotes/') then
  begin
    var Remote: string;
    var Merge: string;
    if FindRemoteOf(Repo, Source, Remote, Merge) then
      SetUpstream(Repo, Name, Source, Quiet);
  end;
end;

// Switches to a new branch, also before the first commit
procedure SwitchToNew(
  const Repo: TRepo;
  const Name, Given: string;
  ForceCreate, Force, Quiet: Boolean;
  const Track: string;
  IgnoreOthers: Boolean = False
);
begin
  var Full := 'refs/heads/' + Name;
  if ForceCreate and not IgnoreOthers and IsValidRefName(Full) then
    CheckUnused(Repo, Full);
  // Empty for the current commit
  var Start := Given;
  if Start = '' then
    Start := 'HEAD';
  if Repo.HeadCommit.IsZero and (Given = '') then
  begin
    if not IsValidRefName(Full) then
      raise EPit.CreateFmt('''%s'' is not a valid branch name', [Name]);
    Repo.Refs.SetSymbolic('HEAD', Full);
  end
  else
  begin
    var Exists := Repo.Refs.Exists(Full);
    if Exists and not ForceCreate then
      raise EPit.CreateFmt('a branch named ''%s'' already exists', [Name]);
    var Id: TOid;
    if not TryResolveCommit(Repo, Start, Id) then
      raise EPit.CreateFmt(
        '''%s'' is not a commit and a branch ''%s'' cannot be created from it',
        [Start, Name]
      );
    if not IsValidRefName(Full) or Name.StartsWith('-') then
      raise EPit.CreateFmt('''%s'' is not a valid branch name', [Name]);
    // The files first: nothing is made when they cannot be changed
    // Without a starting point the files and their conflicts stay as they are
    var Moves := (Given <> '') or Force;
    var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, Moves);
    if Moves then
      CheckNoConflicts(Index);
    var Checkout := TCheckout.Create(Repo, Index);
    Checkout.Describe(Full, Id);
    var NewTree := Repo.Objects.ReadCommit(Id).Tree;
    if Recursing and Moves then
      PrepareSubmodules(Repo, NewTree, Force);
    if Force then
      Discard(Checkout, NewTree)
    else if Moves then
      Checkout.Move(Repo.HeadTree, NewTree);
    if Moves then
      Index.Save;
    var OldName := HeadName(Repo);
    CreateBranch(Repo, Name, Start, ForceCreate, Quiet, Track);
    // After a reset of the current branch this is the new commit
    var OldId := Repo.HeadCommit;
    Repo.Refs.SetSymbolic('HEAD', Full);
    Repo.Refs.LogOnly('HEAD', OldId, Id, 'checkout: moving from ' + OldName + ' to ' + Name);
    ClearOperation(Repo);
    if not Quiet and not Force and (Given <> '') then
      ShowLocalChanges(Repo, Index, Checkout.Tree);
  end;
  CheckedOut := TCheckoutKind.Branch;
  if not Quiet then
    Note('Switched to a new branch ''' + Name + '''');
end;

procedure SwitchToExisting(
  const Repo: TRepo;
  const Given: string;
  Detach, Force, Quiet: Boolean;
  IgnoreOthers: Boolean = False
);
begin
  // Without a name the files stay as they are, and nothing is said about them
  var Name := Given;
  if Name = '' then
    Name := 'HEAD';
  if (Name = '-') or Name.StartsWith('@{-') then
  begin
    var Number := 1;
    if Name <> '-' then
      Number := -StrToInt(Name.Substring(2, Length(Name) - 3));
    Name := PreviousBranch(Repo, Number);
    if Name = '' then
      raise EPit.CreateFmt('invalid reference: %s', [Given]);
  end;
  var OldBranch := Repo.Refs.HeadBranch;
  var OldId := Repo.HeadCommit;
  var Full := 'refs/heads/' + Name;
  if Detach or not IsValidRefName(Full) or not Repo.Refs.Exists(Full) then
    Full := '';
  var Id: TOid;
  if not TryResolveCommit(Repo, Name, Id) then
    raise EPit.CreateFmt('invalid reference: %s', [Given]);
  if Full <> '' then
  begin
    Repo.Refs.TryRead(Full, Id);
    if (Full <> OldBranch) and not IgnoreOthers then
      CheckUnused(Repo, Full);
  end;
  SwitchTo(Repo, Id, Full, Name, Force);
  if Quiet then
    Exit;
  if not Force and (Given <> '') then
  begin
    var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
    ShowLocalChanges(Repo, Index, TWorkTree.Create(Repo));
  end;
  if (OldBranch = '') and (OldId <> Id) and not OldId.IsZero then
    Note(
      'Previous HEAD position was ' + Repo.Objects.Abbreviate(OldId) + ' ' +
          Repo.Objects.ReadCommit(OldId).Subject
    );
  if (Full = '') and (OldBranch <> '') and not Detach and
      Repo.Config.GetBool('advice.detachedhead', True) then
    Note(
      'Note: switching to ''' + Name + '''.'#10#10 +
          'You are in ''detached HEAD'' state. You can look around, make experimental'#10 +
          'changes and commit them, and you can discard any commits you make in this'#10 +
          'state without impacting any branches by switching back to a branch.'#10#10 +
          'If you want to create a new branch to retain commits you create, you may'#10 +
          'do so (now or later) by using -c with the switch command. Example:'#10#10 +
          '  git switch -c <new-branch-name>'#10#10 +
          'Or undo this operation with:'#10#10 +
          '  git switch -'#10#10 +
          'Turn off this advice by setting config variable advice.detachedHead to false'#10
    );
  if Full = '' then
    Note(
      'HEAD is now at ' + Repo.Objects.Abbreviate(Id) + ' ' + Repo.Objects.ReadCommit(Id).Subject
    )
  else
  begin
    if OldBranch = Full then
      Note('Already on ''' + Name + '''')
    else
      Note('Switched to branch ''' + Name + '''');
    Emit(TrackingText(Repo, Name));
  end;
end;

function GuessRemote(const Repo: TRepo; const Name: string): string;
begin
  Result := '';
  if not IsValidRefName('refs/heads/' + Name) then
    Exit;
  for var Remote in Repo.Config.Subsections('remote') do
    if Repo.Refs.Exists('refs/remotes/' + Remote + '/' + Name) then
    begin
      if Result <> '' then
        Exit('');
      Result := Remote + '/' + Name;
    end;
end;

// Start is the commit whose files are checked out, or an empty string for HEAD
procedure SwitchOrphan(
  const Repo: TRepo;
  const Name, Start: string;
  KeepFiles, Force: Boolean
);
begin
  if Repo.Refs.Exists('refs/heads/' + Name) then
    raise EPit.CreateFmt('a branch named ''%s'' already exists', [Name]);
  var NewTree := EmptyTree;
  if KeepFiles then
    NewTree := Repo.HeadTree;
  if Start <> '' then
    NewTree := Repo.Objects.ReadCommit(ResolveCommit(Repo, Start)).Tree;
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
  if Force then
    TCheckout.Create(Repo, Index).Force(NewTree)
  else
  begin
    CheckNoConflicts(Index);
    TCheckout.Create(Repo, Index).Move(Repo.HeadTree, NewTree);
  end;
  Index.Save;
  Repo.Refs.SetSymbolic('HEAD', 'refs/heads/' + Name);
  ClearOperation(Repo);
  Note('Switched to a new branch ''' + Name + '''');
end;

function TrackOption(const Args: TArgs): string;
begin
  Result := '';
  if Args.Has('track') then
    Result := 'yes'
  else if Args.Has('no-track') then
    Result := 'no';
end;

function NoBranch(const Repo: TRepo; const Name: string): EPit;
begin
  var Full := FullRefName(Repo, Name);
  var Kind := 'commit ';
  var Shown := Name;
  if Full = 'HEAD' then
  begin
    Kind := '';
    if Repo.Refs.HeadBranch <> '' then
      Shown := Repo.Refs.HeadBranch;
  end
  else if Full.StartsWith('refs/tags/') then
    Kind := 'tag '
  else if Full.StartsWith('refs/remotes/') then
    Kind := 'remote branch ';
  Result := EPit.CreateFmt(
    'a branch is expected, got %s''%s'''#10 +
        'hint: If you want to detach HEAD at the commit, try again with the --detach option.',
    [Kind, Shown]
  );
end;

function DoSwitch(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'c|create= C|force-create= d|detach f|force discard-changes q|quiet t|track no-track ' +
        'orphan= guess no-guess ignore-other-worktrees ' +
        'recurse-submodules=? no-recurse-submodules'
  );
  var Repo := Context.Repo;
  Repo.NeedWorkTree;
  var Names := Args.All;
  var Force := Args.Has('discard-changes') or Args.Has('force');
  KeepsUntracked := not Args.Has('force');
  Recursing := WantsRecursion(Repo, RecursionOption(Args));
  var Command := '';
  case CurrentOperation(Repo) of
    TOperation.Merging: Command := 'merge';
    TOperation.CherryPicking: Command := 'cherry-pick';
    TOperation.Reverting: Command := 'revert';
    TOperation.Rebasing: Command := 'rebase';
  end;
  if Command <> '' then
    raise EPit.CreateFmt(
      'cannot switch branch while %sing'#10'Consider "git %s --quit" or "git worktree add".',
      [Command.TrimRight(['e']), Command]
    );
  var Quiet := Args.Has('quiet');
  if Args.Has('orphan') then
  begin
    if Length(Names) > 0 then
      raise EPit.Create('''--orphan'' cannot take <start-point>');
    SwitchOrphan(Repo, Args.Get('orphan'), '', False, Force);
    Exit(0);
  end;
  if Args.Has('create') or Args.Has('force-create') then
  begin
    var Start := '';
    if Length(Names) > 0 then
      Start := Names[0];
    SwitchToNew(
      Repo,
      Args.Get('create', Args.Get('force-create')),
      Start,
      Args.Has('force-create'),
      Force,
      Quiet,
      TrackOption(Args),
      Args.Has('ignore-other-worktrees')
    );
    Exit(0);
  end;
  if Length(Names) = 0 then
  begin
    if not Args.Has('detach') then
      raise EPit.Create('missing branch or commit argument');
    SwitchToExisting(Repo, '', True, Force, Quiet);
    Exit(0);
  end;
  if Length(Names) > 1 then
    raise EPit.Create('only one reference expected');
  if (Names[0] = '-') or Names[0].StartsWith('@{-') then
  begin
    var Number := 1;
    if (Names[0] <> '-') and not TryStrToInt(Names[0].Substring(3).TrimRight(['}']), Number) then
      Number := 1;
    var Previous := PreviousBranch(Repo, Number);
    if (Previous <> '') and not Args.Has('detach') and
        not Repo.Refs.Exists('refs/heads/' + Previous) then
      Names := [Previous];
  end;
  var IsBranch := (Names[0] = '-') or Names[0].StartsWith('@{-') or
      IsValidRefName('refs/heads/' + Names[0]) and Repo.Refs.Exists('refs/heads/' + Names[0]);
  if not Args.Has('detach') and not IsBranch then
  begin
    var Guess := GuessRemote(Repo, Names[0]);
    if (Guess <> '') and not Args.Has('no-guess') then
    begin
      SwitchToNew(Repo, Names[0], 'refs/remotes/' + Guess, False, Force, Quiet, 'yes');
      Exit(0);
    end;
    var Id: TOid;
    if TryResolveCommit(Repo, Names[0], Id) then
      raise NoBranch(Repo, Names[0]);
    raise EPit.CreateFmt('invalid reference: %s', [Names[0]]);
  end;
  SwitchToExisting(
    Repo,
    Names[0],
    Args.Has('detach'),
    Force,
    Quiet,
    Args.Has('ignore-other-worktrees')
  );
  Result := 0;
end;

{ Restoring files }

type
  TRestoreOptions = record
    // Zero for the index
    Tree: TOid;
    Staged: Boolean;
    Files: Boolean;
    // Also delete tracked files that are not in the source
    Exact: Boolean;
    // 2 for ours and 3 for theirs of a conflict
    Stage: Integer;
    IgnoreUnmerged: Boolean;
    // --recurse-submodules
    MovesModules: Boolean;
  end;

// Returns the number of files
function RestorePaths(
  const Repo: TRepo;
  const Paths: TArray<string>;
  const Options: TRestoreOptions
): Integer;
begin
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
  var Tree := TWorkTree.Create(Repo);
  var Spec := TPathSpec.Create(Repo, Paths);
  var Wanted := TVec<TIndexEntry>.Create;
  var Names := THashSet<string>.Create;
  // The paths of conflicts that cannot be restored
  var Blocked: TArray<string> := [];
  Result := 0;
  try
    if Options.Tree.IsZero then
    begin
      for var Entry in Index.Entries do
      begin
        // One that is not in the work tree on purpose is not looked at
        if Entry.SkipWorktree or not Spec.Matches(Entry.Path) then
          Continue;
        if Entry.Stage = 0 then
        begin
          Wanted.Add(Entry);
          Names.Add(Entry.Path);
        end
        else if Options.Stage > 0 then
        begin
          if not Names.Add(Entry.Path) then
            Continue;
          var Side: TIndexEntry;
          if not Index.TryGetStage(Entry.Path, Options.Stage, Side) then
          begin
            var SideName := 'our';
            if Options.Stage = 3 then
              SideName := 'their';
            raise EPit.CreateError(
              'path ''' + Entry.Path + ''' does not have ' + SideName + ' version'
            );
          end;
          Wanted.Add(Side);
        end
        else if Names.Add(Entry.Path) then
          Blocked := Blocked + [Entry.Path];
      end;
    end
    else
    begin
      for var Item in FlattenTree(Repo.Objects, Options.Tree) do
      begin
        var Old: TIndexEntry;
        if Index.TryGet(Item.Path, Old) and Old.SkipWorktree and (Old.Id = Item.Id) and
            (Old.Mode = Item.Mode) then
          Continue;
        if Spec.Matches(Item.Path) then
        begin
          Wanted.Add(MakeEntry(Item.Path, Item.Mode, Item.Id));
          Names.Add(Item.Path);
        end;
      end;
      // A path that is only in the index is known too
      if Options.Exact then
        for var Entry in Index.Entries do
          if not Entry.SkipWorktree and Spec.Matches(Entry.Path) and (Entry.Stage > 0) and
              Names.Add(Entry.Path) then
            Blocked := Blocked + [Entry.Path];
    end;
    Spec.CheckAllMatched;
    var Severity := 'error';
    if Options.IgnoreUnmerged then
      Severity := 'warning';
    for var Path in Blocked do
      Note(Severity + ': path ''' + Path + ''' is unmerged');
    if (Length(Blocked) > 0) and not Options.IgnoreUnmerged then
      raise EPit.CreateSilent(1);

    if Options.Exact and not Options.Tree.IsZero then
      for var Entry in Index.Entries do
        if not Entry.SkipWorktree and Spec.Matches(Entry.Path) and
            not Names.Contains(Entry.Path) then
        begin
          if Options.Files then
            Tree.Remove(Entry.Path);
          if Options.Staged then
            Index.Remove(Entry.Path);
          Inc(Result);
        end;
    if Options.Staged then
      Index.MakeRoom(Names.ToArray);
  finally
    Names.Free;
  end;

  if not Options.Tree.IsZero then
    CheckoutAttributes(Repo).UseTree(Options.Tree);
  for var Entry in Wanted.ToArray do
  begin
    if Options.MovesModules and Options.Files and (Entry.Mode = ModeSubmodule) then
      ForceSubmodule(Repo, Entry.Path, Entry.Id);
    var Known: TIndexEntry;
    var IsKnown := Index.TryGet(Entry.Path, Known) and (Known.Id = Entry.Id) and
        (Known.Mode = Entry.Mode);
    if Options.Files then
    begin
      if IsKnown then
      begin
        var NewMode: Integer;
        var NewId: TOid;
        var Refreshed: Boolean;
        if Tree.Check(Index, Known, NewMode, NewId, Refreshed) = TWorkState.Same then
        begin
          if Refreshed then
            Index.Put(Known);
          Continue;
        end;
      end;
      Tree.ClearWay(Entry.Path);
      var Written := Tree.WriteEntry(Entry.Path, Entry.Mode, Entry.Id);
      Written.IntentToAdd := Entry.IntentToAdd;
      Inc(Result);
      // The sides of a conflict stay in the index
      if (Entry.Stage = 0) and (Options.Staged or IsKnown) then
        Index.Put(Written);
    end
    else if not IsKnown then
    begin
      Index.Put(MakeEntry(Entry.Path, Entry.Mode, Entry.Id));
      Inc(Result);
    end;
  end;
  Index.Save;
end;

function RunRestore(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'S|staged W|worktree s|source= ours theirs q|quiet ignore-unmerged overlay no-overlay ' +
        'p|patch recurse-submodules=? no-recurse-submodules'
  );
  var Repo := Context.Repo;
  Repo.NeedWorkTree;
  var SourceId: TOid;
  if Args.Has('source') and not TryResolve(Repo, Args.Get('source'), SourceId) then
    raise EPit.CreateFmt('could not resolve %s', [Args.Get('source')]);
  if Args.Has('patch') then
    Exit(
      RunRestorePatch(
        Repo,
        Args.Get('source'),
        Args.Has('staged'),
        Args.Has('worktree') or not Args.Has('staged'),
        Args.All
      )
    );
  if Length(Args.All) = 0 then
    raise EPit.Create('you must specify path(s) to restore');
  var Options := Default(TRestoreOptions);
  Options.Staged := Args.Has('staged');
  Options.Files := Args.Has('worktree') or not Options.Staged;
  Options.Exact := not Args.Has('overlay');
  Options.IgnoreUnmerged := Args.Has('ignore-unmerged');
  Options.MovesModules := WantsRecursion(Repo, RecursionOption(Args));
  if Args.Has('ours') then
    Options.Stage := 2
  else if Args.Has('theirs') then
    Options.Stage := 3;
  if Args.Has('source') then
    Options.Tree := Repo.Objects.Peel(SourceId, TObjectKind.Tree)
  else if Options.Staged then
  begin
    if Repo.HeadCommit.IsZero then
      raise EPit.Create('could not resolve HEAD');
    Options.Tree := Repo.HeadTree;
  end;
  RestorePaths(Repo, Args.All, Options);
  CheckedOut := TCheckoutKind.Files;
  Result := 0;
end;

function DoCheckout(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'b= B= d|detach f|force q|quiet t|track no-track orphan= ours theirs guess no-guess ' +
        'overlay no-overlay p|patch ignore-other-worktrees recurse-submodules=? ' +
        'no-recurse-submodules'
  );
  var Repo := Context.Repo;
  Repo.NeedWorkTree;
  var Names := Args.Free;
  var Quiet := Args.Has('quiet');
  Recursing := WantsRecursion(Repo, RecursionOption(Args));
  Result := 0;
  if Args.Has('orphan') then
  begin
    var Start := '';
    if Length(Names) > 0 then
      Start := Names[0];
    if Length(Names) + Length(Args.AfterDashes) > 1 then
      raise EPit.Create('''--orphan'' and updating paths cannot be used together');
    SwitchOrphan(Repo, Args.Get('orphan'), Start, True, Args.Has('force'));
    Exit;
  end;
  if Args.Has('b') or Args.Has('B') then
  begin
    var Start := '';
    if Length(Names) > 0 then
      Start := Names[0];
    // As git: `-B` tells about local changes, `-b` does not
    if (Start = '') and Args.Has('B') and not Repo.HeadCommit.IsZero then
      Start := 'HEAD';
    SwitchToNew(
      Repo,
      Args.Get('b', Args.Get('B')),
      Start,
      Args.Has('B'),
      Args.Has('force'),
      Quiet,
      TrackOption(Args),
      Args.Has('ignore-other-worktrees')
    );
    Exit;
  end;

  var Id: TOid;
  var Options := Default(TRestoreOptions);
  Options.Files := True;
  Options.Exact := Args.Has('no-overlay');
  Options.IgnoreUnmerged := Args.Has('force');
  if Args.Has('ours') then
    Options.Stage := 2
  else if Args.Has('theirs') then
    Options.Stage := 3;
  var Paths := Args.AfterDashes;
  var Source := '';
  if Length(Names) > 0 then
  begin
    var IsRevision := (Names[0] = '-') or TryResolve(Repo, Names[0], Id);
    var IsPath := StateOf(Repo.FullPath(RepoPath(Repo, Names[0]))).Exists;
    if IsRevision and IsPath and not Args.HasDashes then
      raise EPit.CreateFmt(
        '''%s'' could be both a local file and a tracking branch.'#10 +
            'Please use -- (and optionally --no-guess) to disambiguate',
        [Names[0]]
      );
    if IsRevision then
    begin
      Source := Names[0];
      Names := Copy(Names, 1, Length(Names));
    end
    else if not IsPath and (Length(Names) = 1) and (Length(Paths) = 0) then
    begin
      var Guess := GuessRemote(Repo, Names[0]);
      if (Guess <> '') and not Args.Has('no-guess') then
      begin
        SwitchToNew(
          Repo,
          Names[0],
          'refs/remotes/' + Guess,
          False,
          Args.Has('force'),
          Quiet,
          'yes'
        );
        Exit;
      end;
    end
    else if Args.HasDashes then
      raise EPit.CreateFmt('invalid reference: %s', [Names[0]]);
    Paths := Names + Paths;
  end;
  if Args.Has('patch') then
    Exit(RunCheckoutPatch(Repo, Source, Paths));
  if (Length(Paths) = 0) and (not Args.HasDashes or (Source <> '')) then
  begin
    if Source = '' then
      if Args.Has('force') or Args.Has('detach') then
        Source := 'HEAD'
      else
      begin
        // Only tells what has changed
        CheckedOut := TCheckoutKind.Branch;
        ShowLocalChanges(
          Repo,
          TIndex.Create(Repo.IndexPath, Repo.WorkTree),
          TWorkTree.Create(Repo)
        );
        Exit;
      end;
    if (Source = 'HEAD') and not Args.Has('detach') then
    begin
      // Stays on the branch
      var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, Args.Has('force'));
      if Args.Has('force') then
      begin
        TCheckout.Create(Repo, Index).Force(Repo.HeadTree);
        Index.Save;
        ClearOperation(Repo);
      end
      else
        ShowLocalChanges(Repo, Index, TWorkTree.Create(Repo));
      Exit;
    end;
    SwitchToExisting(
      Repo,
      Source,
      Args.Has('detach'),
      Args.Has('force'),
      Quiet,
      Args.Has('ignore-other-worktrees')
    );
    Exit;
  end;
  if Length(Paths) = 0 then
    raise EPit.Create('you must specify path(s) to restore');
  if Source <> '' then
  begin
    Options.Tree := ResolveKind(Repo, Source, TObjectKind.Tree);
    Options.Staged := True;
  end;
  Options.MovesModules := Recursing;
  var Count := RestorePaths(Repo, Paths, Options);
  CheckedOut := TCheckoutKind.Files;
  // git is silent when the paths are after dashes
  if not Quiet and not Args.HasDashes then
  begin
    var Noun := ' paths';
    if Count = 1 then
      Noun := ' path';
    var From := 'the index';
    if Source <> '' then
      From := Repo.Objects.Abbreviate(Options.Tree);
    Note('Updated ' + Count.ToString + Noun + ' from ' + From);
  end;
end;

// Runs one of the two and then goes on in the submodules
function WithSubmodules(const Context: TContext; const Proc: TCommandProc): Integer;
begin
  var Force := False;
  for var Text in Context.Arguments do
    Force := Force or (Text = '-f') or (Text = '--force') or (Text = '--discard-changes');
  Result := Proc(Context);
  if (Result = 0) and Recursing then
    MoveSubmodules(Context.Repo, Force);
end;

function RunSwitch(const Context: TContext): Integer;
begin
  Result := WithSubmodules(Context, DoSwitch);
end;

function RunCheckout(const Context: TContext): Integer;
begin
  Result := WithSubmodules(Context, DoCheckout);
end;

{ branch }

procedure ListBranches(const Repo: TRepo; const Args: TArgs);
begin
  var Colors := TColors.Create(Repo.Config, WantsColor(Repo.Config, 'branch', ColorChoice(Args)));
  var Head := Repo.Refs.HeadBranch;
  var Groups: TArray<string> := ['refs/heads/'];
  if Args.Has('remotes') then
    Groups := ['refs/remotes/'];
  if Args.Has('all') then
    Groups := ['refs/heads/', 'refs/remotes/'];
  var Lines := TVec<string>.Create;
  var Ids := TVec<TOid>.Create;
  var Marks := TVec<string>.Create;
  var Upstreams := TVec<string>.Create;
  // The names of their colors
  var Slots := TVec<string>.Create;
  // Where other work trees have a branch
  var Places := TVec<string>.Create;
  var Others: TArray<TWorktreeInfo> := [];
  if IsDirectory(Repo.CommonDir + '/worktrees') then
    Others := ListWorktrees(Repo);
  var Detached: TArray<TRef> := [];
  if (Head = '') and not Args.Has('remotes') and not Repo.HeadCommit.IsZero and
      (Length(Args.All) = 0) then
  begin
    var Item := Default(TRef);
    Item.Name := 'HEAD';
    Item.Id := Repo.HeadCommit;
    Detached := SelectRefs(Repo, Args, [Item]);
  end;
  if Args.Has('format') then
  begin
    var Format := RefFormatFrom(Repo, Args, '');
    var Shown := Detached;
    for var Group in Groups do
      for var Item in SelectRefs(Repo, Args, Repo.Refs.List(Group), 'branch.sort') do
      begin
        var Wanted := Length(Args.All) = 0;
        for var Pattern in Args.All do
          Wanted := Wanted or WildMatch(Pattern, ShortRefName(Item.Name), Args.Has('ignore-case'));
        if Wanted then
          Shown := Shown + [Item];
      end;
    for var Item in Shown do
    begin
      var Named := Item;
      if Item.Name = 'HEAD' then
        Named.Name := '(' + DetachedText(Repo) + ')';
      var Line := Format.Render(Named);
      if (Line <> '') or not Args.Has('omit-empty') then
        EmitLine(Line);
    end;
    Exit;
  end;
  if Length(Detached) > 0 then
  begin
    var Text := '(' + DetachedText(Repo) + ')';
    if Text = '()' then
      Text := '(no branch)';
    if CurrentOperation(Repo) = TOperation.Rebasing then
      Text := '(no branch, rebasing ' +
          ShortRefName(ReadText(Repo.GitPath('rebase-merge/head-name')).Trim) + ')';
    Lines.Add(Text);
    Ids.Add(Repo.HeadCommit);
    Marks.Add('* ');
    Upstreams.Add('');
    Slots.Add('branch.current');
    Places.Add('');
  end;
  for var Group in Groups do
    for var Item in SelectRefs(Repo, Args, Repo.Refs.List(Group), 'branch.sort') do
    begin
      var Text := ShortRefName(Item.Name);
      if (Group = 'refs/remotes/') and Args.Has('all') then
        Text := 'remotes/' + Text;
      if Length(Args.All) > 0 then
      begin
        var Wanted := False;
        for var Pattern in Args.All do
          Wanted := Wanted or WildMatch(Pattern, ShortRefName(Item.Name), False);
        if not Wanted then
          Continue;
      end;
      var Mark := '  ';
      var Place := '';
      for var Info in Others do
        if (Info.Branch = Item.Name) and not Info.IsBare then
          Place := Info.Path;
      if Item.Name = Head then
      begin
        Mark := '* ';
        Place := '';
      end
      else if Place <> '' then
        Mark := '+ ';
      Places.Add(Place);
      var Target := Repo.Refs.SymbolicTarget(Item.Name);
      if Target <> '' then
        Text := Text + ' -> ' + ShortRefName(Target);
      Lines.Add(Text);
      Ids.Add(Item.Id);
      Marks.Add(Mark);
      if Mark = '* ' then
        Slots.Add('branch.current')
      else if Group = 'refs/remotes/' then
        Slots.Add('branch.remote')
      else
        Slots.Add('branch.local');
      if Group = 'refs/heads/' then
        Upstreams.Add(UpstreamOf(Repo, ShortRefName(Item.Name)))
      else
        Upstreams.Add('');
    end;
  var Width := 0;
  for var Line in Lines.ToArray do
    // Without what a symbolic one stands for
    Width := Max(Width, Length(Line.Replace(' -> ', #10).Split([#10])[0]));
  for var I := 0 to Lines.Count - 1 do
  begin
    if not Args.Has('verbose') or Lines[I].Contains(' -> ') then
    begin
      EmitLine(Marks[I] + Colors.Start(Slots[I]) + Lines[I] + Colors.Stop);
      Continue;
    end;
    var Note := '';
    var Theirs: TOid;
    if Upstreams[I] <> '' then
      if not Repo.Refs.TryRead(Upstreams[I], Theirs) then
        Note := 'gone'
      else
      begin
        var Ahead: Integer;
        var Behind: Integer;
        CountAheadBehind(Repo.Objects, Ids[I], Theirs, Ahead, Behind);
        if Ahead > 0 then
          Note := 'ahead ' + Ahead.ToString;
        if Behind > 0 then
        begin
          if Note <> '' then
            Note := Note + ', ';
          Note := Note + 'behind ' + Behind.ToString;
        end;
      end;
    if (Length(Args.GetAll('verbose')) > 1) and (Upstreams[I] <> '') then
      if Note = '' then
        Note := Colors.Paint('branch.upstream', ShortRefName(Upstreams[I]))
      else
        Note := Colors.Paint('branch.upstream', ShortRefName(Upstreams[I])) + ': ' + Note;
    if Note <> '' then
      Note := '[' + Note + '] ';
    if (Length(Args.GetAll('verbose')) > 1) and (Places[I] <> '') then
      Note := '(' + Places[I] + ') ' + Note;
    EmitLine(
      Marks[I] + Colors.Start(Slots[I]) + Lines[I].PadRight(Width) + Colors.Stop + ' ' +
          Repo.Objects.Abbreviate(Ids[I]) + ' ' + Note +
          Repo.Objects.ReadCommit(Ids[I]).Subject
    );
  end;
end;

function DeleteBranches(const Repo: TRepo; const Args: TArgs): Integer;
begin
  Result := 0;
  var Force := Args.Has('D') or Args.Has('force');
  for var Name in Args.All do
  begin
    var Full := 'refs/heads/' + Name;
    if Args.Has('remotes') then
      Full := 'refs/remotes/' + Name;
    var Id: TOid;
    if not Repo.Refs.TryRead(Full, Id) then
    begin
      Note('error: branch ''' + Name + ''' not found.');
      Result := 1;
      Continue;
    end;
    var User: string;
    if not Args.Has('remotes') and FindBranchUser(Repo, Full, True, User) then
    begin
      Note('error: cannot delete branch ''' + Name + ''' used by worktree at ''' + User + '''');
      Result := 1;
      Continue;
    end;
    if not Force and not Args.Has('remotes') then
    begin
      // Merged to its upstream, or to HEAD when it has none
      var Target := Repo.HeadCommit;
      var Upstream := UpstreamOf(Repo, Name);
      var Theirs: TOid;
      if (Upstream <> '') and Repo.Refs.TryRead(Upstream, Theirs) then
        Target := Theirs;
      if Target.IsZero or not IsAncestor(Repo.Objects, Id, Target) then
      begin
        Note(
          'error: The branch ''' + Name + ''' is not fully merged.'#10 +
              'If you are sure you want to delete it, run ''git branch -D ' + Name + '''.'
        );
        Result := 1;
        Continue;
      end;
    end;
    var Shown := Repo.Objects.Abbreviate(Id);
    if Repo.Refs.SymbolicTarget(Full) <> '' then
      Shown := Repo.Refs.SymbolicTarget(Full);
    Repo.Refs.DeleteFrom(Full, Id);
    RemoveConfigSection(Repo.GitPath('config'), 'branch.' + Name);
    if not Args.Has('quiet') then
      if Args.Has('remotes') then
        EmitLine('Deleted remote-tracking branch ' + Name + ' (was ' + Shown + ').')
      else
        EmitLine('Deleted branch ' + Name + ' (was ' + Shown + ').');
  end;
end;

// Nobody moves a branch below the files of a work tree
procedure CheckMayMove(const Repo: TRepo; const Name: string);
begin
  var User: string;
  if FindBranchUser(Repo, 'refs/heads/' + Name, True, User) then
    raise EPit.CreateFmt(
      'cannot force update the branch ''%s'' used by worktree at ''%s''',
      [Name, User]
    );
end;

procedure RenameBranch(const Repo: TRepo; const Args: TArgs);
begin
  var Names := Args.All;
  if (Length(Names) < 1) or (Length(Names) > 2) then
    raise EPit.Create('branch name required');
  var OldName := ShortRefName(Repo.Refs.HeadBranch);
  if Length(Names) = 2 then
    OldName := Names[0];
  var NewName := Names[High(Names)];
  if OldName = '' then
    raise EPit.Create('cannot rename the current branch while not on any.');
  var OldFull := 'refs/heads/' + OldName;
  var NewFull := 'refs/heads/' + NewName;
  if not IsValidRefName(NewFull) then
    raise EPit.CreateFmt('''%s'' is not a valid branch name', [NewName]);
  var IsHead := Repo.Refs.HeadBranch = OldFull;
  if not Repo.Refs.Exists(OldFull) then
  begin
    // Before the first commit only HEAD knows the name
    if not IsHead then
      raise EPit.CreateFmt('no branch named ''%s''', [OldName]);
    Repo.Refs.SetSymbolic('HEAD', NewFull);
    Exit;
  end;
  // Where the file system does not tell them apart, the new name seems to exist already
  if (OldName <> NewName) and
      not ((OldName.ToLower = NewName.ToLower) and
      Repo.Config.GetBool('core.ignorecase', False)) then
    if Repo.Refs.Exists(NewFull) then
    begin
      if not Args.Has('M') and not Args.Has('force') then
        raise EPit.CreateFmt('a branch named ''%s'' already exists', [NewName]);
      CheckMayMove(Repo, NewName);
      Repo.Refs.Delete(NewFull);
    end;
  for var Info in ListWorktrees(Repo) do
    if BranchInOperation(Info, OldFull) <> '' then
      raise EPit.CreateFmt(
        'branch %s is being %s at %s',
        [OldFull, BranchInOperation(Info, OldFull), Info.Path]
      );
  var Message := 'Branch: renamed ' + OldFull + ' to ' + NewFull;
  var Users: TArray<TWorktreeInfo> := [];
  if IsDirectory(Repo.CommonDir + '/worktrees') then
    for var Info in ListWorktrees(Repo) do
      if not Info.IsCurrent and (Info.Branch = OldFull) then
        Users := Users + [Info];
  Repo.Refs.Rename(OldFull, NewFull, Message);
  for var Info in Users do
  begin
    Repo.Refs.SetSymbolic(Info.RefName('HEAD'), NewFull);
    Repo.Refs.LogOnly(Info.RefName('HEAD'), TOid.Zero, Info.Head, Message);
  end;
  if IsHead then
  begin
    Repo.Refs.SetSymbolic('HEAD', NewFull);
    // The branch goes and comes back in the log of HEAD
    var Id := Repo.HeadCommit;
    var Between := TOid.Zero;
    if OldName = NewName then
      Between := Id;
    Repo.Refs.LogOnly('HEAD', Id, TOid.Zero, Message);
    Repo.Refs.LogOnly('HEAD', Between, Id, Message);
  end;
  if OldName <> NewName then
    RenameConfigSection(Repo.GitPath('config'), 'branch.' + OldName, 'branch.' + NewName);
end;

function RunBranch(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'a|all r|remotes l|list v|verbose show-current d|delete D m|move M f|force q|quiet ' +
        't|track no-track u|set-upstream-to= unset-upstream color=? no-color' + RefListFlags
  );
  var Repo := Context.Repo;
  Result := 0;
  if Args.Has('show-current') then
  begin
    if Repo.Refs.HeadBranch <> '' then
      EmitLine(ShortRefName(Repo.Refs.HeadBranch));
    Exit;
  end;
  if Args.Has('delete') or Args.Has('D') then
  begin
    if Length(Args.All) = 0 then
      raise EPit.Create('branch name required');
    Exit(DeleteBranches(Repo, Args));
  end;
  if Args.Has('move') or Args.Has('M') then
  begin
    RenameBranch(Repo, Args);
    Exit;
  end;
  var Names := Args.All;
  if Args.Has('set-upstream-to') or Args.Has('unset-upstream') then
  begin
    var Name := ShortRefName(Repo.Refs.HeadBranch);
    if Length(Names) > 0 then
      Name := Names[0];
    if not Repo.Refs.Exists('refs/heads/' + Name) then
      raise EPit.CreateFmt('branch ''%s'' does not exist', [Name]);
    if Args.Has('unset-upstream') then
    begin
      if UpstreamOf(Repo, Name) = '' then
        raise EPit.CreateFmt('Branch ''%s'' has no upstream information', [Name]);
      UnsetConfigValue(Repo.GitPath('config'), 'branch.' + Name + '.remote');
      UnsetConfigValue(Repo.GitPath('config'), 'branch.' + Name + '.merge');
      Exit;
    end;
    var Upstream := FullRefName(Repo, Args.Get('set-upstream-to'));
    if Upstream = '' then
      raise EPit.CreateFmt(
        'the requested upstream branch ''%s'' does not exist',
        [Args.Get('set-upstream-to')]
      );
    SetUpstream(Repo, Name, Upstream, Args.Has('quiet'));
    Exit;
  end;
  if (Length(Names) = 0) or Args.Has('list') or HasRefFilter(Args) then
  begin
    StartPager(Repo.Config, 'branch');
    ListBranches(Repo, Args);
    Exit;
  end;
  if Length(Names) > 2 then
    raise EPit.CreateError('usage: pit branch [<options>] [-f] <name> [<start>]', 129);
  var Start := 'HEAD';
  if Length(Names) = 2 then
    Start := Names[1]
  else if Repo.Refs.HeadBranch <> '' then
    // The log names the branch
    Start := ShortRefName(Repo.Refs.HeadBranch);
  if Args.Has('force') then
    CheckMayMove(Repo, Names[0]);
  CreateBranch(Repo, Names[0], Start, Args.Has('force'), Args.Has('quiet'), TrackOption(Args));
end;

// The hook runs after everything the command has said
function WithHook(const Context: TContext; const Proc: TCommandProc): Integer;
begin
  CheckedOut := TCheckoutKind.Nothing;
  var OldId := Context.Repo.HeadCommit;
  Result := Proc(Context);
  if (Result = 0) and (CheckedOut <> TCheckoutKind.Nothing) then
    Result := RunPostCheckout(
      Context.Repo,
      OldId,
      Context.Repo.HeadCommit,
      CheckedOut = TCheckoutKind.Branch
    );
end;

function RunSwitchHooked(const Context: TContext): Integer;
begin
  Result := WithHook(Context, RunSwitch);
end;

function RunRestoreHooked(const Context: TContext): Integer;
begin
  Result := WithHook(Context, RunRestore);
end;

function RunCheckoutHooked(const Context: TContext): Integer;
begin
  Result := WithHook(Context, RunCheckout);
end;

{ tag }

function RunTag(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'l|list a|annotate m|message= F|file= d|delete f|force n=? s|sign no-sign ' +
        'u|local-user= v|verify e|edit cleanup=' + RefListFlags
  );
  var Repo := Context.Repo;
  var Names := Args.All;
  Result := 0;
  if Args.Has('verify') then
  begin
    if Args.Has('format') then
      raise EPit.CreateError('unknown option `format''', 129);
    for var Name in Names do
      if not VerifyTag(Repo, Name, True, False) then
        Result := 1;
    Exit;
  end;
  if Args.Has('delete') then
  begin
    for var Name in Names do
    begin
      var Id: TOid;
      if not Repo.Refs.TryRead('refs/tags/' + Name, Id) then
      begin
        Note('error: tag ''' + Name + ''' not found.');
        Result := 1;
        Continue;
      end;
      Repo.Refs.DeleteFrom('refs/tags/' + Name, Id);
      EmitLine('Deleted tag ''' + Name + ''' (was ' + Repo.Objects.Abbreviate(Id) + ')');
    end;
    Exit;
  end;
  if (Length(Names) = 0) or Args.Has('list') or HasRefFilter(Args) or
      Args.Has('n') or Args.Has('format') then
  begin
    StartPager(Repo.Config, 'tag');
    for var Item in SelectRefs(Repo, Args, Repo.Refs.List('refs/tags/'), 'tag.sort') do
    begin
      var Name := ShortRefName(Item.Name);
      var Wanted := Length(Names) = 0;
      for var Pattern in Names do
        Wanted := Wanted or WildMatch(Pattern, Name, False);
      if not Wanted then
        Continue;
      if Args.Has('format') then
      begin
        var Line := RefFormatFrom(Repo, Args, '').Render(Item);
        if (Line <> '') or not Args.Has('omit-empty') then
          EmitLine(Line);
        Continue;
      end;
      if not Args.Has('n') then
      begin
        EmitLine(Name);
        Continue;
      end;
      var Raw := Repo.Objects.Read(Item.Id);
      var Text := '';
      if Raw.Kind = TObjectKind.Tag then
        Text := FirstLine(ParseTag(Raw.Data).Message)
      else if Raw.Kind = TObjectKind.Commit then
        Text := Repo.Objects.ReadCommit(Item.Id).Subject;
      EmitLine(Name.PadRight(15) + ' ' + Text);
    end;
    Exit;
  end;
  var Full := 'refs/tags/' + Names[0];
  if not IsValidRefName(Full) or Names[0].StartsWith('-') then
    raise EPit.CreateFmt('''%s'' is not a valid tag name.', [Names[0]]);
  var Target := 'HEAD';
  if Length(Names) > 1 then
    Target := Names[1];
  var Id: TOid;
  if not TryResolve(Repo, Target, Id) then
    raise EPit.CreateFmt('Failed to resolve ''%s'' as a valid ref.', [Target]);
  var OldId: TOid;
  var Exists := Repo.Refs.TryRead(Full, OldId);
  if Exists and not Args.Has('force') then
    raise EPit.CreateFmt('tag ''%s'' already exists', [Names[0]]);
  var IsAnnotated := Args.Has('annotate') or Args.Has('message') or Args.Has('file');
  var IsSigned := Args.Has('sign') or Args.Has('local-user') or
      not Args.Has('no-sign') and
      (Repo.Config.GetBool('tag.gpgsign', False) or
      IsAnnotated and Repo.Config.GetBool('tag.forcesignannotated', False));
  if IsAnnotated or IsSigned then
  begin
    var Message := '';
    for var Text in Args.GetAll('message') do
    begin
      if Message <> '' then
        Message := Message + NewLine;
      Message := Message + Chomp(Text) + NewLine;
    end;
    if Args.Has('file') then
      Message := ReadText(Context.FullPath(Args.Get('file')));
    var Edited := Args.Has('edit') or not Args.Has('message') and not Args.Has('file');
    var Comment := CommentChar(Repo.Config, Message);
    if Edited then
    begin
      var Hint := NewLine + 'Write a message for tag:'#10'  ' + Names[0] +
          #10'Lines starting with ''' + Comment + ''' will be ignored.'#10;
      if Args.Get('cleanup') = 'whitespace' then
        Hint := Hint.Replace('ignored.', 'kept; you may remove them yourself if you want to.');
      // The hint is only for an empty message
      if Message = '' then
        Message := NewLine + CommentLines(Hint, Comment)
      else
        Message := Chomp(Message);
      Message := EditText(Repo, Repo.GitPath('TAG_EDITMSG'), Message);
    end;
    Message := CleanUp(Message, ParseCleanup(Args.Get('cleanup'), True), Comment);
    if (Message = '') and not Args.Has('message') then
      raise EPit.Create('no tag message?');
    var Kind: TObjectKind;
    var Size: Integer;
    Repo.Objects.TryHead(Id, Kind, Size);
    var Data := BytesOf(
      'object ' + Id.ToHex + #10'type ' + KindNames[Kind] + #10'tag ' + Names[0] +
          #10'tagger ' + Repo.CommitterIdent + #10#10 + Message
    );
    if IsSigned then
      Data := SignTag(Repo, Data, Args.Get('local-user'));
    Id := Repo.Objects.Write(TObjectKind.Tag, Data);
  end;
  if Args.Has('force') then
    Repo.Refs.Update(Full, Id, '')
  else
    Repo.Refs.UpdateFrom(Full, TOid.Zero, Id, '');
  if Exists and (OldId <> Id) then
    EmitLine('Updated tag ''' + Names[0] + ''' (was ' + Repo.Objects.Abbreviate(OldId) + ')');
end;

{ reflog }

function RunReflog(const Context: TContext): Integer;
begin
  var Arguments := Context.Arguments;
  var Verb := 'show';
  if Length(Arguments) > 0 then
    case Arguments[0] of
      'show', 'expire', 'delete', 'exists':
      begin
        Verb := Arguments[0];
        Arguments := Copy(Arguments, 1, Length(Arguments));
      end;
    end;
  if Verb <> 'show' then
    Exit(RunLogVerb(Context, Verb, Arguments));
  // The same as a log of a certain form
  Context.Arguments := ['-g', '--abbrev-commit', '--pretty=oneline'] + Arguments;
  Result := RunLog(Context);
end;

procedure RegisterBranches;
begin
  RegisterCommand('branch', 'List, make, rename and delete branches', RunBranch);
  RegisterCommand('switch', 'Switch to another branch', RunSwitchHooked);
  RegisterCommand('checkout', 'Switch to a commit, or restore files', RunCheckoutHooked);
  RegisterCommand('restore', 'Restore files of the work tree or the index', RunRestoreHooked);
  RegisterCommand('tag', 'List, make and delete tags', RunTag);
  RegisterCommand('reflog', 'Show where references have been', RunReflog);
end;

end.
