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
    Offset: Integer;
    EntryKind: TPackEntryKind;
    // Of a whole object
    Kind: TObjectKind;
    // The size of the contents: of the delta when it is one
    Size: Integer;
    BaseOffset: Integer;
    BaseId: TOid;
    // Where the zlib stream starts
    DataOffset: Integer;
  end;

  // Finds a base that is not in the pack
  TBaseSource = class(TRefObject)
  public
    function ReadBase(const Id: TOid): TRawObject; virtual; abstract;
  end;

  TPack = class(TRefObject)
  private
    FPath: string;
    FIndex: TBytes;
    FCount: Integer;
    FBytes: TBytes;
    FStop: Integer;
    FCache: TDictionary<Integer, TRawObject>;
    FCacheSize: Integer;
    FByOffset: TDictionary<Integer, Integer>;
    // The source has the pack, not the other way round
    [weak]
    FSource: TBaseSource;
    procedure LoadIndex;
    procedure Remember(Offset: Integer; const Item: TRawObject);
  public
    // Path without `.pack`
    constructor Create(const APath: string; const ASource: TBaseSource);
    // A pack without an index
    constructor CreateFromBytes(const Contents: TBytes; const ASource: TBaseSource);
    destructor Destroy; override;
    function IdAt(Position: Integer): TOid;
    function OffsetAt(Position: Integer): Integer;
    // The name of the object that starts at the offset
    function IdAtOffset(Offset: Integer): TOid;
    function CrcAt(Position: Integer): Int64;
    // The position in the index, or -1
    function Find(const Id: TOid): Integer;
    // The first position whose name is not below Id
    function LowerBound(const Id: TOid): Integer;
    function ReadEntry(Offset: Integer): TPackEntry;
    // The contents of the entry as stored; Stop is after it then
    function ReadStored(const Entry: TPackEntry): TBytes;
    // The same when the end does not matter, which is faster
    function ReadContents(const Entry: TPackEntry): TBytes;
    function ReadAt(Offset: Integer): TRawObject;
    // The kind, which is the one of the first base
    function KindAt(Offset: Integer): TObjectKind;
    // The kind and size without building the contents
    function HeadAt(Offset: Integer; out Size: Integer): TObjectKind;
    function SizeAt(Offset: Integer): Integer;
    // The contents of the pack file
    function Bytes: TBytes;
    property Stop: Integer read FStop;
    property Path: string read FPath;
    property Count: Integer read FCount;
    property IndexBytes: TBytes read FIndex;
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
  Pit.Zlib;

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

constructor TPack.Create(const APath: string; const ASource: TBaseSource);
begin
  inherited Create;
  FPath := APath;
  FSource := ASource;
  FCache := TDictionary<Integer, TRawObject>.Create;
  LoadIndex;
end;

constructor TPack.CreateFromBytes(const Contents: TBytes; const ASource: TBaseSource);
begin
  inherited Create;
  FSource := ASource;
  FCache := TDictionary<Integer, TRawObject>.Create;
  FBytes := Contents;
end;

destructor TPack.Destroy;
begin
  if FByOffset <> nil then
    FByOffset.Free;
  FCache.Free;
  inherited Destroy;
end;

procedure TPack.LoadIndex;
begin
  FIndex := ReadFile(FPath + '.idx');
  if (Length(FIndex) < 1032 + 2 * OidSize) or (BE32(FIndex, 0) <> $FF744F63) or
      (BE32(FIndex, 4) <> 2) then
    raise EPit.CreateFmt('index file %s.idx is not version 2', [FPath]);
  FCount := Integer(BE32(FIndex, 8 + 255 * 4));
  if Length(FIndex) < 1032 + 2 * OidSize + FCount * (OidSize + 8) then
    raise EPit.CreateFmt('index file %s.idx is too small', [FPath]);
end;

function TPack.Bytes: TBytes;
begin
  if FBytes = nil then
  begin
    FBytes := ReadFile(FPath + '.pack');
    if Length(FBytes) < 12 + OidSize then
      raise EPit.CreateFmt('pack %s.pack is too short', [FPath]);
  end;
  Result := FBytes;
end;

function TPack.IdAt(Position: Integer): TOid;
begin
  Result := TOid.FromBytes(FIndex, 1032 + Position * OidSize);
end;

function TPack.CrcAt(Position: Integer): Int64;
begin
  Result := BE32(FIndex, 1032 + FCount * OidSize + Position * 4);
end;

function TPack.OffsetAt(Position: Integer): Integer;
begin
  var Value := BE32(FIndex, 1032 + FCount * (OidSize + 4) + Position * 4);
  if Value >= $80000000 then
  begin
    var Large := BE64(FIndex, 1032 + FCount * (OidSize + 8) + Integer(Value and $7FFFFFFF) * 8);
    if Large > UInt64(MaxInt) then
      raise EPit.CreateFmt('pack %s is larger than 2 GiB, which is not supported', [FPath]);
    Exit(Integer(Large));
  end;
  Result := Integer(Value);
end;

function TPack.IdAtOffset(Offset: Integer): TOid;
begin
  if FByOffset = nil then
  begin
    FByOffset := TDictionary<Integer, Integer>.Create(FCount);
    for var I := 0 to FCount - 1 do
      FByOffset.Add(OffsetAt(I), I);
  end;
  var Position: Integer;
  if not FByOffset.TryGetValue(Offset, Position) then
    raise EPit.CreateFmt('there is no object at offset %d', [Offset]);
  Result := IdAt(Position);
end;

function TPack.LowerBound(const Id: TOid): Integer;
begin
  var First := Integer(Id.A shr 56);
  var Low := 0;
  if First > 0 then
    Low := Integer(BE32(FIndex, 8 + (First - 1) * 4));
  var High := Integer(BE32(FIndex, 8 + First * 4));
  while Low < High do
  begin
    var Middle := (Low + High) div 2;
    var Head := BE64(FIndex, 1032 + Middle * OidSize);
    if (Head < Id.A) or ((Head = Id.A) and (IdAt(Middle) < Id)) then
      Low := Middle + 1
    else
      High := Middle;
  end;
  Result := Low;
end;

function TPack.Find(const Id: TOid): Integer;
begin
  Result := LowerBound(Id);
  if (Result >= FCount) or (IdAt(Result) <> Id) then
    Result := -1;
end;

function TPack.ReadEntry(Offset: Integer): TPackEntry;
begin
  Result := Default(TPackEntry);
  Result.Offset := Offset;
  var Source := Bytes;
  if (Offset < 12) or (Offset + 2 + OidSize > Length(Source)) then
    raise EPit.Create('pack is too short');
  var At := Offset;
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
      Result.BaseOffset := Offset - Integer(Distance);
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
  Result.DataOffset := At;
end;

function TPack.ReadStored(const Entry: TPackEntry): TBytes;
begin
  FStop := Entry.DataOffset;
  Result := InflateAt(Bytes, FStop, Length(FBytes) - OidSize, Entry.Size);
end;

function TPack.ReadContents(const Entry: TPackEntry): TBytes;
begin
  Result := InflateFrom(Bytes, Entry.DataOffset, Length(FBytes) - OidSize, Entry.Size);
end;

procedure TPack.Remember(Offset: Integer; const Item: TRawObject);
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

function TPack.ReadAt(Offset: Integer): TRawObject;
begin
  if FCache.TryGetValue(Offset, Result) then
    Exit;
  // The deltas from the wanted object down to its base
  var Deltas := TVec<TBytes>.Create;
  var Offsets := TVec<Integer>.Create;
  var At := Offset;
  var IsOutside := False;
  Result := Default(TRawObject);
  repeat
    if FCache.TryGetValue(At, Result) then
      Break;
    var Entry := ReadEntry(At);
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
      if FCount > 0 then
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
  if Deltas.Count = 0 then
    Exit;
  if not IsOutside then
    Remember(At, Result);
  for var I := Deltas.Count - 1 downto 0 do
  begin
    Result.Data := ApplyDelta(Result.Data, Deltas[I]);
    Remember(Offsets[I], Result);
  end;
end;

function TPack.KindAt(Offset: Integer): TObjectKind;
begin
  Result := TObjectKind.Unknown;
  var At := Offset;
  while True do
  begin
    var Entry := ReadEntry(At);
    case Entry.EntryKind of
      TPackEntryKind.Whole: Exit(Entry.Kind);
      TPackEntryKind.OffsetDelta: At := Entry.BaseOffset;
    else
      var Position := -1;
      if FCount > 0 then
        Position := Find(Entry.BaseId);
      if Position < 0 then
        Exit(FSource.ReadBase(Entry.BaseId).Kind);
      At := OffsetAt(Position);
    end;
  end;
end;

function TPack.SizeAt(Offset: Integer): Integer;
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

function TPack.HeadAt(Offset: Integer; out Size: Integer): TObjectKind;
begin
  Size := SizeAt(Offset);
  Result := KindAt(Offset);
end;

end.
