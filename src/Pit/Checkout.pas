unit Pit.Checkout;

// Moves the index and the work tree from one tree to another and keeps local changes, by the
// table "Two Tree Merge" of git-read-tree.

interface

uses
  Pit.Base,
  Pit.Index,
  Pit.Oid,
  Pit.Repo,
  Pit.Sparse,
  Pit.WorkTree;

type
  TIgnoreTest = reference to function(const Path: string; IsDirectory: Boolean): Boolean;

  // The words of the messages
  TCheckoutReason = (ByCheckout, ByMerge, ByReset, ByGoingBack);

  TCheckout = class(TRefObject)
  private
    FRepo: TRepo;
    FIndex: TIndex;
    FTree: TWorkTree;
    FDirty: TVec<string>;
    FUntracked: TVec<string>;
    // Untracked files that would be deleted
    FLost: TVec<string>;
    // Directories with untracked files where a tracked file was that goes away
    FFull: TVec<string>;
    // Nil when all files are wanted
    FSparse: TSparse;
    FLeftDirty: TArray<string>;
    // Paths that ApplySparse would have written if nothing had been there
    FPresent: TArray<string>;
    FConflicts: TArray<string>;
    function IsWanted(const Path: string): Boolean;
    // Writes the file and its entry, or only the entry when it is not wanted in the work tree
    procedure PutFile(const Path: string; Mode: Integer; const Id: TOid);
    procedure CheckAbsent(const Path: string; const Ignored: TIgnoreTest);
    function IsClean(const Path: string): Boolean;
    procedure RaiseBlocked(Reason: TCheckoutReason);
  public
    constructor Create(const ARepo: TRepo; const AIndex: TIndex);
    // Tells the filters what is checked out: the full name of a branch, or an empty string
    procedure Describe(const RefName: string; const Commit: TOid);
    // Changes only what differs between the trees. Raises EPit before the first change when
    // something would be lost. The caller saves the index.
    procedure Move(
      const OldTree, NewTree: TOid;
      Reason: TCheckoutReason = TCheckoutReason.ByCheckout
    );
    // Makes the index and the tracked files equal to the tree. Local changes are lost.
    procedure Force(const NewTree: TOid);
    // As Force, but raises before the first change when an untracked file would be lost
    procedure GoBack(
      const NewTree: TOid;
      Reason: TCheckoutReason = TCheckoutReason.ByGoingBack
    );
    // `reset --merge`: undoes what is staged and conflicts, and keeps the other local changes.
    // Raises before the first change when one of them would be lost. Failure ends the message.
    procedure Unstage(const NewTree: TOid; const Failure: string);
    // Sets the index to the tree and leaves the files alone
    procedure ResetIndex(const NewTree: TOid);
    // Raises when files that are neither tracked nor ignored are at one of the paths
    procedure CheckUntracked(const Paths: TArray<string>; Reason: TCheckoutReason);
    // Writes the files that are wanted but were left out, and removes the others. Files with
    // changes stay (LeftDirty).
    procedure ApplySparse;
    // Tells about LeftDirty
    procedure WarnLeft;
    property Tree: TWorkTree read FTree;
    property Sparse: TSparse read FSparse write FSparse;
    property LeftDirty: TArray<string> read FLeftDirty;
    // Paths that Move writes even outside of a sparse checkout, because they have conflicts
    property Conflicts: TArray<string> read FConflicts write FConflicts;
  end;

implementation

uses
  Pit.Attributes,
  Pit.Changes,
  Pit.Convert,
  Pit.Files,
  Pit.Ignore,
  Pit.Objects,
  Pit.Output,
  System.Generics.Collections,
  System.SysUtils;

constructor TCheckout.Create(const ARepo: TRepo; const AIndex: TIndex);
begin
  inherited Create;
  FRepo := ARepo;
  FIndex := AIndex;
  FTree := TWorkTree.Create(ARepo);
  FTree.OnlyStates := True;
  FDirty := TVec<string>.Create;
  FUntracked := TVec<string>.Create;
  FLost := TVec<string>.Create;
  FFull := TVec<string>.Create;
  FSparse := LoadSparse(ARepo);
end;

function TCheckout.IsWanted(const Path: string): Boolean;
begin
  Result := (FSparse = nil) or FSparse.Includes(Path) or
      TArray.Contains<string>(FConflicts, Path);
end;

procedure TCheckout.PutFile(const Path: string; Mode: Integer; const Id: TOid);
begin
  if IsWanted(Path) then
  begin
    FTree.ClearWay(Path);
    // A filter may put the file off. The caller finishes them all
    FIndex.Put(FTree.WriteEntry(Path, Mode, Id, True));
    Exit;
  end;
  var Old: TIndexEntry;
  if FIndex.Contains(Path) and not (FIndex.TryGet(Path, Old) and Old.SkipWorktree) then
    FTree.Remove(Path);
  var Entry := MakeEntry(Path, Mode, Id);
  Entry.SkipWorktree := True;
  FIndex.Put(Entry);
end;

procedure TCheckout.ApplySparse;
begin
  FLeftDirty := [];
  FPresent := [];
  if FRepo.Objects.Promisor <> nil then
  begin
    var Needed: TArray<TOid> := [];
    for var Item in FIndex.Entries do
      if Item.SkipWorktree and (Item.Mode <> ModeSubmodule) and IsWanted(Item.Path) then
        Needed := Needed + [Item.Id];
    FRepo.Objects.Prefetch(Needed);
  end;
  for var Item in FIndex.Entries do
  begin
    var IsHere := IsWanted(Item.Path);
    if (Item.Stage > 0) or Item.IntentToAdd or (IsHere <> Item.SkipWorktree) then
      Continue;
    var Entry := Item;
    if IsHere then
    begin
      if (FTree.FileAbove(Entry.Path) <> '') or StateOf(FRepo.FullPath(Entry.Path)).Exists then
      begin
        // The user has something else there
        FPresent := FPresent + [Entry.Path];
        Entry.SkipWorktree := False;
        FIndex.Put(Entry);
        Continue;
      end;
      FTree.ClearWay(Entry.Path);
      FIndex.Put(FTree.WriteEntry(Entry.Path, Entry.Mode, Entry.Id));
      Continue;
    end;
    if not IsClean(Entry.Path) then
    begin
      FLeftDirty := FLeftDirty + [Entry.Path];
      Continue;
    end;
    FTree.Remove(Entry.Path);
    Entry.SkipWorktree := True;
    FIndex.Put(Entry);
  end;
end;

procedure TCheckout.WarnLeft;
begin
  if Length(FPresent) > 0 then
    Note(
      'warning: The following paths were already present and thus not updated despite sparse ' +
          'patterns:'#10#9 + string.Join(#10#9, FPresent) +
          #10#10'After fixing the above paths, you may want to run `git sparse-checkout reapply`.'
    );
  if Length(FLeftDirty) > 0 then
    Note(
      'warning: The following paths are not up to date and were left despite sparse patterns:'#10#9 +
          string.Join(#10#9, FLeftDirty) +
          #10#10'After fixing the above paths, you may want to run `git sparse-checkout reapply`.'
    );
end;

procedure TCheckout.Describe(const RefName: string; const Commit: TOid);
begin
  ConverterOf(FRepo).RefName := RefName;
  ConverterOf(FRepo).Treeish := Commit;
end;

function TCheckout.IsClean(const Path: string): Boolean;
begin
  var Entry: TIndexEntry;
  if not FIndex.TryGet(Path, Entry) then
    Exit(False);
  // What is in a submodule stays there whatever happens here
  if Entry.Mode = ModeSubmodule then
    Exit(True);
  var NewMode: Integer;
  var NewId: TOid;
  var Refreshed: Boolean;
  // There may be other files now where it was
  if FTree.IsBehindLink(Path) or DirectoryExists(FRepo.FullPath(Path), False) then
    Exit(False);
  // A file that is gone has nothing to lose
  Result := FTree.Check(FIndex, Entry, NewMode, NewId, Refreshed) in
      [TWorkState.Same, TWorkState.Deleted];
end;

// Notes files that would be overwritten when the path, which is not in the index, is written
procedure TCheckout.CheckAbsent(const Path: string; const Ignored: TIgnoreTest);
begin
  // A file in place of a parent directory
  var Slash := Path.IndexOf('/');
  while Slash >= 0 do
  begin
    var Parent := Path.Substring(0, Slash);
    var State := StateOf(FRepo.FullPath(Parent));
    if not State.Exists then
      Exit;
    if State.Kind <> TFileKind.fkDirectory then
    begin
      // One that is tracked is removed by its own change
      if not FIndex.Contains(Parent) and not Ignored(Parent, False) then
        FUntracked.Add(Parent);
      Exit;
    end;
    Slash := Path.IndexOf('/', Slash + 1);
  end;
  var State := StateOf(FRepo.FullPath(Path));
  if not State.Exists then
    Exit;
  if State.Kind <> TFileKind.fkDirectory then
  begin
    if not Ignored(Path, False) then
      FUntracked.Add(Path);
    Exit;
  end;
  // A directory: the files in it that nobody removes
  for var Name in FTree.FilesBelow(Path) do
    if not FIndex.Contains(Name) and not Ignored(Name, False) then
    begin
      FUntracked.Add(Path);
      Exit;
    end;
end;

procedure TCheckout.RaiseBlocked(Reason: TCheckoutReason);
begin
  if (FDirty.Count = 0) and (FUntracked.Count = 0) and (FLost.Count = 0) and
      (FFull.Count = 0) then
    Exit;
  var Operation := 'checkout';
  var Before := 'switch branches';
  if Reason = TCheckoutReason.ByMerge then
  begin
    Operation := 'merge';
    Before := 'merge';
  end
  else if Reason = TCheckoutReason.ByGoingBack then
  begin
    Operation := 'reset';
    Before := 'reset';
  end;
  var Text := '';
  if FDirty.Count > 0 then
    Text := 'Your local changes to the following files would be overwritten by ' + Operation +
        ':'#10#9 + string.Join(#10#9, FDirty.ToArray) +
        #10'Please commit your changes or stash them before you ' + Before + '.'#10;
  if FFull.Count > 0 then
  begin
    if Text <> '' then
      Text := Text + 'error: ';
    Text := Text + 'Updating the following directories would lose untracked files in them:'#10#9 +
        string.Join(#10#9, FFull.ToArray) + #10#10;
  end;
  if FUntracked.Count > 0 then
  begin
    if Text <> '' then
      Text := Text + 'error: ';
    Text := Text + 'The following untracked working tree files would be overwritten by ' +
        Operation + ':'#10#9 + string.Join(#10#9, FUntracked.ToArray) +
        #10'Please move or remove them before you ' + Before + '.'#10;
  end;
  if FLost.Count > 0 then
  begin
    if Text <> '' then
      Text := Text + 'error: ';
    Text := Text + 'The following untracked working tree files would be removed by ' + Operation +
        ':'#10#9 + string.Join(#10#9, FLost.ToArray) + #10'Please move or remove them before you ' +
        Before + '.'#10;
  end;
  raise EPit.CreateError(Text + 'Aborting');
end;

procedure TCheckout.CheckUntracked(const Paths: TArray<string>; Reason: TCheckoutReason);
begin
  var Ignore := TIgnore.Create(FRepo);
  for var Path in Paths do
    CheckAbsent(Path, Ignore.IsIgnored);
  // A reset tells about one only
  if (Reason = TCheckoutReason.ByReset) and (FUntracked.Count > 0) then
    if DirectoryExists(FRepo.FullPath(FUntracked[0]), False) then
      raise EPit.CreateError(
        'Updating ''' + FUntracked[0] + ''' would lose untracked files in it',
        128
      )
    else
      raise EPit.CreateError(
        'Untracked working tree file ''' + FUntracked[0] + ''' would be overwritten by merge.',
        128
      );
  RaiseBlocked(Reason);
end;

procedure TCheckout.Move(const OldTree, NewTree: TOid; Reason: TCheckoutReason);
begin
  // A reset stops at the first problem
  var Refuse: TProc<string> :=
      procedure(Text: string)
      begin
        if Reason = TCheckoutReason.ByReset then
          raise EPit.CreateError(Text);
      end;
  if FIndex.HasConflicts then
    raise EPit.CreateError('you need to resolve your current index first');
  var Removed := TVec<string>.Create;
  var Written := TVec<TChange>.Create;
  var Ignore := TIgnore.Create(FRepo);
  for var Change in DiffTrees(FRepo.Objects, OldTree, NewTree) do
  begin
    var Entry: TIndexEntry;
    var InIndex := FIndex.TryGet(Change.Path, Entry);
    var IsNew := InIndex and (Entry.Id = Change.NewId) and (Entry.Mode = Change.NewMode);
    if IsNew then
      // The index is there already
      Continue;
    if (InIndex or (Change.Status = 'M')) and
        ((Entry.Id <> Change.OldId) or (Entry.Mode <> Change.OldMode)) then
      Refuse('Entry ''' + Change.Path + ''' would be overwritten by merge. Cannot merge.')
    else if InIndex and not IsClean(Change.Path) then
      Refuse('Entry ''' + Change.Path + ''' not uptodate. Cannot merge.');
    if Change.Status = 'D' then
    begin
      if not InIndex then
      begin
        if StateOf(FRepo.FullPath(Change.Path)).Exists and
            not Ignore.IsIgnored(Change.Path, False) then
        begin
          Refuse('Untracked working tree file ''' + Change.Path + ''' would be removed by merge.');
          FLost.Add(Change.Path);
        end;
        Continue;
      end;
      if (Entry.Mode <> ModeSubmodule) and DirectoryExists(FRepo.FullPath(Change.Path), False) and
          (Length(FTree.FilesBelow(Change.Path)) > 0) then
        FFull.Add(Change.Path)
      else if (Entry.Id <> Change.OldId) or (Entry.Mode <> Change.OldMode) or
          not IsClean(Change.Path) then
        FDirty.Add(Change.Path)
      else
        Removed.Add(Change.Path);
      Continue;
    end;
    if not InIndex then
    begin
      if (Change.NewMode = ModeSubmodule) and DirectoryExists(FRepo.FullPath(Change.Path)) then
        // Its files are from when it was here before
      else if not IsWanted(Change.Path) then
        // It is only noted in the index
      else if Change.Status = 'A' then
      begin
        CheckAbsent(Change.Path, Ignore.IsIgnored);
        if FUntracked.Count > 0 then
          Refuse(
            'Untracked working tree file ''' + Change.Path + ''' would be overwritten by merge.'
          );
      end
      else
        FDirty.Add(Change.Path);
    end
    else if (Change.Status = 'A') or (Entry.Id <> Change.OldId) or
        (Entry.Mode <> Change.OldMode) or not IsClean(Change.Path) then
      FDirty.Add(Change.Path);
    Written.Add(Change);
  end;
  RaiseBlocked(Reason);

  var Needed: TArray<TOid> := [];
  if FRepo.Objects.Promisor <> nil then
    for var Change in Written.ToArray do
      if (Change.NewMode <> ModeSubmodule) and IsWanted(Change.Path) then
        Needed := Needed + [Change.NewId];
  FRepo.Objects.Prefetch(Needed);
  for var Path in Removed.ToArray do
  begin
    FTree.Remove(Path);
    FIndex.Remove(Path);
  end;
  FIndex.HasMovedFiles := True;
  CheckoutAttributes(FRepo).UseTree(NewTree);
  for var Change in Written.ToArray do
    // What may still be in the way is ignored
    PutFile(Change.Path, Change.NewMode, Change.NewId);
  FTree.FinishEntries(FIndex);
  if FSparse <> nil then
  begin
    ApplySparse;
    WarnLeft;
  end;
  FIndex.MatchTrees(FRepo.Objects, NewTree);
  FIndex.ClearUndo;
end;

procedure TCheckout.GoBack(const NewTree: TOid; Reason: TCheckoutReason);
begin
  var New: TArray<string> := [];
  for var Item in FlattenTree(FRepo.Objects, NewTree) do
    if (Item.Mode <> ModeSubmodule) and IsWanted(Item.Path) and
        (not FIndex.Contains(Item.Path) or DirectoryExists(FRepo.FullPath(Item.Path), False)) then
      New := New + [Item.Path];
  CheckUntracked(New, Reason);
  Force(NewTree);
end;

procedure TCheckout.Unstage(const NewTree: TOid; const Failure: string);
begin
  var Refuse: TProc<string> :=
      procedure(Text: string)
      begin
        raise EPit.CreateError(Text + #10'fatal: ' + Failure, 128);
      end;
  var Unmerged := TDictionary<string, Boolean>.Create;
  var Wanted := TDictionary<string, TFileEntry>.Create;
  var Removed := TVec<string>.Create;
  var Written := TVec<TFileEntry>.Create;
  var Ignore := TIgnore.Create(FRepo);
  try
    for var Path in FIndex.UnmergedPaths do
      Unmerged.Add(Path, True);
    for var Item in FlattenTree(FRepo.Objects, NewTree) do
    begin
      Wanted.Add(Item.Path, Item);
      var Entry: TIndexEntry;
      var IsUnmerged := Unmerged.ContainsKey(Item.Path);
      if not IsUnmerged and FIndex.TryGet(Item.Path, Entry) then
      begin
        if (Entry.Id = Item.Id) and (Entry.Mode = Item.Mode) then
          Continue;
        if not IsClean(Item.Path) then
          Refuse('Entry ''' + Item.Path + ''' not uptodate. Cannot merge.');
      end
      else if IsWanted(Item.Path) and
          not ((Item.Mode = ModeSubmodule) and DirectoryExists(FRepo.FullPath(Item.Path))) and
          (not IsUnmerged or DirectoryExists(FRepo.FullPath(Item.Path), False)) then
      begin
        CheckAbsent(Item.Path, Ignore.IsIgnored);
        if FUntracked.Count > 0 then
          if DirectoryExists(FRepo.FullPath(FUntracked[0]), False) then
            Refuse('Updating ''' + FUntracked[0] + ''' would lose untracked files in it')
          else
            Refuse(
              'Untracked working tree file ''' + FUntracked[0] +
                  ''' would be overwritten by merge.'
            );
      end;
      Written.Add(Item);
    end;
    for var Entry in FIndex.Entries do
      if not Wanted.ContainsKey(Entry.Path) and
          ((Removed.Count = 0) or (Removed.Last <> Entry.Path)) then
      begin
        if not Unmerged.ContainsKey(Entry.Path) and not IsClean(Entry.Path) then
          Refuse('Entry ''' + Entry.Path + ''' not uptodate. Cannot merge.');
        Removed.Add(Entry.Path);
      end;
  finally
    Wanted.Free;
    Unmerged.Free;
  end;
  // What the operation has written stays in the work tree until the next `reapply`
  for var Item in Written.ToArray do
    if FIndex.Contains(Item.Path) then
      FConflicts := FConflicts + [Item.Path];
  for var Path in Removed.ToArray do
  begin
    FTree.Remove(Path);
    FIndex.Remove(Path);
  end;
  FIndex.HasMovedFiles := True;
  CheckoutAttributes(FRepo).UseTree(NewTree);
  for var Item in Written.ToArray do
  begin
    var Entry: TIndexEntry;
    if FIndex.TryGet(Item.Path, Entry) and Entry.SkipWorktree then
    begin
      Entry.Id := Item.Id;
      Entry.Mode := Item.Mode;
      FIndex.Put(Entry);
    end
    else
      PutFile(Item.Path, Item.Mode, Item.Id);
  end;
  FTree.FinishEntries(FIndex);
  FIndex.MatchTrees(FRepo.Objects, NewTree);
  FIndex.ClearUndo;
end;

procedure TCheckout.Force(const NewTree: TOid);
begin
  var Files := FlattenTree(FRepo.Objects, NewTree);
  var Wanted := THashSet<string>.Create;
  try
    for var Item in Files do
      Wanted.Add(Item.Path);
    for var Entry in FIndex.Entries do
      if not Wanted.Contains(Entry.Path) then
      begin
        FTree.Remove(Entry.Path);
        FIndex.Remove(Entry.Path);
      end;
  finally
    Wanted.Free;
  end;
  FIndex.HasMovedFiles := True;
  CheckoutAttributes(FRepo).UseTree(NewTree);
  if FRepo.Objects.Promisor <> nil then
  begin
    var Ids: TArray<TOid> := [];
    for var Item in Files do
      if (Item.Mode <> ModeSubmodule) and IsWanted(Item.Path) then
        Ids := Ids + [Item.Id];
    FRepo.Objects.Prefetch(Ids);
  end;
  for var Item in Files do
  begin
    var Entry: TIndexEntry;
    if FIndex.TryGet(Item.Path, Entry) and (Entry.Id = Item.Id) and (Entry.Mode = Item.Mode) then
    begin
      var NewMode: Integer;
      var NewId: TOid;
      var Refreshed: Boolean;
      if FTree.Check(FIndex, Entry, NewMode, NewId, Refreshed) = TWorkState.Same then
      begin
        if Refreshed then
          FIndex.Put(Entry);
        Continue;
      end;
    end;
    PutFile(Item.Path, Item.Mode, Item.Id);
  end;
  FTree.FinishEntries(FIndex);
  if FSparse <> nil then
  begin
    ApplySparse;
    WarnLeft;
  end;
  FIndex.MatchTrees(FRepo.Objects, NewTree);
  FIndex.ClearUndo;
end;

procedure TCheckout.ResetIndex(const NewTree: TOid);
begin
  for var Path in FIndex.UnmergedPaths do
    FIndex.Remove(Path);
  var Files := FlattenTree(FRepo.Objects, NewTree);
  var Entries := TVec<TIndexEntry>.Create;
  for var Item in Files do
  begin
    var Entry: TIndexEntry;
    if not FIndex.TryGet(Item.Path, Entry) or (Entry.Id <> Item.Id) or
        (Entry.Mode <> Item.Mode) then
    begin
      Entry := MakeEntry(Item.Path, Item.Mode, Item.Id);
      Entry.SkipWorktree := (FSparse <> nil) and not FSparse.Includes(Item.Path) and
          not StateOf(FRepo.FullPath(Item.Path)).Exists;
    end;
    Entry.IntentToAdd := False;
    Entries.Add(Entry);
  end;
  // Conflicts can still be brought back
  var Undo := FIndex.UndoEntries;
  FIndex.Clear;
  for var Item in Undo do
    FIndex.AddUndo(Item);
  for var Entry in Entries.ToArray do
    FIndex.Put(Entry);
  FIndex.MatchTrees(FRepo.Objects, NewTree);
end;

end.
