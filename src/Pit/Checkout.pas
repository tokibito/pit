unit Pit.Checkout;

// Moves the index and the work tree from one tree to another and keeps local changes, by the
// table "Two Tree Merge" of git-read-tree.

interface

uses
  Pit.Base,
  Pit.Index,
  Pit.Oid,
  Pit.Repo,
  Pit.WorkTree;

type
  TIgnoreTest = reference to function(const Path: string; IsDirectory: Boolean): Boolean;

  // The words of the messages
  TCheckoutReason = (ByCheckout, ByMerge, ByReset);

  TCheckout = class(TRefObject)
  private
    FRepo: TRepo;
    FIndex: TIndex;
    FTree: TWorkTree;
    FDirty: TVec<string>;
    FUntracked: TVec<string>;
    // Untracked files that would be deleted
    FLost: TVec<string>;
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
    // Sets the index to the tree and leaves the files alone
    procedure ResetIndex(const NewTree: TOid);
    // Raises when files that are neither tracked nor ignored are at one of the paths
    procedure CheckUntracked(const Paths: TArray<string>; Reason: TCheckoutReason);
    property Tree: TWorkTree read FTree;
  end;

implementation

uses
  Pit.Attributes,
  Pit.Changes,
  Pit.Convert,
  Pit.Files,
  Pit.Ignore,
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
  var NewMode: Integer;
  var NewId: TOid;
  var Refreshed: Boolean;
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
  if (FDirty.Count = 0) and (FUntracked.Count = 0) and (FLost.Count = 0) then
    Exit;
  var Operation := 'checkout';
  var Before := 'switch branches';
  if Reason = TCheckoutReason.ByMerge then
  begin
    Operation := 'merge';
    Before := 'merge';
  end;
  var Text := '';
  if FDirty.Count > 0 then
    Text := 'Your local changes to the following files would be overwritten by ' + Operation +
        ':'#10#9 + string.Join(#10#9, FDirty.ToArray) +
        #10'Please commit your changes or stash them before you ' + Before + '.'#10;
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
      if (Entry.Id <> Change.OldId) or (Entry.Mode <> Change.OldMode) or
          not IsClean(Change.Path) then
        FDirty.Add(Change.Path)
      else
        Removed.Add(Change.Path);
      Continue;
    end;
    if not InIndex then
    begin
      if Change.Status = 'A' then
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

  for var Path in Removed.ToArray do
  begin
    FTree.Remove(Path);
    FIndex.Remove(Path);
  end;
  FIndex.HasMovedFiles := True;
  CheckoutAttributes(FRepo).UseTree(NewTree);
  for var Change in Written.ToArray do
  begin
    // What may still be in the way is ignored
    FTree.ClearWay(Change.Path);
    FIndex.Put(FTree.WriteEntry(Change.Path, Change.NewMode, Change.NewId, True));
  end;
  FTree.FinishEntries(FIndex);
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
    FTree.ClearWay(Item.Path);
    FIndex.Put(FTree.WriteEntry(Item.Path, Item.Mode, Item.Id, True));
  end;
  FTree.FinishEntries(FIndex);
end;

procedure TCheckout.ResetIndex(const NewTree: TOid);
begin
  var Files := FlattenTree(FRepo.Objects, NewTree);
  var Entries := TVec<TIndexEntry>.Create;
  for var Item in Files do
  begin
    var Entry: TIndexEntry;
    if not FIndex.TryGet(Item.Path, Entry) or (Entry.Id <> Item.Id) or
        (Entry.Mode <> Item.Mode) then
      Entry := MakeEntry(Item.Path, Item.Mode, Item.Id);
    Entry.IntentToAdd := False;
    Entries.Add(Entry);
  end;
  FIndex.Clear;
  for var Entry in Entries.ToArray do
    FIndex.Put(Entry);
end;

end.
