unit Pit.PackWriter;

// Writes packs with deltas and their indexes, and makes the index of a pack that has none
// (gitformat-pack).

interface

uses
  Pit.Base,
  Pit.Filters,
  Pit.Objects,
  Pit.Oid,
  Pit.Pack,
  System.Generics.Collections,
  System.SysUtils;

type
  // An object to pack. Objects with similar hints are tried as bases for each other.
  TPackItem = record
    Id: TOid;
    // The path of a file or directory, for the hint
    Name: string;
  end;

  TIndexItem = record
    Id: TOid;
    Offset: Int64;
    Crc: Cardinal;
  end;

  TPackResult = record
    // Empty when the pack was written to a file
    Pack: TBytes;
    Index: TBytes;
    // The reverse index
    Reverse: TBytes;
    // The checksum at the end of the pack, which is its name
    Name: string;
    // Of the files that were written, without the extension
    Path: string;
    Count: Integer;
    Deltas: Integer;
  end;

  TPackSettings = record
    // How many objects are tried as the base of one
    Window: Integer;
    Depth: Integer;
    // Take over deltas of existing packs
    Reuse: Boolean;
    // Take over objects that are not deltas as they are compressed
    ReuseObjects: Boolean;
    // Bases that the receiver has but that are not in the pack are allowed
    Thin: Boolean;
    // Bytes in one pack file, after which another one is started; 0 for no limit
    MaxSize: Int64;
    // The files get a mark that a remote has what is missing (.promisor)
    IsPromised: Boolean;
    class function Default: TPackSettings; static;
  end;

  TCollectOptions = record
    // Commits below which nothing is wanted, and below which the receiver has nothing, although it
    // has the commits (shallow clones). Can be nil
    CutTips, CutHidden: THashSet<TOid>;
    Filter: TObjectFilter;
    // Leave out what is not here instead of failing (partial clones)
    SkipMissing: Boolean;
  end;

type
  TObjectVisitor = reference to procedure(const Id: TOid; const Item: TRawObject);

function WritePack(
  const Objects: TObjectStore;
  const Items: TArray<TPackItem>;
  const Settings: TPackSettings
): TPackResult;

// The same to files, whose names start with Prefix and go on with `-NAME.pack`. The pack does not
// have to fit into the memory. There can be more than one when Settings.MaxSize is set. Times makes it a cruft pack, whose objects have times.
function WritePackFiles(
  const Objects: TObjectStore;
  const Items: TArray<TPackItem>;
  const Settings: TPackSettings;
  const Prefix: string;
  const Times: TDictionary<TOid, Int64> = nil
): TArray<TPackResult>;

// Reads a pack from the start to the end, checks it, and makes its index. Bases that are missing
// in a thin pack are taken from Objects and added to the pack. Visit is called with each object.
function IndexPack(
  const Objects: TObjectStore;
  const Contents: TBytes;
  const Visit: TObjectVisitor = nil
): TPackResult;

// The same for a pack in a file, which has to be complete
function IndexPackFile(const FileName: string; const Visit: TObjectVisitor = nil): TPackResult;

// Saves the files to the directory of the packs. Returns the path without the extension.
function SavePack(const Objects: TObjectStore; const Pack: TPackResult): string;

// The objects that can be reached from Tips but not from Hidden. Tips can be of any kind.
function CollectObjects(const Objects: TObjectStore; const Tips, Hidden: TArray<TOid>): TArray<
  TPackItem
>; overload;
function CollectObjects(
  const Objects: TObjectStore;
  const Tips, Hidden: TArray<TOid>;
  const Options: TCollectOptions
): TArray<TPackItem>; overload;

// The reverse index of positions in the order of the pack
function BuildReverse(const Order: TArray<Integer>; const PackHash: TBytes): TBytes;

implementation

uses
  Pit.Delta,
  Pit.Files,
  Pit.History,
  Pit.TreeScan,
  Pit.Zlib,
  Puy.Bytes,
  Puy.Isolates,
  Puy.OS,
  System.Classes,
  System.Generics.Defaults,
  System.Hash,
  System.Math,
  System.ZLib;

const
  MaxIsolates = 4;

class function TPackSettings.Default: TPackSettings;
begin
  Result := System.Default(TPackSettings);
  Result.Window := 10;
  Result.Depth := 50;
  Result.Reuse := True;
  Result.ReuseObjects := True;
end;

{ Writing }

type
  // Writes a pack to a file or to the memory, and computes its checksum
  TPackSink = class(TRefObject)
  private
    FStream: TStream;
    FHash: THasher;
    FBuffer: TBytes;
    FUsed: Integer;
    FFlushed: Int64;
    // Where the checksum of the current entry starts
    FMark: Integer;
    procedure Flush;
    procedure Need(Count: Integer);
    function GetSize: Int64;
  public
    constructor Create(const AStream: TStream);
    procedure AddByte(Value: Integer);
    procedure Add(const Data: TBytes; Offset, Count: Integer);
    // Starts an entry, and returns the CRC-32 of it at its end
    procedure Start;
    function Crc: Cardinal;
    // Forgets the entry
    procedure TakeBack;
    procedure AddHeader(Code, Size: Integer);
    procedure AddDistance(Distance: Int64);
    // Adds the checksum and returns it
    function Finish: TBytes;
    property Size: Int64 read GetSize;
  end;

const
  SinkSize = 1024 * 1024;

constructor TPackSink.Create(const AStream: TStream);
begin
  inherited Create;
  FStream := AStream;
  FHash := THasher.Create;
  SetLength(FBuffer, SinkSize);
end;

procedure TPackSink.Flush;
begin
  if FUsed = 0 then
    Exit;
  FHash.Update(FBuffer, FUsed);
  FStream.WriteBuffer(FBuffer, 0, FUsed);
  Inc(FFlushed, FUsed);
  FUsed := 0;
  FMark := 0;
  if Length(FBuffer) > SinkSize then
    SetLength(FBuffer, SinkSize);
end;

procedure TPackSink.Need(Count: Integer);
begin
  if FUsed + Count <= Length(FBuffer) then
    Exit;
  // An entry stays in one piece until its checksum is known
  if FMark > 0 then
  begin
    var Head := Copy(FBuffer, FMark, FUsed - FMark);
    FUsed := FMark;
    Flush;
    if Length(Head) > 0 then
      TArray.Copy<Byte>(Head, FBuffer, 0, 0, Length(Head));
    FUsed := Length(Head);
  end;
  if FUsed + Count > Length(FBuffer) then
    SetLength(FBuffer, FUsed + Count);
end;

function TPackSink.GetSize: Int64;
begin
  Result := FFlushed + FUsed;
end;

procedure TPackSink.AddByte(Value: Integer);
begin
  if FUsed = Length(FBuffer) then
    Need(1);
  FBuffer[FUsed] := Value;
  Inc(FUsed);
end;

procedure TPackSink.Add(const Data: TBytes; Offset, Count: Integer);
begin
  if Count = 0 then
    Exit;
  Need(Count);
  TArray.Copy<Byte>(Data, FBuffer, Offset, FUsed, Count);
  Inc(FUsed, Count);
end;

procedure TPackSink.Start;
begin
  if FUsed > SinkSize - 4096 then
    Flush;
  FMark := FUsed;
end;

function TPackSink.Crc: Cardinal;
begin
  Result := THashCRC32.GetHashValue(FBuffer, FMark, FUsed - FMark);
end;

procedure TPackSink.TakeBack;
begin
  FUsed := FMark;
end;

procedure TPackSink.AddHeader(Code, Size: Integer);
begin
  var First := Code shl 4 or Size and 15;
  Size := Size shr 4;
  while Size > 0 do
  begin
    AddByte(First or $80);
    First := Size and $7F;
    Size := Size shr 7;
  end;
  AddByte(First);
end;

procedure TPackSink.AddDistance(Distance: Int64);
begin
  var Bytes: TArray<Integer>;
  SetLength(Bytes, 10);
  var Used := 1;
  Bytes[0] := Integer(Distance and $7F);
  Distance := Distance shr 7;
  while Distance > 0 do
  begin
    Dec(Distance);
    Bytes[Used] := Integer(Distance and $7F) or $80;
    Inc(Used);
    Distance := Distance shr 7;
  end;
  for var I := Used - 1 downto 0 do
    AddByte(Bytes[I]);
end;

function TPackSink.Finish: TBytes;
begin
  FMark := 0;
  if FUsed > 0 then
    Flush;
  Result := FHash.Bytes;
  FStream.WriteBuffer(Result, 0, Length(Result));
end;

// The checksum of a file is the last part of it
function WithChecksum(const Parts: TArray<TBytes>): TBytes;
begin
  var Target := TByteBuilder.Create;
  for var Part in Parts do
    Target.Add(Part);
  Target.Add(ChecksumOf(Target.ToBytes));
  Result := Target.ToBytes;
end;

function BuildIndex(const Items: TArray<TIndexItem>; const PackHash: TBytes): TBytes;
begin
  var Count := Length(Items);
  var Ids: TArray<TOid>;
  SetLength(Ids, Count);
  for var I := 0 to Count - 1 do
    Ids[I] := Items[I].Id;
  var Order := SortedOrder(Ids);
  // The fan-out table, the names, the checksums and the offsets, all as numbers of 32 bits
  var WordsPerId := OidSize div 4;
  var Words: TArray<Cardinal>;
  SetLength(Words, 258 + Count * (WordsPerId + 2));
  Words[0] := $FF744F63;
  Words[1] := 2;
  var At := 0;
  for var First := 0 to 255 do
  begin
    while (At < Count) and (Integer(Ids[Order[At]].A shr 56) <= First) do
      Inc(At);
    Words[2 + First] := Cardinal(At);
  end;
  var Large := TByteBuilder.Create;
  var LargeCount := 0;
  for var I := 0 to Count - 1 do
  begin
    var Position := Order[I];
    Ids[Position].ToWords(Words, 258 + I * WordsPerId);
    Words[258 + Count * WordsPerId + I] := Items[Position].Crc;
    var Offset := Items[Position].Offset;
    if Offset >= $80000000 then
    begin
      Large.AddBE64(Offset);
      Offset := $80000000 + LargeCount;
      Inc(LargeCount);
    end;
    Words[258 + Count * (WordsPerId + 1) + I] := Cardinal(Offset);
  end;
  Result := WithChecksum([ArrayToBytes(Words, TByteOrder.BigEndian), Large.ToBytes, PackHash]);
end;

function BuildReverse(const Order: TArray<Integer>; const PackHash: TBytes): TBytes;
begin
  var Head: TArray<Integer> := [$52494458, 1, 1];
  if OidSize = 32 then
    Head[2] := 2;
  Result := WithChecksum([
    ArrayToBytes(Head, TByteOrder.BigEndian),
    ArrayToBytes(Order, TByteOrder.BigEndian),
    PackHash
  ]);
end;

// The items are in the order of the pack
function ReverseOf(const Items: TArray<TIndexItem>; const PackHash: TBytes): TBytes;
begin
  var Ids: TArray<TOid>;
  SetLength(Ids, Length(Items));
  for var I := 0 to High(Items) do
    Ids[I] := Items[I].Id;
  var ByName := SortedOrder(Ids);
  var Order: TArray<Integer>;
  SetLength(Order, Length(Items));
  for var I := 0 to High(ByName) do
    Order[ByName[I]] := I;
  Result := BuildReverse(Order, PackHash);
end;

function ResultOf(const Items: TArray<TIndexItem>; const PackHash: TBytes): TPackResult;
begin
  Result := Default(TPackResult);
  Result.Index := BuildIndex(Items, PackHash);
  Result.Reverse := ReverseOf(Items, PackHash);
  Result.Name := BytesToHex(PackHash);
  Result.Count := Length(Items);
end;

// The times of the objects of a cruft pack in the order of the names
function BuildTimes(
  const Items: TArray<TIndexItem>;
  const PackHash: TBytes;
  const Times: TDictionary<TOid, Int64>
): TBytes;
begin
  var Ids: TArray<TOid>;
  SetLength(Ids, Length(Items));
  for var I := 0 to High(Items) do
    Ids[I] := Items[I].Id;
  var Words: TArray<Cardinal> := [$4D544D45, 1, 1];
  if OidSize = 32 then
    Words[2] := 2;
  SetLength(Words, 3 + Length(Items));
  var At := 3;
  for var I in SortedOrder(Ids) do
  begin
    var Time: Int64;
    if not Times.TryGetValue(Ids[I], Time) then
      Time := 0;
    Words[At] := Cardinal(Time and $FFFFFFFF);
    Inc(At);
  end;
  Result := WithChecksum([ArrayToBytes(Words, TByteOrder.BigEndian), PackHash]);
end;

type
  // What is known about an object while packs are written
  TPackEntryPlan = class(TRefObject)
  public
    Id: TOid;
    Kind: TObjectKind;
    Name: string;
    // In the order in which the objects were given, which mostly is from new to old
    Number: Integer;
    Size: Integer;
    // Taken over from an existing pack
    Source: TPack;
    SourceEntry: TPackEntry;
    // A delta to another object
    Base: TPackEntryPlan;
    // The size of the delta, and the delta when it was compressed already
    DeltaSize: Integer;
    Delta: TBytes;
    Depth: Integer;
    // 0 until it is written
    Offset: Int64;
    // Which of the packs has it
    Pack: Integer;
    // Whether the last base of the chain is an object that still can get a base. Such a delta is
    // no base for others: it could come to depend on itself.
    function IsUnsettled: Boolean;
  end;

  TPackBuilder = class(TRefObject)
  private
    FObjects: TObjectStore;
    FSettings: TPackSettings;
    FPlans: TDictionary<TOid, TPackEntryPlan>;
    FTarget: TPackSink;
    FItems: TVec<TIndexItem>;
    FDeltas: Integer;
    FAll: TArray<TPackEntryPlan>;
    // The first one that may not be written yet
    FNext: Integer;
    FPack: Integer;
    procedure LoadHead(const Plan: TPackEntryPlan);
    procedure PlanReuse(const Plan: TPackEntryPlan);
    procedure FindDeltas(const Plans: TArray<TPackEntryPlan>);
    // Returns False when the pack is full
    function WriteEntry(const Plan: TPackEntryPlan): Boolean;
  public
    constructor Create(const AObjects: TObjectStore; const ASettings: TPackSettings);
    destructor Destroy; override;
    procedure Prepare(const Items: TArray<TPackItem>);
    // Writes a pack to the stream with as many objects as may be in one. Its header has the number
    // of all that were left, so that IsFull tells the caller to correct it.
    function Run(const Target: TStream; out IsFull: Boolean): TPackResult;
    function IsDone: Boolean;
    property Items: TVec<TIndexItem> read FItems;
  end;

constructor TPackBuilder.Create(const AObjects: TObjectStore; const ASettings: TPackSettings);
begin
  inherited Create;
  FObjects := AObjects;
  FSettings := ASettings;
  FPlans := TDictionary<TOid, TPackEntryPlan>.Create;
  FItems := TVec<TIndexItem>.Create;
end;

destructor TPackBuilder.Destroy;
begin
  FPlans.Free;
  inherited Destroy;
end;

function TPackEntryPlan.IsUnsettled: Boolean;
begin
  if Source = nil then
    Exit(False);
  var Last := Base;
  while (Last <> nil) and (Last.Base <> nil) do
    Last := Last.Base;
  Result := (Last <> nil) and (Last.Source = nil);
end;

procedure TPackBuilder.LoadHead(const Plan: TPackEntryPlan);
begin
  Plan.Source := nil;
  if not FObjects.TryHead(Plan.Id, Plan.Kind, Plan.Size) then
    raise EPit.CreateFmt('unable to read %s', [Plan.Id.ToHex]);
end;

procedure TPackBuilder.PlanReuse(const Plan: TPackEntryPlan);
begin
  var Pack: TPack;
  var Offset := FObjects.FindPacked(Plan.Id, Pack);
  if Offset < 0 then
    for var Store in FObjects.Alternates do
      if Offset < 0 then
        Offset := Store.FindPacked(Plan.Id, Pack);
  if Offset < 0 then
    Exit;
  Plan.SourceEntry := Pack.ReadEntry(Offset);
  Plan.Source := Pack;
end;

{ The search for deltas }

type
  // An object in the search. Only numbers, so that it can go to another isolate.
  TDeltaCandidate = record
    Id: TOid;
    Kind: TObjectKind;
    Size: Integer;
    Depth: Integer;
    // Whether a base is wanted; the others are only bases
    IsOpen: Boolean;
  end;

  // The result for a candidate
  TFoundDelta = record
    // The number of the base, or -1
    Base: Integer;
    Size: Integer;
    // Compressed
    Data: TBytes;
  end;

  TDeltaTask = record
    // The object directories
    Directory: string;
    Format: string;
    Window: Integer;
    MaxDepth: Integer;
    Candidates: TArray<TDeltaCandidate>;
  end;

// Similar objects are next to each other. Each is tried with the ones before it.
function SearchDeltas(
  const Objects: TObjectStore;
  const Task: TDeltaTask
): TArray<TFoundDelta>;
begin
  // The candidates that are tried, the next one to try last
  var Window: TArray<TDeltaBase>;
  SetLength(Window, Task.Window);
  var Numbers: TArray<Integer>;
  SetLength(Numbers, Task.Window);
  var Used := 0;
  var Depths: TArray<Integer>;
  SetLength(Depths, Length(Task.Candidates));
  SetLength(Result, Length(Task.Candidates));
  for var Number := 0 to High(Task.Candidates) do
  begin
    var Current := Task.Candidates[Number];
    Depths[Number] := Current.Depth;
    if (Used > 0) and (Task.Candidates[Numbers[Used - 1]].Kind <> Current.Kind) then
      Used := 0;
    var Found := Default(TFoundDelta);
    Found.Base := -1;
    // The contents of a base are read when they are needed: most objects come from old packs
    var Contents: TDeltaBase := nil;
    if Current.IsOpen then
    begin
      Contents := TDeltaBase.Create(Objects.Read(Current.Id).Data);
      var Limit := Current.Size div 2 - OidSize;
      var Best := 0;
      for var At := Used - 1 downto 0 do
      begin
        var Base := Task.Candidates[Numbers[At]];
        // A deeper chain has to be worth it
        var Depth := Depths[Numbers[At]];
        var Allowed := Limit;
        if Depth > 0 then
          Allowed := Int64(Limit) * (Task.MaxDepth - Depth) div Task.MaxDepth;
        if (Depth >= Task.MaxDepth) or (Allowed < 8) or (Base.Size < Current.Size div 32) then
          Continue;
        if Window[At] = nil then
          Window[At] := TDeltaBase.Create(Objects.Read(Base.Id).Data);
        var Delta := Window[At].DeltaTo(Contents.Data, Allowed);
        if Length(Delta) = 0 then
          Continue;
        Found.Base := Numbers[At];
        Found.Size := Length(Delta);
        Found.Data := Delta;
        Best := At;
        Depths[Number] := Depth + 1;
        Limit := Length(Delta) - 1;
        // Good enough
        if Length(Delta) < 32 then
          Break;
      end;
      if Found.Base >= 0 then
      begin
        Found.Data := Deflate(Found.Data);
        // A good base stays longer, so that the chains do not become deeper than they have to
        var Data := Window[Best];
        for var I := Best to Used - 2 do
        begin
          Window[I] := Window[I + 1];
          Numbers[I] := Numbers[I + 1];
        end;
        Window[Used - 1] := Data;
        Numbers[Used - 1] := Found.Base;
      end;
    end;
    Result[Number] := Found;
    if Depths[Number] >= Task.MaxDepth then
      Continue;
    if Used = Task.Window then
    begin
      for var I := 0 to Used - 2 do
      begin
        Window[I] := Window[I + 1];
        Numbers[I] := Numbers[I + 1];
      end;
      Dec(Used);
    end;
    Window[Used] := Contents;
    Numbers[Used] := Number;
    Inc(Used);
  end;
end;

procedure TPackBuilder.FindDeltas(const Plans: TArray<TPackEntryPlan>);
const
  // Larger objects are stored as they are
  MaxDeltaSize = 16 * 1024 * 1024;
  // Less than this is done sooner than another isolate has started
  MinShare = 4 * 1024 * 1024;
begin
  // Similar objects next to each other: by kind, then by the name, then the largest first,
  // because removing takes less than adding
  var Wanted := TVec<TPackEntryPlan>.Create;
  for var Plan in Plans do
    if (Plan.Size >= 50) and (Plan.Size <= MaxDeltaSize) and not Plan.IsUnsettled then
      Wanted.Add(Plan);
  var Sorted := Wanted.ToArray;
  TArray.Sort<TPackEntryPlan>(
    Sorted,
    TComparer<TPackEntryPlan>.Construct(
      function(const X, Y: TPackEntryPlan): Integer
      begin
        if X.Kind <> Y.Kind then
          Result := Ord(X.Kind) - Ord(Y.Kind)
        else if X.Name <> Y.Name then
        begin
          Result := 1;
          if X.Name < Y.Name then
            Result := -1;
        end
        else if X.Size <> Y.Size then
          Result := Y.Size - X.Size
        else
          Result := X.Number - Y.Number;
      end
    )
  );
  // Only the neighbors of objects without a delta take part
  var IsNear: TArray<Boolean>;
  SetLength(IsNear, Length(Sorted));
  var Work: Int64 := 0;
  var Left := 0;
  for var I := High(Sorted) downto 0 do
  begin
    if Sorted[I].Source = nil then
    begin
      Left := FSettings.Window + 1;
      Inc(Work, Sorted[I].Size);
    end;
    IsNear[I] := Left > 0;
    Dec(Left);
  end;
  var Near := TVec<TPackEntryPlan>.Create;
  for var I := 0 to High(Sorted) do
    if IsNear[I] then
      Near.Add(Sorted[I]);
  Sorted := Near.ToArray;

  var Shares := Min(Integer(Work div MinShare) + 1, Min(GetProcessorCount, MaxIsolates));
  var Tasks: TArray<TDeltaTask> := [];
  var Starts: TArray<Integer> := [];
  var Task := Default(TDeltaTask);
  Task.Directory := FObjects.Directory;
  Task.Format := ObjectFormat;
  Task.Window := FSettings.Window;
  Task.MaxDepth := FSettings.Depth;
  var List := TVec<TDeltaCandidate>.Create;
  var Start := 0;
  var Done: Int64 := 0;
  for var I := 0 to High(Sorted) do
  begin
    var Item := Default(TDeltaCandidate);
    Item.Id := Sorted[I].Id;
    Item.Kind := Sorted[I].Kind;
    Item.Size := Sorted[I].Size;
    Item.Depth := Sorted[I].Depth;
    Item.IsOpen := Sorted[I].Source = nil;
    List.Add(Item);
    if Item.IsOpen then
      Inc(Done, Item.Size);
    // Not between versions of a file, if possible
    var IsBorder := (I = High(Sorted)) or (Sorted[I + 1].Name <> Sorted[I].Name) or
        (Done > Work div Shares * 2);
    if (I = High(Sorted)) or IsBorder and (Done >= Work div Shares) then
    begin
      Task.Candidates := List.ToArray;
      Tasks := Tasks + [Task];
      Starts := Starts + [Start];
      List.Clear;
      Start := I + 1;
      Done := 0;
    end;
  end;

  var Results: TArray<TArray<TFoundDelta>> := [];
  if Length(Tasks) = 1 then
    Results := [SearchDeltas(FObjects, Tasks[0])]
  else if Length(Tasks) > 1 then
  begin
    var Options := Default(TParallelOptions);
    Options.MaxIsolates := MaxIsolates;
    Options.ChunkSize := 1;
    Results := TParallel.Map<TDeltaTask, TArray<TFoundDelta>>(
      Tasks,
      function(const Item: TDeltaTask): TArray<TFoundDelta>
      begin
        UseObjectFormat(Item.Format);
        Result := SearchDeltas(TObjectStore.Create(Item.Directory), Item);
      end,
      Options
    );
  end;
  for var I := 0 to High(Results) do
    for var J := 0 to High(Results[I]) do
    begin
      var Found := Results[I][J];
      if Found.Base < 0 then
        Continue;
      var Plan := Sorted[Starts[I] + J];
      Plan.Base := Sorted[Starts[I] + Found.Base];
      Plan.DeltaSize := Found.Size;
      Plan.Delta := Found.Data;
    end;
end;

function TPackBuilder.WriteEntry(const Plan: TPackEntryPlan): Boolean;
begin
  if Plan.Offset > 0 then
    Exit(True);
  // A base comes before its deltas
  var Chain := TVec<TPackEntryPlan>.Create;
  var Current := Plan;
  while Current.Base <> nil do
  begin
    if Current.Base.Offset > 0 then
    begin
      if Current.Base.Pack <> FPack then
      begin
        // It cannot reach into another pack
        Current.Base := nil;
        Current.Delta := nil;
        LoadHead(Current);
      end;
      Break;
    end;
    Chain.Add(Current);
    Current := Current.Base;
  end;
  while True do
  begin
    Current.Offset := FTarget.Size;
    FTarget.Start;
    if Current.Base <> nil then
    begin
      var Size := Current.DeltaSize;
      if Current.Source <> nil then
        Size := Current.SourceEntry.Size;
      FTarget.AddHeader(6, Size);
      FTarget.AddDistance(Current.Offset - Current.Base.Offset);
    end
    else
      FTarget.AddHeader(Ord(Current.Kind), Current.Size);
    if Current.Source <> nil then
    begin
      var First := Current.SourceEntry.DataOffset;
      var Size := Current.Source.EndOf(Current.SourceEntry.Offset) - First;
      var At: Integer;
      var Data := Current.Source.Range(First, Integer(Size), At);
      FTarget.Add(Data, At, Integer(Size));
    end
    else if Current.Base <> nil then
      FTarget.Add(Current.Delta, 0, Length(Current.Delta))
    else
    begin
      var Data := Deflate(FObjects.Read(Current.Id).Data);
      FTarget.Add(Data, 0, Length(Data));
    end;
    if (FSettings.MaxSize > 0) and (FItems.Count > 0) and
        (FTarget.Size + OidSize > FSettings.MaxSize) then
    begin
      FTarget.TakeBack;
      Current.Offset := 0;
      Exit(False);
    end;
    if Current.Base <> nil then
      Inc(FDeltas);
    Current.Pack := FPack;
    Current.Delta := nil;
    var Item := Default(TIndexItem);
    Item.Id := Current.Id;
    Item.Offset := Current.Offset;
    Item.Crc := FTarget.Crc;
    FItems.Add(Item);
    if Chain.Count = 0 then
      Break;
    Current := Chain.Pop;
  end;
  Result := True;
end;

procedure TPackBuilder.Prepare(const Items: TArray<TPackItem>);
begin
  if FObjects.Promisor <> nil then
  begin
    // What is missing comes in one go
    var Ids: TArray<TOid>;
    SetLength(Ids, Length(Items));
    for var I := 0 to High(Items) do
      Ids[I] := Items[I].Id;
    FObjects.Prefetch(Ids);
  end;
  var Plans := TVec<TPackEntryPlan>.Create;
  for var Item in Items do
  begin
    if FPlans.ContainsKey(Item.Id) then
      Continue;
    var Plan := TPackEntryPlan.Create;
    Plan.Id := Item.Id;
    // Files that are called the same in other directories are often alike too
    Plan.Name := NameOf(Item.Name) + #0 + Item.Name;
    Plan.Number := Plans.Count;
    FPlans.Add(Item.Id, Plan);
    Plans.Add(Plan);
  end;
  var All := Plans.ToArray;
  FAll := All;
  for var Plan in All do
  begin
    if FSettings.ReuseObjects then
      PlanReuse(Plan);
    if Plan.Source = nil then
      LoadHead(Plan)
    else if Plan.SourceEntry.EntryKind = TPackEntryKind.Whole then
    begin
      Plan.Kind := Plan.SourceEntry.Kind;
      Plan.Size := Plan.SourceEntry.Size;
    end
    else if not FSettings.Reuse then
      LoadHead(Plan);
  end;
  // An old delta can be kept when its base is packed too
  for var Plan in All do
    if (Plan.Source <> nil) and (Plan.SourceEntry.EntryKind <> TPackEntryKind.Whole) then
    begin
      var BaseId := Plan.SourceEntry.BaseId;
      if Plan.SourceEntry.EntryKind = TPackEntryKind.OffsetDelta then
        BaseId := Plan.Source.IdAtOffset(Plan.SourceEntry.BaseOffset);
      var Base: TPackEntryPlan;
      // Between two packs a delta could come to depend on itself
      if FPlans.TryGetValue(BaseId, Base) and (Base.Source = Plan.Source) then
        Plan.Base := Base
      else
        LoadHead(Plan);
    end;
  // The kind and the depth of what was taken over come from its base
  var Chain := TVec<TPackEntryPlan>.Create;
  for var Plan in All do
  begin
    var Current := Plan;
    while (Current.Base <> nil) and (Current.Depth = 0) do
    begin
      Chain.Add(Current);
      Current := Current.Base;
    end;
    while Chain.Count > 0 do
    begin
      var Next := Chain.Pop;
      Next.Kind := Next.Base.Kind;
      Next.Depth := Next.Base.Depth + 1;
    end;
  end;
  // What was looked for before without success is not worth another search when all of it comes
  // from one pack
  var NeedsDeltas := False;
  for var Plan in All do
    if (Plan.Source = nil) or not FSettings.Reuse then
    begin
      NeedsDeltas := True;
      if Plan.SourceEntry.EntryKind = TPackEntryKind.Whole then
        Plan.Source := nil;
    end;
  if NeedsDeltas and (FSettings.Window > 0) and (FSettings.Depth > 0) then
  begin
    // Only the search needs the sizes of old deltas
    for var Plan in All do
      if (Plan.Source <> nil) and (Plan.Base <> nil) then
        Plan.Size := Plan.Source.SizeAt(Plan.SourceEntry.Offset);
    FindDeltas(All);
  end;
end;

function TPackBuilder.IsDone: Boolean;
begin
  while (FNext < Length(FAll)) and (FAll[FNext].Offset > 0) do
    Inc(FNext);
  Result := FNext = Length(FAll);
end;

function TPackBuilder.Run(const Target: TStream; out IsFull: Boolean): TPackResult;
begin
  FTarget := TPackSink.Create(Target);
  FItems := TVec<TIndexItem>.Create;
  FDeltas := 0;
  Inc(FPack);
  var Left := 0;
  for var Plan in FAll do
    if Plan.Offset = 0 then
      Inc(Left);
  var Head := TByteBuilder.Create;
  Head.AddText('PACK');
  Head.AddBE32(2);
  Head.AddBE32(Left);
  FTarget.Add(Head.ToBytes, 0, 12);
  IsFull := False;
  for var Plan in FAll do
    if not WriteEntry(Plan) then
    begin
      IsFull := True;
      Break;
    end;
  var Hash := FTarget.Finish;
  Result := ResultOf(FItems.ToArray, Hash);
  Result.Deltas := FDeltas;
end;

function WritePack(
  const Objects: TObjectStore;
  const Items: TArray<TPackItem>;
  const Settings: TPackSettings
): TPackResult;
begin
  var Target := TMemoryStream.Create;
  var Whole := Settings;
  Whole.MaxSize := 0;
  var Old := Objects.IgnoresReplacements;
  Objects.IgnoresReplacements := True;
  try
    var Builder := TPackBuilder.Create(Objects, Whole);
    Builder.Prepare(Items);
    var IsFull: Boolean;
    Result := Builder.Run(Target, IsFull);
  finally
    Objects.IgnoresReplacements := Old;
  end;
  Result.Pack := Target.ToBytes;
end;

// Sets the number of objects of a pack that was ended early. Returns its checksum
function CorrectCount(const Target: TStream; Count: Integer): TBytes;
const
  PartSize = 1024 * 1024;
begin
  var Bytes := TByteBuilder.Create;
  Bytes.AddBE32(Count);
  Target.Position := 8;
  Target.WriteBuffer(Bytes.ToBytes, 0, 4);
  Target.Position := 0;
  var Hash := THasher.Create;
  var Left := Target.Size - OidSize;
  var Part: TBytes;
  SetLength(Part, PartSize);
  while Left > 0 do
  begin
    var Count_ := PartSize;
    if Left < PartSize then
      Count_ := Integer(Left);
    Target.ReadBuffer(Part, 0, Count_);
    Hash.Update(Part, Count_);
    Dec(Left, Count_);
  end;
  Result := Hash.Bytes;
  Target.WriteBuffer(Result, 0, OidSize);
end;

function WritePackFiles(
  const Objects: TObjectStore;
  const Items: TArray<TPackItem>;
  const Settings: TPackSettings;
  const Prefix: string;
  const Times: TDictionary<TOid, Int64>
): TArray<TPackResult>;
begin
  Result := [];
  MakeDirectories(ParentOf(Prefix));
  var Old := Objects.IgnoresReplacements;
  Objects.IgnoresReplacements := True;
  try
    var Builder := TPackBuilder.Create(Objects, Settings);
    Builder.Prepare(Items);
    // git removes files with such a name when they are old
    var Temp := ParentOf(Prefix) + '/tmp_pack_' + Int64(GetProcessId).ToString;
    repeat
      try
        var Written: TPackResult;
        var Hash: TBytes;
        var Target := TFileStream.Create(Temp, fmCreate);
        try
          var IsFull: Boolean;
          Written := Builder.Run(Target, IsFull);
          if IsFull then
            Written := ResultOf(
              Builder.Items.ToArray,
              CorrectCount(Target, Builder.Items.Count)
            );
          Hash := Copy(Written.Index, Length(Written.Index) - 2 * OidSize, OidSize);
        finally
          Target.Close;
        end;
        Written.Path := Prefix + '-' + Written.Name;
        Result := Result + [Written];
        if not IsFile(Written.Path + '.idx') then
        begin
          // The mark first, so that the pack is never without it
          if Settings.IsPromised then
            WriteText(Written.Path + '.promisor', '');
          TFileSystem.Host.Rename(Temp, Written.Path + '.pack');
          SetReadOnly(Written.Path + '.pack');
          WriteFile(Written.Path + '.rev', Written.Reverse);
          SetReadOnly(Written.Path + '.rev');
          if Times <> nil then
          begin
            WriteFile(Written.Path + '.mtimes', BuildTimes(Builder.Items.ToArray, Hash, Times));
            SetReadOnly(Written.Path + '.mtimes');
          end;
          // The index last: git looks for it first
          WriteFile(Written.Path + '.idx', Written.Index);
          SetReadOnly(Written.Path + '.idx');
        end;
      finally
        RemoveFile(Temp);
      end;
    until Builder.IsDone;
  finally
    Objects.IgnoresReplacements := Old;
  end;
end;

{ Indexing }

type
  // Finds bases among the objects of the pack that are known already, and then in the repository
  TIndexSource = class(TBaseSource)
  public
    Objects: TObjectStore;
    [weak]
    Pack: TPack;
    Offsets: TDictionary<TOid, Int64>;
    // Bases that are not in the pack
    Borrowed: TDictionary<TOid, TRawObject>;
    constructor Create(const AObjects: TObjectStore);
    destructor Destroy; override;
    function ReadBase(const Id: TOid): TRawObject; override;
  end;

constructor TIndexSource.Create(const AObjects: TObjectStore);
begin
  inherited Create;
  Objects := AObjects;
  Offsets := TDictionary<TOid, Int64>.Create;
  Borrowed := TDictionary<TOid, TRawObject>.Create;
end;

destructor TIndexSource.Destroy;
begin
  Offsets.Free;
  Borrowed.Free;
  inherited Destroy;
end;

function TIndexSource.ReadBase(const Id: TOid): TRawObject;
begin
  var Offset: Int64;
  if Offsets.TryGetValue(Id, Offset) then
    Exit(Pack.ReadAt(Offset));
  if Borrowed.TryGetValue(Id, Result) then
    Exit;
  Result := Objects.ReadBase(Id);
  Borrowed.Add(Id, Result);
end;

type
  // A step of making objects: each is a delta to the last one before it with a lower depth
  TResolveStep = record
    // The number of the entry in the pack, or -1 for a base that is not in it
    Entry: Integer;
    Depth: Integer;
    Size: Integer;
    Offset: Int64;
    Kind: TObjectKind;
  end;

  TResolveTask = record
    // Where the pack is, unless it is shared
    FileName: string;
    Format: string;
    Steps: TArray<TResolveStep>;
  end;

  TStepReader = reference to function(const Step: TResolveStep): TBytes;

// Makes the objects of the steps in order and returns the names of those that are deltas
function ResolveSteps(
  const Steps: TArray<TResolveStep>;
  const Read: TStepReader;
  const Visit: TObjectVisitor
): TArray<TOid>;
begin
  SetLength(Result, Length(Steps));
  // The contents on the way from the base to the current object
  var Stack: TArray<TBytes>;
  SetLength(Stack, 64);
  var Kind := TObjectKind.Unknown;
  for var I := 0 to High(Steps) do
  begin
    var Step := Steps[I];
    if Step.Depth >= Length(Stack) then
      SetLength(Stack, 2 * Length(Stack));
    if Step.Depth = 0 then
    begin
      Kind := Step.Kind;
      Stack[0] := Read(Step);
      Continue;
    end;
    var Data := ApplyDelta(Stack[Step.Depth - 1], Read(Step));
    Stack[Step.Depth] := Data;
    Result[I] := HashObject(Kind, Data);
    if Assigned(Visit) then
    begin
      var Item := Default(TRawObject);
      Item.Kind := Kind;
      Item.Data := Data;
      Visit(Result[I], Item);
    end;
  end;
end;

function PackReader(const Pack: TPack): TStepReader;
begin
  Result :=
      function(const Step: TResolveStep): TBytes
      begin
        var Entry := Default(TPackEntry);
        Entry.DataOffset := Step.Offset;
        Entry.Size := Step.Size;
        Result := Pack.ReadContents(Entry);
      end;
end;

type
  TIndexer = class(TRefObject)
  private
    FPack: TPack;
    FSource: TIndexSource;
    FVisit: TObjectVisitor;
    FCount: Integer;
    FEntries: TArray<TPackEntry>;
    FItems: TArray<TIndexItem>;
    FIsKnown: TArray<Boolean>;
    FResolved: Integer;
    // The first delta of an entry, and the next one with the same base. One more than the number
    FFirst, FNext: TArray<Integer>;
    // Deltas by the name of their base, until that is found
    FById: TDictionary<TOid, TVec<Integer>>;
    procedure Check;
    procedure Scan;
    procedure Link;
    procedure SetName(Number: Integer; const Id: TOid);
    procedure AddSteps(Root: Integer; const Steps: TVec<TResolveStep>);
    procedure ResolveAll;
    procedure ResolveRest;
    procedure Store(const Steps: TArray<TResolveStep>; const Ids: TArray<TOid>);
  public
    constructor Create(
      const APack: TPack;
      const ASource: TIndexSource;
      const AVisit: TObjectVisitor
    );
    destructor Destroy; override;
    // Returns the checksum of the pack
    function Run: TBytes;
    property Items: TArray<TIndexItem> read FItems;
  end;

constructor TIndexer.Create(
  const APack: TPack;
  const ASource: TIndexSource;
  const AVisit: TObjectVisitor
);
begin
  inherited Create;
  FPack := APack;
  FSource := ASource;
  FVisit := AVisit;
  FById := TDictionary<TOid, TVec<Integer>>.Create;
end;

destructor TIndexer.Destroy;
begin
  FById.Free;
  inherited Destroy;
end;

// The header and the checksum of the whole pack
procedure TIndexer.Check;
const
  PartSize = 1024 * 1024;
begin
  if FPack.Size < 12 + OidSize then
    raise EPit.Create('pack signature mismatch');
  var Head := FPack.ReadPart(0, 12);
  if TextOf(Head, 0, 4) <> 'PACK' then
    raise EPit.Create('pack signature mismatch');
  var Version := BE32(Head, 4);
  if (Version <> 2) and (Version <> 3) then
    raise EPit.CreateFmt('pack version %d unsupported', [Version]);
  FCount := Integer(BE32(Head, 8));
  // No entry is smaller than its header and an empty zlib stream
  if Int64(FCount) * 9 > FPack.Size then
    raise EPit.Create('pack is too short');
  var Hash := THasher.Create;
  var At: Int64 := 0;
  var Body := FPack.Size - OidSize;
  while At < Body do
  begin
    var Part := FPack.ReadPart(At, Integer(Min(Body - At, Int64(PartSize))));
    Hash.Update(Part);
    Inc(At, Length(Part));
  end;
  if Hash.Id <> TOid.FromBytes(FPack.Checksum, 0) then
    raise EPit.Create('pack is corrupted (checksum mismatch)');
end;

procedure TIndexer.SetName(Number: Integer; const Id: TOid);
begin
  FItems[Number].Id := Id;
  FIsKnown[Number] := True;
  Inc(FResolved);
end;

// One pass for the borders of the entries and the names of the objects that are stored whole
procedure TIndexer.Scan;
begin
  SetLength(FEntries, FCount);
  SetLength(FItems, FCount);
  SetLength(FIsKnown, FCount);
  var Body := FPack.Size - OidSize;
  var At: Int64 := 12;
  for var I := 0 to FCount - 1 do
  begin
    var Entry := FPack.ReadEntry(At);
    var Data := FPack.ReadStored(Entry);
    var Stop := FPack.Stop;
    if Stop > Body then
      raise EPit.Create('pack is too short');
    if Stop - At > MaxInt then
      raise EPit.Create('objects larger than 2 GiB are not supported');
    FEntries[I] := Entry;
    FItems[I].Offset := At;
    var Start: Integer;
    var Source := FPack.Range(At, Integer(Stop - At), Start);
    FItems[I].Crc := THashCRC32.GetHashValue(Source, Start, Integer(Stop - At));
    At := Stop;
    if Entry.EntryKind <> TPackEntryKind.Whole then
      Continue;
    SetName(I, HashObject(Entry.Kind, Data));
    if Assigned(FVisit) then
    begin
      var Item := Default(TRawObject);
      Item.Kind := Entry.Kind;
      Item.Data := Data;
      FVisit(FItems[I].Id, Item);
    end;
  end;
  if At <> Body then
    raise EPit.Create('pack has junk at the end');
end;

// Finds the deltas of each entry
procedure TIndexer.Link;
begin
  SetLength(FFirst, FCount);
  SetLength(FNext, FCount);
  var ByName := TDictionary<TOid, Integer>.Create;
  try
    var NeedsNames := False;
    for var I := 0 to FCount - 1 do
      if FEntries[I].EntryKind = TPackEntryKind.RefDelta then
        NeedsNames := True;
    if NeedsNames then
      for var I := 0 to FCount - 1 do
        if FIsKnown[I] then
          ByName.TryAdd(FItems[I].Id, I);
    // From the end on, so that the first delta comes first
    for var I := FCount - 1 downto 0 do
    begin
      var Base := -1;
      case FEntries[I].EntryKind of
        TPackEntryKind.Whole: Continue;
        TPackEntryKind.OffsetDelta:
        begin
          var Wanted := FEntries[I].BaseOffset;
          var Low := 0;
          var High := I;
          while Low < High do
          begin
            var Middle := (Low + High) shr 1;
            if FItems[Middle].Offset < Wanted then
              Low := Middle + 1
            else
              High := Middle;
          end;
          if (Low = I) or (FItems[Low].Offset <> Wanted) then
            raise EPit.CreateFmt(
              'delta base offset is out of bound at offset %d',
              [FEntries[I].Offset]
            );
          Base := Low;
        end;
      else
        if not ByName.TryGetValue(FEntries[I].BaseId, Base) then
        begin
          var Others: TVec<Integer>;
          if not FById.TryGetValue(FEntries[I].BaseId, Others) then
          begin
            Others := TVec<Integer>.Create;
            FById.Add(FEntries[I].BaseId, Others);
          end;
          Others.Add(I);
          Continue;
        end;
      end;
      FNext[I] := FFirst[Base];
      FFirst[Base] := I + 1;
    end;
  finally
    ByName.Free;
  end;
end;

// The deltas that build on an entry, each one before what builds on it. Root is not added.
procedure TIndexer.AddSteps(Root: Integer; const Steps: TVec<TResolveStep>);
begin
  var Pending := TVec<Integer>.Create;
  var Depths := TVec<Integer>.Create;
  var Push: TProc<Integer, Integer> :=
      procedure(Entry, Depth: Integer)
      begin
        var Child := FFirst[Entry];
        while Child > 0 do
        begin
          Pending.Add(Child - 1);
          Depths.Add(Depth);
          Child := FNext[Child - 1];
        end;
      end;
  Push(Root, 1);
  while Pending.Count > 0 do
  begin
    var Step := Default(TResolveStep);
    Step.Entry := Pending.Pop;
    Step.Depth := Depths.Pop;
    Step.Size := FEntries[Step.Entry].Size;
    Step.Offset := FEntries[Step.Entry].DataOffset;
    Steps.Add(Step);
    Push(Step.Entry, Step.Depth + 1);
  end;
end;

procedure TIndexer.Store(const Steps: TArray<TResolveStep>; const Ids: TArray<TOid>);
begin
  for var I := 0 to High(Steps) do
    if Steps[I].Depth > 0 then
      SetName(Steps[I].Entry, Ids[I]);
end;

procedure TIndexer.ResolveAll;
const
  // Fewer deltas are done sooner than another isolate has started
  MinShare = 2000;
  // Each isolate needs a copy of a pack that is only in the memory
  MaxSharedSize = 256 * 1024 * 1024;
begin
  var Deltas := FCount - FResolved;
  var Shares := 1;
  if not Assigned(FVisit) and ((FPack.FileName <> '') or (FPack.Size <= MaxSharedSize)) then
    Shares := Min(Deltas div MinShare + 1, Min(GetProcessorCount, MaxIsolates));
  var Task := Default(TResolveTask);
  Task.FileName := FPack.FileName;
  Task.Format := ObjectFormat;
  var Tasks: TArray<TResolveTask> := [];
  var Steps := TVec<TResolveStep>.Create;
  for var I := 0 to FCount - 1 do
  begin
    if (FEntries[I].EntryKind = TPackEntryKind.Whole) and (FFirst[I] > 0) then
    begin
      var Root := Default(TResolveStep);
      Root.Entry := I;
      Root.Size := FEntries[I].Size;
      Root.Offset := FEntries[I].DataOffset;
      Root.Kind := FEntries[I].Kind;
      Steps.Add(Root);
      AddSteps(I, Steps);
    end;
    if (Steps.Count > 0) and
        ((I = FCount - 1) or (Shares > 1) and (Steps.Count > Deltas div Shares)) then
    begin
      Task.Steps := Steps.ToArray;
      Tasks := Tasks + [Task];
      Steps.Clear;
    end;
  end;
  if Length(Tasks) = 0 then
    Exit;
  if Length(Tasks) = 1 then
  begin
    Store(Tasks[0].Steps, ResolveSteps(Tasks[0].Steps, PackReader(FPack), FVisit));
    Exit;
  end;
  var Options := Default(TParallelOptions);
  Options.MaxIsolates := MaxIsolates;
  Options.ChunkSize := 1;
  var Shared := Default(TShared<TBytes>);
  if FPack.FileName = '' then
    Shared := TShared<TBytes>.Create(FPack.Bytes);
  var Results := TParallel.Map<TResolveTask, TArray<TOid>>(
    Tasks,
    function(const Item: TResolveTask): TArray<TOid>
    begin
      UseObjectFormat(Item.Format);
      var Pack: TPack := nil;
      if Item.FileName <> '' then
        Pack := TPack.CreateFromFile(Item.FileName, nil)
      else
        Pack := TPack.CreateFromBytes(Shared.Value, nil);
      Result := ResolveSteps(Item.Steps, PackReader(Pack), nil);
    end,
    Options
  );
  for var I := 0 to High(Tasks) do
    Store(Tasks[I].Steps, Results[I]);
end;

// Deltas whose base has only got its name now, or is outside of the pack
procedure TIndexer.ResolveRest;
begin
  if FResolved = FCount then
    Exit;
  for var I := 0 to FCount - 1 do
    if FIsKnown[I] then
      FSource.Offsets.AddOrSetValue(FItems[I].Id, FItems[I].Offset);
  var HasFound := True;
  while HasFound and (FResolved < FCount) do
  begin
    HasFound := False;
    // Bases in the pack first: a thin pack gets only what is missing
    for var IsOutside := False to True do
    begin
      if HasFound then
        Break;
      for var Id in FById.Keys.ToArray do
      begin
        if FSource.Offsets.ContainsKey(Id) = IsOutside then
          Continue;
        if IsOutside and ((FSource.Objects = nil) or not FSource.Objects.Exists(Id)) then
          Continue;
        var Base := FSource.ReadBase(Id);
        var Steps := TVec<TResolveStep>.Create;
        var Root := Default(TResolveStep);
        Root.Entry := -1;
        Root.Kind := Base.Kind;
        Steps.Add(Root);
        var Children := FById[Id].ToArray;
        FById.Remove(Id);
        for var I := High(Children) downto 0 do
        begin
          var Step := Default(TResolveStep);
          Step.Entry := Children[I];
          Step.Depth := 1;
          Step.Size := FEntries[Step.Entry].Size;
          Step.Offset := FEntries[Step.Entry].DataOffset;
          Steps.Add(Step);
          var Below := TVec<TResolveStep>.Create;
          AddSteps(Step.Entry, Below);
          for var Item in Below.ToArray do
          begin
            var Deeper := Item;
            Inc(Deeper.Depth);
            Steps.Add(Deeper);
          end;
        end;
        var Read := PackReader(FPack);
        var List := Steps.ToArray;
        Store(
          List,
          ResolveSteps(
            List,
            function(const Step: TResolveStep): TBytes
            begin
              if Step.Entry < 0 then
                Result := Base.Data
              else
                Result := Read(Step);
            end,
            FVisit
          )
        );
        for var Step in List do
          if Step.Entry >= 0 then
            FSource.Offsets.AddOrSetValue(FItems[Step.Entry].Id, FItems[Step.Entry].Offset);
        HasFound := True;
      end;
    end;
  end;
  if FResolved < FCount then
    raise EPit.CreateFmt('pack has %d unresolved deltas', [FCount - FResolved]);
end;

function TIndexer.Run: TBytes;
begin
  Check;
  Scan;
  Link;
  ResolveAll;
  ResolveRest;
  Result := FPack.Checksum;
end;

function IndexPackFile(const FileName: string; const Visit: TObjectVisitor): TPackResult;
begin
  var Source := TIndexSource.Create(nil);
  var Pack := TPack.CreateFromFile(FileName, Source);
  Source.Pack := Pack;
  var Indexer := TIndexer.Create(Pack, Source, Visit);
  var Hash := Indexer.Run;
  Pack.Close;
  Result := ResultOf(Indexer.Items, Hash);
end;

function IndexPack(
  const Objects: TObjectStore;
  const Contents: TBytes;
  const Visit: TObjectVisitor
): TPackResult;
begin
  var Source := TIndexSource.Create(Objects);
  var Pack := TPack.CreateFromBytes(Contents, Source);
  Source.Pack := Pack;
  var Indexer := TIndexer.Create(Pack, Source, Visit);
  var Hash := Indexer.Run;
  var Missing := TVec<TOid>.Create;
  for var Id in Source.Borrowed.Keys do
    if not Source.Offsets.ContainsKey(Id) then
      Missing.Add(Id);
  if Missing.Count = 0 then
  begin
    Result := ResultOf(Indexer.Items, Hash);
    Result.Pack := Contents;
    Exit;
  end;
  // Makes a thin pack complete
  var Items := Indexer.Items;
  var Target := TMemoryStream.Create;
  var Sink := TPackSink.Create(Target);
  var Head := TByteBuilder.Create;
  Head.AddText('PACK');
  Head.AddBE32(2);
  Head.AddBE32(Length(Items) + Missing.Count);
  Sink.Add(Head.ToBytes, 0, 12);
  Sink.Add(Contents, 12, Length(Contents) - OidSize - 12);
  for var Id in Missing.ToArray do
  begin
    var Item := Source.Borrowed[Id];
    var Extra := Default(TIndexItem);
    Extra.Id := Id;
    Extra.Offset := Sink.Size;
    Sink.Start;
    Sink.AddHeader(Ord(Item.Kind), Length(Item.Data));
    var Data := Deflate(Item.Data);
    Sink.Add(Data, 0, Length(Data));
    Extra.Crc := Sink.Crc;
    Items := Items + [Extra];
  end;
  Result := ResultOf(Items, Sink.Finish);
  Result.Pack := Target.ToBytes;
end;

function SavePack(const Objects: TObjectStore; const Pack: TPackResult): string;
begin
  Result := Pack.Path;
  if Result = '' then
  begin
    Result := Objects.Directory + '/pack/pack-' + Pack.Name;
    MakeDirectories(ParentOf(Result));
    if not IsFile(Result + '.idx') then
    begin
      // The index last: git looks for it first
      WriteFile(Result + '.pack', Pack.Pack);
      WriteFile(Result + '.rev', Pack.Reverse);
      WriteFile(Result + '.idx', Pack.Index);
      SetReadOnly(Result + '.pack');
      SetReadOnly(Result + '.rev');
      SetReadOnly(Result + '.idx');
    end;
  end;
  Objects.Reload;
end;

{ Collecting }

function CollectObjects(const Objects: TObjectStore; const Tips, Hidden: TArray<TOid>): TArray<
  TPackItem
>;
begin
  Result := CollectObjects(Objects, Tips, Hidden, Default(TCollectOptions));
end;

type
  // Goes through commits, trees and tags and remembers what it has seen
  TCollector = class(TRefObject)
  private
    FObjects: TObjectStore;
    FOptions: TCollectOptions;
    FSeen: THashSet<TOid>;
    // With a limit for the depth of trees: how deep each one was seen at the least
    FDepths: TDictionary<TOid, Integer>;
    // Which entries of a tree are new. Not used with a limit for the depth, where an entry that
    // was seen can count again
    FScan: TTreeScan;
    // Trees and files that were asked for, which come last: they may have a name by then
    FNamed: TArray<TOid>;
    FTags, FTrees, FBlobs: TVec<TPackItem>;
    FCommits, FHiddenCommits: TArray<TOid>;
    procedure AddTree(const Top: TOid; IsHidden, IsWanted: Boolean);
    procedure AddBlob(const Id: TOid; const Name: string; Depth: Integer);
    procedure AddTip(const Id: TOid; IsHidden: Boolean);
    function Enter(const Id: TOid; Depth: Integer): Boolean;
  public
    constructor Create(const AObjects: TObjectStore; const AOptions: TCollectOptions);
    destructor Destroy; override;
    function Run(const Tips, Hidden: TArray<TOid>): TArray<TPackItem>;
  end;

constructor TCollector.Create(const AObjects: TObjectStore; const AOptions: TCollectOptions);
begin
  inherited Create;
  FObjects := AObjects;
  FOptions := AOptions;
  FSeen := THashSet<TOid>.Create;
  FDepths := TDictionary<TOid, Integer>.Create;
  if not AOptions.Filter.HasTreeDepth then
    FScan := TTreeScan.Create;
  FTags := TVec<TPackItem>.Create;
  FTrees := TVec<TPackItem>.Create;
  FBlobs := TVec<TPackItem>.Create;
end;

destructor TCollector.Destroy;
begin
  FSeen.Free;
  FDepths.Free;
  inherited Destroy;
end;

function ItemOf(const Id: TOid; const Name: string): TPackItem;
begin
  Result := Default(TPackItem);
  Result.Id := Id;
  Result.Name := Name;
end;

// Whether a tree has to be looked at: a new one, or one that is now less deep
function TCollector.Enter(const Id: TOid; Depth: Integer): Boolean;
begin
  Result := FSeen.Add(Id);
  if not FOptions.Filter.HasTreeDepth then
    Exit;
  var Old: Integer;
  if not Result and FDepths.TryGetValue(Id, Old) and (Old > Depth) then
    Result := True;
  if Result then
    FDepths.AddOrSetValue(Id, Depth);
end;

procedure TCollector.AddBlob(const Id: TOid; const Name: string; Depth: Integer);
begin
  if FOptions.SkipMissing and not FObjects.Exists(Id) then
    Exit;
  if not FOptions.Filter.IsEmpty then
  begin
    var Size := 0;
    var Kind: TObjectKind;
    if FOptions.Filter.NeedsSize then
      FObjects.TryHead(Id, Kind, Size);
    if not FOptions.Filter.AllowsBlob(Size, Depth) then
    begin
      // It may come again at a place that is not as deep
      if FOptions.Filter.HasTreeDepth then
        FSeen.Remove(Id);
      Exit;
    end;
  end;
  FBlobs.Add(ItemOf(Id, Name));
end;

procedure TCollector.AddTree(const Top: TOid; IsHidden, IsWanted: Boolean);
begin
  if not IsHidden and not IsWanted and not FOptions.Filter.AllowsTree(0) or
      not Enter(Top, 0) then
    Exit;
  var Pending := TVec<TPackItem>.Create;
  var Depths := TVec<Integer>.Create;
  Pending.Add(ItemOf(Top, ''));
  Depths.Add(0);
  while Pending.Count > 0 do
  begin
    var Current := Pending.Pop;
    var Depth := Depths.Pop;
    if (FOptions.SkipMissing or IsHidden) and not FObjects.Exists(Current.Id) and
        (Current.Id <> EmptyTree) then
      Continue;
    if not IsHidden and
        (FOptions.Filter.AllowsTree(Depth) or IsWanted and (Current.Id = Top)) then
      FTrees.Add(Current);
    var Data := FObjects.ReadKind(Current.Id, TObjectKind.Tree);
    var Cursor := TTreeCursor.Create(Data);
    var Starts: TArray<Integer> := [];
    if FScan <> nil then
      Starts := FScan.NewEntries(Current.Name, Data)
    else
      Starts := EntryStarts(Data);
    for var Start in Starts do
    begin
      Cursor.MoveTo(Start);
      if Cursor.IsSubmodule then
        Continue;
      var Id := Cursor.Id;
      if Cursor.IsTree then
      begin
        if not IsHidden and FOptions.Filter.HasTreeDepth and
            (Depth + 1 >= FOptions.Filter.TreeDepth) then
          Continue;
        if not Enter(Id, Depth + 1) then
          Continue;
        Pending.Add(ItemOf(Id, JoinPath(Current.Name, Cursor.Name)));
        Depths.Add(Depth + 1);
      end
      else if FSeen.Add(Id) and not IsHidden then
        AddBlob(Id, JoinPath(Current.Name, Cursor.Name), Depth + 1);
    end;
  end;
end;

// Follows a tag to its object
procedure TCollector.AddTip(const Id: TOid; IsHidden: Boolean);
begin
  var Current := Id;
  while True do
  begin
    var Kind: TObjectKind;
    var Size: Integer;
    if (IsHidden or FOptions.SkipMissing) and not FObjects.Exists(Current) or
        not FObjects.TryHead(Current, Kind, Size) then
      // The other side may name objects that are not here
      if IsHidden or FOptions.SkipMissing then
        Exit
      else
        raise EPit.CreateFmt('bad object %s', [Current.ToHex]);
    case Kind of
      TObjectKind.Commit:
      begin
        if IsHidden then
          FHiddenCommits := FHiddenCommits + [Current]
        else
          FCommits := FCommits + [Current];
        Exit;
      end;
      TObjectKind.Tag:
      begin
        if FSeen.Add(Current) and not IsHidden then
          FTags.Add(ItemOf(Current, ''));
        Current := FObjects.ReadTag(Current).Target;
      end;
      TObjectKind.Tree:
      begin
        if not IsHidden and FOptions.Filter.IsEmpty then
          FNamed := FNamed + [Current]
        else
          AddTree(Current, IsHidden, True);
        Exit;
      end;
    else
      if not IsHidden and FOptions.Filter.IsEmpty then
      begin
        FNamed := FNamed + [Current];
        Exit;
      end;
      // What was asked for by its name is not left out
      if FSeen.Add(Current) and not IsHidden then
        FBlobs.Add(ItemOf(Current, ''));
      Exit;
    end;
  end;
end;

function FollowUpTo(
  const Cut: THashSet<TOid>;
  const Objects: TObjectStore;
  SkipMissing: Boolean
): TFunc<TCommit, TArray<TOid>>;
begin
  if (Cut = nil) and not SkipMissing then
    Exit(nil);
  Result :=
      function(Commit: TCommit): TArray<TOid>
      begin
        if (Cut <> nil) and Cut.Contains(Commit.Id) then
          Exit([]);
        Result := Commit.Parents;
        if not SkipMissing then
          Exit;
        Result := [];
        for var Parent in Commit.Parents do
          if Objects.Exists(Parent) then
            Result := Result + [Parent];
      end;
end;

function TCollector.Run(const Tips, Hidden: TArray<TOid>): TArray<TPackItem>;
begin
  for var Id in Hidden do
    AddTip(Id, True);
  for var Id in Tips do
    AddTip(Id, False);
  var Walk := Default(TWalkOptions);
  Walk.Follow := FollowUpTo(FOptions.CutTips, FObjects, FOptions.SkipMissing);
  Walk.FollowHidden := FollowUpTo(FOptions.CutHidden, FObjects, FOptions.SkipMissing);
  var Wanted := WalkCommits(FObjects, FCommits, FHiddenCommits, Walk);
  // The files of the commits just below the wanted ones are there already
  if Length(FHiddenCommits) > 0 then
  begin
    // Once each, also when many commits have the same parent
    var New := THashSet<TOid>.Create;
    try
      for var Commit in Wanted do
        New.Add(Commit.Id);
      for var Id in FHiddenCommits do
        AddTree(FObjects.ReadCommit(Id).Tree, True, False);
      for var Commit in Wanted do
        if (FOptions.CutTips = nil) or not FOptions.CutTips.Contains(Commit.Id) then
          for var Parent in Commit.Parents do
            if not New.Contains(Parent) and
                (not FOptions.SkipMissing or FObjects.Exists(Parent)) then
              AddTree(FObjects.ReadCommit(Parent).Tree, True, False);
    finally
      New.Free;
    end;
  end;
  var Heads := TVec<TPackItem>.Create;
  for var Commit in Wanted do
  begin
    if FOptions.Filter.Kind in [TObjectKind.Unknown, TObjectKind.Commit] then
      Heads.Add(ItemOf(Commit.Id, ''));
    AddTree(Commit.Tree, False, False);
  end;
  for var Id in FNamed do
  begin
    var Kind: TObjectKind;
    var Size: Integer;
    if FObjects.TryHead(Id, Kind, Size) and (Kind = TObjectKind.Tree) then
      AddTree(Id, False, True)
    else if FSeen.Add(Id) then
      FBlobs.Add(ItemOf(Id, ''));
  end;
  Result := Heads.ToArray + FTags.ToArray + FTrees.ToArray + FBlobs.ToArray;
end;

function CollectObjects(
  const Objects: TObjectStore;
  const Tips, Hidden: TArray<TOid>;
  const Options: TCollectOptions
): TArray<TPackItem>;
begin
  var Old := Objects.IgnoresReplacements;
  Objects.IgnoresReplacements := True;
  try
    Result := TCollector.Create(Objects, Options).Run(Tips, Hidden);
  finally
    Objects.IgnoresReplacements := Old;
  end;
end;

end.
