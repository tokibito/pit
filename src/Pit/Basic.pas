unit Pit.Basic;

// The everyday commands: add, rm, mv, status, commit, reset, diff, log, show.

interface

procedure RegisterBasic;

implementation

uses
  Pit.Base,
  Pit.Changes,
  Pit.Checkout,
  Pit.Combined,
  Pit.Command,
  Pit.CommitGraph,
  Pit.Committing,
  Pit.Dates,
  Pit.Files,
  Pit.Format,
  Pit.History,
  Pit.Ignore,
  Pit.Index,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.Patch,
  Pit.PathSpec,
  Pit.Refs,
  Pit.Repo,
  Pit.Revisions,
  Pit.Sparse,
  Pit.Status,
  Pit.SubmoduleCommands,
  Pit.Submodules,
  Pit.TreeScan,
  Pit.WorkTree,
  Puy.Console,
  System.Classes,
  System.Generics.Collections,
  System.SysUtils;

{ add, rm, mv }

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
begin
  var Changes := Tree.Changes(Index, Spec, False);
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
    'A|all u|update f|force n|dry-run v|verbose N|intent-to-add sparse'
  );
  var Repo := Context.Repo;
  Repo.NeedWorkTree;
  var Names := Args.All;
  Result := 0;
  if (Length(Names) = 0) and not Args.Has('all') and not Args.Has('update') then
  begin
    Note('Nothing specified, nothing added.'#10'hint: Maybe you wanted to say ''git add .''?');
    Exit;
  end;
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, not Args.Has('dry-run'));
  var Tree := TWorkTree.Create(Repo);
  var Ignore := TIgnore.Create(Repo);
  var Spec := TPathSpec.Create(Repo, Names);
  var Report: TProc<string> :=
      procedure(Text: string)
      begin
        if Args.Has('verbose') or Args.Has('dry-run') then
          EmitLine(Text);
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
      if Args.Has('dry-run') then
        Continue;
      var Old: TIndexEntry;
      var IsModule := Index.TryGet(Path, Old) and (Old.Mode = ModeSubmodule);
      Index.Remove(Path);
      if Args.Has('cached') then
        Continue;
      if IsModule then
      begin
        if IsDirectory(Repo.FullPath(Path) + '/.git') then
          AbsorbGitDir(Repo, Path);
        RemoveTree(Repo.FullPath(Path));
        RemoveModuleSection(Repo, Index, Path);
      end;
      Tree.Remove(Path);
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

// What --ignore-submodules says
function IgnoreInSubmodules(const Args: TArgs): string;
begin
  Result := Args.Get('ignore-submodules');
  if (Result = '') and Args.Has('ignore-submodules') then
    Result := 'all';
end;

{ status }

function RunStatus(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    's|short b|branch porcelain=? u|untracked-files=? ignored=? z long ignore-submodules=?'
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
  if Args.Has('short') or Args.Has('porcelain') or Args.Has('z') then
    Status.ShowShort(
      Args.Has('branch'),
      Args.Has('porcelain') or Args.Has('z'),
      Args.Has('z')
    )
  else
    Status.ShowLong(False);
  Result := 0;
end;

{ commit }

function ReadMessageFile(const Context: TContext; const Name: string): string;
begin
  if Name <> '-' then
    Exit(ReadText(Context.FullPath(Name)));
  var Lines := '';
  while not Eof do
    Lines := Lines + TConsole.ReadLine + NewLine;
  Result := Lines;
end;

function MergeParents(const Repo: TRepo): TArray<TOid>;
begin
  Result := [];
  if IsFile(Repo.GitPath('MERGE_HEAD')) then
    for var Line in Chomp(ReadText(Repo.GitPath('MERGE_HEAD'))).Split([NewLine]) do
      Result := Result + [TOid.Parse(Line)];
end;

function RunCommit(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'm|message= F|file= a|all amend allow-empty allow-empty-message C|reuse-message= author= ' +
        'date= q|quiet n|no-verify e|edit no-edit i|include o|only s|signoff reset-author ' +
        'dry-run v|verbose no-gpg-sign no-status'
  );
  var Repo := Context.Repo;
  Repo.NeedWorkTree;
  var Head := Repo.HeadCommit;
  var Amend := Args.Has('amend');
  if Amend and Head.IsZero then
    raise EPit.Create('You have nothing to amend.');
  var Operation := CurrentOperation(Repo);
  if Amend and (Operation = TOperation.Merging) then
    raise EPit.Create('You are in the middle of a merge -- cannot amend.');
  if Amend and (Operation = TOperation.CherryPicking) then
    raise EPit.Create('You are in the middle of a cherry-pick -- cannot amend.');

  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
  var Tree := TWorkTree.Create(Repo);
  var Silent: TProc<string> :=
      procedure(Text: string)
      begin
      end;
  var Paths := Args.All;
  // The index that is committed: another one when only some paths are
  var Partial: TIndex := nil;
  if Length(Paths) > 0 then
  begin
    if Args.Has('all') then
      raise EPit.CreateFmt('paths ''%s ...'' with -a does not make sense', [Paths[0]]);
    var Spec := TPathSpec.Create(Repo, Paths);
    if not Args.Has('include') then
    begin
      if Operation = TOperation.Merging then
        raise EPit.Create('cannot do a partial commit during a merge.');
      if Operation = TOperation.CherryPicking then
        raise EPit.Create('cannot do a partial commit during a cherry-pick.');
      Partial := TIndex.Create('', '');
      for var Item in FlattenTree(Repo.Objects, Repo.HeadTree) do
      begin
        Spec.Matches(Item.Path);
        Partial.Put(MakeEntry(Item.Path, Item.Mode, Item.Id));
      end;
    end;
    for var Entry in Index.Entries do
      Spec.Matches(Entry.Path);
    if not Args.Has('include') then
      Spec.CheckAllMatched;
    UpdateTracked(Repo, Index, Tree, Spec, Silent);
    if Partial <> nil then
    begin
      for var Entry in Partial.Entries do
        if Spec.Matches(Entry.Path) and not Index.Contains(Entry.Path) then
          Partial.Remove(Entry.Path);
      for var Entry in Index.Entries do
        if Spec.Matches(Entry.Path) then
          Partial.Put(Entry);
    end;
  end
  else if Args.Has('all') then
    UpdateTracked(Repo, Index, Tree, TPathSpec.Create(Repo, []), Silent);
  var Committed := Index;
  if Partial <> nil then
    Committed := Partial;
  if Committed.HasConflicts then
  begin
    for var Path in Committed.UnmergedPaths do
      EmitLine('U'#9 + Path);
    raise EPit.CreateError(
      'Committing is not possible because you have unmerged files.'#10 +
          'hint: Fix them up in the work tree, and then use ''git add/rm <file>'''#10 +
          'hint: as appropriate to mark resolution and make a commit.'#10 +
          'fatal: Exiting because of an unresolved conflict.',
      128
    );
  end;

  var Details := Default(TCommitDetails);
  Details.Head := Head;
  Details.Tree := WriteTreeOf(Committed, Repo.Objects);
  var Old: TCommit := nil;
  if Amend then
    Old := Repo.Objects.ReadCommit(Head);
  if Amend then
    Details.Parents := Old.Parents
  else if not Head.IsZero then
    Details.Parents := [Head] + MergeParents(Repo);

  if not Args.Has('allow-empty') and (Operation <> TOperation.Merging) then
  begin
    var ParentTree := EmptyTree;
    if Length(Details.Parents) > 0 then
      ParentTree := Repo.Objects.ReadCommit(Details.Parents[0]).Tree;
    // The first commit may not be empty either; an amended merge may
    if (Details.Tree = ParentTree) and (Length(Details.Parents) < 2) then
    begin
      if Amend then
      begin
        if Repo.Refs.HeadBranch <> '' then
          EmitLine('On branch ' + ShortRefName(Repo.Refs.HeadBranch));
        EmitLine('No changes');
        Note(
          'You asked to amend the most recent commit, but doing so would make'#10 +
              'it empty. You can repeat your command with --allow-empty, or you can'#10 +
              'remove the commit entirely with "git reset HEAD^".'
        );
        Exit(1);
      end;
      // Of the index that would have been committed, also with --quiet
      TStatus.Create(
        Repo,
        TPathSpec.Create(Repo, []),
        True,
        TUntrackedMode.Normal,
        False,
        Index
      ).ShowLong(True);
      Exit(1);
    end;
  end;
  // An index that stays as it is does not have to be locked while the user writes the message.
  // Others may change it from now on: it must not be saved again.
  var ChangesIndex := (Length(Paths) > 0) or Args.Has('all');
  if not ChangesIndex and not Args.Has('dry-run') then
    Index.Save;

  // The message
  var Message := '';
  var Edited := Args.Has('edit');
  for var Text in Args.GetAll('message') do
  begin
    if Message <> '' then
      Message := Message + NewLine;
    Message := Message + Chomp(Text) + NewLine;
  end;
  var Reused: TCommit := nil;
  if Args.Has('reuse-message') then
    Reused := Repo.Objects.ReadCommit(ResolveCommit(Repo, Args.Get('reuse-message')));
  if Args.Has('file') then
    Message := ReadMessageFile(Context, Args.Get('file'))
  else if Reused <> nil then
    Message := Reused.Message
  else if not Args.Has('message') then
  begin
    Edited := not Args.Has('no-edit');
    if Amend then
      Message := Old.Message
    else if IsFile(Repo.GitPath('MERGE_MSG')) then
      Message := ReadText(Repo.GitPath('MERGE_MSG'));
  end;
  if Edited then
    Message := CleanMessage(EditText(Repo, Repo.GitPath('COMMIT_EDITMSG'), Message), True)
  else
    // Lines with # are only taken for comments after an editor
    Message := CleanMessage(Message);
  if Args.Has('signoff') then
  begin
    var Line := 'Signed-off-by: ' +
        Repo.CommitterIdent.Substring(0, Repo.CommitterIdent.IndexOf('>') + 1);
    if not Message.Contains(Line) then
      Message := Message + NewLine + Line + NewLine;
  end;
  if (Message = '') and not Args.Has('allow-empty-message') then
  begin
    Note('Aborting commit due to empty commit message.');
    Exit(1);
  end;
  Details.Message := Message;

  // The author
  if Reused <> nil then
    Details.Author := Reused.Author
  else if Amend and not Args.Has('reset-author') then
    Details.Author := Old.Author
  else if Operation = TOperation.CherryPicking then
    Details.Author := Repo.Objects.ReadCommit(
      Resolve(Repo, 'CHERRY_PICK_HEAD')
    ).Author
  else
    Details.Author := Repo.AuthorIdent;
  var Name: string;
  var Email: string;
  var Time: Int64;
  var Zone: string;
  SplitIdent(Details.Author, Name, Email, Time, Zone);
  var Date := Time.ToString + ' ' + Zone;
  if Args.Has('author') then
  begin
    var Given := Args.Get('author');
    if not Given.Contains('<') then
      raise EPit.CreateFmt(
        '--author ''%s'' is not ''Name <email>'' and matches no existing author',
        [Given]
      );
    var UnusedTime: Int64;
    var UnusedZone: string;
    SplitIdent(Given, Name, Email, UnusedTime, UnusedZone);
  end;
  if Args.Has('date') then
    Date := ParseDate(Args.Get('date'));
  Details.Author := Name + ' <' + Email + '> ' + Date;

  Details.Action := 'commit';
  if Amend then
    Details.Action := 'commit (amend)'
  else if Head.IsZero then
    Details.Action := 'commit (initial)'
  else if Operation = TOperation.Merging then
    Details.Action := 'commit (merge)'
  else if Operation = TOperation.CherryPicking then
    Details.Action := 'commit (cherry-pick)';
  Details.Verbose := not Args.Has('quiet');
  Details.ShowDate := Amend or Args.Has('date') or (Reused <> nil) or
      (Operation = TOperation.CherryPicking);
  if Args.Has('dry-run') then
    Exit(0);
  MakeCommit(Repo, Details);
  if ChangesIndex then
    Index.Save;
  ClearOperation(Repo);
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
    'soft mixed hard keep q|quiet recurse-submodules=? no-recurse-submodules'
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
  Result := 0;
  if Length(Paths) > 0 then
  begin
    var Kinds: TArray<string> := ['soft', 'hard', 'keep'];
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
        var Entry: TIndexEntry;
        if not Index.TryGet(Item.Path, Entry) or (Entry.Id <> Item.Id) or
            (Entry.Mode <> Item.Mode) then
          Index.Put(MakeEntry(Item.Path, Item.Mode, Item.Id));
      end;
    finally
      Files.Free;
    end;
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
    if CurrentOperation(Repo) = TOperation.Merging then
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
    else if Args.Has('hard') then
      Checkout.Force(NewTree)
    else
      Checkout.ResetIndex(NewTree);
    Index.Save;
    if Recursing then
      MoveSubmodules(Repo, Args.Has('hard'));
    if not Args.Has('hard') and not Args.Has('keep') and not Args.Has('quiet') then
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
    ClearOperation(Repo);
end;

{ diff, log, show }

const
  ShowFlags = ' p|u|patch stat shortstat numstat summary name-only name-status raw U|unified= ' +
      'full-index M|find-renames=? no-renames s|no-patch minimal no-color no-ext-diff cc c ' +
      'submodule=? ignore-submodules=? ';

function ParseShowOptions(const Repo: TRepo; const Args: TArgs): TShowOptions;
begin
  Result := TShowOptions.Default;
  Result.Patch := Args.Has('patch') or Args.Has('unified');
  Result.Stat := Args.Has('stat');
  Result.ShortStat := Args.Has('shortstat');
  Result.NumStat := Args.Has('numstat');
  Result.Summary := Args.Has('summary');
  Result.NameOnly := Args.Has('name-only');
  Result.NameStatus := Args.Has('name-status');
  Result.Raw := Args.Has('raw');
  Result.FullIndex := Args.Has('full-index');
  Result.Context := Args.GetInt('unified', 3);
  Result.Submodule := Repo.Config.Get('diff.submodule', 'short');
  if Args.Has('submodule') then
    Result.Submodule := Args.Get('submodule');
  if Result.Submodule = '' then
    Result.Submodule := 'log';
  if (Result.Submodule <> 'short') and (Result.Submodule <> 'log') and
      (Result.Submodule <> 'diff') then
    raise EPit.CreateError(
      'failed to parse --submodule option parameter: ''' + Result.Submodule + '''',
      129
    );
  var Setting := Repo.Config.Get('diff.renames', 'true').ToLower;
  if (Setting = 'false') or (Setting = 'no') or (Setting = '0') then
    Result.RenameScore := 0;
  if Args.Has('find-renames') then
  begin
    Result.RenameScore := DefaultRenameScore;
    var Text := Args.Get('find-renames');
    if Text <> '' then
      if Text.EndsWith('%') then
        Result.RenameScore := StrToInt(Text.Substring(0, Length(Text) - 1))
      else
        // The digits of a fraction
        Result.RenameScore := Round(100 * Double.Parse('0.' + Text));
  end;
  if Args.Has('no-renames') then
    Result.RenameScore := 0;
end;

function FilterChanges(const Changes: TArray<TChange>; const Spec: TPathSpec): TArray<TChange>;
begin
  if (Spec = nil) or Spec.IsEmpty then
    Exit(Changes);
  var Kept := TVec<TChange>.Create;
  for var Change in Changes do
    if Spec.Matches(Change.Path) then
      Kept.Add(Change);
  Result := Kept.ToArray;
end;

function WithRenames(
  const Repo: TRepo;
  const Changes: TArray<TChange>;
  const Options: TShowOptions;
  const ReadNew: TContentReader = nil
): TArray<TChange>;
begin
  if Options.RenameScore = 0 then
    Exit(Changes);
  Result := DetectRenames(Repo.Objects, Changes, Options.RenameScore, True, nil, ReadNew);
end;

// Splits the free arguments into revisions and paths
procedure SplitArguments(
  const Repo: TRepo;
  const Args: TArgs;
  out Names, Paths: TArray<string>
);
begin
  Names := [];
  Paths := Args.AfterDashes;
  for var I := 0 to High(Args.Free) do
  begin
    var Text := Args.Free[I];
    var Probe := Default(TRevisionSet);
    if TryAddRevision(Repo, Text, Probe) then
    begin
      Names := Names + [Text];
      Continue;
    end;
    var Id: TOid;
    if TryResolve(Repo, Text, Id) then
    begin
      Names := Names + [Text];
      Continue;
    end;
    if Args.HasDashes then
      raise EPit.CreateFmt('bad revision ''%s''', [Text]);
    // From the first path on there are only paths
    for var Path in Copy(Args.Free, I, Length(Args.Free)) do
    begin
      if not StateOf(Repo.FullPath(RepoPath(Repo, Path))).Exists and (Path.IndexOf('*') < 0) then
        raise UnknownRevision(Path);
      Paths := Paths + [Path];
    end;
    Exit;
  end;
end;

// The tracked files as they are in the work tree
function WorkTreeFiles(const Repo: TRepo; const Index: TIndex; const Tree: TWorkTree): TArray<
  TFileEntry
>;
begin
  var Changed := TDictionary<string, TChange>.Create;
  try
    for var Change in Tree.Changes(Index, nil, False) do
      Changed.Add(Change.Path, Change);
    var Files := TVec<TFileEntry>.Create;
    for var Entry in Index.Entries do
    begin
      var Item := Default(TFileEntry);
      Item.Path := Entry.Path;
      if Entry.Stage > 0 then
      begin
        // The file of a conflict counts as it is, whatever the index has
        var State := StateOf(Repo.FullPath(Entry.Path));
        if (Files.Count > 0) and (Files.Last.Path = Entry.Path) or not State.Exists or
            (State.Kind = TFileKind.fkDirectory) then
          Continue;
        Item.Mode := Tree.ModeOf(State);
        Item.Id := HashObject(TObjectKind.Blob, Tree.ReadContents(Entry.Path, State));
        Files.Add(Item);
        Continue;
      end;
      Item.Mode := Entry.Mode;
      Item.Id := Entry.Id;
      var Change: TChange;
      if Changed.TryGetValue(Entry.Path, Change) then
      begin
        if Change.Status = 'D' then
          Continue;
        Item.Mode := Change.NewMode;
        Item.Id := Change.NewId;
      end;
      Files.Add(Item);
    end;
    Result := Files.ToArray;
  finally
    Changed.Free;
  end;
end;

// An unmerged path in a list: U, and how the file differs from our version
function UnmergedChanges(
  const Repo: TRepo;
  const Index: TIndex;
  const Tree: TWorkTree;
  const Path: string
): TArray<TChange>;
begin
  var Change := Default(TChange);
  Change.Status := 'U';
  Change.Path := Path;
  var State := StateOf(Repo.FullPath(Path));
  var IsThere := State.Exists and (State.Kind <> TFileKind.fkDirectory);
  if IsThere then
    Change.NewMode := Tree.ModeOf(State);
  Result := [Change];
  var Ours: TIndexEntry;
  if not Index.TryGetStage(Path, 2, Ours) then
    Exit;
  Change.OldPath := Path;
  Change.OldMode := Ours.Mode;
  Change.OldId := Ours.Id;
  Change.NewMode := 0;
  if not IsThere then
    Change.Status := 'D'
  else
  begin
    Change.NewMode := Tree.ModeOf(State, Ours.Mode);
    Change.NewId := HashObject(TObjectKind.Blob, Tree.ReadContents(Path, State));
    if (Change.NewId = Ours.Id) and (Change.NewMode = Ours.Mode) then
      Exit;
    Change.Status := 'M';
    if (Change.NewMode and $F000) <> (Ours.Mode and $F000) then
      Change.Status := 'T';
  end;
  Result := Result + [Change];
end;

// The patch of an unmerged path: against both sides when there are two
// Shows how the file differs from both sides. False when one of the three is missing.
function ShowUnmerged(
  const Repo: TRepo;
  const Index: TIndex;
  const Tree: TWorkTree;
  const Path: string
): Boolean;
begin
  var Parents: TArray<TParentFile> := [];
  for var Stage := 2 to 3 do
  begin
    var Entry: TIndexEntry;
    if not Index.TryGetStage(Path, Stage, Entry) then
      Exit(False);
    var Parent := Default(TParentFile);
    Parent.Mode := Entry.Mode;
    Parent.Id := Entry.Id;
    if Entry.Mode = ModeSubmodule then
    begin
      // Without its commit there is nothing to compare
      EmitLine('diff --cc ' + QuotePath(Path));
      var Other: TIndexEntry;
      Index.TryGetStage(Path, 3, Other);
      EmitLine(
        'index ' + Repo.Objects.Abbreviate(Entry.Id) + ',' + Repo.Objects.Abbreviate(Other.Id) +
            '..' + Repo.Objects.Abbreviate(TOid.Zero)
      );
      EmitLine('--- ' + QuotePath('a/' + Path));
      EmitLine('+++ ' + QuotePath('b/' + Path));
      Exit(True);
    end;
    Parent.Data := Repo.Objects.ReadBlob(Entry.Id);
    Parents := Parents + [Parent];
  end;
  var State := StateOf(Repo.FullPath(Path));
  if not State.Exists or (State.Kind = TFileKind.fkDirectory) then
    Exit(False);
  Result := True;
  ShowCombined(
    Repo,
    Path,
    Parents,
    Tree.ModeOf(State),
    TOid.Zero,
    Tree.ReadContents(Path, State)
  );
end;

function RunDiff(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    ShowFlags + 'cached staged quiet exit-code R merge-base'
  );
  var Repo := Context.Repo;
  var Options := ParseShowOptions(Repo, Args);
  if not Options.HasAny and not Args.Has('no-patch') then
    Options.Patch := True;
  var Names: TArray<string>;
  var Paths: TArray<string>;
  SplitArguments(Repo, Args, Names, Paths);
  var Spec := TPathSpec.Create(Repo, Paths);
  var Changes: TArray<TChange> := [];
  var Reader: TContentReader := nil;
  var Combined: TProc<TChange> := nil;
  var Shown := False;
  var Cached := Args.Has('cached') or Args.Has('staged');

  var Trees: TArray<TOid> := [];
  for var Name in Names do
  begin
    if Name.Contains('..') then
    begin
      var Revisions := Default(TRevisionSet);
      TryAddRevision(Repo, Name, Revisions);
      // `A..B` compares A and B, `A...B` their common ancestor and B
      Trees := [
        Repo.Objects.Peel(Revisions.Hidden[0], TObjectKind.Tree),
        Repo.Objects.Peel(Revisions.Shown[High(Revisions.Shown)], TObjectKind.Tree)
      ];
    end
    else
      Trees := Trees + [ResolveKind(Repo, Name, TObjectKind.Tree)];
  end;
  if Length(Trees) > 2 then
    raise EPit.CreateError('comparing more than two revisions is not supported', 129);
  if Length(Trees) = 2 then
    Changes := DiffTrees(Repo.Objects, Trees[0], Trees[1])
  else if Cached then
  begin
    var Tree := Repo.HeadTree;
    if Length(Trees) = 1 then
      Tree := Trees[0];
    var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
    Changes := DiffTreeIndex(Repo.Objects, Tree, Index);
    var Unmerged := Index.UnmergedPaths;
    if Length(Unmerged) > 0 then
    begin
      var Known := TDictionary<string, TFileEntry>.Create;
      try
        for var Item in FlattenTree(Repo.Objects, Tree) do
          Known.Add(Item.Path, Item);
        for var Path in Unmerged do
        begin
          var Change := Default(TChange);
          Change.Status := 'U';
          Change.Path := Path;
          var Old: TFileEntry;
          if Known.TryGetValue(Path, Old) then
          begin
            Change.OldMode := Old.Mode;
            Change.OldId := Old.Id;
          end;
          Changes := Changes + [Change];
        end;
      finally
        Known.Free;
      end;
    end;
    SortChanges(Changes);
  end
  else
  begin
    Repo.NeedWorkTree;
    var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
    var Tree := TWorkTree.Create(Repo);
    Tree.IgnoreInSubmodules := IgnoreInSubmodules(Args);
    Reader :=
        function(const Change: TChange): TBytes
        begin
          // One that is left out of the work tree counts as unchanged
          var Entry: TIndexEntry;
          if Index.TryGet(Change.Path, Entry) and Entry.SkipWorktree then
            Exit(Repo.Objects.ReadBlob(Entry.Id));
          Result := Tree.ReadContents(Change.Path, StateOf(Repo.FullPath(Change.Path)));
        end;
    if Length(Trees) = 1 then
      Changes := DiffFiles(
        FlattenTree(Repo.Objects, Trees[0]),
        WorkTreeFiles(Repo, Index, Tree)
      )
    else
    begin
      Changes := Tree.Changes(Index, nil, True);
      // The combined patches come before everything else
      for var Path in Index.UnmergedPaths do
        if not Options.Patch or not Spec.IsEmpty and not Spec.Matches(Path) or
            Args.Has('quiet') or not ShowUnmerged(Repo, Index, Tree, Path) then
          Changes := Changes + UnmergedChanges(Repo, Index, Tree, Path)
        else
          Shown := True;
      SortChanges(Changes);
      Combined :=
          procedure(Change: TChange)
          begin
            EmitLine('* Unmerged path ' + QuotePath(Change.Path));
          end;
    end;
  end;
  Changes := FilterChanges(Changes, Spec);
  if Args.Has('R') then
    raise EPit.CreateError('-R is not supported', 129);
  Changes := WithRenames(Repo, Changes, Options, Reader);
  if not Args.Has('quiet') then
    ShowChanges(Repo, Changes, Options, Reader, Combined);
  Result := 0;
  if (Args.Has('quiet') or Args.Has('exit-code')) and (Shown or (Length(Changes) > 0)) then
    Result := 1;
end;

function CommitChanges(const Repo: TRepo; const Commit: TCommit): TArray<TChange>;
begin
  var OldTree := TOid.Zero;
  if Length(Commit.Parents) > 0 then
    OldTree := Repo.Objects.ReadCommit(Commit.Parents[0]).Tree;
  Result := DiffTrees(Repo.Objects, OldTree, Commit.Tree);
end;

const
  LogFlags = ShowFlags + 'n|max-count= skip= # oneline pretty=? format= abbrev-commit ' +
      'no-abbrev-commit reverse merges no-merges first-parent all branches tags date= decorate=? ' +
      'no-decorate topo-order date-order count author= grep= since= until= parents ' +
      'not';

function FormatFrom(const Repo: TRepo; const Args: TArgs): TCommitFormat;
begin
  var Name := Args.Get('format', Args.Get('pretty', ''));
  var Abbreviate := Args.Has('abbrev-commit');
  if Args.Has('oneline') then
  begin
    Name := 'oneline';
    Abbreviate := True;
  end;
  if Name = '' then
    Name := 'medium';
  if Args.Has('no-abbrev-commit') then
    Abbreviate := False;
  var Dates := Args.Get('date', 'default');
  Result := TCommitFormat.Create(
    Repo,
    Name,
    Abbreviate,
    Dates.StartsWith('iso'),
    Args.Has('decorate') and (Args.Get('decorate') <> 'no')
  );
end;

// Whether options name references to start from
function HasGroups(const Args: TArgs): Boolean;
begin
  Result := False;
  var Options: TArray<string> := ['all', 'branches', 'tags'];
  for var Name in Options do
    Result := Result or Args.Has(Name) or Args.Has('not:' + Name);
end;

procedure CollectRevisions(
  const Repo: TRepo;
  const Args: TArgs;
  const Names: TArray<string>;
  var Revisions: TRevisionSet
);
begin
  for var Name in Names do
    if not TryAddRevision(Repo, Name, Revisions) then
      raise UnknownRevision(Name);
  var AddGroups: TFunc<string, TArray<TOid>> :=
      function(Before: string): TArray<TOid>
      begin
        Result := [];
        var Groups: TArray<string> := [];
        if Args.Has(Before + 'all') then
          Groups := ['refs/']
        else
        begin
          if Args.Has(Before + 'branches') then
            Groups := Groups + ['refs/heads/'];
          if Args.Has(Before + 'tags') then
            Groups := Groups + ['refs/tags/'];
        end;
        for var Group in Groups do
          for var Item in Repo.Refs.List(Group) do
          begin
            var Id: TOid;
            if Repo.Objects.TryPeel(Item.Id, TObjectKind.Commit, Id) then
              Result := Result + [Id];
          end;
        if Args.Has(Before + 'all') and not Repo.HeadCommit.IsZero then
          Result := Result + [Repo.HeadCommit];
      end;
  Revisions.Shown := Revisions.Shown + AddGroups('');
  Revisions.Hidden := Revisions.Hidden + AddGroups('not:');
  if (Length(Names) = 0) and not HasGroups(Args) then
  begin
    if Repo.HeadCommit.IsZero then
      raise EPit.CreateFmt(
        'your current branch ''%s'' does not have any commits yet',
        [ShortRefName(Repo.Refs.HeadBranch)]
      );
    Revisions.Shown := [Repo.HeadCommit];
  end;
end;

// Whether the path is the same in both trees
function SameEntry(
  const Objects: TObjectStore;
  const OldTree, NewTree: TOid;
  const Path: string
): Boolean;
begin
  Result := False;
  var OldTop := OldTree;
  var NewTop := NewTree;
  var Rest := Path;
  while True do
  begin
    var Slash := Rest.IndexOf('/');
    var Name := Rest;
    if Slash >= 0 then
      Name := Rest.Substring(0, Slash);
    var Old: TTreeEntry;
    var New: TTreeEntry;
    var HasOld := Objects.FindInTree(OldTop, Name, Old);
    var HasNew := Objects.FindInTree(NewTop, Name, New);
    if not HasOld and not HasNew or (Old.Id = New.Id) and (Old.Mode = New.Mode) then
      Exit(True);
    if Slash < 0 then
      Exit(False);
    Rest := Rest.Substring(Slash + 1);
    // A file has nothing below it
    if not Old.IsTree or not New.IsTree then
    begin
      var Found: TTreeEntry;
      Exit(
        not (Old.IsTree and Objects.FindInTree(Old.Id, Rest, Found)) and
            not (New.IsTree and Objects.FindInTree(New.Id, Rest, Found))
      );
    end;
    OldTop := Old.Id;
    NewTop := New.Id;
  end;
end;

// Whether the files that match are the same in both trees
function SameIn(const Repo: TRepo; const OldTree, NewTree: TOid; const Spec: TPathSpec): Boolean;
begin
  if OldTree = NewTree then
    Exit(True);
  // Plain paths are looked up in both trees
  var IsPlain := not OldTree.IsZero;
  for var Item in Spec.Items do
    IsPlain := IsPlain and not Item.Wild and not Item.Excluded and (Item.Path <> '');
  if IsPlain then
  begin
    for var Item in Spec.Items do
      if not SameEntry(Repo.Objects, OldTree, NewTree, Item.Path) then
        Exit(False);
    Exit(True);
  end;
  // Only the directories that lead to the paths are read
  var Filter: TPathFilter :=
      function(const Path: string; IsDirectory: Boolean): Boolean
      begin
        if IsDirectory then
          Result := Spec.CanMatchBelow(Path)
        else
          Result := Spec.Matches(Path);
      end;
  Result := Length(FilterChanges(DiffTrees(Repo.Objects, OldTree, NewTree, Filter), Spec)) = 0;
end;

// Tells from the filters of the commit graph that a commit is like its first parent. Nil when the
// paths are patterns, which the filters do not know.
function FilterTest(const Repo: TRepo; const Spec: TPathSpec): TFunc<TCommit, Boolean>;
begin
  var Hashes: TArray<TPathHash> := [];
  for var Item in Spec.Items do
  begin
    if Item.Wild or Item.Excluded or (Item.Path = '') then
      Exit(nil);
    Hashes := Hashes + [TPathHash.Create(Item.Path)];
  end;
  if (Length(Hashes) = 0) or (Repo.Objects.Graph = nil) or
      not Repo.Config.GetBool('commitgraph.readchangedpaths', True) then
    Exit(nil);
  Result :=
      function(Commit: TCommit): Boolean
      begin
        if Commit.Position < 0 then
          Exit(False);
        var Filter := Repo.Objects.Graph.FilterAt(Commit.Position);
        for var Hash in Hashes do
          if FilterMayHave(Filter, Hash) then
            Exit(False);
        Result := True;
      end;
end;

function WalkOptions(const Repo: TRepo; const Args: TArgs; const Spec: TPathSpec): TWalkOptions;
begin
  Result := Default(TWalkOptions);
  var Unchanged := FilterTest(Repo, Spec);
  // Whether the commit has the same files as one of its parents
  var IsLike: TFunc<TCommit, Integer, Boolean> :=
      function(Commit: TCommit; Number: Integer): Boolean
      begin
        if (Number = 0) and Assigned(Unchanged) and Unchanged(Commit) then
          Exit(True);
        Result := SameIn(
          Repo,
          Repo.Objects.ReadCommit(Commit.Parents[Number]).Tree,
          Commit.Tree,
          Spec
        );
      end;
  if Args.Has('topo-order') or Args.Has('date-order') then
    Result.Order := TWalkOrder.Topological;
  Result.Reversed := Args.Has('reverse');
  Result.FirstParent := Args.Has('first-parent');
  Result.MaxCount := Args.GetInt('max-count', Args.GetInt('#', -1));
  Result.Skip := Args.GetInt('skip', 0);
  var Since: Int64 := 0;
  var Until_: Int64 := High(Int64);
  if Args.Has('since') then
    Since := Int64.Parse(ParseDate(Args.Get('since')).Split([' '])[0]);
  if Args.Has('until') then
    Until_ := Int64.Parse(ParseDate(Args.Get('until')).Split([' '])[0]);
  Result.Filter :=
      function(Commit: TCommit): Boolean
      begin
        if Args.Has('merges') and (Length(Commit.Parents) < 2) then
          Exit(False);
        if Args.Has('no-merges') and (Length(Commit.Parents) > 1) then
          Exit(False);
        if (Commit.Time < Since) or (Commit.Time > Until_) then
          Exit(False);
        if Args.Has('author') and not Commit.Author.Contains(Args.Get('author')) then
          Exit(False);
        if Args.Has('grep') and not Commit.Message.Contains(Args.Get('grep')) then
          Exit(False);
        if Spec.IsEmpty then
          Exit(True);
        // A commit that is like one of its parents is left out
        if Length(Commit.Parents) = 0 then
          Exit(not SameIn(Repo, TOid.Zero, Commit.Tree, Spec));
        for var I := 0 to High(Commit.Parents) do
          if IsLike(Commit, I) then
            Exit(False);
        Result := True;
      end;
  if not Spec.IsEmpty then
    Result.Follow :=
        function(Commit: TCommit): TArray<TOid>
        begin
          Result := Commit.Parents;
          // The history of a merge that took over one side is the history of that side
          if Length(Commit.Parents) > 1 then
            for var I := 0 to High(Commit.Parents) do
              if IsLike(Commit, I) then
                Exit([Commit.Parents[I]]);
        end;
end;

// The files of a merge that are not as in one of its parents
procedure ShowMergeCombined(const Repo: TRepo; const Commit: TCommit; const Spec: TPathSpec);
begin
  // The changes against each parent by path
  var Changes := TDictionary<string, TArray<TChange>>.Create;
  try
    for var Parent in Commit.Parents do
      for var Change in FilterChanges(
        DiffTrees(Repo.Objects, Repo.Objects.ReadCommit(Parent).Tree, Commit.Tree),
        Spec
      ) do
      begin
        var Old: TArray<TChange>;
        if not Changes.TryGetValue(Change.Path, Old) then
          Old := [];
        Changes.AddOrSetValue(Change.Path, Old + [Change]);
      end;
    var Paths := Changes.Keys.ToArray;
    TArray.Sort<string>(Paths);
    for var Path in Paths do
    begin
      var Items := Changes[Path];
      if Length(Items) < Length(Commit.Parents) then
        Continue;
      var Parents: TArray<TParentFile> := [];
      for var Change in Items do
      begin
        var Parent := Default(TParentFile);
        Parent.Mode := Change.OldMode;
        Parent.Id := Change.OldId;
        if Change.OldMode <> 0 then
          Parent.Data := Repo.Objects.ReadBlob(Change.OldId);
        Parents := Parents + [Parent];
      end;
      var Data: TBytes := [];
      if Items[0].NewMode <> 0 then
        Data := Repo.Objects.ReadBlob(Items[0].NewId);
      ShowCombined(Repo, Path, Parents, Items[0].NewMode, Items[0].NewId, Data);
    end;
  finally
    Changes.Free;
  end;
end;

procedure ShowCommit(
  const Repo: TRepo;
  const Commit: TCommit;
  const Format: TCommitFormat;
  const Options: TShowOptions;
  const Spec: TPathSpec;
  WithMerges: Boolean
);
begin
  Emit(Format.Show(Commit));
  if Length(Commit.Parents) > 1 then
  begin
    if WithMerges and (Options.Stat or Options.ShortStat or Options.NumStat or Options.Summary) then
    begin
      // Numbers are against the first parent
      var Numbers := Options;
      Numbers.Patch := False;
      if Format.IsLong then
        EmitLine('');
      ShowChanges(
        Repo,
        WithRenames(Repo, FilterChanges(CommitChanges(Repo, Commit), Spec), Options),
        Numbers
      );
    end;
    if WithMerges and Options.Patch then
    begin
      if Format.IsLong then
        EmitLine('');
      ShowMergeCombined(Repo, Commit, Spec);
    end;
    Exit;
  end;
  if not Options.HasAny then
    Exit;
  var Changes := WithRenames(Repo, FilterChanges(CommitChanges(Repo, Commit), Spec), Options);
  if Length(Changes) = 0 then
    Exit;
  if Format.Separated then
    EmitLine('')
  else if Format.IsLong then
    // Statistics before a patch are after a line of their own
    if Options.Patch and Options.Stat then
      EmitLine('---')
    else
      EmitLine('')
  else if not Format.IsOneLine then
    EmitLine('');
  ShowChanges(Repo, Changes, Options);
end;

function RunLog(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, LogFlags);
  var Repo := Context.Repo;
  var Names: TArray<string>;
  var Paths: TArray<string>;
  SplitArguments(Repo, Args, Names, Paths);
  var Revisions := Default(TRevisionSet);
  CollectRevisions(Repo, Args, Names, Revisions);
  var Format := FormatFrom(Repo, Args);
  var Options := ParseShowOptions(Repo, Args);
  var Spec := TPathSpec.Create(Repo, Paths);
  var IsFirst := True;
  for var Commit in WalkCommits(
    Repo.Objects,
    Revisions.Shown,
    Revisions.Hidden,
    WalkOptions(Repo, Args, Spec)
  ) do
  begin
    if not IsFirst and (Format.IsLong or Format.Separated) then
      EmitLine('');
    IsFirst := False;
    ShowCommit(Repo, Commit, Format, Options, Spec, Args.Has('cc') or Args.Has('c'));
  end;
  Result := 0;
end;

// The lines of `--objects`: tags that were named, then trees and files in the order in which the
// commits show them first
function ObjectsOf(
  const Repo: TRepo;
  const Names: TArray<string>;
  const Commits: TArray<TCommit>;
  const Hidden: TArray<TOid>;
  const Spec: TPathSpec
): TArray<string>;
begin
  var Lines := TVec<string>.Create;
  var Seen := THashSet<TOid>.Create;
  try
    var AddTree: TProc<TOid, string, Boolean> := nil;
    var HasSpec := not Spec.IsEmpty;
    var Scan := TTreeScan.Create;
    AddTree :=
        procedure(Id: TOid; Path: string; IsShown: Boolean)
        begin
          if not Seen.Add(Id) then
            Exit;
          if IsShown then
            Lines.Add(Id.ToHex + ' ' + Path);
          var Prefix := Path;
          if Path <> '' then
            Prefix := Path + '/';
          // Most entries were seen before: only the names of the others are read
          var Data := Repo.Objects.ReadKind(Id, TObjectKind.Tree);
          var Cursor := TTreeCursor.Create(Data);
          for var Start in Scan.NewEntries(Path, Data) do
          begin
            Cursor.MoveTo(Start);
            if Cursor.IsSubmodule then
              Continue;
            var Entry := Cursor.Id;
            if Seen.Contains(Entry) then
              Continue;
            var Below := Prefix + Cursor.Name;
            if Cursor.IsTree then
            begin
              if not IsShown or not HasSpec or Spec.CanMatchBelow(Below) then
                AddTree(Entry, Below, IsShown);
            end
            else if (not IsShown or not HasSpec or Spec.Matches(Below)) and Seen.Add(Entry) and
                IsShown then
              Lines.Add(Entry.ToHex + ' ' + Below);
          end;
        end;
    for var Name in Names do
    begin
      var Id: TOid;
      if TryResolve(Repo, Name, Id) and (Repo.Objects.Read(Id).Kind = TObjectKind.Tag) and
          Seen.Add(Id) then
        Lines.Add(Id.ToHex + ' ' + Repo.Objects.ReadTag(Id).Name);
    end;
    if Length(Hidden) > 0 then
    begin
      // What the commits at the border have is known to the reader of the list
      var Border := THashSet<TOid>.Create;
      var Reached := Reachable(Repo.Objects, Hidden);
      try
        for var Id in Hidden do
          Border.Add(Id);
        for var Commit in Commits do
          for var Parent in Commit.Parents do
            if Reached.Contains(Parent) then
              Border.Add(Parent);
        for var Id in Border.ToArray do
          AddTree(Repo.Objects.ReadCommit(Id).Tree, '', False);
      finally
        Border.Free;
        Reached.Free;
      end;
    end;
    for var Commit in Commits do
      AddTree(Commit.Tree, '', True);
    Result := Lines.ToArray;
  finally
    Seen.Free;
  end;
end;

function RunRevList(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, LogFlags + ' objects');
  var Repo := Context.Repo;
  var Names: TArray<string>;
  var Paths: TArray<string>;
  SplitArguments(Repo, Args, Names, Paths);
  if (Length(Names) = 0) and not HasGroups(Args) then
    raise EPit.CreateError('usage: pit rev-list [<options>] <commit>... [--] [<path>...]', 129);
  var Revisions := Default(TRevisionSet);
  CollectRevisions(Repo, Args, Names, Revisions);
  var Found := WalkCommits(
    Repo.Objects,
    Revisions.Shown,
    Revisions.Hidden,
    WalkOptions(Repo, Args, TPathSpec.Create(Repo, Paths))
  );
  Result := 0;
  var Objects: TArray<string> := [];
  if Args.Has('objects') then
    Objects := ObjectsOf(Repo, Names, Found, Revisions.Hidden, TPathSpec.Create(Repo, Paths));
  if Args.Has('count') then
  begin
    EmitLine((Length(Found) + Length(Objects)).ToString);
    Exit;
  end;
  for var Commit in Found do
  begin
    var Line := Commit.Id.ToHex;
    if Args.Has('abbrev-commit') then
      Line := Repo.Objects.Abbreviate(Commit.Id);
    if Args.Has('parents') then
      for var Parent in Commit.Parents do
        Line := Line + ' ' + Parent.ToHex;
    EmitLine(Line);
  end;
  for var Line in Objects do
    EmitLine(Line);
end;

function RunShow(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, LogFlags);
  var Repo := Context.Repo;
  var Names: TArray<string>;
  var Paths: TArray<string>;
  SplitArguments(Repo, Args, Names, Paths);
  if Length(Names) = 0 then
    Names := ['HEAD'];
  var Format := FormatFrom(Repo, Args);
  var Options := ParseShowOptions(Repo, Args);
  if not Options.HasAny and not Args.Has('no-patch') then
    Options.Patch := True;
  var Spec := TPathSpec.Create(Repo, Paths);
  var IsFirst := True;
  for var Name in Names do
  begin
    var Id := Resolve(Repo, Name);
    if not IsFirst then
      EmitLine('');
    IsFirst := False;
    while True do
    begin
      var Item := Repo.Objects.Read(Id);
      case Item.Kind of
        TObjectKind.Tag:
        begin
          var Tag := ParseTag(Item.Data);
          var Who: string;
          var Email: string;
          var Time: Int64;
          var Zone: string;
          SplitIdent(Tag.Tagger, Who, Email, Time, Zone);
          EmitLine('tag ' + Tag.Name);
          EmitLine('Tagger: ' + Who + ' <' + Email + '>');
          EmitLine('Date:   ' + FormatDefaultDate(Time, Zone));
          EmitLine('');
          Emit(Tag.Message);
          EmitLine('');
          Id := Tag.Target;
          Continue;
        end;
        TObjectKind.Tree:
        begin
          EmitLine('tree ' + Name);
          EmitLine('');
          for var Entry in ParseTree(Item.Data) do
            if Entry.IsTree then
              EmitLine(Entry.Name + '/')
            else
              EmitLine(Entry.Name);
        end;
        TObjectKind.Commit:
          ShowCommit(Repo, Repo.Objects.ReadCommit(Id), Format, Options, Spec, True);
      else
        EmitBytes(Item.Data);
      end;
      Break;
    end;
  end;
  Result := 0;
end;

procedure RegisterBasic;
begin
  RegisterCommand('add', 'Put the contents of files into the index', RunAdd);
  RegisterCommand('rm', 'Remove files from the work tree and the index', RunRm);
  RegisterCommand('mv', 'Move or rename files', RunMv);
  RegisterCommand('status', 'Show what has changed', RunStatus);
  RegisterCommand('commit', 'Store the index as a commit', RunCommit);
  RegisterCommand('reset', 'Move the branch, and the index and files with it', RunReset);
  RegisterCommand('diff', 'Show differences', RunDiff);
  RegisterCommand('log', 'Show the history', RunLog);
  RegisterCommand('show', 'Show objects with their changes', RunShow);
  RegisterCommand('rev-list', 'List the names of commits', RunRevList);
end;

end.
