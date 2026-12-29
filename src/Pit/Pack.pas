unit Pit.Pack;

// Reads packs and their version 2 indexes (gitformat-pack).

interface

uses
  Pit.Base,
  Pit.Oid,
  System.Classes,
  System.Generics.Collections,
  System.SysUtils;

type
  TObjectKind = (Unknown, Commit, Tree, Blob, Tag);

  TRawObject = record
    Kind: TObjectKind;
    Data: TBytes;
  end;

  TPackEntryKind = (Whole, OffsetDelta, RefDelta);

  // The header of an entry of a pack
  TPackEntry = record
    Offset: Int64;
    EntryKind: TPackEntryKind;
    // Of a whole object
    Kind: TObjectKind;
    // The size of the contents: of the delta when it is one
    Size: Integer;
    BaseOffset: Int64;
    BaseId: TOid;
    // Where the zlib stream starts
    DataOffset: Int64;
  end;

  // Finds a base that is not in the pack
  TBaseSource = class(TRefObject)
  public
    function ReadBase(const Id: TOid): TRawObject; virtual; abstract;
  end;

  // The pack is read in pieces, so that it can be larger than the memory
  TPack = class(TRefObject)
  private
    FPath: string;
    FFileName: string;
    // Read when it is needed: a multi-pack-index may do instead
    FIndex: TBytes;
    FCount: Integer;
    // An index of version 1 has no checksums of the entries
    FHasCrcs: Boolean;
    FNames: TOidTable;
    // The answer of LowerBound before: a name is often shortened and then read
    FLastId: TOid;
    FLastPosition: Integer;
    // All of a pack that has no file
    FBytes: TBytes;
    FFile: TFileStream;
    FSize: Int64;
    // Pieces of the file by their number
    FPieces: TDictionary<Integer, TBytes>;
    FStop: Int64;
    FCache: TDictionary<Int64, TRawObject>;
    FCacheSize: Integer;
    // Of deltas, by the offset
    FKinds: TDictionary<Int64, TObjectKind>;
    // Where the entries start and their positions in the index, by the offset. The last offset is
    // the end.
    FOffsets: TArray<Int64>;
    FOrder: TArray<Integer>;
    // The source has the pack, not the other way round
    [weak]
    FSource: TBaseSource;
    procedure Init(const ASource: TBaseSource);
    procedure LoadIndex;
    procedure Open;
    procedure Remember(const Offset: Int64; const Item: TRawObject);
    procedure LoadOrder;
    function ReadOrder: Boolean;
    function GetCount: Integer;
    function GetIndex: TBytes;
    function GetSize: Int64;
    function PlaceOf(const Offset: Int64): Integer;
  public
    // Path without `.pack`
    constructor Create(const APath: string; const ASource: TBaseSource);
    // A pack without an index
    constructor CreateFromBytes(const Contents: TBytes; const ASource: TBaseSource);
    constructor CreateFromFile(const AFileName: string; const ASource: TBaseSource);
    destructor Destroy; override;
    // Lets go of the file, so that it can be deleted. It is opened again when it is needed.
    procedure Close;
    function IdAt(Position: Integer): TOid;
    function OffsetAt(Position: Integer): Int64;
    // The name of the object that starts at the offset
    function IdAtOffset(const Offset: Int64): TOid;
    // Where the entry at the offset ends
    function EndOf(const Offset: Int64): Int64;
    // Positions in the index by the place in the pack
    function Order: TArray<Integer>;
    // Whether the index is the same as one that was made from the pack
    function HasIndex(const Rebuilt: TBytes): Boolean;
    function CrcAt(Position: Integer): Int64;
    // The position in the index, or -1
    function Find(const Id: TOid): Integer;
    // The first position whose name is not below Id
    function LowerBound(const Id: TOid): Integer;
    // Whether a name next to the position, which is where Id is or would be, has the same first
    // seven digits
    function HasAlike(Position: Integer; const Id: TOid): Boolean;
    // An array that has at least Count bytes of the pack from the offset on, or all up to the end
    // of the pack, and where they start in it
    function Range(const Offset: Int64; Count: Integer; out Start: Integer): TBytes;
    function ReadPart(const Offset: Int64; Count: Integer): TBytes;
    function ReadEntry(const Offset: Int64): TPackEntry;
    // The contents of the entry as stored; Stop is after it then
    function ReadStored(const Entry: TPackEntry): TBytes;
    // The same when the end does not matter, which is faster
    function ReadContents(const Entry: TPackEntry): TBytes;
    function ReadAt(const Offset: Int64): TRawObject;
    // The kind, which is the one of the first base
    function KindAt(const Offset: Int64): TObjectKind;
    // The kind and size without building the contents
    function HeadAt(const Offset: Int64; out Size: Integer): TObjectKind;
    function SizeAt(const Offset: Int64): Integer;
    // All of the pack file, which must be smaller than 2 GiB
    function Bytes: TBytes;
    // The checksum at the end, which the index has too
    function Checksum: TBytes;
    property Size: Int64 read GetSize;
    property Stop: Int64 read FStop;
    property Path: string read FPath;
    // Of the pack itself; empty when it is only in the memory
    property FileName: string read FFileName;
    property Count: Integer read GetCount;
    property IndexBytes: TBytes read GetIndex;
  end;

const
  KindNames: array[TObjectKind] of string = ('unknown', 'commit', 'tree', 'blob', 'tag');

function KindFromName(const Name: string): TObjectKind;

// Makes the target of a delta from its base
function ApplyDelta(const Base, Delta: TBytes): TBytes;
// The sizes at the start of a delta. At moves after them.
function ReadDeltaSize(const Delta: TBytes; var At: Integer): Integer;

implementation

uses
  Pit.Files,
  Pit.Zlib,
  Puy.Bytes;

const
  MaxCacheSize = 48 * 1024 * 1024;

function KindFromName(const Name: string): TObjectKind;
begin
  for var Kind := TObjectKind.Commit to TObjectKind.Tag do
    if KindNames[Kind] = Name then
      Exit(Kind);
  Result := TObjectKind.Unknown;
end;

function ReadDeltaSize(const Delta: TBytes; var At: Integer): Integer;
begin
  Result := 0;
  var Shift := 0;
  repeat
    if At > High(Delta) then
      raise EPit.Create('corrupt delta');
    var B := Integer(Delta[At]);
    Inc(At);
    Result := Result or ((B and $7F) shl Shift);
    Inc(Shift, 7);
    if B < $80 then
      Break;
  until False;
end;

function ApplyDelta(const Base, Delta: TBytes): TBytes;
const
  // Below this many bytes a loop is faster than TArray.Copy
  LoopSize = 16;
begin
  var At := 0;
  if ReadDeltaSize(Delta, At) <> Length(Base) then
    raise EPit.Create('delta does not fit its base');
  var Size := ReadDeltaSize(Delta, At);
  SetLength(Result, Size);
  var Used := 0;
  var Last := High(Delta);
  while At <= Last do
  begin
    var Op := Integer(Delta[At]);
    Inc(At);
    if Op >= $80 then
    begin
      var Offset := 0;
      var Count := 0;
      if Op and 1 <> 0 then
      begin
        Offset := Delta[At];
        Inc(At);
      end;
      if Op and 2 <> 0 then
      begin
        Offset := Offset or Integer(Delta[At]) shl 8;
        Inc(At);
      end;
      if Op and 4 <> 0 then
      begin
        Offset := Offset or Integer(Delta[At]) shl 16;
        Inc(At);
      end;
      if Op and 8 <> 0 then
      begin
        Offset := Offset or Integer(Delta[At]) shl 24;
        Inc(At);
      end;
      if Op and 16 <> 0 then
      begin
        Count := Delta[At];
        Inc(At);
      end;
      if Op and 32 <> 0 then
      begin
        Count := Count or Integer(Delta[At]) shl 8;
        Inc(At);
      end;
      if Op and 64 <> 0 then
      begin
        Count := Count or Integer(Delta[At]) shl 16;
        Inc(At);
      end;
      if Count = 0 then
        Count := $10000;
      if (Offset < 0) or (Offset + Count > Length(Base)) then
        raise EPit.Create('corrupt delta');
      if Used + Count > Size then
        raise EPit.Create('corrupt delta');
      if Count < LoopSize then
        for var I := 0 to Count - 1 do
          Result[Used + I] := Base[Offset + I]
      else
        TArray.Copy<Byte>(Base, Result, Offset, Used, Count);
      Inc(Used, Count);
    end
    else
    begin
      if (Op = 0) or (At + Op > Length(Delta)) or (Used + Op > Size) then
        raise EPit.Create('corrupt delta');
      if Op < LoopSize then
        for var I := 0 to Op - 1 do
          Result[Used + I] := Delta[At + I]
      else
        TArray.Copy<Byte>(Delta, Result, At, Used, Op);
      Inc(Used, Op);
      Inc(At, Op);
    end;
  end;
  if Used <> Size then
    raise EPit.Create('corrupt delta');
end;

{ TPack }

const
  PieceBits = 16;
  // Entries that start in a piece mostly end in it with this much more
  Overlap = 4096;
  MaxPieces = 2048;

constructor TPack.Create(const APath: string; const ASource: TBaseSource);
begin
  inherited Create;
  FPath := APath;
  FFileName := APath + '.pack';
  Init(ASource);
end;

constructor TPack.CreateFromBytes(const Contents: TBytes; const ASource: TBaseSource);
begin
  inherited Create;
  Init(ASource);
  FBytes := Contents;
  FSize := Length(Contents);
end;

constructor TPack.CreateFromFile(const AFileName: string; const ASource: TBaseSource);
begin
  inherited Create;
  Init(ASource);
  FFileName := AFileName;
end;

procedure TPack.Init(const ASource: TBaseSource);
begin
  FSource := ASource;
  FCache := TDictionary<Int64, TRawObject>.Create;
  FPieces := TDictionary<Integer, TBytes>.Create;
  FKinds := TDictionary<Int64, TObjectKind>.Create;
end;

destructor TPack.Destroy;
begin
  Close;
  FPieces.Free;
  FKinds.Free;
  FCache.Free;
  inherited Destroy;
end;

procedure TPack.Close;
begin
  if FFile <> nil then
    FFile.Close;
  FFile := nil;
end;

procedure TPack.Open;
begin
  FFile := TFileStream.Create(FFileName, fmOpenRead);
  FSize := FFile.Size;
  if FSize < 12 + OidSize then
    raise EPit.CreateFmt('pack %s is too short', [FFileName]);
end;

function TPack.GetSize: Int64;
begin
  if (FBytes = nil) and (FFile = nil) then
    Open;
  Result := FSize;
end;

// The same in the form of version 2, without checksums
function FromVersion1(const Data: TBytes; const Path: string): TBytes;
begin
  var Count := Integer(BE32(Data, 255 * 4));
  if Length(Data) <> 1024 + Count * (OidSize + 4) + 2 * OidSize then
    raise EPit.CreateFmt('index file %s.idx is corrupt', [Path]);
  var Target := TByteBuilder.Create;
  Target.AddBE32($FF744F63);
  Target.AddBE32(2);
  Target.Add(Data, 0, 1024);
  for var I := 0 to Count - 1 do
    Target.Add(Data, 1024 + I * (OidSize + 4) + 4, OidSize);
  var Zeros: TBytes;
  SetLength(Zeros, 4 * Count);
  Target.Add(Zeros);
  for var I := 0 to Count - 1 do
  begin
    // The offsets have all 32 bits, while version 2 uses the highest one for larger numbers
    if Data[1024 + I * (OidSize + 4)] >= $80 then
      raise EPit.CreateFmt('index file %s.idx of version 1 is for a pack above 2 GiB', [Path]);
    Target.Add(Data, 1024 + I * (OidSize + 4), 4);
  end;
  Target.Add(Data, Length(Data) - 2 * OidSize, 2 * OidSize);
  Result := Target.ToBytes;
end;

procedure TPack.LoadIndex;
begin
  if (FIndex <> nil) or (FPath = '') then
    Exit;
  FIndex := ReadFile(FPath + '.idx');
  FHasCrcs := True;
  if (Length(FIndex) >= 1024 + 2 * OidSize) and (BE32(FIndex, 0) <> $FF744F63) then
  begin
    FIndex := FromVersion1(FIndex, FPath);
    FHasCrcs := False;
  end;
  if (Length(FIndex) < 1032 + 2 * OidSize) or (BE32(FIndex, 0) <> $FF744F63) or
      (BE32(FIndex, 4) <> 2) then
    raise EPit.CreateFmt('index file %s.idx is not version 2', [FPath]);
  FCount := Integer(BE32(FIndex, 8 + 255 * 4));
  if Length(FIndex) < 1032 + 2 * OidSize + FCount * (OidSize + 8) then
    raise EPit.CreateFmt('index file %s.idx is too small', [FPath]);
  FNames := TOidTable.Create(FIndex, 1032, FCount);
end;

function TPack.GetCount: Integer;
begin
  LoadIndex;
  Result := FCount;
end;

function TPack.GetIndex: TBytes;
begin
  LoadIndex;
  Result := FIndex;
end;

function TPack.Range(const Offset: Int64; Count: Integer; out Start: Integer): TBytes;
begin
  if FBytes <> nil then
  begin
    Start := Integer(Offset);
    Exit(FBytes);
  end;
  var Number := Integer(Offset shr PieceBits);
  Start := Integer(Offset and (1 shl PieceBits - 1));
  if Start + Count > 1 shl PieceBits + Overlap then
  begin
    Start := 0;
    Exit(ReadPart(Offset, Count));
  end;
  if FPieces.TryGetValue(Number, Result) then
    Exit;
  Result := ReadPart(Int64(Number) shl PieceBits, 1 shl PieceBits + Overlap);
  if FPieces.Count >= MaxPieces then
    FPieces.Clear;
  FPieces.Add(Number, Result);
end;

function TPack.ReadPart(const Offset: Int64; Count: Integer): TBytes;
begin
  var Rest := GetSize - Offset;
  if Rest < 0 then
    Rest := 0;
  if Rest < Count then
    Count := Integer(Rest);
  if FBytes <> nil then
    Exit(Copy(FBytes, Integer(Offset), Count));
  SetLength(Result, Count);
  FFile.Position := Offset;
  var Got := 0;
  while Got < Count do
  begin
    var More := FFile.Read(Result, Got, Count - Got);
    if More <= 0 then
      raise EPit.CreateFmt('unable to read %s', [FFileName]);
    Inc(Got, More);
  end;
end;

function TPack.Bytes: TBytes;
begin
  if FBytes <> nil then
    Exit(FBytes);
  if GetSize > MaxInt then
    raise EPit.CreateFmt('pack %s is larger than 2 GiB, which is not supported here', [FFileName]);
  Result := ReadPart(0, Integer(FSize));
end;

function TPack.Checksum: TBytes;
begin
  Result := ReadPart(GetSize - OidSize, OidSize);
end;

function TPack.IdAt(Position: Integer): TOid;
begin
  LoadIndex;
  Result := FNames.At(Position);
end;

function TPack.HasIndex(const Rebuilt: TBytes): Boolean;
begin
  LoadIndex;
  if FHasCrcs then
    Exit(SameBytes(Rebuilt, FIndex));
  // All but the checksums of the entries and of the index
  var Names := 1032 + FCount * OidSize;
  var Offsets := Names + 4 * FCount;
  Result := (Length(Rebuilt) = Length(FIndex)) and BytesEqual(Rebuilt, 0, FIndex, 0, Names) and
      BytesEqual(Rebuilt, Offsets, FIndex, Offsets, 4 * FCount + OidSize);
end;

function TPack.CrcAt(Position: Integer): Int64;
begin
  LoadIndex;
  Result := BE32(FIndex, 1032 + FCount * OidSize + Position * 4);
end;

function TPack.OffsetAt(Position: Integer): Int64;
begin
  LoadIndex;
  Result := BE32(FIndex, 1032 + FCount * (OidSize + 4) + Position * 4);
  if Result >= $80000000 then
  begin
    var At := 1032 + FCount * (OidSize + 8) + Integer(Result and $7FFFFFFF) * 8;
    if At + 8 > Length(FIndex) - 2 * OidSize then
      raise EPit.CreateFmt('index file %s.idx has a bad offset', [FPath]);
    Result := Int64(BE64(FIndex, At));
  end;
end;

// Takes the order from the reverse index (gitformat-pack). Returns False when there is none that
// fits.
function TPack.ReadOrder: Boolean;
begin
  Result := False;
  if not FileExists(FPath + '.rev') then
    Exit;
  var Data := ReadFile(FPath + '.rev');
  if (Length(Data) <> 12 + 4 * FCount + 2 * OidSize) or (BE32(Data, 0) <> $52494458) or
      (BE32(Data, 4) <> 1) then
    Exit;
  FOrder := BytesToIntegers(Data, 12, FCount, TByteOrder.BigEndian);
  var Last: Int64 := 0;
  for var I := 0 to FCount - 1 do
  begin
    var Position := FOrder[I];
    if (Position < 0) or (Position >= FCount) then
      Exit;
    FOffsets[I] := OffsetAt(Position);
    if FOffsets[I] <= Last then
      Exit;
    Last := FOffsets[I];
  end;
  Result := True;
end;

procedure TPack.LoadOrder;
begin
  if FOffsets <> nil then
    Exit;
  LoadIndex;
  SetLength(FOffsets, FCount + 1);
  FOffsets[FCount] := GetSize - OidSize;
  if ReadOrder then
    Exit;
  var Sorted: TArray<Int64>;
  SetLength(Sorted, FCount);
  for var I := 0 to FCount - 1 do
    Sorted[I] := OffsetAt(I);
  TArray.Sort<Int64>(Sorted);
  for var I := 0 to FCount - 1 do
    FOffsets[I] := Sorted[I];
  FOffsets[FCount] := FSize - OidSize;
  SetLength(FOrder, FCount);
  for var I := 0 to FCount - 1 do
    FOrder[PlaceOf(OffsetAt(I))] := I;
end;

function TPack.PlaceOf(const Offset: Int64): Integer;
begin
  var Low := 0;
  var High := FCount;
  while Low < High do
  begin
    var Middle := (Low + High) shr 1;
    if FOffsets[Middle] < Offset then
      Low := Middle + 1
    else
      High := Middle;
  end;
  if (Low >= FCount) or (FOffsets[Low] <> Offset) then
    raise EPit.CreateFmt('there is no object at offset %d', [Offset]);
  Result := Low;
end;

function TPack.Order: TArray<Integer>;
begin
  LoadOrder;
  Result := FOrder;
end;

function TPack.IdAtOffset(const Offset: Int64): TOid;
begin
  LoadOrder;
  Result := IdAt(FOrder[PlaceOf(Offset)]);
end;

function TPack.EndOf(const Offset: Int64): Int64;
begin
  LoadOrder;
  Result := FOffsets[PlaceOf(Offset) + 1];
end;

function TPack.LowerBound(const Id: TOid): Integer;
begin
  if (FNames <> nil) and (Id = FLastId) then
    Exit(FLastPosition);
  LoadIndex;
  var First := Integer(Id.A shr 56);
  var Low := 0;
  if First > 0 then
    Low := Integer(BE32(FIndex, 8 + (First - 1) * 4));
  Result := FNames.LowerBound(Id, Low, Integer(BE32(FIndex, 8 + First * 4)));
  FLastId := Id;
  FLastPosition := Result;
end;

function TPack.HasAlike(Position: Integer; const Id: TOid): Boolean;
begin
  var Head := Cardinal(Id.A shr 36);
  if (Position > 0) and (FNames.HeadAt(Position - 1) shr 4 = Head) then
    Exit(True);
  if (Position < FCount) and (FNames.At(Position) = Id) then
    Inc(Position);
  Result := (Position < FCount) and (FNames.HeadAt(Position) shr 4 = Head);
end;

function TPack.Find(const Id: TOid): Integer;
begin
  Result := LowerBound(Id);
  if (Result >= FCount) or (FNames.At(Result) <> Id) then
    Result := -1;
end;

function TPack.ReadEntry(const Offset: Int64): TPackEntry;
begin
  Result := Default(TPackEntry);
  Result.Offset := Offset;
  if (Offset < 12) or (Offset + 2 + OidSize > GetSize) then
    raise EPit.Create('pack is too short');
  // The longest header has two numbers of up to ten bytes, or a number and a name
  var Start: Integer;
  var Source := Range(Offset, 20 + OidSize, Start);
  var At := Start;
  var B := Integer(Source[At]);
  Inc(At);
  var Code := (B shr 4) and 7;
  var Size := Int64(B and 15);
  var Shift := 4;
  while B >= $80 do
  begin
    B := Source[At];
    Inc(At);
    Size := Size or Int64(B and $7F) shl Shift;
    Inc(Shift, 7);
  end;
  if Size > MaxInt - 1 then
    raise EPit.Create('objects larger than 2 GiB are not supported');
  Result.Size := Integer(Size);
  case Code of
    1..4: Result.Kind := TObjectKind(Code);
    6:
    begin
      Result.EntryKind := TPackEntryKind.OffsetDelta;
      B := Source[At];
      Inc(At);
      var Distance := Int64(B and $7F);
      while B >= $80 do
      begin
        B := Source[At];
        Inc(At);
        Distance := ((Distance + 1) shl 7) or (B and $7F);
      end;
      if (Distance <= 0) or (Distance >= Offset) then
        raise EPit.CreateFmt('delta base offset is out of bound at offset %d', [Offset]);
      Result.BaseOffset := Offset - Distance;
    end;
    7:
    begin
      Result.EntryKind := TPackEntryKind.RefDelta;
      Result.BaseId := TOid.FromBytes(Source, At);
      Inc(At, OidSize);
    end;
  else
    raise EPit.CreateFmt('unknown object type %d at offset %d in pack', [Code, Offset]);
  end;
  Result.DataOffset := Offset + At - Start;
end;

// How much room compressed data of the size takes at most, unless it is stored in a strange way
function PartFor(Size: Integer): Integer;
begin
  Result := Size;
  if Size < MaxInt - MaxInt div 500 then
    Result := Size + Size div 1000 + 128;
end;

function TPack.ReadStored(const Entry: TPackEntry): TBytes;
begin
  Result := nil;
  var Limit := GetSize - OidSize - Entry.DataOffset;
  var Part: Int64 := PartFor(Entry.Size);
  while True do
  begin
    if Part > Limit then
      Part := Limit;
    if Part > MaxInt then
      Part := MaxInt;
    var Start: Integer;
    var Source := Range(Entry.DataOffset, Integer(Part), Start);
    var At := Start;
    try
      Result := InflateAt(Source, At, Start + Integer(Part), Entry.Size);
      FStop := Entry.DataOffset + At - Start;
      Exit;
    except
      on EPit do
        if (Part = Limit) or (Part = MaxInt) then
          raise;
    end;
    Part := 4 * Part;
  end;
end;

function TPack.ReadContents(const Entry: TPackEntry): TBytes;
begin
  var Part := PartFor(Entry.Size);
  var Limit := GetSize - OidSize - Entry.DataOffset;
  if Limit < Part then
    Part := Integer(Limit);
  var Start: Integer;
  var Source := Range(Entry.DataOffset, Part, Start);
  try
    Result := InflateFrom(Source, Start, Start + Part, Entry.Size);
  except
    // The part may have been too short
    on EPit do
      Result := ReadStored(Entry);
  end;
end;

procedure TPack.Remember(const Offset: Int64; const Item: TRawObject);
begin
  if Length(Item.Data) > MaxCacheSize div 8 then
    Exit;
  if FCacheSize > MaxCacheSize then
  begin
    FCache.Clear;
    FCacheSize := 0;
  end;
  if FCache.TryAdd(Offset, Item) then
    Inc(FCacheSize, Length(Item.Data) + 64);
end;

function TPack.ReadAt(const Offset: Int64): TRawObject;
begin
  if FCache.TryGetValue(Offset, Result) then
    Exit;
  Result := Default(TRawObject);
  var Entry := ReadEntry(Offset);
  if Entry.EntryKind = TPackEntryKind.Whole then
  begin
    Result.Kind := Entry.Kind;
    Result.Data := ReadContents(Entry);
    Exit;
  end;
  // The deltas from the wanted object down to its base
  var Deltas := TVec<TBytes>.Create;
  var Offsets := TVec<Int64>.Create;
  var At := Offset;
  var IsOutside := False;
  repeat
    if At <> Offset then
    begin
      if FCache.TryGetValue(At, Result) then
        Break;
      Entry := ReadEntry(At);
    end;
    if Entry.EntryKind = TPackEntryKind.Whole then
    begin
      Result.Kind := Entry.Kind;
      Result.Data := ReadContents(Entry);
      Break;
    end;
    Deltas.Add(ReadContents(Entry));
    Offsets.Add(At);
    if Entry.EntryKind = TPackEntryKind.OffsetDelta then
      At := Entry.BaseOffset
    else
    begin
      var Position := -1;
      if Count > 0 then
        Position := Find(Entry.BaseId);
      if Position < 0 then
      begin
        // Not in this pack, so it has no offset to remember it by
        Result := FSource.ReadBase(Entry.BaseId);
        IsOutside := True;
        Break;
      end;
      At := OffsetAt(Position);
    end;
  until False;
  if not IsOutside then
    Remember(At, Result);
  for var I := Deltas.Count - 1 downto 0 do
  begin
    Result.Data := ApplyDelta(Result.Data, Deltas[I]);
    Remember(Offsets[I], Result);
  end;
end;

function TPack.KindAt(const Offset: Int64): TObjectKind;
begin
  Result := TObjectKind.Unknown;
  var Seen := TVec<Int64>.Create;
  var At := Offset;
  while Result = TObjectKind.Unknown do
  begin
    if FKinds.TryGetValue(At, Result) then
      Break;
    var Entry := ReadEntry(At);
    if Entry.EntryKind = TPackEntryKind.Whole then
    begin
      Result := Entry.Kind;
      Break;
    end;
    Seen.Add(At);
    if Entry.EntryKind = TPackEntryKind.OffsetDelta then
    begin
      At := Entry.BaseOffset;
      Continue;
    end;
    var Position := -1;
    if Count > 0 then
      Position := Find(Entry.BaseId);
    if Position < 0 then
      Result := FSource.ReadBase(Entry.BaseId).Kind
    else
      At := OffsetAt(Position);
  end;
  for var I := 0 to Seen.Count - 1 do
    FKinds.TryAdd(Seen[I], Result);
end;

function TPack.SizeAt(const Offset: Int64): Integer;
begin
  var Entry := ReadEntry(Offset);
  if Entry.EntryKind = TPackEntryKind.Whole then
    Exit(Entry.Size);
  // A delta starts with the sizes of its base and of its result
  var Delta := ReadContents(Entry);
  var At := 0;
  ReadDeltaSize(Delta, At);
  Result := ReadDeltaSize(Delta, At);
end;

function TPack.HeadAt(const Offset: Int64; out Size: Integer): TObjectKind;
begin
  Size := SizeAt(Offset);
  Result := KindAt(Offset);
end;

end.
