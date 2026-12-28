unit Pit.Index;

// The index, version 2 (gitformat-index). Version 3 is read too.

interface

uses
  Pit.Base,
  Pit.Files,
  Pit.Objects,
  Pit.Oid,
  System.Generics.Collections,
  System.SysUtils;

type
  TIndexEntry = record
    Path: string;
    Mode: Integer;
    Id: TOid;
    // 0, or 1 to 3 for the base, ours and theirs of a conflict
    Stage: Integer;
    Size: Int64;
    // Nanoseconds since 1970
    Modified: Int64;
    // When the attributes last changed (ctime) and which file it was, as stat gives them. They
    // tell of a change that keeps the size and the time of the file.
    ChangedSeconds, ChangedNanos, Device, Inode, User, Group: Cardinal;
    AssumeValid: Boolean;
    IntentToAdd: Boolean;
    // Compared with the file by this process
    Fresh: Boolean;
    procedure SetState(const State: TFileState);
    // Whether the file is as it was at SetState. The device is left out: it can be another one
    // each time a file system is mounted.
    function HasState(const State: TFileState): Boolean;
  end;

  TIndex = class(TRefObject)
  private
    FPath: string;
    FWorkTree: string;
    FMap: TDictionary<string, TIndexEntry>;
    FSorted: TArray<TIndexEntry>;
    FIsSorted: Boolean;
    // Of the file when it was read or written
    FState: TFileState;
    // Until the index is saved, when it was read to be changed
    FLock: TLockFile;
    FConflicts: Integer;
    function GetEntries: TArray<TIndexEntry>;
    procedure Parse(const Data: TBytes);
    procedure PutKey(const Key: string; const Entry: TIndexEntry);
    procedure RemoveKey(const Key: string);
    function ToBytes: TBytes;
    function MayHideChange(const Entry: TIndexEntry): Boolean;
  public
    // For the hook post-index-change: the files were brought up to date with it, or entries were
    // changed that the files may not fit to
    HasMovedFiles: Boolean;
    HasOtherEntries: Boolean;
    // WorkTree is where the files are, or empty when there are none. Only an index that was read
    // with Lock can be saved. No other process can change the file from then on until it is saved
    // or the object goes away.
    constructor Create(const APath, AWorkTree: string; Lock: Boolean = False);
    destructor Destroy; override;
    // Writes the file and gives the lock back
    procedure Save;
    // Writes the contents to another file, or into the lock, for programs that look at them
    procedure SaveTo(const Path: string);
    function LockPath: string;
    procedure LoadFrom(const Path: string);
    // For an index without a lock in which only the states of files were refreshed. Does nothing
    // when the file is locked or has changed since it was read.
    procedure SaveRefreshed;
    function TryGet(const Path: string; out Entry: TIndexEntry): Boolean;
    function TryGetStage(const Path: string; Stage: Integer; out Entry: TIndexEntry): Boolean;
    // Whether the path has an entry of any stage
    function Contains(const Path: string): Boolean;
    // Whether it was added with --intent-to-add
    function IsAnnounced(const Path: string): Boolean;
    function IsUnmerged(const Path: string): Boolean;
    // Sets an entry. One of stage 0 replaces the stages of a conflict, and also an entry for one
    // of its parent directories. The caller removes entries below a path that becomes a file.
    procedure Put(const Entry: TIndexEntry);
    // Removes the entries below paths that are about to become files
    procedure MakeRoom(const Paths: TArray<string>);
    // Removes all stages
    procedure Remove(const Path: string);
    procedure Clear;
    // Whether there is an entry below the directory
    function HasBelow(const Directory: string): Boolean;
    function UnmergedPaths: TArray<string>;
    function HasConflicts: Boolean;
    // Whether the file may have changed after the entry was made without a different time
    function IsRacy(const Entry: TIndexEntry): Boolean;
    // In the order of the path and the stage
    property Entries: TArray<TIndexEntry> read GetEntries;
  end;

type
  THashStored = reference to function(const WorkTree, Path: string; const Data: TBytes): TOid;

var
  // The name that the contents of a file of the work tree get when they are stored
  HashStored: THashStored;
  // Told about each index that was written
  IndexSaved: reference to procedure(const Path: string; MovedFiles, OtherEntries: Boolean);

function MakeEntry(
  const Path: string;
  Mode: Integer;
  const Id: TOid;
  Stage: Integer = 0
): TIndexEntry;

// Writes the trees of the index and returns the top one
function WriteTreeOf(const Index: TIndex; const Objects: TObjectStore): TOid;

implementation

uses
  Pit.Pack;

const
  Second = 1000000000;

procedure TIndexEntry.SetState(const State: TFileState);
begin
  Size := State.Size;
  Modified := State.Modified;
  Fresh := True;
  ChangedSeconds := Cardinal(State.Changed div Second and $FFFFFFFF);
  ChangedNanos := Cardinal(State.Changed mod Second);
  Device := State.Device;
  Inode := State.Inode;
  User := State.User;
  Group := State.Group;
end;

function TIndexEntry.HasState(const State: TFileState): Boolean;
begin
  Result := (Size = State.Size) and (Modified = State.Modified) and
      (ChangedSeconds = Cardinal(State.Changed div Second and $FFFFFFFF)) and
      (ChangedNanos = Cardinal(State.Changed mod Second)) and (Inode = State.Inode) and
      (User = State.User) and (Group = State.Group);
end;

function MakeEntry(const Path: string; Mode: Integer; const Id: TOid; Stage: Integer): TIndexEntry;
begin
  Result := Default(TIndexEntry);
  Result.Path := Path;
  Result.Mode := Mode;
  Result.Id := Id;
  Result.Stage := Stage;
end;

// The keys sort as the entries do: no path has a zero character
function KeyOf(const Path: string; Stage: Integer): string;
begin
  if Stage = 0 then
    Exit(Path);
  Result := Path + #0 + Stage.ToString;
end;

constructor TIndex.Create(const APath, AWorkTree: string; Lock: Boolean);
begin
  inherited Create;
  FPath := APath;
  FWorkTree := AWorkTree;
  FMap := TDictionary<string, TIndexEntry>.Create;
  FIsSorted := True;
  // Before the file is read
  if Lock then
    FLock := TLockFile.Create(APath);
  if FileExists(APath) then
  begin
    FState := StateOf(APath);
    Parse(ReadFile(APath));
  end;
end;

destructor TIndex.Destroy;
begin
  FMap.Free;
  inherited Destroy;
end;

procedure TIndex.Parse(const Data: TBytes);
begin
  if (Length(Data) < 32) or (BE32(Data, 0) <> $44495243) then
    raise EPit.Create('index file corrupt');
  var Version := Integer(BE32(Data, 4));
  if (Version < 2) or (Version > 3) then
    raise EPit.CreateFmt('index version %d is not supported', [Version]);
  var Body := Length(Data) - OidSize;
  var Hash := THasher.Create;
  Hash.Update(Data, Body);
  var Expected := TOid.FromBytes(Data, Body);
  if not Expected.IsZero and (Hash.Id <> Expected) then
    raise EPit.Create('index file corrupt: bad signature');
  var Count := Integer(BE32(Data, 8));
  SetLength(FSorted, Count);
  var At := 12;
  for var I := 0 to Count - 1 do
  begin
    var Entry := Default(TIndexEntry);
    Entry.ChangedSeconds := Cardinal(BE32(Data, At));
    Entry.ChangedNanos := Cardinal(BE32(Data, At + 4));
    Entry.Modified := BE32(Data, At + 8) * Second + BE32(Data, At + 12);
    Entry.Device := Cardinal(BE32(Data, At + 16));
    Entry.Inode := Cardinal(BE32(Data, At + 20));
    Entry.Mode := Integer(BE32(Data, At + 24));
    Entry.User := Cardinal(BE32(Data, At + 28));
    Entry.Group := Cardinal(BE32(Data, At + 32));
    Entry.Size := BE32(Data, At + 36);
    Entry.Id := TOid.FromBytes(Data, At + 40);
    var Flags := BE16(Data, At + 40 + OidSize);
    Entry.AssumeValid := Flags and $8000 <> 0;
    Entry.Stage := Flags shr 12 and 3;
    var Start := At + 42 + OidSize;
    if Flags and $4000 <> 0 then
    begin
      Entry.IntentToAdd := BE16(Data, Start) and $2000 <> 0;
      Inc(Start, 2);
    end;
    var Size := Flags and $FFF;
    if Size = $FFF then
      Size := IndexOfByte(Data, 0, Start) - Start;
    Entry.Path := TextOf(Data, Start, Size);
    At := At + (Start - At + Size + 8) and not 7;
    FSorted[I] := Entry;
    if Entry.Stage > 0 then
      Inc(FConflicts);
    FMap.AddOrSetValue(KeyOf(Entry.Path, Entry.Stage), Entry);
  end;
  // An extension in lowercase would change the meaning of the entries
  while At + 8 <= Body do
  begin
    if Data[At] >= 97 then
      raise EPit.CreateFmt(
        'index uses the extension %s, which is not supported',
        [TextOf(Data, At, 4)]
      );
    Inc(At, 8 + Integer(BE32(Data, At + 4)));
  end;
end;

// Whether the file may have changed in the same second in which the entry was made. Once the index
// is newer, git takes such an entry for clean. As in "Use of index and Racy Git problem"
// (Documentation/technical/racy-git), its size is then written as 0.
function TIndex.MayHideChange(const Entry: TIndexEntry): Boolean;
begin
  if Entry.Fresh or (Entry.Stage > 0) or (Entry.Size = 0) or (FState.Modified = 0) or
      (FWorkTree = '') or not IsRacy(Entry) then
    Exit(False);
  var State := StateOf(JoinPath(FWorkTree, Entry.Path));
  if not State.Exists or (State.Kind <> TFileKind.fkFile) or (State.Size <> Entry.Size) or
      (State.Modified div Second <> Entry.Modified div Second) then
    Exit(False);
  var Data := ReadFile(JoinPath(FWorkTree, Entry.Path));
  if Assigned(HashStored) then
    Exit(HashStored(FWorkTree, Entry.Path, Data) <> Entry.Id);
  Result := HashObject(TObjectKind.Blob, Data) <> Entry.Id;
end;

function TIndex.ToBytes: TBytes;
begin
  var Target := TByteBuilder.Create;
  var Items := Entries;
  var Extended := False;
  for var Entry in Items do
    Extended := Extended or Entry.IntentToAdd;
  Target.AddText('DIRC');
  if Extended then
    Target.AddBE32(3)
  else
    Target.AddBE32(2);
  Target.AddBE32(Length(Items));
  var Padding: TBytes := [0, 0, 0, 0, 0, 0, 0, 0];
  for var Entry in Items do
  begin
    Target.AddBE32(Int64(Entry.ChangedSeconds));
    Target.AddBE32(Int64(Entry.ChangedNanos));
    Target.AddBE32(Entry.Modified div Second);
    Target.AddBE32(Entry.Modified mod Second);
    Target.AddBE32(Int64(Entry.Device));
    Target.AddBE32(Int64(Entry.Inode));
    Target.AddBE32(Entry.Mode);
    Target.AddBE32(Int64(Entry.User));
    Target.AddBE32(Int64(Entry.Group));
    if MayHideChange(Entry) then
      Target.AddBE32(0)
    else
      Target.AddBE32(Entry.Size and $FFFFFFFF);
    Entry.Id.AppendTo(Target);
    var Name := BytesOf(Entry.Path);
    var Flags := Entry.Stage shl 12;
    if Entry.AssumeValid then
      Flags := Flags or $8000;
    if Length(Name) < $FFF then
      Flags := Flags or Length(Name)
    else
      Flags := Flags or $FFF;
    var Size := 42 + OidSize + Length(Name);
    if Entry.IntentToAdd then
    begin
      Target.AddBE16(Flags or $4000);
      Target.AddBE16($2000);
      Inc(Size, 2);
    end
    else
      Target.AddBE16(Flags);
    Target.Add(Name);
    Target.Add(Padding, 0, 8 - Size mod 8);
  end;
  Target.Add(ChecksumOf(Target.ToBytes));
  Result := Target.ToBytes;
end;

procedure TIndex.Save;
begin
  if FLock = nil then
    raise EPit.Create('BUG: the index is saved without the lock it was read with');
  FState := FLock.Commit(ToBytes);
  FLock := nil;
  if Assigned(IndexSaved) then
    IndexSaved(FPath, HasMovedFiles, HasOtherEntries);
end;

procedure TIndex.SaveTo(const Path: string);
begin
  WriteFile(Path, ToBytes);
end;

function TIndex.LockPath: string;
begin
  Result := FPath + '.lock';
end;

// Takes over what a program has made of the file that SaveTo has written
procedure TIndex.LoadFrom(const Path: string);
begin
  Clear;
  Parse(ReadFile(Path));
end;

procedure TIndex.SaveRefreshed;
begin
  // The owner of the lock saves it, or has a reason not to
  if FLock <> nil then
    Exit;
  try
    var Lock := TLockFile.Create(FPath);
    var State := StateOf(FPath);
    if (State.Exists = FState.Exists) and (State.Inode = FState.Inode) and
        (State.Size = FState.Size) and (State.Modified = FState.Modified) then
    begin
      FState := Lock.Commit(ToBytes);
      if Assigned(IndexSaved) then
        IndexSaved(FPath, False, False);
    end;
  except
    // Only a cache: another process may hold the lock, or the directory may be read-only
    on EPit do
      Exit;
    on EInOutError do
      Exit;
  end;
end;

function TIndex.GetEntries: TArray<TIndexEntry>;
begin
  if not FIsSorted then
  begin
    var Keys := FMap.Keys.ToArray;
    TArray.Sort<string>(Keys);
    SetLength(FSorted, Length(Keys));
    for var I := 0 to High(Keys) do
      FSorted[I] := FMap[Keys[I]];
    FIsSorted := True;
  end;
  Result := FSorted;
end;

procedure TIndex.PutKey(const Key: string; const Entry: TIndexEntry);
begin
  FMap.AddOrSetValue(Key, Entry);
  FIsSorted := False;
end;

procedure TIndex.RemoveKey(const Key: string);
begin
  if FMap.ContainsKey(Key) then
  begin
    FMap.Remove(Key);
    FIsSorted := False;
  end;
end;

function TIndex.TryGet(const Path: string; out Entry: TIndexEntry): Boolean;
begin
  Result := FMap.TryGetValue(Path, Entry);
end;

function TIndex.TryGetStage(const Path: string; Stage: Integer; out Entry: TIndexEntry): Boolean;
begin
  Result := FMap.TryGetValue(KeyOf(Path, Stage), Entry);
end;

function TIndex.IsAnnounced(const Path: string): Boolean;
begin
  var Entry: TIndexEntry;
  Result := TryGet(Path, Entry) and Entry.IntentToAdd;
end;

function TIndex.IsUnmerged(const Path: string): Boolean;
begin
  Result := False;
  if FConflicts > 0 then
    for var Stage := 1 to 3 do
      if FMap.ContainsKey(KeyOf(Path, Stage)) then
        Exit(True);
end;

function TIndex.Contains(const Path: string): Boolean;
begin
  Result := FMap.ContainsKey(Path) or IsUnmerged(Path);
end;

procedure TIndex.Put(const Entry: TIndexEntry);
begin
  if Entry.Stage = 0 then
  begin
    if FMap.ContainsKey(Entry.Path) then
    begin
      PutKey(Entry.Path, Entry);
      Exit;
    end;
    Remove(Entry.Path);
    var Parent := ParentOf(Entry.Path);
    while Parent <> '' do
    begin
      Remove(Parent);
      Parent := ParentOf(Parent);
    end;
    PutKey(Entry.Path, Entry);
    Exit;
  end;
  RemoveKey(Entry.Path);
  if not FMap.ContainsKey(KeyOf(Entry.Path, Entry.Stage)) then
    Inc(FConflicts);
  PutKey(KeyOf(Entry.Path, Entry.Stage), Entry);
end;

procedure TIndex.MakeRoom(const Paths: TArray<string>);
begin
  var Names := THashSet<string>.Create;
  try
    for var Path in Paths do
      Names.Add(Path);
    for var Entry in Entries do
    begin
      var Parent := ParentOf(Entry.Path);
      while Parent <> '' do
      begin
        if Names.Contains(Parent) then
        begin
          Remove(Entry.Path);
          Break;
        end;
        Parent := ParentOf(Parent);
      end;
    end;
  finally
    Names.Free;
  end;
end;

procedure TIndex.Remove(const Path: string);
begin
  RemoveKey(Path);
  if FConflicts > 0 then
    for var Stage := 1 to 3 do
      if FMap.ContainsKey(KeyOf(Path, Stage)) then
      begin
        RemoveKey(KeyOf(Path, Stage));
        Dec(FConflicts);
      end;
end;

procedure TIndex.Clear;
begin
  FMap.Clear;
  FSorted := [];
  FIsSorted := True;
  FConflicts := 0;
end;

function TIndex.HasBelow(const Directory: string): Boolean;
begin
  var Items := Entries;
  var Wanted := Directory + '/';
  var Low := 0;
  var High := Length(Items);
  while Low < High do
  begin
    var Middle := (Low + High) div 2;
    if Items[Middle].Path < Wanted then
      Low := Middle + 1
    else
      High := Middle;
  end;
  Result := (Low < Length(Items)) and Items[Low].Path.StartsWith(Wanted);
end;

function TIndex.UnmergedPaths: TArray<string>;
begin
  Result := [];
  if FConflicts = 0 then
    Exit;
  for var Entry in Entries do
    if (Entry.Stage > 0) and
        ((Length(Result) = 0) or (Result[High(Result)] <> Entry.Path)) then
      Result := Result + [Entry.Path];
end;

function TIndex.HasConflicts: Boolean;
begin
  Result := FConflicts > 0;
end;

function TIndex.IsRacy(const Entry: TIndexEntry): Boolean;
begin
  var Written := FState.Modified div Second;
  Result := (Entry.Modified div Second >= Written) or (Int64(Entry.ChangedSeconds) >= Written);
end;

function WriteTreeOf(const Index: TIndex; const Objects: TObjectStore): TOid;
begin
  if Index.HasConflicts then
  begin
    for var Entry in Index.Entries do
      if Entry.Stage > 0 then
        WriteLn(ErrOutput, Entry.Path, ': unmerged (', Entry.Id.ToHex, ')');
    raise EPit.Create('git-write-tree: error building trees');
  end;
  var Items := Index.Entries;
  // The open directories from the top to the current one, and their entries so far
  var Names := TVec<string>.Create;
  var Open := TVec<TVec<TTreeEntry>>.Create;
  Names.Add('');
  Open.Add(TVec<TTreeEntry>.Create);

  var CloseLast: TProc :=
      procedure
      begin
        var List := Open.Pop.ToArray;
        SortTree(List);
        var Name := Names.Pop;
        var Item := Default(TTreeEntry);
        Item.Mode := ModeTree;
        Item.Name := NameOf(Name);
        Item.Id := Objects.Write(TObjectKind.Tree, BuildTree(List));
        Open.Last.Add(Item);
      end;

  for var Entry in Items do
  begin
    if Entry.IntentToAdd then
      Continue;
    var Directory := ParentOf(Entry.Path);
    while not ((Names.Last = '') or (Directory = Names.Last) or
        Directory.StartsWith(Names.Last + '/')) do
      CloseLast();
    while Directory <> Names.Last do
    begin
      var Start := 0;
      if Names.Last <> '' then
        Start := Length(Names.Last) + 1;
      var Slash := Directory.IndexOf('/', Start);
      if Slash < 0 then
        Slash := Length(Directory);
      Names.Add(Directory.Substring(0, Slash));
      Open.Add(TVec<TTreeEntry>.Create);
    end;
    var Item := Default(TTreeEntry);
    Item.Mode := Entry.Mode;
    Item.Name := NameOf(Entry.Path);
    Item.Id := Entry.Id;
    Open.Last.Add(Item);
  end;
  while Names.Count > 1 do
    CloseLast();
  var Top := Open.Last.ToArray;
  SortTree(Top);
  Result := Objects.Write(TObjectKind.Tree, BuildTree(Top));
end;

end.
