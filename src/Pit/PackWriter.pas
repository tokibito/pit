unit Pit.PackWriter;

// Writes packs with deltas and their indexes, and makes the index of a pack that has none
// (gitformat-pack).

interface

uses
  Pit.Base,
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
    class function Default: TPackSettings; static;
  end;

type
  TObjectVisitor = reference to procedure(const Id: TOid; const Item: TRawObject);

function WritePack(
  const Objects: TObjectStore;
  const Items: TArray<TPackItem>;
  const Settings: TPackSettings
): TPackResult;

// The same to files, whose names start with Prefix and go on with `-NAME.pack`. The pack does not
// have to fit into the memory. Times makes it a cruft pack, whose objects have times.
function WritePackFile(
  const Objects: TObjectStore;
  const Items: TArray<TPackItem>;
  const Settings: TPackSettings;
  const Prefix: string;
  const Times: TDictionary<TOid, Int64> = nil
): TPackResult;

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
>;

// The reverse index of positions in the order of the pack
function BuildReverse(const Order: TArray<Integer>; const PackHash: TBytes): TBytes;

implementation

uses
  Pit.Delta,
  Pit.Files,
  Pit.History,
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
  Result := WithChecksum(
    [
      ArrayToBytes(Head, TByteOrder.BigEndian),
      ArrayToBytes(Order, TByteOrder.BigEndian),
      PackHash
    ]
  );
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
  end;

  TPackBuilder = class(TRefObject)
  private
    FObjects: TObjectStore;
    FSettings: TPackSettings;
    FPlans: TDictionary<TOid, TPackEntryPlan>;
    FTarget: TPackSink;
    FItems: TVec<TIndexItem>;
    FDeltas: Integer;
    procedure PlanReuse(const Plan: TPackEntryPlan);
    procedure FindDeltas(const Plans: TArray<TPackEntryPlan>);
    procedure WriteEntry(const Plan: TPackEntryPlan);
  public
    constructor Create(const AObjects: TObjectStore; const ASettings: TPackSettings);
    destructor Destroy; override;
    // Writes the pack to the stream
    function Run(const Items: TArray<TPackItem>; const Target: TStream): TPackResult;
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

procedure TPackBuilder.PlanReuse(const Plan: TPackEntryPlan);
begin
  var Pack: TPack;
  var Offset := FObjects.FindPacked(Plan.Id, Pack);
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
    if (Plan.Size >= 50) and (Plan.Size <= MaxDeltaSize) then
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

procedure TPackBuilder.WriteEntry(const Plan: TPackEntryPlan);
begin
  if Plan.Offset > 0 then
    Exit;
  // A base comes before its deltas
  var Chain: TVec<TPackEntryPlan> := nil;
  var Current := Plan;
  if (Plan.Base <> nil) and (Plan.Base.Offset = 0) then
  begin
    Chain := TVec<TPackEntryPlan>.Create;
    while Current.Base <> nil do
    begin
      if Current.Base.Offset > 0 then
        Break;
      Chain.Add(Current);
      Current := Current.Base;
    end;
  end;
  while True do
  begin
    Current.Offset := FTarget.Size;
    FTarget.Start;
    if Current.Base <> nil then
    begin
      Inc(FDeltas);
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
    Current.Delta := nil;
    var Item := Default(TIndexItem);
    Item.Id := Current.Id;
    Item.Offset := Current.Offset;
    Item.Crc := FTarget.Crc;
    FItems.Add(Item);
    if (Chain = nil) or (Chain.Count = 0) then
      Break;
    Current := Chain.Pop;
  end;
end;

function TPackBuilder.Run(const Items: TArray<TPackItem>; const Target: TStream): TPackResult;
begin
  FTarget := TPackSink.Create(Target);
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
  var LoadHead: TProc<TPackEntryPlan> :=
      procedure(Plan: TPackEntryPlan)
      begin
        Plan.Source := nil;
        if not FObjects.TryHead(Plan.Id, Plan.Kind, Plan.Size) then
          raise EPit.CreateFmt('unable to read %s', [Plan.Id.ToHex]);
      end;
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

  var Head := TByteBuilder.Create;
  Head.AddText('PACK');
  Head.AddBE32(2);
  Head.AddBE32(Length(All));
  FTarget.Add(Head.ToBytes, 0, 12);
  for var Plan in All do
    WriteEntry(Plan);
  var Hash := FTarget.Finish;
  Result := Default(TPackResult);
  Result.Index := BuildIndex(FItems.ToArray, Hash);
  Result.Reverse := ReverseOf(FItems.ToArray, Hash);
  Result.Name := BytesToHex(Hash);
  Result.Count := Length(All);
  Result.Deltas := FDeltas;
end;

function WritePack(
  const Objects: TObjectStore;
  const Items: TArray<TPackItem>;
  const Settings: TPackSettings
): TPackResult;
begin
  var Target := TMemoryStream.Create;
  Result := TPackBuilder.Create(Objects, Settings).Run(Items, Target);
  Result.Pack := Target.ToBytes;
end;

function WritePackFile(
  const Objects: TObjectStore;
  const Items: TArray<TPackItem>;
  const Settings: TPackSettings;
  const Prefix: string;
  const Times: TDictionary<TOid, Int64>
): TPackResult;
begin
  MakeDirectories(ParentOf(Prefix));
  // git removes files with such a name when they are old
  var Temp := ParentOf(Prefix) + '/tmp_pack_' + Int64(GetProcessId).ToString;
  try
    var Builder := TPackBuilder.Create(Objects, Settings);
    var Target := TFileStream.Create(Temp, fmCreate);
    try
      Result := Builder.Run(Items, Target);
    finally
      Target.Close;
    end;
    Result.Path := Prefix + '-' + Result.Name;
    var Hash := Copy(Result.Index, Length(Result.Index) - 2 * OidSize, OidSize);
    if not IsFile(Result.Path + '.idx') then
    begin
      TFileSystem.Host.Rename(Temp, Result.Path + '.pack');
      SetReadOnly(Result.Path + '.pack');
      WriteFile(Result.Path + '.rev', Result.Reverse);
      SetReadOnly(Result.Path + '.rev');
      if Times <> nil then
      begin
        WriteFile(Result.Path + '.mtimes', BuildTimes(Builder.Items.ToArray, Hash, Times));
        SetReadOnly(Result.Path + '.mtimes');
      end;
      // The index last: git looks for it first
      WriteFile(Result.Path + '.idx', Result.Index);
      SetReadOnly(Result.Path + '.idx');
    end;
  finally
    RemoveFile(Temp);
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
  Result := Objects.Read(Id);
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

function ResultOf(const Items: TArray<TIndexItem>; const PackHash: TBytes): TPackResult;
begin
  Result := Default(TPackResult);
  Result.Index := BuildIndex(Items, PackHash);
  Result.Reverse := ReverseOf(Items, PackHash);
  Result.Name := BytesToHex(PackHash);
  Result.Count := Length(Items);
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

type
  TCollector = class(TRefObject)
  private
    FObjects: TObjectStore;
    FSeen: THashSet<TOid>;
    FTrees, FBlobs, FPending: TVec<TPackItem>;
  public
    constructor Create(const AObjects: TObjectStore);
    destructor Destroy; override;
    procedure Add(const List: TVec<TPackItem>; const Id: TOid; const Name: string);
    procedure AddTree(const Top: TOid; IsHidden: Boolean);
  end;

constructor TCollector.Create(const AObjects: TObjectStore);
begin
  inherited Create;
  FObjects := AObjects;
  FSeen := THashSet<TOid>.Create;
  FTrees := TVec<TPackItem>.Create;
  FBlobs := TVec<TPackItem>.Create;
  FPending := TVec<TPackItem>.Create;
end;

destructor TCollector.Destroy;
begin
  FSeen.Free;
  inherited Destroy;
end;

procedure TCollector.Add(const List: TVec<TPackItem>; const Id: TOid; const Name: string);
begin
  var Item := Default(TPackItem);
  Item.Id := Id;
  Item.Name := Name;
  List.Add(Item);
end;

// The trees are not parsed as a whole: most of their entries are known from the ones before
procedure TCollector.AddTree(const Top: TOid; IsHidden: Boolean);
begin
  if not FSeen.Add(Top) then
    Exit;
  Add(FPending, Top, '');
  while FPending.Count > 0 do
  begin
    var Current := FPending.Pop;
    if not IsHidden then
      FTrees.Add(Current);
    var Data := FObjects.ReadKind(Current.Id, TObjectKind.Tree);
    var Size := Length(Data);
    var At := 0;
    while At < Size do
    begin
      // The mode is 40000, 160000 or the one of a file
      var NameEnd := IndexOfByte(Data, 0, At);
      if (NameEnd < 0) or (NameEnd + OidSize >= Size) then
        raise EPit.Create('too-short tree object');
      var Start := At;
      At := NameEnd + 1 + OidSize;
      if (Data[Start] = 49) and (Data[Start + 1] = 54) then
        Continue;
      var Id := TOid.FromBytes(Data, NameEnd + 1);
      if not FSeen.Add(Id) then
        Continue;
      var IsTree := Data[Start] = 52;
      if not IsTree and IsHidden then
        Continue;
      Start := IndexOfByte(Data, 32, Start) + 1;
      var Name := TextOf(Data, Start, NameEnd - Start);
      if IsTree then
        Add(FPending, Id, JoinPath(Current.Name, Name))
      else
        Add(FBlobs, Id, JoinPath(Current.Name, Name));
    end;
  end;
end;

function CollectObjects(const Objects: TObjectStore; const Tips, Hidden: TArray<TOid>): TArray<
  TPackItem
>;
begin
  var Collector := TCollector.Create(Objects);
  var Found := TVec<TPackItem>.Create;
  // Sorts the tips by kind. Trees and files are left for the end, as they have no names here.
  var Others: TArray<TOid> := [];
  var Commits: TArray<TOid> := [];
  var HiddenCommits: TArray<TOid> := [];
  var Visit: TProc<TOid, Boolean> :=
      procedure(Id: TOid; IsHidden: Boolean)
      begin
        var Current := Id;
        while True do
        begin
          var Kind: TObjectKind;
          var Size: Integer;
          if not Objects.TryHead(Current, Kind, Size) then
            // The other side may name objects that are not here
            if IsHidden then
              Exit
            else
              raise EPit.CreateFmt('bad object %s', [Current.ToHex]);
          case Kind of
            TObjectKind.Commit:
            begin
              if IsHidden then
                HiddenCommits := HiddenCommits + [Current]
              else
                Commits := Commits + [Current];
              Exit;
            end;
            TObjectKind.Tag:
            begin
              if Collector.FSeen.Add(Current) and not IsHidden then
                Collector.Add(Found, Current, '');
              Current := Objects.ReadTag(Current).Target;
            end;
            TObjectKind.Tree:
            begin
              if IsHidden then
                Collector.AddTree(Current, IsHidden)
              else
                Others := Others + [Current];
              Exit;
            end;
          else
            if IsHidden then
              Collector.FSeen.Add(Current)
            else
              Others := Others + [Current];
            Exit;
          end;
        end;
      end;
  for var Id in Hidden do
    Visit(Id, True);
  for var Id in Tips do
    Visit(Id, False);

  var Wanted := WalkCommits(Objects, Commits, HiddenCommits, Default(TWalkOptions));
  // The files of the commits just below the wanted ones are there already
  if Length(HiddenCommits) > 0 then
  begin
    var New := TCommitNotes.Create;
    for var Commit in Wanted do
      New[Commit] := 1;
    for var Id in HiddenCommits do
      Collector.AddTree(Objects.ReadCommit(Id).Tree, True);
    for var Commit in Wanted do
      for var Parent in Objects.ReadParents(Commit) do
        if New[Parent] = 0 then
        begin
          New[Parent] := 1;
          Collector.AddTree(Parent.Tree, True);
        end;
  end;
  var Heads := TVec<TPackItem>.Create;
  for var Commit in Wanted do
  begin
    Collector.Add(Heads, Commit.Id, '');
    Collector.AddTree(Commit.Tree, False);
  end;
  for var Id in Others do
  begin
    var Kind: TObjectKind;
    var Size: Integer;
    if Objects.TryHead(Id, Kind, Size) and (Kind = TObjectKind.Tree) then
      Collector.AddTree(Id, False)
    else if Collector.FSeen.Add(Id) then
      Collector.Add(Collector.FBlobs, Id, '');
  end;
  Result := Heads.ToArray + Found.ToArray + Collector.FTrees.ToArray + Collector.FBlobs.ToArray;
end;

end.
