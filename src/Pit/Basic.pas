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
  Pit.Status,
  Pit.WorkTree,
  Puy.Console,
  System.Classes,
  System.Generics.Collections,
  System.SysUtils;

{ add, rm, mv }

// Brings the index up to date with the tracked files that match
procedure UpdateTracked(
  const Index: TIndex;
  const Tree: TWorkTree;
  const Spec: TPathSpec;
  const Report: TProc<string>
);
begin
  for var Path in Index.UnmergedPaths do
    if Spec.Matches(Path) then
    begin
      var State := StateOf(Tree.FullPath(Path));
      if State.Exists and (State.Kind <> TFileKind.fkDirectory) then
        Index.Put(Tree.StoreFile(Path))
      else
        Index.Remove(Path);
      Report('add ''' + Path + '''');
    end;
  for var Change in Tree.Changes(Index, Spec, False) do
    if Change.Status = 'D' then
    begin
      Index.Remove(Change.Path);
      Report('remove ''' + Change.Path + '''');
    end
    else
    begin
      Index.Put(Tree.StoreFile(Change.Path, Change.OldMode));
      Report('add ''' + Change.Path + '''');
    end;
end;

function RunAdd(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'A|all u|update f|force n|dry-run v|verbose N|intent-to-add ignore-errors'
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
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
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
  var Refused: TArray<string> := [];
  for var Item in Spec.Items do
  begin
    if Item.Used or Item.Excluded or (Item.Path = '') then
      Continue;
    var State := StateOf(Repo.FullPath(Item.Path));
    if not State.Exists then
      raise EPit.CreateFmt('pathspec ''%s'' did not match any files', [Item.Text]);
    if Ignore.IsIgnored(Item.Path, State.Kind = TFileKind.fkDirectory) and
        not Args.Has('force') then
      Refused := Refused + [Item.Text];
  end;

  if not Args.Has('intent-to-add') then
    UpdateTracked(Index, Tree, Spec, Report)
  else
    // Contents are not stored, but files that are gone are taken out
    for var Change in Tree.Changes(Index, Spec, False) do
      if Change.Status = 'D' then
        Index.Remove(Change.Path);
  for var Path in Untracked do
  begin
    if Path.EndsWith('/') then
      // A repository in the work tree
      Continue;
    if Args.Has('intent-to-add') then
    begin
      var Entry := MakeEntry(Path, ModeFile, Repo.Objects.Write(TObjectKind.Blob, []));
      Entry.Mode := Tree.ModeOf(Path, StateOf(Repo.FullPath(Path)));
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
  var Args := TArgs.Create(Context.Arguments, 'cached f|force r q|quiet n|dry-run ignore-unmatch');
  var Repo := Context.Repo;
  Repo.NeedWorkTree;
  if Length(Args.All) = 0 then
    raise EPit.Create('No pathspec was given. Which files should I remove?');
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
  var Tree := TWorkTree.Create(Repo);
  var Spec := TPathSpec.Create(Repo, Args.All);
  var Paths := TVec<string>.Create;
  for var Entry in Index.Entries do
    if Spec.Matches(Entry.Path) and ((Paths.Count = 0) or (Paths.Last <> Entry.Path)) then
      Paths.Add(Entry.Path);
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
  for var Path in Paths.ToArray do
  begin
    if not Args.Has('quiet') then
      EmitLine('rm ''' + Path + '''');
    if Args.Has('dry-run') then
      Continue;
    Index.Remove(Path);
    if not Args.Has('cached') then
      Tree.Remove(Path);
  end;
  if not Args.Has('dry-run') then
    Index.Save;
  Result := 0;
end;

function RunMv(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'f|force n|dry-run v|verbose k');
  var Repo := Context.Repo;
  Repo.NeedWorkTree;
  var Names := Args.All;
  if Length(Names) < 2 then
    raise EPit.CreateError('usage: pit mv [-f] <source>... <destination>', 129);
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
  var Target := RepoPath(Repo, Names[High(Names)]);
  var IntoDirectory := IsDirectory(Repo.FullPath(Target));
  if not IntoDirectory and (Length(Names) > 2) then
    raise EPit.CreateFmt('destination ''%s'' is not a directory', [Names[High(Names)]]);
  var Sources := TVec<string>.Create;
  var Targets := TVec<string>.Create;
  for var I := 0 to High(Names) - 1 do
  begin
    var Source := RepoPath(Repo, Names[I]);
    var Destination := Target;
    if IntoDirectory then
      Destination := JoinPath(Target, NameOf(Source));
    var State := StateOf(Repo.FullPath(Source));
    var Pair := ', source=' + Source + ', destination=' + Destination;
    if not State.Exists then
      raise EPit.Create('bad source' + Pair);
    if (Destination = Source) or Destination.StartsWith(Source + '/') then
      raise EPit.Create('can not move directory into itself' + Pair);
    if State.Kind = TFileKind.fkDirectory then
    begin
      if not Index.HasBelow(Source) then
        raise EPit.Create('source directory is empty' + Pair);
      if StateOf(Repo.FullPath(Destination)).Exists then
        raise EPit.Create('destination already exists' + Pair);
    end
    else
    begin
      if not Index.Contains(Source) then
        raise EPit.Create('not under version control' + Pair);
      if Index.IsUnmerged(Source) then
        raise EPit.Create('conflicted' + Pair);
      if StateOf(Repo.FullPath(Destination)).Exists and not Args.Has('force') then
        raise EPit.Create('destination exists' + Pair);
      if not IsDirectory(ParentOf(Repo.FullPath(Destination))) then
        raise EPit.Create('destination directory does not exist' + Pair);
    end;
    Sources.Add(Source);
    Targets.Add(Destination);
  end;
  Result := 0;
  for var I := 0 to Sources.Count - 1 do
  begin
    if Args.Has('dry-run') or Args.Has('verbose') then
      EmitLine('Renaming ' + Sources[I] + ' to ' + Targets[I]);
    if Args.Has('dry-run') then
      Continue;
    TFileSystem.Host.Rename(Repo.FullPath(Sources[I]), Repo.FullPath(Targets[I]));
    for var Entry in Index.Entries do
      if (Entry.Path = Sources[I]) or Entry.Path.StartsWith(Sources[I] + '/') then
      begin
        var Moved := Entry;
        Moved.Path := Targets[I] + Entry.Path.Substring(Length(Sources[I]));
        Index.Remove(Entry.Path);
        Index.Put(Moved);
      end;
  end;
  if not Args.Has('dry-run') then
    Index.Save;
end;

{ status }

function RunStatus(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    's|short b|branch porcelain=? u|untracked-files=? ignored=? z long'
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
    Args.Has('ignored')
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
        'dry-run v|verbose no-gpg-sign cleanup= no-status'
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

  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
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
    UpdateTracked(Index, Tree, Spec, Silent);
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
    UpdateTracked(Index, Tree, TPathSpec.Create(Repo, []), Silent);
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
    var ParentTree := TOid.Parse(EmptyTreeHex);
    if Length(Details.Parents) > 0 then
      ParentTree := Repo.Objects.ReadCommit(Details.Parents[0]).Tree;
    // The first commit may not be empty either; an amended merge may
    if (Details.Tree = ParentTree) and (Length(Details.Parents) < 2) then
    begin
      if Paths <> nil then
        Index.Save
      else if Args.Has('all') then
        Index.Save;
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
      if not Args.Has('quiet') then
        TStatus.Create(
          Repo,
          TPathSpec.Create(Repo, []),
          True,
          TUntrackedMode.Normal,
          False
        ).ShowLong(True);
      Exit(1);
    end;
  end;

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
      TOid.Parse(ReadText(Repo.GitPath('CHERRY_PICK_HEAD')).Trim)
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
  Index.Save;
  MakeCommit(Repo, Details);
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
    if Change.Status <> 'A' then
      Lines := Lines + Change.Status + #9 + Change.Path + NewLine;
  if Lines <> '' then
    Emit('Unstaged changes after reset:'#10 + Lines);
end;

function RunReset(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'soft mixed hard keep q|quiet');
  var Repo := Context.Repo;
  var Names := Args.Free;
  var Target := 'HEAD';
  var Id: TOid;
  if Length(Names) > 0 then
    if TryResolve(Repo, Names[0], Id) then
    begin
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
    if Args.Has('soft') or Args.Has('hard') then
      raise EPit.Create('Cannot do hard reset with paths.');
    var Tree := Repo.HeadTree;
    if Target <> 'HEAD' then
      Tree := ResolveKind(Repo, Target, TObjectKind.Tree);
    var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
    var Spec := TPathSpec.Create(Repo, Paths);
    var Files := TDictionary<string, TFileEntry>.Create;
    try
      for var Item in FlattenTree(Repo.Objects, Tree) do
        if Spec.Matches(Item.Path) then
          Files.Add(Item.Path, Item);
      for var Entry in Index.Entries do
        if Spec.Matches(Entry.Path) and not Files.ContainsKey(Entry.Path) then
          Index.Remove(Entry.Path);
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
  var NewTree := TOid.Parse(EmptyTreeHex);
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
    var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
    var Checkout := TCheckout.Create(Repo, Index);
    if Args.Has('hard') then
      Checkout.Force(NewTree)
    else
      Checkout.ResetIndex(NewTree);
    Index.Save;
    if not Args.Has('hard') and not Args.Has('quiet') then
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
      'full-index M|find-renames=? no-renames s|no-patch minimal no-color no-ext-diff cc c ';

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
  const Options: TShowOptions
): TArray<TChange>;
begin
  if Options.RenameScore = 0 then
    Exit(Changes);
  Result := DetectRenames(Repo.Objects, Changes, Options.RenameScore);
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
      if Entry.Stage > 0 then
        Continue;
      var Item := Default(TFileEntry);
      Item.Path := Entry.Path;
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
  Result := [Change];
  var Ours: TIndexEntry;
  if not Index.TryGetStage(Path, 2, Ours) then
    Exit;
  Change.OldPath := Path;
  Change.OldMode := Ours.Mode;
  Change.OldId := Ours.Id;
  var State := StateOf(Repo.FullPath(Path));
  if not State.Exists or (State.Kind = TFileKind.fkDirectory) then
    Change.Status := 'D'
  else
  begin
    Change.NewMode := Tree.ModeOf(Path, State, Ours.Mode);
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
procedure ShowUnmerged(
  const Repo: TRepo;
  const Index: TIndex;
  const Tree: TWorkTree;
  const Path: string
);
begin
  var Parents: TArray<TParentFile> := [];
  for var Stage := 2 to 3 do
  begin
    var Entry: TIndexEntry;
    if not Index.TryGetStage(Path, Stage, Entry) then
      Continue;
    var Parent := Default(TParentFile);
    Parent.Mode := Entry.Mode;
    Parent.Id := Entry.Id;
    Parent.Data := Repo.Objects.ReadBlob(Entry.Id);
    Parents := Parents + [Parent];
  end;
  var State := StateOf(Repo.FullPath(Path));
  if (Length(Parents) < 2) or not State.Exists or (State.Kind = TFileKind.fkDirectory) then
  begin
    EmitLine('* Unmerged path ' + QuotePath(Path));
    Exit;
  end;
  ShowCombined(
    Repo,
    Path,
    Parents,
    Tree.ModeOf(Path, State),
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
    for var Path in Index.UnmergedPaths do
    begin
      var Change := Default(TChange);
      Change.Status := 'U';
      Change.Path := Path;
      Changes := Changes + [Change];
    end;
    SortChanges(Changes);
  end
  else
  begin
    Repo.NeedWorkTree;
    var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
    var Tree := TWorkTree.Create(Repo);
    Reader :=
        function(const Change: TChange): TBytes
        begin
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
      for var Path in Index.UnmergedPaths do
        Changes := Changes + UnmergedChanges(Repo, Index, Tree, Path);
      SortChanges(Changes);
      Combined :=
          procedure(Change: TChange)
          begin
            ShowUnmerged(Repo, Index, Tree, Change.Path);
          end;
    end;
  end;
  Changes := FilterChanges(Changes, Spec);
  if Args.Has('R') then
    raise EPit.CreateError('-R is not supported', 129);
  if not Assigned(Reader) then
    Changes := WithRenames(Repo, Changes, Options);
  if not Args.Has('quiet') then
    ShowChanges(Repo, Changes, Options, Reader, Combined);
  Result := 0;
  if (Args.Has('quiet') or Args.Has('exit-code')) and (Length(Changes) > 0) then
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
      'no-decorate topo-order date-order count author= grep= since= until= parents no-walk ' +
      'left-right follow';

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
  var Groups: TArray<string> := [];
  if Args.Has('all') then
    Groups := ['refs/']
  else
  begin
    if Args.Has('branches') then
      Groups := Groups + ['refs/heads/'];
    if Args.Has('tags') then
      Groups := Groups + ['refs/tags/'];
  end;
  for var Group in Groups do
    for var Item in Repo.Refs.List(Group) do
    begin
      var Id: TOid;
      if Repo.Objects.TryPeel(Item.Id, TObjectKind.Commit, Id) then
        Revisions.Shown := Revisions.Shown + [Id];
    end;
  if Args.Has('all') and not Repo.HeadCommit.IsZero then
    Revisions.Shown := Revisions.Shown + [Repo.HeadCommit];
  if (Length(Revisions.Shown) = 0) and (Length(Groups) = 0) then
  begin
    if Repo.HeadCommit.IsZero then
      raise EPit.CreateFmt(
        'your current branch ''%s'' does not have any commits yet',
        [ShortRefName(Repo.Refs.HeadBranch)]
      );
    Revisions.Shown := [Repo.HeadCommit];
  end;
end;

// Whether the files that match are the same in both trees
function SameIn(const Repo: TRepo; const OldTree, NewTree: TOid; const Spec: TPathSpec): Boolean;
begin
  if OldTree = NewTree then
    Exit(True);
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

function WalkOptions(const Repo: TRepo; const Args: TArgs; const Spec: TPathSpec): TWalkOptions;
begin
  Result := Default(TWalkOptions);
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
        for var Parent in Commit.Parents do
          if SameIn(Repo, Repo.Objects.ReadCommit(Parent).Tree, Commit.Tree, Spec) then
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
            for var Parent in Commit.Parents do
              if SameIn(Repo, Repo.Objects.ReadCommit(Parent).Tree, Commit.Tree, Spec) then
                Exit([Parent]);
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

function RunRevList(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, LogFlags + ' objects');
  var Repo := Context.Repo;
  var Names: TArray<string>;
  var Paths: TArray<string>;
  SplitArguments(Repo, Args, Names, Paths);
  if (Length(Names) = 0) and not Args.Has('all') then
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
  if Args.Has('count') then
  begin
    EmitLine(Length(Found).ToString);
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
