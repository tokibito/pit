unit Pit.WorktreeCommands;

// git worktree: further directories with files of the same repository.

interface

procedure RegisterWorktreeCommands;

implementation

uses
  Pit.Base,
  Pit.Branches,
  Pit.Checkout,
  Pit.Command,
  Pit.Config,
  Pit.Files,
  Pit.Hooks,
  Pit.Index,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.PathSpec,
  Pit.Platform,
  Pit.Refs,
  Pit.Repo,
  Pit.Revisions,
  Pit.Status,
  Pit.WorkTree,
  Pit.Worktrees,
  Puy.OS,
  System.SysUtils;

procedure RaiseUsage(const Text: string);
begin
  raise EPit.CreateError('usage: pit worktree ' + Text, 129);
end;

// The variables speak of the work tree from which the command was started
procedure ForgetPlace;
begin
  var Names: TArray<string> := ['GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_PREFIX'];
  for var Name in Names do
    if HasEnvVar(Name) then
      RemoveEnvironmentVariable(Name);
end;

{ add }

// The start of the name of a directory below worktrees/, which is also part of reference names
function CleanId(const Name: string): string;
begin
  Result := '';
  for var C in Name do
    if (C <= ' ') or (C = #127) or (Pos(C, '~^:?*[\') > 0) then
      Result := Result + '-'
    else if (C = '.') and ((Result = '') or Result.EndsWith('.')) then
      Result := Result + '-'
    else
      Result := Result + C;
  while Result.EndsWith('.lock') or Result.EndsWith('.') do
    if Result.EndsWith('.') then
      Result := Result.Substring(0, Length(Result) - 1) + '-'
    else
      Result := Result.Substring(0, Length(Result) - 5) + '-lock';
  Result := Result.Replace('@{', '@-');
end;

type
  TAddOptions = record
    Path: string;
    // As the user has written it
    Given: string;
    // The branch without refs/heads/, or empty for a detached HEAD
    Branch: string;
    // The commit, or zero for an unborn branch
    Id: TOid;
    Checkout: Boolean;
    Quiet: Boolean;
    // How often --force was given
    Force: Integer;
    // Empty when it is not to be locked
    LockReason: string;
  end;

procedure RemoveRegistration(const Repo: TRepo; const Info: TWorktreeInfo);
begin
  RemoveTree(Info.GitDir);
  RemoveDir(Repo.CommonDir + '/worktrees');
end;

// Checks that nothing is at the place of the new work tree
procedure CheckFree(const Repo: TRepo; const Options: TAddOptions);
begin
  var State := StateOf(Options.Path);
  if State.Exists and
      ((State.Kind <> TFileKind.fkDirectory) or
      (Length(TFileSystem.Host.ListDirectory(Options.Path)) > 0)) then
    raise EPit.CreateFmt('''%s'' already exists', [Options.Given]);
  for var Info in ListWorktrees(Repo) do
  begin
    if Info.Path <> Options.Path then
      Continue;
    if Info.IsMain then
      raise EPit.CreateFmt('''%s'' is the main working tree', [Options.Given]);
    var IsAllowed := (Options.Force > 1) or not Info.IsLocked and (Options.Force > 0);
    if IsAllowed then
    begin
      RemoveRegistration(Repo, Info);
      Exit;
    end;
    if Info.IsLocked then
      raise EPit.CreateFmt(
        '''%s'' is a missing but locked worktree;'#10 +
            'use ''%s -f -f'' to override, or ''unlock'' and ''prune'' or ''remove'' to clear',
        [Options.Given, 'add']
      );
    raise EPit.CreateFmt(
      '''%s'' is a missing but already registered worktree;'#10 +
          'use ''%s -f'' to override, or ''prune'' or ''remove'' to clear',
      [Options.Given, 'add']
    );
  end;
end;

// The settings of one work tree for another one, without those that say where its files are
procedure CopyWorktreeConfig(const Source, Target: string);
begin
  WriteText(Target, ReadText(Source));
  UnsetConfigValue(Target, 'core.worktree');
  UnsetConfigValue(Target, 'core.bare');
end;

procedure MakeWorktree(const Context: TContext; const Options: TAddOptions);
begin
  var Repo := Context.Repo;
  var Folder := Repo.CommonDir + '/worktrees';
  MakeDirectories(Folder);
  var Name := CleanId(NameOf(Options.Path));
  var Id := Name;
  var Number := 0;
  // A number of its own when the name is taken
  while not CreateDir(Folder + '/' + Id) do
  begin
    Inc(Number);
    Id := Name + Number.ToString;
    if Number > 100000 then
      raise EPit.CreateFmt('could not create directory of ''%s''', [Folder + '/' + Name]);
  end;
  var GitDir := Folder + '/' + Id;
  var HadPath := IsDirectory(Options.Path);
  try
    // While it is locked nobody prunes what is not complete
    WriteText(GitDir + '/locked', 'initializing');
    MakeDirectories(Options.Path);
    var Path := AbsolutePath(Options.Path);
    WriteText(GitDir + '/gitdir', Path + '/.git'#10);
    WriteText(GitDir + '/commondir', '../..'#10);
    WriteText(Path + '/.git', 'gitdir: ' + GitDir + #10);
    if Repo.Refs.Format = 'reftable' then
      MarkRefFormat(GitDir, 'reftable')
    else
      WriteText(GitDir + '/HEAD', TOid.Zero.ToHex + #10);
    if Repo.Config.GetBool('extensions.worktreeconfig', False) and
        IsFile(Repo.GitDir + '/config.worktree') then
      CopyWorktreeConfig(Repo.GitDir + '/config.worktree', GitDir + '/config.worktree');
    if Repo.Config.GetBool('core.sparsecheckout', False) and
        IsFile(Repo.GitDir + '/info/sparse-checkout') then
    begin
      MakeDirectories(GitDir + '/info');
      WriteText(
        GitDir + '/info/sparse-checkout',
        ReadText(Repo.GitDir + '/info/sparse-checkout')
      );
    end;

    ForgetPlace;
    var New := TRepo.Create(GitDir, Path, '', Context.Overrides);
    if Options.Branch <> '' then
      New.Refs.SetSymbolic('HEAD', 'refs/heads/' + Options.Branch)
    else
      New.Refs.SetDirect('HEAD', Options.Id);
    if not Options.Id.IsZero then
    begin
      New.Refs.LogOnly('HEAD', TOid.Zero, Options.Id, '');
      if Options.Checkout then
      begin
        var Index := TIndex.Create(New.IndexPath, New.WorkTree, True);
        var Checkout := TCheckout.Create(New, Index);
        Checkout.Describe(New.Refs.HeadBranch, Options.Id);
        Checkout.Force(New.Objects.ReadCommit(Options.Id).Tree);
        Index.Save;
        New.Refs.UpdateDirect('ORIG_HEAD', Options.Id, '');
        // As the reset that git runs
        if Options.Branch <> '' then
          New.Refs.LogOnly('HEAD', Options.Id, Options.Id, 'reset: moving to HEAD');
        if not Options.Quiet then
          EmitLine(
            'HEAD is now at ' + New.Objects.Abbreviate(Options.Id) + ' ' +
                New.Objects.ReadCommit(Options.Id).Subject
          );
      end;
    end
    else if Options.Checkout then
    begin
      // An empty index
      var Index := TIndex.Create(New.IndexPath, New.WorkTree, True);
      Index.Save;
    end;
  except
    RemoveTree(GitDir);
    RemoveDir(Folder);
    if HadPath then
      RemoveFile(Options.Path + '/.git')
    else
      RemoveTree(Options.Path);
    raise;
  end;
  if Options.LockReason = '' then
    RemoveFile(GitDir + '/locked')
  else
    WriteText(GitDir + '/locked', Options.LockReason + NewLine);
  if Options.Checkout and not Options.Id.IsZero then
    RunPostCheckout(
      TRepo.Create(GitDir, AbsolutePath(Options.Path), '', Context.Overrides),
      TOid.Zero,
      Options.Id,
      True
    );
end;

// The only remote branch with the name, as `remotes/origin/x`
function RemoteBranch(const Repo: TRepo; const Name: string): string;
begin
  Result := GuessRemote(Repo, Name);
  if Result <> '' then
    Result := 'refs/remotes/' + Result;
end;

function RunAdd(const Context: TContext): Integer;
const
  Usage = 'add [-f] [--detach] [--checkout] [--lock [--reason <string>]] [--orphan] ' +
      '[(-b | -B) <new-branch>] <path> [<commit-ish>]';
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'f|force d|detach b= B= orphan checkout no-checkout lock reason= q|quiet track no-track ' +
        'guess-remote no-guess-remote'
  );
  var Repo := Context.Repo;
  var Names := Args.All;
  var Detach := Args.Has('detach');
  if Ord(Args.Has('b')) + Ord(Args.Has('B')) + Ord(Detach) > 1 then
    raise EPit.Create('options ''-b'', ''-B'', and ''--detach'' cannot be used together');
  if Detach and Args.Has('orphan') then
    raise EPit.Create('options ''--orphan'', and ''--detach'' cannot be used together');
  if Args.Has('orphan') and (Args.Has('track') or Args.Has('no-track')) then
    raise EPit.Create('''--orphan'' and ''--track'' cannot be used together');
  if Args.Has('orphan') and Args.Has('no-checkout') then
    raise EPit.Create('''--orphan'' and ''--no-checkout'' cannot be used together');
  if Args.Has('orphan') and (Length(Names) = 2) then
    raise EPit.Create('''--orphan'' and ''<commit-ish>'' cannot be used together');
  if Args.Has('reason') and not Args.Has('lock') then
    raise EPit.Create('the option ''--reason'' requires ''--lock''');
  if (Length(Names) = 0) or (Length(Names) > 2) then
    RaiseUsage(Usage);
  var Options := Default(TAddOptions);
  Options.Given := Names[0];
  Options.Path := Context.FullPath(Names[0]).TrimRight(['/']);
  Options.Path := AbsolutePath(Options.Path);
  Options.Force := Length(Args.GetAll('force'));
  Options.Quiet := Args.Has('quiet');
  Options.Checkout := not Args.Has('no-checkout');
  if Args.Has('lock') then
    Options.LockReason := Args.Get('reason', 'added with --lock');

  var Start := 'HEAD';
  if Length(Names) = 2 then
    Start := Names[1];
  if Start = '-' then
    Start := '@{-1}';
  var Orphan := Args.Has('orphan');
  var ForceNew := Args.Has('B');
  // A branch that is to be made
  var NewBranch := Args.Get('b', Args.Get('B'));
  if ForceNew or Args.Has('b') then
  begin
    if ForceNew and (Options.Force = 0) then
    begin
      var User: string;
      if FindBranchUser(Repo, 'refs/heads/' + NewBranch, True, User) then
        raise EPit.CreateFmt('''%s'' is already used by worktree at ''%s''', [NewBranch, User]);
    end;
  end;
  var Track := '';
  if Args.Has('track') then
    Track := 'yes'
  else if Args.Has('no-track') then
    Track := 'no';

  // What the path or the commit says when no branch is given
  if (NewBranch = '') and not Detach then
  begin
    if Length(Names) < 2 then
    begin
      var Name := NameOf(Options.Path);
      if not Orphan and IsValidRefName('refs/heads/' + Name) and
          Repo.Refs.Exists('refs/heads/' + Name) then
        Start := Name
      else
      begin
        NewBranch := Name;
        var Guess := Args.Has('guess-remote') or
            not Args.Has('no-guess-remote') and
            Repo.Config.GetBool('worktree.guessremote', False);
        if not Orphan and Guess and (RemoteBranch(Repo, Name) <> '') then
          Start := RemoteBranch(Repo, Name);
      end;
    end
    else if not Repo.Refs.Exists('refs/heads/' + Start) or not IsValidRefName('refs/' + Start) then
    begin
      var Unused: TOid;
      if not TryResolveCommit(Repo, Start, Unused) and (RemoteBranch(Repo, Start) <> '') then
      begin
        NewBranch := Start;
        Start := RemoteBranch(Repo, Start);
      end;
    end;
  end;
  // In a repository without commits only an unborn branch makes sense
  if not Orphan and not Detach and (Length(Names) < 2) and (Start = 'HEAD') and
      Repo.HeadCommit.IsZero and (Length(Repo.Refs.List('refs/heads/')) = 0) and
      (Length(Repo.Refs.List('refs/remotes/')) = 0) then
  begin
    Note('No possible source branch, inferring ''--orphan''');
    Orphan := True;
  end;

  if not Orphan and not TryResolveCommit(Repo, Start, Options.Id) then
    raise EPit.CreateFmt('invalid reference: %s', [Start]);
  if Start = '@{-1}' then
    Start := PreviousBranch(Repo, 1);
  var Full := 'refs/heads/' + Start;
  var IsBranch := IsValidRefName(Full) and Repo.Refs.Exists(Full);
  if not Options.Quiet then
    if NewBranch <> '' then
    begin
      var OldId: TOid;
      if ForceNew and Repo.Refs.TryRead('refs/heads/' + NewBranch, OldId) then
        Note(
          'Preparing worktree (resetting branch ''' + NewBranch + '''; was at ' +
              Repo.Objects.Abbreviate(OldId) + ')'
        )
      else
        Note('Preparing worktree (new branch ''' + NewBranch + ''')');
    end
    else if IsBranch and not Detach then
      Note('Preparing worktree (checking out ''' + Start + ''')')
    else
      Note('Preparing worktree (detached HEAD ' + Repo.Objects.Abbreviate(Options.Id) + ')');

  if NewBranch <> '' then
  begin
    if Orphan then
    begin
      if not IsValidRefName('refs/heads/' + NewBranch) then
        raise EPit.CreateFmt('''%s'' is not a valid branch name', [NewBranch]);
      if Repo.Refs.Exists('refs/heads/' + NewBranch) then
        raise EPit.CreateFmt('a branch named ''%s'' already exists', [NewBranch]);
    end
    else
      try
        CreateBranch(Repo, NewBranch, Start, ForceNew, Options.Quiet, Track);
      except
        on E: EPit do
        begin
          // git runs `git branch` for this
          E.ExitCode := 255;
          raise;
        end;
      end;
    Options.Branch := NewBranch;
  end
  else if IsBranch and not Detach then
  begin
    Options.Branch := Start;
  end;
  CheckFree(Repo, Options);
  var User: string;
  if (Options.Branch <> '') and (NewBranch = '') and (Options.Force = 0) and
      FindBranchUser(Repo, Full, True, User) then
    raise EPit.CreateFmt('''%s'' is already used by worktree at ''%s''', [Start, User]);
  MakeWorktree(Context, Options);
  Result := 0;
end;

{ list }

// The columns that a text takes in a terminal
function WidthOf(const Text: string): Integer;
begin
  Result := 0;
  for var C in Text do
    case Ord(C) of
      $300..$36F, $200B..$200F, $3099..$309A: ;
      $1100..$115F, $2E80..$3098, $309B..$A4CF, $AC00..$D7A3, $F900..$FAFF, $FE30..$FE6F, $FF00..$FF60, $FFE0..$FFE6, $1F300..$1F64F, $1F900..$1F9FF, $20000..$3FFFD:
        Inc(Result, 2);
    else
      Inc(Result);
    end;
end;

function QuoteReason(const Text: string): string;
begin
  Result := QuotePath(Text);
end;

function RunList(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'v|verbose porcelain z expire=');
  if Length(Args.All) > 0 then
    RaiseUsage('list [-v | --porcelain [-z]]');
  if Args.Has('verbose') and Args.Has('porcelain') then
    raise EPit.Create('options ''--verbose'' and ''--porcelain'' cannot be used together');
  if Args.Has('z') and not Args.Has('porcelain') then
    raise EPit.Create('the option ''-z'' requires ''--porcelain''');
  var Repo := Context.Repo;
  var Items := ListWorktrees(Repo, ExpiryTime(Args.Get('expire', 'now')));
  var Stop := NewLine;
  if Args.Has('z') then
    Stop := #0;
  Result := 0;
  if Args.Has('porcelain') then
  begin
    for var Info in Items do
    begin
      Emit('worktree ' + Info.Path + Stop);
      if Info.IsBare then
        Emit('bare' + Stop)
      else
      begin
        Emit('HEAD ' + Info.Head.ToHex + Stop);
        if Info.Branch = '' then
          Emit('detached' + Stop)
        else
          Emit('branch ' + Info.Branch + Stop);
      end;
      if Info.IsLocked then
      begin
        Emit('locked');
        if Info.LockReason <> '' then
          if Args.Has('z') then
            Emit(' ' + Info.LockReason)
          else
            Emit(' ' + QuoteReason(Info.LockReason));
        Emit(Stop);
      end;
      if Info.PruneReason <> '' then
        Emit('prunable ' + Info.PruneReason + Stop);
      Emit(Stop);
    end;
    Exit;
  end;
  var PathWidth := 0;
  var IdWidth := 7;
  for var Info in Items do
  begin
    // git counts bytes here, and columns for the spaces
    if Length(BytesOf(Info.Path)) > PathWidth then
      PathWidth := Length(BytesOf(Info.Path));
    if not Info.IsBare and (Length(Repo.Objects.Abbreviate(Info.Head)) > IdWidth) then
      IdWidth := Length(Repo.Objects.Abbreviate(Info.Head));
  end;
  for var Info in Items do
  begin
    var Line := Info.Path + StringOfChar(' ', PathWidth - WidthOf(Info.Path) + 2);
    if Info.IsBare then
      Line := Line + '(bare)'
    else
    begin
      Line := Line + Repo.Objects.Abbreviate(Info.Head).PadRight(IdWidth) + ' ';
      if Info.Branch = '' then
        Line := Line + '(detached HEAD)'
      else
        Line := Line + '[' + ShortRefName(Info.Branch) + ']';
    end;
    if Info.IsLocked then
      if Args.Has('verbose') and (Info.LockReason <> '') then
        Line := Line + #10#9'locked: ' + Info.LockReason
      else
        Line := Line + ' locked';
    if Info.PruneReason <> '' then
      if Args.Has('verbose') then
        Line := Line + #10#9'prunable: ' + Info.PruneReason
      else
        Line := Line + ' prunable';
    EmitLine(Line);
  end;
end;

{ lock, unlock, move, remove }

// By its path, or by the end of its path when only one has it
function FindWorktree(const Context: TContext; const Name: string): TWorktreeInfo;
begin
  var Items := ListWorktrees(Context.Repo);
  var Found: TArray<TWorktreeInfo> := [];
  for var Info in Items do
    if not Info.IsMain and Info.Path.EndsWith('/' + Name) then
      Found := Found + [Info];
  if Length(Found) = 1 then
    Exit(Found[0]);
  var Path := AbsolutePath(Context.FullPath(Name)).TrimRight(['/']);
  for var Info in Items do
    if Info.Path = Path then
      Exit(Info);
  raise EPit.CreateFmt('''%s'' is not a working tree', [Name]);
end;

function RunLock(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'reason=');
  if Length(Args.All) <> 1 then
    RaiseUsage('lock [--reason <string>] <worktree>');
  var Info := FindWorktree(Context, Args.All[0]);
  if Info.IsMain then
    raise EPit.Create('The main working tree cannot be locked or unlocked');
  if Info.IsLocked then
  begin
    var Reason := '';
    if Info.LockReason <> '' then
      Reason := ', reason: ' + Info.LockReason;
    raise EPit.CreateFmt('''%s'' is already locked%s', [Args.All[0], Reason]);
  end;
  var Text := Args.Get('reason');
  if Text <> '' then
    Text := Text + NewLine;
  WriteText(Info.GitDir + '/locked', Text);
  Result := 0;
end;

function RunUnlock(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, '');
  if Length(Args.All) <> 1 then
    RaiseUsage('unlock <worktree>');
  var Info := FindWorktree(Context, Args.All[0]);
  if Info.IsMain then
    raise EPit.Create('The main working tree cannot be locked or unlocked');
  if not Info.IsLocked then
    raise EPit.CreateFmt('''%s'' is not locked', [Args.All[0]]);
  RemoveFile(Info.GitDir + '/locked');
  Result := 0;
end;

procedure CheckLock(const Info: TWorktreeInfo; const Verb: string; Force: Integer);
begin
  if not Info.IsLocked or (Force > 1) then
    Exit;
  var Reason: string := ';';
  if Info.LockReason <> '' then
    Reason := ', lock reason: ' + Info.LockReason;
  raise EPit.CreateFmt(
    'cannot %s a locked working tree%s'#10'use ''%s -f -f'' to override or unlock first',
    [Verb, Reason, Verb]
  );
end;

procedure CheckNoSubmodules(const Repo: TRepo);
begin
  var HasModules := IsDirectory(Repo.GitDir + '/modules');
  if not HasModules and IsFile(Repo.IndexPath) then
    for var Entry in TIndex.Create(Repo.IndexPath, Repo.WorkTree).Entries do
      HasModules := HasModules or
          (Entry.Mode = ModeSubmodule) and
          StateOf(Repo.FullPath(Entry.Path + '/.git')).Exists;
  if HasModules then
    raise EPit.Create('working trees containing submodules cannot be moved or removed');
end;

// Checks that the work tree still belongs to its entry
procedure CheckBelongs(const Info: TWorktreeInfo; const Verb: string);
begin
  if not IsFile(Info.Path + '/.git') then
    raise EPit.CreateFmt(
      'validation failed, cannot %s working tree: ''%s'' does not exist',
      [Verb, Info.Path + '/.git']
    );
  var Place := '';
  try
    Place := ReadGitFile(Info.Path + '/.git');
  except
    on EPit do
      raise EPit.CreateFmt(
        'validation failed, cannot %s working tree: ''%s'' is not a .git file, error code 7',
        [Verb, Info.Path + '/.git']
      );
  end;
  if Place <> Info.GitDir then
    raise EPit.CreateFmt(
      'validation failed, cannot %s working tree: ''%s'' does not point back to ''%s''',
      [Verb, Info.Path, Info.GitDir]
    );
end;

function RunRemove(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'f|force');
  if Length(Args.All) <> 1 then
    RaiseUsage('remove [-f] <worktree>');
  var Info := FindWorktree(Context, Args.All[0]);
  if Info.IsMain then
    raise EPit.CreateFmt('''%s'' is a main working tree', [Args.All[0]]);
  var Force := Length(Args.GetAll('force'));
  CheckLock(Info, 'remove', Force);
  var Repo := Context.Repo;
  Result := 0;
  if StateOf(Info.Path).Exists then
  begin
    CheckBelongs(Info, 'remove');
    ForgetPlace;
    var Other := TRepo.Create(Info.GitDir, Info.Path, '', Context.Overrides);
    if Force = 0 then
    begin
      CheckNoSubmodules(Other);
      var Status := TStatus.Create(
        Other,
        TPathSpec.Create(Other, []),
        True,
        TUntrackedMode.Normal,
        False
      );
      if Length(Status.Staged) + Length(Status.Unstaged) + Length(Status.Unmerged) +
          Length(Status.Untracked) > 0 then
        raise EPit.CreateFmt(
          '''%s'' contains modified or untracked files, use --force to delete it',
          [Args.All[0]]
        );
    end;
    RemoveTree(Info.Path);
  end;
  RemoveRegistration(Repo, Info);
end;

function RunMove(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'f|force');
  if Length(Args.All) <> 2 then
    RaiseUsage('move <worktree> <new-path>');
  var Name := Args.All[0];
  var Info := FindWorktree(Context, Name);
  if Info.IsMain then
    raise EPit.CreateFmt('''%s'' is a main working tree', [Name]);
  var Target := AbsolutePath(Context.FullPath(Args.All[1])).TrimRight(['/']);
  var Shown := Args.All[1];
  if IsDirectory(Target) then
  begin
    Shown := JoinPath(Shown, NameOf(Info.Path));
    Target := Target + '/' + NameOf(Info.Path);
  end;
  var Force := Length(Args.GetAll('force'));
  if StateOf(Target).Exists then
    raise EPit.CreateFmt('target ''%s'' already exists', [Shown]);
  for var Other in ListWorktrees(Context.Repo) do
    if Other.Path = Target then
    begin
      if Other.IsLocked and (Force < 2) then
        raise EPit.CreateFmt(
          '''%s'' is a missing but locked worktree;'#10 +
              'use ''%s -f -f'' to override, or ''unlock'' and ''prune'' or ''remove'' to clear',
          [Shown, 'move']
        );
      if Force = 0 then
        raise EPit.CreateFmt(
          '''%s'' is a missing but already registered worktree;'#10 +
              'use ''%s -f'' to override, or ''prune'' or ''remove'' to clear',
          [Shown, 'move']
        );
      RemoveRegistration(Context.Repo, Other);
    end;
  CheckLock(Info, 'move', Force);
  CheckBelongs(Info, 'move');
  CheckNoSubmodules(TRepo.Create(Info.GitDir, Info.Path, '', Context.Overrides));
  try
    TFileSystem.Host.Rename(Info.Path, Target);
  except
    on E: EInOutError do
    begin
      var Reason := E.Message;
      if E.ErrorKind = TIOErrorKind.ekNotFound then
        Reason := 'No such file or directory';
      raise EPit.CreateFmt('failed to move ''%s'' to ''%s'': %s', [Info.Path, Shown, Reason]);
    end;
  end;
  WriteText(Info.GitDir + '/gitdir', Target + '/.git'#10);
  Result := 0;
end;

{ prune, repair }

function RunPrune(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'n|dry-run v|verbose expire=');
  if Length(Args.All) > 0 then
    RaiseUsage('prune [-n] [-v] [--expire <expire>]');
  PruneWorktrees(
    Context.Repo,
    ExpiryTime(Args.Get('expire', 'now')),
    Args.Has('dry-run') or Args.Has('verbose'),
    Args.Has('dry-run')
  );
  Result := 0;
end;

// Makes the entry of a work tree that was moved by hand point to it again
procedure RepairEntry(const Context: TContext; const Given: string; var Failed: Boolean);
begin
  var Repo := Context.Repo;
  var Path := AbsolutePath(Context.FullPath(Given)).TrimRight(['/']);
  var DotGit := Path + '/.git';
  if not IsDirectory(Path) then
  begin
    Note('error: not a valid path: ' + Given);
    Failed := True;
    Exit;
  end;
  // The main work tree has nothing to repair
  if IsDirectory(DotGit) and (Path = ParentOf(Repo.CommonDir)) then
    Exit;
  if not IsFile(DotGit) then
  begin
    Note('error: unable to locate repository; .git is not a file: ' + DotGit);
    Failed := True;
    Exit;
  end;
  var Text := ReadText(DotGit).Trim;
  var GitDir := '';
  var Shown := '';
  if Text.StartsWith('gitdir: ') then
    GitDir := AbsolutePath(JoinPath(Path, SlashPath(Text.Substring(8))));
  if (GitDir <> '') and IsFile(GitDir + '/HEAD') then
    Shown := GitDir + '/gitdir'
  else if GitDir <> '' then
  begin
    // The repository has moved too: its entry has the same name
    GitDir := Repo.CommonDir + '/worktrees/' + NameOf(GitDir);
    if not IsFile(GitDir + '/HEAD') then
      GitDir := '';
    Shown := GitDir + '/gitdir';
    if Shown.StartsWith(Context.Directory + '/') then
      Shown := Shown.Substring(Length(Context.Directory) + 1);
  end;
  if GitDir = '' then
  begin
    Note('error: unable to locate repository; .git file broken: ' + DotGit);
    Failed := True;
    Exit;
  end;
  var Known := '';
  if IsFile(GitDir + '/gitdir') then
    Known := ReadText(GitDir + '/gitdir').Trim;
  if Known = DotGit then
    Exit;
  if Known = '' then
    Note('repair: gitdir unreadable: ' + Shown)
  else
    Note('repair: gitdir incorrect: ' + Shown);
  WriteText(GitDir + '/gitdir', DotGit + #10);
end;

function RunRepair(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, '');
  var Repo := Context.Repo;
  var Names := Args.All;
  if Length(Names) = 0 then
    Names := ['.'];
  var Failed := False;
  for var Name in Names do
    RepairEntry(Context, Name, Failed);
  // The files of the work trees that point to a repository that has moved
  for var Info in ListWorktrees(Repo) do
  begin
    if Info.IsMain or (Info.Path = '') or not IsDirectory(Info.Path) then
      Continue;
    var DotGit := Info.Path + '/.git';
    var Reason := '';
    if IsDirectory(DotGit) then
    begin
      Note('error: .git is not a file: ' + Info.Path);
      Failed := True;
      Continue;
    end;
    try
      var Place := ReadGitFile(DotGit);
      if Place = '' then
        Reason := '.git file broken'
      else if Place <> Info.GitDir then
        Reason := '.git file incorrect';
    except
      on EPit do
        Reason := '.git file broken';
    end;
    if Reason = '' then
      Continue;
    Note('repair: ' + Reason + ': ' + Info.Path);
    WriteText(DotGit, 'gitdir: ' + Info.GitDir + #10);
  end;
  Result := Ord(Failed);
end;

function RunWorktree(const Context: TContext): Integer;
begin
  if Length(Context.Arguments) = 0 then
    raise EPit.CreateError('need a subcommand', 129);
  var Verb := Context.Arguments[0];
  Context.Arguments := Copy(Context.Arguments, 1, Length(Context.Arguments));
  case Verb of
    'add': Result := RunAdd(Context);
    'list': Result := RunList(Context);
    'lock': Result := RunLock(Context);
    'unlock': Result := RunUnlock(Context);
    'remove': Result := RunRemove(Context);
    'move': Result := RunMove(Context);
    'prune': Result := RunPrune(Context);
    'repair': Result := RunRepair(Context);
  else
    raise EPit.CreateError('unknown subcommand: `' + Verb + '''', 129);
  end;
end;

procedure RegisterWorktreeCommands;
begin
  RegisterCommand('worktree', 'Have files of several branches at the same time', RunWorktree);
end;

end.
