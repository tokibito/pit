unit Pit.Basic;

// The everyday commands: add, rm, mv, status, commit, reset, diff, log, show.

interface

uses
  Pit.Index,
  Pit.PathSpec,
  Pit.Repo,
  Pit.Sparse,
  Pit.WorkTree,
  System.SysUtils;

// Brings the index up to date with the tracked files that match
procedure UpdateTracked(
  const Repo: TRepo;
  const Index: TIndex;
  const Tree: TWorkTree;
  const Spec: TPathSpec;
  const Report: TProc<string>;
  // Leaves out what it does not allow
  const Guard: TSparseGuard = nil
);

procedure RegisterBasic;

implementation

uses
  Pit.Base,
  Pit.Changes,
  Pit.Checkout,
  Pit.Color,
  Pit.Command,
  Pit.CommitGraph,
  Pit.CommitMessage,
  Pit.Committing,
  Pit.Convert,
  Pit.Dates,
  Pit.DiffOptions,
  Pit.Files,
  Pit.Format,
  Pit.Ignore,
  Pit.Interactive,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.Patch,
  Pit.Refs,
  Pit.Rerere,
  Pit.Revisions,
  Pit.Stash,
  Pit.Status,
  Pit.SubmoduleCommands,
  Pit.Submodules,
  Pit.TreeScan,
  Puy.Console,
  System.Classes,
  System.Generics.Collections;

{ add, rm, mv }

procedure UpdateTracked(
  const Repo: TRepo;
  const Index: TIndex;
  const Tree: TWorkTree;
  const Spec: TPathSpec;
  const Report: TProc<string>;
  const Guard: TSparseGuard
);
begin
  Tree.OnlyStates := True;
  var Changes := Tree.Changes(Index, Spec, False);
  Tree.OnlyStates := False;
  for var Path in Index.UnmergedPaths do
    if Spec.Matches(Path) then
    begin
      var Change := Default(TChange);
      Change.Path := Path;
      Change.Status := 'U';
      Changes := Changes + [Change];
    end;
  SortChanges(Changes);
  for var Change in Changes do
  begin
    if (Guard <> nil) and not Guard.Allows(Change.Path) then
      Continue;
    var IsGone := Change.Status = 'D';
    if Change.Status = 'U' then
    begin
      var State := StateOf(Tree.FullPath(Change.Path));
      IsGone := not State.Exists or
          (State.Kind = TFileKind.fkDirectory) and
          not IsPopulated(Repo, Change.Path);
    end;
    if IsGone then
    begin
      Index.Remove(Change.Path);
      Report('remove ''' + Change.Path + '''');
      Continue;
    end;
    if Change.Status = 'U' then
      Index.Put(Tree.StoreFile(Change.Path))
    else
      Index.Put(Tree.StoreFile(Change.Path, Change.OldMode));
    Report('add ''' + Change.Path + '''');
  end;
end;

// Adds another repository in the work tree, which is a submodule nobody else can get
procedure AddEmbedded(
  const Repo: TRepo;
  const Index: TIndex;
  const Tree: TWorkTree;
  const Name: string;
  DryRun: Boolean;
  var HasWarned: Boolean
);
begin
  var Path := Name.TrimRight(['/']);
  var Entry := Tree.StoreFile(Path);
  Note('warning: adding embedded git repository: ' + Path);
  if not HasWarned then
    Note(
      'hint: You''ve added another git repository inside your current repository.'#10 +
          'hint: Clones of the outer repository will not contain the contents of'#10 +
          'hint: the embedded repository and will not know how to obtain it.'#10 +
          'hint: If you meant to add a submodule, use:'#10'hint: '#10 +
          'hint: '#9'git submodule add <url> ' + Path + #10'hint: '#10 +
          'hint: If you added this path by mistake, you can remove it from the'#10 +
          'hint: index with:'#10'hint: '#10'hint: '#9'git rm --cached ' + Path + #10'hint: '#10 +
          'hint: See "git help submodule" for more information.'
    );
  HasWarned := True;
  if not DryRun then
    Index.Put(Entry);
end;

function RunAdd(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'A|all u|update f|force n|dry-run v|verbose N|intent-to-add renormalize sparse ' +
        'p|patch i|interactive'
  );
  var Repo := Context.Repo;
  Repo.NeedWorkTree;
  var Names := Args.All;
  if (Args.Has('patch') or Args.Has('interactive')) and Args.Has('dry-run') then
    raise EPit.Create(
      'options ''--dry-run'' and ''--interactive/--patch'' cannot be used together'
    );
  if Args.Has('patch') then
    Exit(RunAddPatch(Context, Names));
  if Args.Has('interactive') then
    Exit(RunAddInteractive(Context, Names));
  Result := 0;
  if (Length(Names) = 0) and not Args.Has('all') and not Args.Has('update') and
      not Args.Has('renormalize') then
  begin
    Note('Nothing specified, nothing added.'#10'hint: Maybe you wanted to say ''git add .''?');
    Exit;
  end;
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, not Args.Has('dry-run'));
  var Tree := TWorkTree.Create(Repo);
  var Ignore := TIgnore.Create(Repo);
  var Spec := TPathSpec.Create(Repo, Names);
  for var Name in Names do
    if not Name.StartsWith(':') and Tree.IsBehindLink(RepoPath(Repo, Name)) then
      raise EPit.CreateFmt('pathspec ''%s'' is beyond a symbolic link', [Name]);
  var Report: TProc<string> :=
      procedure(Text: string)
      begin
        if Args.Has('verbose') or Args.Has('dry-run') then
          EmitLine(Text);
      end;

  if Args.Has('renormalize') then
  begin
    // All tracked files are stored again
    ConverterOf(Repo).Renormalize := True;
    for var Entry in Index.Entries do
      if Spec.Matches(Entry.Path) and (Entry.Stage = 0) and (Entry.Mode <> ModeSubmodule) then
      begin
        var State := StateOf(Repo.FullPath(Entry.Path));
        if not State.Exists then
          raise EPit.CreateFmt(
            'unable to stat ''%s'': No such file or directory',
            [Entry.Path]
          );
        var NewEntry := Tree.StoreFile(Entry.Path, Entry.Mode);
        if not Args.Has('dry-run') then
          Index.Put(NewEntry);
        Report('add ''' + Entry.Path + '''');
      end;
    Spec.CheckAllMatched;
    if not Args.Has('dry-run') then
      Index.Save;
    Exit;
  end;

  // Which arguments name something is checked before anything changes
  var Untracked: TArray<string> := [];
  if not Args.Has('update') then
  begin
    var Ignored: TVec<string> := nil;
    if Args.Has('force') then
      Ignored := TVec<string>.Create;
    Untracked := Tree.Untracked(Index, Spec, TUntrackedMode.All, Ignored);
    if Ignored <> nil then
      for var Path in Ignored.ToArray do
        if Spec.Matches(Path) then
          Untracked := Untracked + [Path];
  end;
  for var Entry in Index.Entries do
    Spec.Matches(Entry.Path);
  var Guard := TSparseGuard.Create(Repo, Index, Args.Has('sparse'));
  Guard.CheckItems(Spec, Untracked);
  var Allowed := TVec<string>.Create;
  for var Path in Untracked do
    if Guard.Allows(Path) then
      Allowed.Add(Path)
    else
      Guard.Refuse(Path);
  Untracked := Allowed.ToArray;
  var Refused: TArray<string> := [];
  for var Item in Spec.Items do
  begin
    var Outer := Item.Path;
    while Outer.Contains('/') do
    begin
      Outer := ParentOf(Outer);
      var Module: TIndexEntry;
      if Index.TryGet(Outer, Module) and (Module.Mode = ModeSubmodule) then
        raise EPit.CreateFmt('Pathspec ''%s'' is in submodule ''%s''', [Item.Text, Outer]);
    end;
    if Item.Excluded or (Item.Path = '') or Args.Has('update') then
      Continue;
    var State := StateOf(Repo.FullPath(Item.Path));
    if not Item.Used and not State.Exists then
      raise EPit.CreateFmt('pathspec ''%s'' did not match any files', [Item.Text]);
    if Args.Has('force') then
      Continue;
    // An ignored directory is refused even when files in it are tracked
    var Fixed := Item.Path;
    if Item.Wild then
    begin
      Fixed := Fixed.Substring(0, Fixed.IndexOfAny(['*', '?', '[', '\']));
      Fixed := Fixed.Substring(0, Fixed.LastIndexOf('/') + 1);
    end;
    var Parts := Fixed.Split(['/']);
    var Folder := '';
    var Blocked := '';
    for var Part in Parts do
    begin
      if Part = '' then
        Break;
      Folder := JoinPath(Folder, Part);
      var Kind := StateOf(Repo.FullPath(Folder));
      if not Kind.Exists or (Kind.Kind <> TFileKind.fkDirectory) then
        Break;
      if Ignore.IsIgnored(Folder, True) then
      begin
        Blocked := Folder;
        Break;
      end;
    end;
    if (Blocked = '') and not Item.Used and Ignore.IsIgnored(Item.Path, False) then
      Blocked := Item.Path;
    if Blocked <> '' then
    begin
      Blocked := RelativeTo(Repo.Prefix, Blocked);
      var Known := NewLine + string.Join(NewLine, Refused) + NewLine;
      if not Known.Contains(NewLine + Blocked + NewLine) then
        Refused := Refused + [Blocked];
    end;
  end;

  if not Args.Has('intent-to-add') then
    UpdateTracked(Repo, Index, Tree, Spec, Report, Guard)
  else
  begin
    // Contents are not stored, but files that are gone are taken out
    for var Change in Tree.Changes(Index, Spec, False) do
      if Change.Status = 'D' then
        Index.Remove(Change.Path);
    for var Path in Index.UnmergedPaths do
      if Spec.Matches(Path) then
      begin
        Index.Remove(Path);
        var State := StateOf(Repo.FullPath(Path));
        if State.Exists and (State.Kind <> TFileKind.fkDirectory) then
          Untracked := Untracked + [Path];
      end;
  end;
  var HasWarned := not Repo.Config.GetBool('advice.addembeddedrepo', True);
  for var Path in Untracked do
  begin
    if Path.EndsWith('/') then
    begin
      AddEmbedded(Repo, Index, Tree, Path, Args.Has('dry-run'), HasWarned);
      Report('add ''' + Path + '''');
      Continue;
    end;
    if Args.Has('intent-to-add') then
    begin
      var Entry := MakeEntry(Path, ModeFile, Repo.Objects.Write(TObjectKind.Blob, []));
      Entry.Mode := Tree.ModeOf(StateOf(Repo.FullPath(Path)));
      Entry.IntentToAdd := True;
      Index.Put(Entry);
    end
    else if Args.Has('dry-run') then
      Report('add ''' + Path + '''')
    else
    begin
      Index.Put(Tree.StoreFile(Path));
      Report('add ''' + Path + '''');
    end;
  end;
  if not Args.Has('dry-run') then
    Index.Save;
  if Guard.Report then
    Result := 1;
  if Length(Refused) > 0 then
  begin
    Note(
      'The following paths are ignored by one of your .gitignore files:'#10 +
          string.Join(NewLine, Refused) + #10'hint: Use -f if you really want to add them.'
    );
    Result := 1;
  end;
end;

function RunRm(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'cached f|force r q|quiet n|dry-run ignore-unmatch sparse'
  );
  var Repo := Context.Repo;
  Repo.NeedWorkTree;
  if Length(Args.All) = 0 then
    raise EPit.Create('No pathspec was given. Which files should I remove?');
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, not Args.Has('dry-run'));
  var Tree := TWorkTree.Create(Repo);
  // Nothing in a submodule is to be lost
  Tree.IgnoreInSubmodules := 'none';
  var Spec := TPathSpec.Create(Repo, Args.All);
  var Paths := TVec<string>.Create;
  var Guard := TSparseGuard.Create(Repo, Index, Args.Has('sparse'));
  Guard.CheckItems(Spec, []);
  for var Entry in Index.Entries do
    if Spec.Matches(Entry.Path) and ((Paths.Count = 0) or (Paths.Last <> Entry.Path)) and
        Guard.Allows(Entry.Path) then
      Paths.Add(Entry.Path);
  if Guard.Report and (Paths.Count = 0) then
    Exit(1);
  for var Item in Spec.Items do
  begin
    if not Item.Used and not Args.Has('ignore-unmatch') then
      raise EPit.CreateFmt('pathspec ''%s'' did not match any files', [Item.Text]);
    if Item.Used and not Args.Has('r') and not Item.Wild and
        ((Item.Path = '') or Index.HasBelow(Item.Path)) then
      raise EPit.CreateFmt('not removing ''%s'' recursively without -r', [Item.Text]);
  end;
  if not Args.Has('force') then
  begin
    // What would be lost: contents that are neither in HEAD nor in the file
    var Head := TDictionary<string, TFileEntry>.Create;
    var Both := '';
    var InIndex := '';
    var InFile := '';
    try
      for var Item in FlattenTree(Repo.Objects, Repo.HeadTree) do
        Head.Add(Item.Path, Item);
      for var Path in Paths.ToArray do
      begin
        var Entry: TIndexEntry;
        if not Index.TryGet(Path, Entry) then
          Continue;
        var NewMode: Integer;
        var NewId: TOid;
        var Refreshed: Boolean;
        var State := Tree.Check(Index, Entry, NewMode, NewId, Refreshed);
        if State = TWorkState.Deleted then
          Continue;
        var Old: TFileEntry;
        var Staged := not Head.TryGetValue(Path, Old) or (Old.Id <> Entry.Id) or
            (Old.Mode <> Entry.Mode);
        var Changed := State <> TWorkState.Same;
        // Nothing is lost of a file that is only announced (`add -N`)
        if Args.Has('cached') and Entry.IntentToAdd then
          Continue;
        if Staged and Changed then
          Both := Both + #10'    ' + Path
        else if not Args.Has('cached') then
          if Staged then
            InIndex := InIndex + #10'    ' + Path
          else if Changed then
            InFile := InFile + #10'    ' + Path;
      end;
    finally
      Head.Free;
    end;
    var Text := '';
    if Both <> '' then
      Text :=
          'the following file has staged content different from both the'#10'file and the HEAD:' +
          Both + #10'(use -f to force removal)'
    else if InIndex <> '' then
      Text := 'the following file has changes staged in the index:' + InIndex +
          #10'(use --cached to keep the file, or -f to force removal)'
    else if InFile <> '' then
      Text := 'the following file has local modifications:' + InFile +
          #10'(use --cached to keep the file, or -f to force removal)';
    if Text <> '' then
      raise EPit.CreateError(Text);
  end;
  var Versions := TDictionary<string, Integer>.Create;
  try
    for var Path in Paths.ToArray do
      Versions.Add(Path, 0);
    for var Entry in Index.Entries do
      if Versions.ContainsKey(Entry.Path) then
        Versions[Entry.Path] := Versions[Entry.Path] + 1;
    // Except when only its own name was given
    for var Path in Paths.ToArray do
    begin
      var IsExact := True;
      for var Item in Spec.Items do
        IsExact := IsExact and ((Item.Path = Path) or not Item.Matches(Path));
      if IsExact then
        Versions[Path] := 1;
    end;
    for var Path in Paths.ToArray do
    begin
      if not Args.Has('quiet') then
        // One line for each version of an unmerged file
        for var I := 1 to Versions[Path] do
          EmitLine('rm ''' + Path + '''');
    end;
    var HasRemoved := False;
    if not Args.Has('dry-run') then
      for var Path in Paths.ToArray do
      begin
        var Entry: TIndexEntry;
        var IsModule := Index.TryGet(Path, Entry) and (Entry.Mode = ModeSubmodule);
        Index.Remove(Path);
        if Args.Has('cached') then
          Continue;
        // A directory in the place of a file stays, and nothing changes when it is the first one
        if not IsModule and IsDirectory(Repo.FullPath(Path)) and
            (StateOf(Repo.FullPath(Path)).Kind = TFileKind.fkDirectory) then
        begin
          if not HasRemoved then
            raise EPit.CreateFmt('git rm: ''%s'': Is a directory', [Path]);
          Continue;
        end;
        if IsModule then
        begin
          if IsDirectory(Repo.FullPath(Path) + '/.git') then
            AbsorbGitDir(Repo, Path);
          RemoveTree(Repo.FullPath(Path));
          RemoveModuleSection(Repo, Index, Path);
        end;
        Tree.Remove(Path);
        HasRemoved := True;
      end;
  finally
    Versions.Free;
  end;
  if not Args.Has('dry-run') then
    Index.Save;
  Result := 0;
end;

type
  { One step of `mv`. A directory is renamed as a whole; the files below it that are in the index
    then follow as steps of their own, which only change the index. }
  TMoveStep = record
    Source, Target: string;
    IsWhole: Boolean;
    IsBelow: Boolean;
  end;

function RunMv(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'f|force n|dry-run v|verbose k sparse');
  var Repo := Context.Repo;
  Repo.NeedWorkTree;
  var Names := Args.All;
  if Length(Names) < 2 then
    raise EPit.CreateError('usage: pit mv [-f] <source>... <destination>', 129);
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, not Args.Has('dry-run'));
  var LastName := Names[High(Names)];
  var Target := RepoPath(Repo, LastName);
  var IntoDirectory := IsDirectory(Repo.FullPath(Target));
  if not IntoDirectory and (Length(Names) > 2) then
    raise EPit.CreateFmt('destination ''%s'' is not a directory', [LastName]);

  var Guard := TSparseGuard.Create(Repo, Index, Args.Has('sparse'));
  // Everything is checked first, so that a refusal leaves nothing half done
  var Steps := TVec<TMoveStep>.Create;
  for var I := 0 to High(Names) - 1 do
  begin
    var Step := Default(TMoveStep);
    Step.Source := RepoPath(Repo, Names[I]);
    Step.Target := Target;
    if IntoDirectory then
      Step.Target := JoinPath(Target, NameOf(Step.Source));
    Steps.Add(Step);
  end;
  var Accepted := TVec<TMoveStep>.Create;
  var Seen := TDictionary<string, Boolean>.Create;
  try
    var Position := 0;
    while Position < Steps.Count do
    begin
      var Step := Steps[Position];
      Inc(Position);
      if Args.Has('dry-run') then
        EmitLine('Checking rename of ''' + Step.Source + ''' to ''' + Step.Target + '''');
      var State := StateOf(Repo.FullPath(Step.Source));
      var Found := StateOf(Repo.FullPath(Step.Target));
      var Problem := '';
      if not State.Exists then
        Problem := 'bad source'
      else if (Step.Target = Step.Source) or Step.Target.StartsWith(Step.Source + '/') then
        Problem := 'can not move directory into itself'
      else if State.Kind = TFileKind.fkDirectory then
      begin
        var Module: TIndexEntry;
        if Index.Contains(Step.Source) and
            not (Index.TryGet(Step.Source, Module) and (Module.Mode = ModeSubmodule)) then
          raise EPit.CreateFmt('Directory %s is in index and no submodule?', [Step.Source]);
        if Index.Contains(Step.Source) then
        begin
          if Found.Exists then
            Problem := 'destination already exists'
          else if Seen.ContainsKey(Step.Target) then
            Problem := 'multiple sources for the same target';
        end
        else if not Index.HasBelow(Step.Source) then
          Problem := 'source directory is empty'
        else if Found.Exists then
          Problem := 'destination already exists'
        else
        begin
          Step.IsWhole := True;
          var Previous := '';
          for var Entry in Index.Entries do
            if Entry.Path.StartsWith(Step.Source + '/') and (Entry.Path <> Previous) then
            begin
              Previous := Entry.Path;
              var Below := Default(TMoveStep);
              Below.Source := Entry.Path;
              Below.Target := Step.Target + Entry.Path.Substring(Length(Step.Source));
              Below.IsBelow := True;
              Steps.Add(Below);
            end;
        end;
      end
      else if not Index.Contains(Step.Source) then
        Problem := 'not under version control'
      else if Index.IsUnmerged(Step.Source) then
        Problem := 'conflicted'
      else if Found.Exists and not Args.Has('force') then
        Problem := 'destination exists'
      else if Found.Exists and (Found.Kind = TFileKind.fkDirectory) then
        Problem := 'Cannot overwrite'
      else if Seen.ContainsKey(Step.Target) then
        Problem := 'multiple sources for the same target'
      else if LastName.EndsWith('/') and not IntoDirectory and not Step.IsBelow then
      begin
        Problem := 'destination directory does not exist';
        Step.Target := Step.Target + '/';
      end
      else if Found.Exists and Args.Has('verbose') then
        Note('warning: overwriting ''' + Step.Target + '''');
      if (Problem = '') and not Step.IsWhole then
      begin
        var IsAllowed := True;
        for var Path in [Step.Source, Step.Target] do
          if not Guard.Allows(Path) then
          begin
            Guard.Refuse(Path);
            IsAllowed := False;
          end;
        if not IsAllowed then
          Continue;
      end;
      if Problem <> '' then
      begin
        if Args.Has('k') then
          Continue;
        raise EPit.Create(
          Problem + ', source=' + Step.Source + ', destination=' + Step.Target
        );
      end;
      Seen.AddOrSetValue(Step.Target, True);
      Accepted.Add(Step);
    end;
  finally
    Seen.Free;
  end;
  for var Whole in Accepted.ToArray do
    if Whole.IsWhole then
      for var Step in Accepted.ToArray do
        if not Step.IsBelow and Step.Source.StartsWith(Whole.Source + '/') then
          raise EPit.CreateFmt(
            'cannot move both ''%s'' and its parent directory ''%s''',
            [Step.Source, Whole.Source]
          );

  if Guard.Report then
    Exit(1);
  Result := 0;
  var Failed: TArray<string> := [];
  for var Step in Accepted.ToArray do
  begin
    var IsLeft := False;
    for var Folder in Failed do
      IsLeft := IsLeft or Step.IsBelow and Step.Source.StartsWith(Folder + '/');
    if IsLeft then
      Continue;
    if Args.Has('dry-run') or Args.Has('verbose') then
      EmitLine('Renaming ' + Step.Source + ' to ' + Step.Target);
    if Args.Has('dry-run') then
      Continue;
    if not Step.IsBelow then
    begin
      // A link to a directory will do
      var Parent := ParentOf(Repo.FullPath(Step.Target));
      // A place outside of a sparse checkout is not there
      if Args.Has('sparse') and not Guard.InCheckout(Step.Target) then
        MakeDirectories(Parent);
      if not IsDirectory(Parent) then
      begin
        if Args.Has('k') then
        begin
          // The files below a directory that stays have to stay as well
          Failed := Failed + [Step.Source];
          Continue;
        end;
        var Reason := 'No such file or directory';
        if FileExists(Parent) then
          Reason := 'Not a directory';
        raise EPit.CreateFmt('renaming ''%s'' failed: %s', [Step.Source, Reason]);
      end;
      TFileSystem.Host.Rename(Repo.FullPath(Step.Source), Repo.FullPath(Step.Target));
    end;
    var Moved: TIndexEntry;
    if not Step.IsWhole and Index.TryGet(Step.Source, Moved) then
    begin
      Index.Remove(Step.Source);
      Moved.Path := Step.Target;
      Index.Put(Moved);
      if Moved.Mode = ModeSubmodule then
        RenameModulePath(Repo, Index, Step.Source, Step.Target);
    end;
  end;
  // What was moved out of a sparse checkout leaves the work tree
  if Args.Has('sparse') and not Args.Has('dry-run') then
    TCheckout.Create(Repo, Index).ApplySparse;
  if not Args.Has('dry-run') then
    Index.Save;
end;

{ status }

function RunStatus(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    's|short b|branch porcelain=? u|untracked-files=? ignored=? z long v|verbose ' +
        'ignore-submodules=?'
  );
  var Mode := TUntrackedMode.Normal;
  var ShowUntracked := True;
  var Setting := Context.Repo.Config.Get('status.showuntrackedfiles', 'normal');
  if Args.Has('untracked-files') then
  begin
    Setting := Args.Get('untracked-files');
    if Setting = '' then
      Setting := 'all';
  end;
  case Setting of
    'all': Mode := TUntrackedMode.All;
    'no': ShowUntracked := False;
    'normal': Mode := TUntrackedMode.Normal;
  else
    raise EPit.CreateFmt('Invalid untracked files mode ''%s''', [Setting]);
  end;
  if Args.Has('porcelain') and (Args.Get('porcelain') <> '') and
      (Args.Get('porcelain') <> 'v1') then
    raise EPit.Create('only version 1 of the porcelain format is supported');
  var Status := TStatus.Create(
    Context.Repo,
    TPathSpec.Create(Context.Repo, Args.All),
    ShowUntracked,
    Mode,
    Args.Has('ignored'),
    nil,
    IgnoreInSubmodules(Args)
  );
  if not Args.Has('porcelain') and not Args.Has('z') then
    Status.Colors := TColors.Create(
      Context.Repo.Config,
      WantsColor(Context.Repo.Config, 'status', '')
    );
  if Args.Has('short') or Args.Has('porcelain') or Args.Has('z') then
    Status.ShowShort(
      Args.Has('branch'),
      Args.Has('porcelain') or Args.Has('z'),
      Args.Has('z')
    )
  else
  begin
    Status.Details := VerboseText(
      Context.Repo,
      Status.Staged,
      Status.Unstaged,
      Length(Args.GetAll('verbose')),
      '',
      ColorsFor(Context.Repo.Config, 'diff')
    );
    Status.ShowLong(False);
  end;
  Result := 0;
end;

{ reset }

procedure ShowUnstaged(const Tree: TWorkTree; const Index: TIndex);
begin
  var Changes := Tree.Changes(Index, nil, True);
  for var Path in Index.UnmergedPaths do
  begin
    var Change := Default(TChange);
    Change.Status := 'U';
    Change.Path := Path;
    Changes := Changes + [Change];
  end;
  SortChanges(Changes);
  var Lines := '';
  for var Change in Changes do
    Lines := Lines + Change.Status + #9 + Change.Path + NewLine;
  if Lines <> '' then
    Emit('Unstaged changes after reset:'#10 + Lines);
end;

function RunReset(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'soft mixed hard keep merge q|quiet p|patch recurse-submodules=? no-recurse-submodules'
  );
  var Repo := Context.Repo;
  var Names := Args.Free;
  var Target := 'HEAD';
  var Id: TOid;
  if Length(Names) > 0 then
    if TryResolve(Repo, Names[0], Id) or
        (Names[0] = 'HEAD') and Args.HasDashes and Repo.HeadCommit.IsZero then
    begin
      // Before the first commit HEAD stands for no files
      Target := Names[0];
      Names := Copy(Names, 1, Length(Names));
    end
    else if Args.HasDashes or
        not StateOf(Repo.FullPath(RepoPath(Repo, Names[0]))).Exists and
        not TIndex.Create(Repo.IndexPath, Repo.WorkTree).Contains(RepoPath(Repo, Names[0])) then
      raise UnknownRevision(Names[0]);
  var Paths := Names + Args.AfterDashes;
  if Args.Has('patch') then
  begin
    if Args.Has('soft') or Args.Has('mixed') or Args.Has('hard') or Args.Has('keep') or
        Args.Has('merge') then
      raise EPit.Create('options ''--patch'' and ''--{hard,mixed,soft}'' cannot be used together');
    Exit(RunResetPatch(Repo, Target, Paths));
  end;
  Result := 0;
  if Length(Paths) > 0 then
  begin
    var Kinds: TArray<string> := ['soft', 'hard', 'keep', 'merge'];
    for var Kind in Kinds do
      if Args.Has(Kind) then
        raise EPit.CreateFmt('Cannot do %s reset with paths.', [Kind]);
    var Tree := Repo.HeadTree;
    if Target <> 'HEAD' then
      Tree := ResolveKind(Repo, Target, TObjectKind.Tree);
    var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
    var Spec := TPathSpec.Create(Repo, Paths);
    var Files := TDictionary<string, TFileEntry>.Create;
    try
      for var Item in FlattenTree(Repo.Objects, Tree) do
        if Spec.Matches(Item.Path) then
          Files.Add(Item.Path, Item);
      for var Entry in Index.Entries do
        if Spec.Matches(Entry.Path) and not Files.ContainsKey(Entry.Path) then
          Index.Remove(Entry.Path);
      Index.MakeRoom(Files.Keys.ToArray);
      for var Item in Files.Values do
      begin
        var Entry := Default(TIndexEntry);
        if not Index.TryGet(Item.Path, Entry) or (Entry.Id <> Item.Id) or
            (Entry.Mode <> Item.Mode) then
        begin
          var IsOutside := Entry.SkipWorktree;
          Entry := MakeEntry(Item.Path, Item.Mode, Item.Id);
          Entry.SkipWorktree := IsOutside;
          Index.Put(Entry);
        end;
      end;
    finally
      Files.Free;
    end;
    Index.HasOtherEntries := True;
    Index.Save;
    if not Args.Has('quiet') and not Repo.Bare then
      ShowUnstaged(TWorkTree.Create(Repo), Index);
    Exit;
  end;

  var Head := Repo.HeadCommit;
  var NewId := Head;
  if not ((Target = 'HEAD') and Head.IsZero) then
    NewId := ResolveCommit(Repo, Target);
  var NewTree := EmptyTree;
  if not NewId.IsZero then
    NewTree := Repo.Objects.ReadCommit(NewId).Tree;
  if Args.Has('soft') then
  begin
    if (CurrentOperation(Repo) = TOperation.Merging) or
        not Repo.Bare and TIndex.Create(Repo.IndexPath, Repo.WorkTree).HasConflicts then
      raise EPit.Create('Cannot do a soft reset in the middle of a merge.');
  end
  else
  begin
    Repo.NeedWorkTree;
    var Recursing := (Args.Has('hard') or Args.Has('keep')) and
        WantsRecursion(Repo, RecursionOption(Args));
    if Recursing then
      PrepareSubmodules(Repo, NewTree, Args.Has('hard'));
    var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
    var Checkout := TCheckout.Create(Repo, Index);
    var RefName := FullRefName(Repo, Target);
    if RefName = 'HEAD' then
      RefName := Repo.Refs.HeadBranch;
    Checkout.Describe(RefName, NewId);
    if Args.Has('keep') then
    begin
      if Index.HasConflicts or (CurrentOperation(Repo) = TOperation.Merging) then
        raise EPit.Create('Cannot do a keep reset in the middle of a merge.');
      try
        Checkout.Move(Repo.HeadTree, NewTree, TCheckoutReason.ByReset);
      except
        on E: EPit do
        begin
          Note('error: ' + E.Message);
          raise EPit.Create('Could not reset index file to revision ''' + Target + '''.');
        end;
      end;
      Checkout.ResetIndex(NewTree);
    end
    else if Args.Has('merge') then
      Checkout.Unstage(NewTree, 'Could not reset index file to revision ''' + Target + '''.')
    else if Args.Has('hard') then
      Checkout.Force(NewTree)
    else
      Checkout.ResetIndex(NewTree);
    Index.HasOtherEntries := not Index.HasMovedFiles;
    Index.Save;
    if Recursing then
      MoveSubmodules(Repo, Args.Has('hard'));
    if not Args.Has('hard') and not Args.Has('keep') and not Args.Has('merge') and
        not Args.Has('quiet') then
      ShowUnstaged(Checkout.Tree, Index);
  end;
  if not NewId.IsZero then
  begin
    if not Head.IsZero then
      Repo.Refs.UpdateDirect('ORIG_HEAD', Head, '');
    Repo.Refs.Update('HEAD', NewId, 'reset: moving to ' + Target);
    if Args.Has('hard') and not Args.Has('quiet') then
      EmitLine(
        'HEAD is now at ' + Repo.Objects.Abbreviate(NewId) + ' ' +
            Repo.Objects.ReadCommit(NewId).Subject
      );
  end;
  if not Args.Has('soft') then
  begin
    ClearOperation(Repo);
    // What rerere has noted about the merge belongs to it
    RemoveFile(Repo.GitPath('MERGE_RR'));
    EndMergeAutoStash(Repo, False);
  end;
end;

procedure RegisterBasic;
begin
  RegisterCommand('add', 'Put the contents of files into the index', RunAdd);
  RegisterCommand('rm', 'Remove files from the work tree and the index', RunRm);
  RegisterCommand('mv', 'Move or rename files', RunMv);
  RegisterCommand('status', 'Show what has changed', RunStatus);
  RegisterCommand('reset', 'Move the branch, and the index and files with it', RunReset);
end;

end.
