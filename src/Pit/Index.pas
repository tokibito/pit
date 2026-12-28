unit Pit.Index;

// The index, version 2 to 4 (gitformat-index), with the names of the trees it was made from. A
// split index and a sparse index are read, and written as a whole one.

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
    // Not in the work tree, on purpose
    SkipWorktree: Boolean;
    // Compared with the file by this process
    Fresh: Boolean;
    procedure SetState(const State: TFileState);
    // Whether the file is as it was at SetState. The device is left out: it can be another one
    // each time a file system is mounted.
    function HasState(const State: TFileState): Boolean;
  end;

  // What the configuration says about the index of a repository
  TIndexSettings = class(TRefObject)
  public
    // 0 for the one of the file, or 2
    Version: Integer;
    // Leaves out the checksum
    SkipHash: Boolean;
    // Entries that are skipped are taken in again when their files are there
    FindsSkipped: Boolean;
    // To expand the directories of a sparse index
    Objects: TObjectStore;
  end;

  // A directory of the index and the tree that has its entries (the TREE extension)
  TCachedTree = class(TRefObject)
  public
    Name: string;
    // The entries below the directory, or -1 when they have changed since the tree was written
    Count: Integer;
    Id: TOid;
    Children: TArray<TCachedTree>;
    constructor Create(const AName: string);
    function Find(const AName: string): TCachedTree;
    // As Find, but makes a new one
    function Need(const AName: string): TCachedTree;
    // The names of the trees that are known, below it too
    function AllIds: TArray<TOid>;
  end;

  // The versions a resolved conflict had, by stage from 1 on. A mode of 0 is for a missing one.
  TUndoEntry = record
    Path: string;
    Modes: TArray<Integer>;
    Ids: TArray<TOid>;
  end;

  TIndex = class(TRefObject)
  private
    FSettings: TIndexSettings;
    FVersion: Integer;
    FWasSparse: Boolean;
    FTrees: TCachedTree;
    FTreesChanged: Boolean;
    FUndo: TVec<TUndoEntry>;
    FPath: string;
    FWorkTree: string;
    // Nil until entries are added or removed: the sorted entries are enough to find one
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
    procedure ParseTrees(const Data: TBytes; At, Stop: Integer);
    procedure ParseUndo(const Data: TBytes; At, Stop: Integer);
    procedure JoinShared(const Data: TBytes; At, Stop: Integer);
    procedure ExpandDirectories;
    procedure FindSkipped;
    function PositionOf(const Path: string; Stage: Integer): Integer;
    procedure NeedMap;
    procedure Invalidate(const Path: string);
    procedure NoteUndo(const Path: string);
    procedure AddExtension(const Target: TByteBuilder; const Name: string; const Contents: TBytes);
    function TreesToBytes: TBytes;
    function UndoToBytes: TBytes;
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
    // The top tree. Only what has changed since is made again.
    function WriteTrees(const Objects: TObjectStore): TOid;
    // Notes which directories are the same as in the tree
    procedure MatchTrees(const Objects: TObjectStore; const Tree: TOid);
    // The first position of an entry that is not below Path, a text that all of them compare to
    function LowerBound(const Path: string): Integer;
    // Versions of conflicts that were resolved
    function UndoEntries: TArray<TUndoEntry>;
    procedure AddUndo(const Undo: TUndoEntry);
    procedure ClearUndo;
    // Brings a conflict back that was resolved. Returns whether there was one
    function Unresolve(const Path: string): Boolean;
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
    property Trees: TCachedTree read FTrees;
    // Whether the file has directories in place of files outside of a sparse checkout
    property WasSparse: Boolean read FWasSparse;
    // Whether trees were written that the file does not have
    property HasNewTrees: Boolean read FTreesChanged;
    // Of the file: 2 to 4. A new one can be set.
    property Version: Integer read FVersion write FVersion;
  end;

type
  THashStored = reference to function(const WorkTree, Path: string; const Data: TBytes): TOid;

var
  // The name that the contents of a file of the work tree get when they are stored
  HashStored: THashStored;
  // Told about each index that was written
  IndexSaved: reference to procedure(const Path: string; MovedFiles, OtherEntries: Boolean);
  // For the next index: TRepo sets it when it is asked for the path
  NextIndexSettings: TIndexSettings;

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
  Pit.Pack,
  Puy.Bytes;

const
  Second = 1000000000;

{ TCachedTree }

constructor TCachedTree.Create(const AName: string);
begin
  inherited Create;
  Name := AName;
  Count := -1;
end;

function TCachedTree.Find(const AName: string): TCachedTree;
begin
  for var Child in Children do
    if Child.Name = AName then
      Exit(Child);
  Result := nil;
end;

function TCachedTree.AllIds: TArray<TOid>;
begin
  Result := [];
  if Count >= 0 then
    Result := [Id];
  for var Child in Children do
    Result := Result + Child.AllIds;
end;

function TCachedTree.Need(const AName: string): TCachedTree;
begin
  Result := Find(AName);
  if Result = nil then
  begin
    Result := TCachedTree.Create(AName);
    Children := Children + [Result];
  end;
end;

{ TIndexEntry }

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
  FSettings := NextIndexSettings;
  if FSettings = nil then
    FSettings := TIndexSettings.Create;
  FTrees := TCachedTree.Create('');
  FUndo := TVec<TUndoEntry>.Create;
  FIsSorted := True;
  // Before the file is read
  if Lock then
    FLock := TLockFile.Create(APath);
  if FileExists(APath) then
  begin
    FState := StateOf(APath);
    Parse(ReadFile(APath));
    FindSkipped;
  end;
end;

destructor TIndex.Destroy;
begin
  if FMap <> nil then
    FMap.Free;
  inherited Destroy;
end;

// A number in the encoding of the offsets of deltas (gitformat-pack)
function ReadOffset(const Data: TBytes; var At: Integer): Integer;
begin
  var B := Integer(Data[At]);
  Inc(At);
  Result := B and $7F;
  while B >= $80 do
  begin
    B := Data[At];
    Inc(At);
    Result := ((Result + 1) shl 7) or (B and $7F);
  end;
end;

procedure TIndex.Parse(const Data: TBytes);
begin
  if (Length(Data) < 12 + OidSize) or (BE32(Data, 0) <> $44495243) then
    raise EPit.Create('index file corrupt');
  FVersion := Integer(BE32(Data, 4));
  if (FVersion < 2) or (FVersion > 4) then
    raise EPit.CreateFmt('index version %d is not supported', [FVersion]);
  var Body := Length(Data) - OidSize;
  // Zero when the checksum was left out (index.skipHash)
  var Expected := TOid.FromBytes(Data, Body);
  if not Expected.IsZero then
  begin
    var Hash := THasher.Create;
    Hash.Update(Data, Body);
    if Hash.Id <> Expected then
      raise EPit.Create('index file corrupt: bad signature');
  end;
  var Count := Integer(BE32(Data, 8));
  if Count > Body div (OidSize + 42) then
    raise EPit.Create('index file corrupt');
  SetLength(FSorted, Count);
  // The numbers of an entry are read at once, which is much faster than one by one
  var Fixed := 10 + OidSize div 4;
  var Values: TArray<Cardinal>;
  SetLength(Values, 18);
  var HasDirectories := False;
  var LastPath: TBytes := nil;
  var At := 12;
  for var I := 0 to Count - 1 do
  begin
    var Entry := Default(TIndexEntry);
    BytesToArray(Data, At, Values, 0, Fixed, TByteOrder.BigEndian);
    Entry.ChangedSeconds := Values[0];
    Entry.ChangedNanos := Values[1];
    Entry.Modified := Int64(Values[2]) * Second + Int64(Values[3]);
    Entry.Device := Values[4];
    Entry.Inode := Values[5];
    Entry.Mode := Integer(Values[6]);
    Entry.User := Values[7];
    Entry.Group := Values[8];
    Entry.Size := Int64(Values[9]);
    Entry.Id := TOid.FromWords(Values, 10);
    var Flags := BE16(Data, At + 40 + OidSize);
    Entry.AssumeValid := Flags and $8000 <> 0;
    Entry.Stage := Flags shr 12 and 3;
    var Start := At + 42 + OidSize;
    if Flags and $4000 <> 0 then
    begin
      if FVersion < 3 then
        raise EPit.Create('index file corrupt');
      var More := BE16(Data, Start);
      Entry.SkipWorktree := More and $4000 <> 0;
      Entry.IntentToAdd := More and $2000 <> 0;
      Inc(Start, 2);
    end;
    if FVersion = 4 then
    begin
      // The end of the path before is cut off, and the rest is stored
      var Kept := Length(LastPath) - ReadOffset(Data, Start);
      var Stop := IndexOfByte(Data, 0, Start);
      if (Kept < 0) or (Stop < 0) then
        raise EPit.Create('index file corrupt');
      SetLength(LastPath, Kept + Stop - Start);
      if Stop > Start then
        TArray.Copy<Byte>(Data, LastPath, Start, Kept, Stop - Start);
      Entry.Path := TextOf(LastPath);
      At := Stop + 1;
    end
    else
    begin
      var Size := Flags and $FFF;
      if Size = $FFF then
        Size := IndexOfByte(Data, 0, Start) - Start;
      Entry.Path := TextOf(Data, Start, Size);
      At := At + (Start - At + Size + 8) and not 7;
    end;
    if Entry.Stage > 0 then
      Inc(FConflicts);
    HasDirectories := HasDirectories or (Entry.Mode = ModeTree);
    FSorted[I] := Entry;
  end;
  while At + 8 <= Body do
  begin
    var Name := TextOf(Data, At, 4);
    var Start := At + 8;
    At := Start + Integer(BE32(Data, At + 4));
    if (At > Body) or (At < Start) then
      raise EPit.Create('index file corrupt');
    case Name of
      'TREE': ParseTrees(Data, Start, At);
      'REUC': ParseUndo(Data, Start, At);
      'link': JoinShared(Data, Start, At);
      // Only says that there can be directories
      'sdir': ;
    else
      // The others are for speed. One in lowercase would change the meaning of the entries
      if Data[Start - 8] >= 97 then
        raise EPit.CreateFmt('index uses the extension %s, which is not supported', [Name]);
    end;
  end;
  if HasDirectories then
    ExpandDirectories;
end;

procedure TIndex.ParseTrees(const Data: TBytes; At, Stop: Integer);
begin
  // The directories that still wait for children, and how many
  var Open := TVec<TCachedTree>.Create;
  var Missing := TVec<Integer>.Create;
  while At < Stop do
  begin
    var NameEnd := IndexOfByte(Data, 0, At);
    var LineEnd := IndexOfByte(Data, 10, NameEnd + 1);
    if (NameEnd < 0) or (LineEnd < 0) or (LineEnd >= Stop) then
      Break;
    var Node := TCachedTree.Create(TextOf(Data, At, NameEnd - At));
    var Numbers := TextOf(Data, NameEnd + 1, LineEnd - NameEnd - 1).Split([' ']);
    var Below := 0;
    if (Length(Numbers) <> 2) or not TryStrToInt(Numbers[0], Node.Count) or
        not TryStrToInt(Numbers[1], Below) then
      Break;
    At := LineEnd + 1;
    if Node.Count >= 0 then
    begin
      if At + OidSize > Stop then
        Break;
      Node.Id := TOid.FromBytes(Data, At);
      Inc(At, OidSize);
    end;
    if Open.Count = 0 then
      FTrees := Node
    else
    begin
      Open.Last.Children := Open.Last.Children + [Node];
      Missing[Missing.Count - 1] := Missing.Last - 1;
    end;
    Open.Add(Node);
    Missing.Add(Below);
    while (Open.Count > 0) and (Missing.Last <= 0) do
    begin
      Open.Pop;
      Missing.Pop;
    end;
    if Open.Count = 0 then
      Exit;
  end;
  // Not as it should be, but it can be made again
  FTrees := TCachedTree.Create('');
end;

procedure TIndex.ParseUndo(const Data: TBytes; At, Stop: Integer);
begin
  while At < Stop do
  begin
    var Entry := Default(TUndoEntry);
    var Next := IndexOfByte(Data, 0, At);
    Entry.Path := TextOf(Data, At, Next - At);
    At := Next + 1;
    for var I := 1 to 3 do
    begin
      Next := IndexOfByte(Data, 0, At);
      Entry.Modes := Entry.Modes + [OctalToInt(TextOf(Data, At, Next - At))];
      At := Next + 1;
    end;
    for var I := 0 to 2 do
      if Entry.Modes[I] <> 0 then
      begin
        Entry.Ids := Entry.Ids + [TOid.FromBytes(Data, At)];
        Inc(At, OidSize);
      end
      else
        Entry.Ids := Entry.Ids + [TOid.Zero];
    FUndo.Add(Entry);
  end;
end;

// The positions of the set bits of an EWAH bitmap (gitformat-bitmap)
function ReadBitmap(const Data: TBytes; var At: Integer): TArray<Integer>;
begin
  var Bits := TVec<Integer>.Create;
  var Words := Integer(BE32(Data, At + 4));
  Inc(At, 8);
  var Stop := At + 8 * Words;
  var Position := 0;
  while At < Stop do
  begin
    // How many words of equal bits and how many words as they are follow
    var Marker := BE64(Data, At);
    Inc(At, 8);
    var Equal := Integer(Marker shr 1 and $FFFFFFFF) * 64;
    if Odd(Marker) then
      for var I := Position to Position + Equal - 1 do
        Bits.Add(I);
    Inc(Position, Equal);
    for var I := 1 to Integer(Marker shr 33) do
    begin
      var Word := BE64(Data, At);
      Inc(At, 8);
      for var Bit := 0 to 63 do
        if Odd(Word shr Bit) then
          Bits.Add(Position + Bit);
      Inc(Position, 64);
    end;
  end;
  Inc(At, 4);
  Result := Bits.ToArray;
end;

// A split index: the entries read so far replace some of a shared file, or are new
procedure TIndex.JoinShared(const Data: TBytes; At, Stop: Integer);
begin
  var Id := TOid.FromBytes(Data, At);
  Inc(At, OidSize);
  if Id.IsZero then
    Exit;
  var Deleted: TArray<Integer> := [];
  var Replaced: TArray<Integer> := [];
  if At < Stop then
  begin
    Deleted := ReadBitmap(Data, At);
    Replaced := ReadBitmap(Data, At);
  end;
  var Path := JoinPath(ParentOf(FPath), 'sharedindex.' + Id.ToHex);
  if not IsFile(Path) then
    raise EPit.CreateFmt('could not open ''%s'': No such file or directory', [Path]);
  // Without the settings: skipped files are looked for once, at the end
  var Shared := TIndex.Create(Path, '');
  var Items := Shared.FSorted;
  var Own := FSorted;
  FMap := TDictionary<string, TIndexEntry>.Create;
  for var I := 0 to High(Replaced) do
  begin
    var Entry := Own[I];
    // The name can be left out
    Entry.Path := Items[Replaced[I]].Path;
    Entry.Stage := Items[Replaced[I]].Stage;
    Items[Replaced[I]] := Entry;
  end;
  for var I in Deleted do
    Items[I].Path := '';
  for var Entry in Items + Copy(Own, Length(Replaced), Length(Own)) do
    if Entry.Path <> '' then
      FMap.AddOrSetValue(KeyOf(Entry.Path, Entry.Stage), Entry);
  FIsSorted := False;
  FConflicts := 0;
  for var Entry in FMap.Values do
    if Entry.Stage > 0 then
      Inc(FConflicts);
end;

// The files of the directories of a sparse index, which all are outside of the sparse checkout
procedure TIndex.ExpandDirectories;
begin
  if FSettings.Objects = nil then
    raise EPit.Create('the index is sparse, which is not supported here');
  var Objects := FSettings.Objects;
  var Found := TVec<TIndexEntry>.Create;
  var Expand: TProc<string, TOid> := nil;
  Expand :=
      procedure(Prefix: string; Tree: TOid)
      begin
        for var Item in Objects.ReadTree(Tree) do
          if Item.IsTree then
            Expand(Prefix + Item.Name + '/', Item.Id)
          else
          begin
            var Entry := MakeEntry(Prefix + Item.Name, Item.Mode, Item.Id);
            Entry.SkipWorktree := True;
            Found.Add(Entry);
          end;
      end;
  for var Entry in Entries do
    if Entry.Mode = ModeTree then
      Expand(Entry.Path, Entry.Id)
    else
      Found.Add(Entry);
  Expand := nil;
  FSorted := Found.ToArray;
  if FMap <> nil then
  begin
    FMap.Free;
    FMap := nil;
  end;
  FIsSorted := True;
  // The counts of the cached trees are of the directories
  FTrees := TCachedTree.Create('');
  FWasSparse := True;
end;

// Files that should not be there but are, so that their changes are seen
procedure TIndex.FindSkipped;
begin
  if not FSettings.FindsSkipped or (FWorkTree = '') then
    Exit;
  var Items := Entries;
  // Most are in directories that are not there
  var Folder := '';
  var IsThere := True;
  for var I := 0 to High(Items) do
    if Items[I].SkipWorktree then
    begin
      var Parent := ParentOf(Items[I].Path);
      if (Parent <> Folder) and not (not IsThere and Parent.StartsWith(Folder + '/')) then
      begin
        Folder := Parent;
        IsThere := (Parent = '') or IsDirectory(JoinPath(FWorkTree, Parent));
      end;
      if IsThere and StateOf(JoinPath(FWorkTree, Items[I].Path)).Exists then
      begin
        FSorted[I].SkipWorktree := False;
        if FMap <> nil then
          FMap[KeyOf(Items[I].Path, Items[I].Stage)] := FSorted[I];
      end;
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

procedure TIndex.AddExtension(
  const Target: TByteBuilder;
  const Name: string;
  const Contents: TBytes
);
begin
  Target.AddText(Name);
  Target.AddBE32(Length(Contents));
  Target.Add(Contents);
end;

function TIndex.TreesToBytes: TBytes;
begin
  var Target := TByteBuilder.Create;
  // The children in the order of git, which looks for them by it: the shortest names first
  var Add: TProc<TCachedTree> := nil;
  Add :=
      procedure(Node: TCachedTree)
      begin
        var Children: TArray<TCachedTree> := [];
        for var Child in Node.Children do
          if (Child.Count > 0) or (Length(Child.Children) > 0) then
          begin
            Children := Children + [Child];
            var Size := Length(BytesOf(Child.Name));
            var I := High(Children);
            while I > 0 do
            begin
              var Other := Children[I - 1];
              var OtherSize := Length(BytesOf(Other.Name));
              if (OtherSize < Size) or (OtherSize = Size) and (Other.Name < Child.Name) then
                Break;
              Exchange(Children, I, I - 1);
              Dec(I);
            end;
          end;
        Target.AddText(
          Node.Name + #0 + Node.Count.ToString + ' ' + Length(Children).ToString + NewLine
        );
        if Node.Count >= 0 then
          Node.Id.AppendTo(Target);
        for var Child in Children do
          Add(Child);
      end;
  Add(FTrees);
  Add := nil;
  Result := Target.ToBytes;
end;

function TIndex.UndoToBytes: TBytes;
begin
  var Target := TByteBuilder.Create;
  for var Entry in FUndo.ToArray do
  begin
    Target.AddText(Entry.Path + #0);
    for var Mode in Entry.Modes do
      Target.AddText(IntToOctal(Mode) + #0);
    for var I := 0 to 2 do
      if Entry.Modes[I] <> 0 then
        Entry.Ids[I].AppendTo(Target);
  end;
  Result := Target.ToBytes;
end;

procedure AddOffset(const Target: TByteBuilder; Value: Integer);
begin
  var Bytes: TArray<Integer> := [Value and $7F];
  Value := Value shr 7;
  while Value > 0 do
  begin
    Dec(Value);
    Bytes := Bytes + [Value and $7F or $80];
    Value := Value shr 7;
  end;
  for var I := High(Bytes) downto 0 do
    Target.AddByte(Bytes[I]);
end;

function TIndex.ToBytes: TBytes;
begin
  var Target := TByteBuilder.Create;
  var Items := Entries;
  var Extended := False;
  for var Entry in Items do
    if Entry.IntentToAdd or Entry.SkipWorktree then
    begin
      Extended := True;
      Break;
    end;
  if FVersion = 0 then
    FVersion := FSettings.Version;
  if FVersion < 4 then
    if Extended then
      FVersion := 3
    else
      FVersion := 2;
  Target.AddText('DIRC');
  Target.AddBE32(FVersion);
  Target.AddBE32(Length(Items));
  var Padding: TBytes := [0, 0, 0, 0, 0, 0, 0, 0];
  // All numbers of an entry are written at once
  var Fixed := 10 + OidSize div 4;
  var Values: TArray<Cardinal>;
  SetLength(Values, 18);
  var Head: TBytes;
  SetLength(Head, 72);
  var LastName: TBytes := nil;
  for var Entry in Items do
  begin
    Values[0] := Entry.ChangedSeconds;
    Values[1] := Entry.ChangedNanos;
    Values[2] := Cardinal(Entry.Modified div Second);
    Values[3] := Cardinal(Entry.Modified mod Second);
    Values[4] := Entry.Device;
    Values[5] := Entry.Inode;
    Values[6] := Cardinal(Entry.Mode);
    Values[7] := Entry.User;
    Values[8] := Entry.Group;
    if MayHideChange(Entry) then
      Values[9] := 0
    else
      Values[9] := Cardinal(Entry.Size and $FFFFFFFF);
    Values[10] := Cardinal(Entry.Id.A shr 32);
    Values[11] := Cardinal(Entry.Id.A and $FFFFFFFF);
    Values[12] := Cardinal(Entry.Id.B shr 32);
    Values[13] := Cardinal(Entry.Id.B and $FFFFFFFF);
    Values[14] := Cardinal(Entry.Id.C shr 32);
    if OidSize = 32 then
    begin
      Values[15] := Cardinal(Entry.Id.C and $FFFFFFFF);
      Values[16] := Cardinal(Entry.Id.D shr 32);
      Values[17] := Cardinal(Entry.Id.D and $FFFFFFFF);
    end;
    ArrayToBytes(Values, 0, Fixed, Head, 0, TByteOrder.BigEndian);
    Target.Add(Head, 0, 4 * Fixed);
    var Name := BytesOf(Entry.Path);
    var Flags := Entry.Stage shl 12;
    if Entry.AssumeValid then
      Flags := Flags or $8000;
    if Length(Name) < $FFF then
      Flags := Flags or Length(Name)
    else
      Flags := Flags or $FFF;
    var Size := 42 + OidSize + Length(Name);
    if Entry.IntentToAdd or Entry.SkipWorktree then
    begin
      Target.AddBE16(Flags or $4000);
      var More := 0;
      if Entry.SkipWorktree then
        More := $4000;
      if Entry.IntentToAdd then
        More := More or $2000;
      Target.AddBE16(More);
      Inc(Size, 2);
    end
    else
      Target.AddBE16(Flags);
    if FVersion = 4 then
    begin
      var Same := 0;
      while (Same < Length(Name)) and (Same < Length(LastName)) and
          (Name[Same] = LastName[Same]) do
        Inc(Same);
      AddOffset(Target, Length(LastName) - Same);
      Target.Add(Name, Same, Length(Name) - Same);
      Target.AddByte(0);
      LastName := Name;
    end
    else
    begin
      Target.Add(Name);
      Target.Add(Padding, 0, 8 - Size mod 8);
    end;
  end;
  if (FTrees.Count >= 0) or (Length(FTrees.Children) > 0) then
    AddExtension(Target, 'TREE', TreesToBytes);
  if FUndo.Count > 0 then
    AddExtension(Target, 'REUC', UndoToBytes);
  if FSettings.SkipHash then
    TOid.Zero.AppendTo(Target)
  else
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

function TIndex.LowerBound(const Path: string): Integer;
begin
  var Items := Entries;
  Result := 0;
  var High := Length(Items);
  while Result < High do
  begin
    var Middle := (Result + High) div 2;
    if Items[Middle].Path < Path then
      Result := Middle + 1
    else
      High := Middle;
  end;
end;

function TIndex.PositionOf(const Path: string; Stage: Integer): Integer;
begin
  Result := LowerBound(Path);
  while (Result < Length(FSorted)) and (FSorted[Result].Path = Path) do
  begin
    if FSorted[Result].Stage = Stage then
      Exit;
    Inc(Result);
  end;
  Result := -1;
end;

procedure TIndex.NeedMap;
begin
  if FMap <> nil then
    Exit;
  FMap := TDictionary<string, TIndexEntry>.Create(Length(FSorted));
  for var Entry in FSorted do
    FMap.AddOrSetValue(KeyOf(Entry.Path, Entry.Stage), Entry);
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

// The trees above the path are no longer those of the index
procedure TIndex.Invalidate(const Path: string);
begin
  var Node := FTrees;
  var Start := 0;
  while Node <> nil do
  begin
    Node.Count := -1;
    var Slash := Path.IndexOf('/', Start);
    if (Slash < 0) or (Length(Node.Children) = 0) then
      Exit;
    Node := Node.Find(Path.Substring(Start, Slash - Start));
    Start := Slash + 1;
  end;
end;

procedure TIndex.PutKey(const Key: string; const Entry: TIndexEntry);
begin
  if FIsSorted then
  begin
    var Position := PositionOf(Entry.Path, Entry.Stage);
    if Position >= 0 then
    begin
      var Old := FSorted[Position];
      if (Old.Id <> Entry.Id) or (Old.Mode <> Entry.Mode) or
          (Old.IntentToAdd <> Entry.IntentToAdd) then
        Invalidate(Entry.Path);
      FSorted[Position] := Entry;
      if FMap <> nil then
        FMap[Key] := Entry;
      Exit;
    end;
  end;
  Invalidate(Entry.Path);
  NeedMap;
  FMap.AddOrSetValue(Key, Entry);
  FIsSorted := False;
end;

procedure TIndex.RemoveKey(const Key: string);
begin
  NeedMap;
  var Old: TIndexEntry;
  if FMap.TryGetValue(Key, Old) then
  begin
    Invalidate(Old.Path);
    FMap.Remove(Key);
    FIsSorted := False;
  end;
end;

function TIndex.TryGetStage(const Path: string; Stage: Integer; out Entry: TIndexEntry): Boolean;
begin
  if FMap <> nil then
    Exit(FMap.TryGetValue(KeyOf(Path, Stage), Entry));
  var Position := PositionOf(Path, Stage);
  Result := Position >= 0;
  if Result then
    Entry := FSorted[Position]
  else
    Entry := Default(TIndexEntry);
end;

function TIndex.TryGet(const Path: string; out Entry: TIndexEntry): Boolean;
begin
  Result := TryGetStage(Path, 0, Entry);
end;

function TIndex.IsAnnounced(const Path: string): Boolean;
begin
  var Entry: TIndexEntry;
  Result := TryGet(Path, Entry) and Entry.IntentToAdd;
end;

function TIndex.IsUnmerged(const Path: string): Boolean;
begin
  Result := False;
  var Entry: TIndexEntry;
  if FConflicts > 0 then
    for var Stage := 1 to 3 do
      if TryGetStage(Path, Stage, Entry) then
        Exit(True);
end;

function TIndex.Contains(const Path: string): Boolean;
begin
  var Entry: TIndexEntry;
  Result := TryGet(Path, Entry) or IsUnmerged(Path);
end;

procedure TIndex.Put(const Entry: TIndexEntry);
begin
  if Entry.Stage = 0 then
  begin
    if not IsUnmerged(Entry.Path) then
    begin
      var Old: TIndexEntry;
      if TryGet(Entry.Path, Old) then
      begin
        PutKey(Entry.Path, Entry);
        Exit;
      end;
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
  var Key := KeyOf(Entry.Path, Entry.Stage);
  if not FMap.ContainsKey(Key) then
    Inc(FConflicts);
  PutKey(Key, Entry);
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

// Keeps the versions of a conflict that goes away
procedure TIndex.NoteUndo(const Path: string);
begin
  var Undo := Default(TUndoEntry);
  Undo.Path := Path;
  for var Stage := 1 to 3 do
  begin
    var Entry: TIndexEntry;
    if not TryGetStage(Path, Stage, Entry) then
      Entry := Default(TIndexEntry);
    Undo.Modes := Undo.Modes + [Entry.Mode];
    Undo.Ids := Undo.Ids + [Entry.Id];
  end;
  AddUndo(Undo);
end;

procedure TIndex.AddUndo(const Undo: TUndoEntry);
begin
  var Path := Undo.Path;
  var At := 0;
  while (At < FUndo.Count) and (FUndo[At].Path < Path) do
    Inc(At);
  if (At < FUndo.Count) and (FUndo[At].Path = Path) then
  begin
    FUndo[At] := Undo;
    Exit;
  end;
  var Items := FUndo.ToArray;
  FUndo := TVec<TUndoEntry>.Create;
  FUndo.AddRange(Copy(Items, 0, At) + [Undo] + Copy(Items, At, Length(Items)));
end;

function TIndex.UndoEntries: TArray<TUndoEntry>;
begin
  Result := FUndo.ToArray;
end;

procedure TIndex.ClearUndo;
begin
  FUndo := TVec<TUndoEntry>.Create;
end;

function TIndex.Unresolve(const Path: string): Boolean;
begin
  Result := False;
  var Items := FUndo.ToArray;
  FUndo := TVec<TUndoEntry>.Create;
  for var Item in Items do
  begin
    if Item.Path <> Path then
    begin
      FUndo.Add(Item);
      Continue;
    end;
    RemoveKey(Path);
    for var I := 0 to 2 do
      if Item.Modes[I] <> 0 then
        Put(MakeEntry(Path, Item.Modes[I], Item.Ids[I], I + 1));
    Result := True;
  end;
end;

procedure TIndex.Remove(const Path: string);
begin
  if IsUnmerged(Path) then
    NoteUndo(Path)
  else if not Contains(Path) then
    Exit;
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
  if FMap <> nil then
  begin
    FMap.Free;
    FMap := nil;
  end;
  FSorted := [];
  FIsSorted := True;
  FConflicts := 0;
  FTrees := TCachedTree.Create('');
  ClearUndo;
end;

function TIndex.HasBelow(const Directory: string): Boolean;
begin
  var Position := LowerBound(Directory + '/');
  Result := (Position < Length(FSorted)) and
      FSorted[Position].Path.StartsWith(Directory + '/');
end;

function TIndex.WriteTrees(const Objects: TObjectStore): TOid;
begin
  var Items := Entries;
  var At := 0;
  // Returns whether there is something in the directory
  var Build: TFunc<TCachedTree, string, Boolean> := nil;
  Build :=
      function(Node: TCachedTree; Prefix: string): Boolean
      begin
        if (Node.Count > 0) and (At + Node.Count <= Length(Items)) and Objects.Exists(Node.Id) then
        begin
          Inc(At, Node.Count);
          Exit(True);
        end;
        var Start := At;
        var IsWhole := True;
        var List := TVec<TTreeEntry>.Create;
        var Children: TArray<TCachedTree> := [];
        while (At < Length(Items)) and Items[At].Path.StartsWith(Prefix) do
        begin
          var Entry := Items[At];
          var Item := Default(TTreeEntry);
          var Slash := Entry.Path.IndexOf('/', Length(Prefix));
          if Slash >= 0 then
          begin
            Item.Name := Entry.Path.Substring(Length(Prefix), Slash - Length(Prefix));
            var Child := Node.Find(Item.Name);
            if Child = nil then
              Child := TCachedTree.Create(Item.Name);
            Children := Children + [Child];
            var HasFiles := Build(Child, Prefix + Item.Name + '/');
            IsWhole := IsWhole and (Child.Count >= 0);
            if not HasFiles then
              Continue;
            Item.Mode := ModeTree;
            Item.Id := Child.Id;
            List.Add(Item);
            Continue;
          end;
          Inc(At);
          if Entry.IntentToAdd then
          begin
            // The tree is not the one of the index then
            IsWhole := False;
            Continue;
          end;
          Item.Mode := Entry.Mode;
          Item.Name := Entry.Path.Substring(Length(Prefix));
          Item.Id := Entry.Id;
          List.Add(Item);
        end;
        Node.Children := Children;
        Node.Count := -1;
        if IsWhole then
          Node.Count := At - Start;
        FTreesChanged := True;
        Result := (List.Count > 0) or (Prefix = '');
        if not Result then
          Exit;
        var Sorted := List.ToArray;
        SortTree(Sorted);
        Node.Id := Objects.Write(TObjectKind.Tree, BuildTree(Sorted));
      end;
  Build(FTrees, '');
  Build := nil;
  Result := FTrees.Id;
end;

procedure TIndex.MatchTrees(const Objects: TObjectStore; const Tree: TOid);
begin
  var Items := Entries;
  var At := 0;
  var Match: TFunc<TCachedTree, TOid, string, Boolean> := nil;
  Match :=
      function(Node: TCachedTree; Id: TOid; Prefix: string): Boolean
      begin
        if (Node.Count >= 0) and (Node.Id = Id) then
        begin
          Inc(At, Node.Count);
          Exit(True);
        end;
        Result := True;
        var Start := At;
        for var Entry in Objects.ReadTree(Id) do
        begin
          var Path := Prefix + Entry.Name;
          if Entry.IsTree then
            Path := Path + '/';
          while (At < Length(Items)) and (Items[At].Path < Path) do
          begin
            Inc(At);
            Result := False;
          end;
          if Entry.IsTree then
          begin
            if (At = Length(Items)) or not Items[At].Path.StartsWith(Path) or
                not Match(Node.Need(Entry.Name), Entry.Id, Path) then
              Result := False;
          end
          else if (At < Length(Items)) and (Items[At].Path = Path) then
          begin
            if (Items[At].Id <> Entry.Id) or (Items[At].Mode <> Entry.Mode) or
                (Items[At].Stage > 0) or Items[At].IntentToAdd then
              Result := False;
            Inc(At);
          end
          else
            Result := False;
        end;
        while (At < Length(Items)) and Items[At].Path.StartsWith(Prefix) do
        begin
          Inc(At);
          Result := False;
        end;
        if Result then
        begin
          Node.Count := At - Start;
          Node.Id := Id;
          FTreesChanged := True;
        end;
      end;
  Match(FTrees, Tree, '');
  Match := nil;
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
  Result := Index.WriteTrees(Objects);
end;

end.
