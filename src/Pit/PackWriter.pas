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
    Offset: Integer;
    Crc: Cardinal;
  end;

  TPackResult = record
    Pack: TBytes;
    Index: TBytes;
    // The checksum at the end of the pack, which is its name
    Name: string;
    Count: Integer;
    Deltas: Integer;
  end;

  TPackSettings = record
    // How many objects are tried as the base of one
    Window: Integer;
    Depth: Integer;
    // Take over what existing packs have
    Reuse: Boolean;
    // Bases that the receiver has but that are not in the pack are allowed
    Thin: Boolean;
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

// Reads a pack from the start to the end, checks it, and makes its index. Bases that are missing
// in a thin pack are taken from Objects and added to the pack. Visit is called with each object.
function IndexPack(
  const Objects: TObjectStore;
  const Contents: TBytes;
  const Visit: TObjectVisitor = nil
): TPackResult;

// Saves both files to the directory of the packs. Returns the path without the extension.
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

// The operations that make Target from Base, or an empty array when they take more than Limit
function MakeDelta(const Base, Target: TBytes; Limit: Integer): TBytes;

implementation

uses
  Pit.Files,
  Pit.History,
  Pit.Zlib,
  System.Classes,
  System.Generics.Defaults,
  System.Hash,
  System.Math,
  System.ZLib;

class function TPackSettings.Default: TPackSettings;
begin
  Result := System.Default(TPackSettings);
  Result.Window := 6;
  Result.Depth := 50;
  Result.Reuse := True;
end;

{ Deltas }

type
  // Collects the operations of a delta
  TDeltaBuilder = record
    Target: TByteBuilder;
    Limit: Integer;
    procedure AddSize(Value: Integer);
    procedure AddCopy(Offset, Count: Integer);
    procedure AddLiteral(const Data: TBytes; Start, Stop: Integer);
    function IsFull: Boolean;
  end;

procedure TDeltaBuilder.AddSize(Value: Integer);
begin
  while Value >= $80 do
  begin
    Target.AddByte(Value and $7F or $80);
    Value := Value shr 7;
  end;
  Target.AddByte(Value);
end;

procedure TDeltaBuilder.AddCopy(Offset, Count: Integer);
begin
  while Count > 0 do
  begin
    var Size := Min(Count, $10000);
    var Bytes: TArray<Integer>;
    SetLength(Bytes, 6);
    var Used := 0;
    var Op := $80;
    for var I := 0 to 3 do
    begin
      var Part := Offset shr (8 * I) and $FF;
      if Part <> 0 then
      begin
        Op := Op or 1 shl I;
        Bytes[Used] := Part;
        Inc(Used);
      end;
    end;
    // No size at all means 65536
    if Size <> $10000 then
      for var I := 0 to 1 do
      begin
        var Part := Size shr (8 * I) and $FF;
        if Part <> 0 then
        begin
          Op := Op or $10 shl I;
          Bytes[Used] := Part;
          Inc(Used);
        end;
      end;
    Target.AddByte(Op);
    for var I := 0 to Used - 1 do
      Target.AddByte(Bytes[I]);
    Inc(Offset, Size);
    Dec(Count, Size);
  end;
end;

procedure TDeltaBuilder.AddLiteral(const Data: TBytes; Start, Stop: Integer);
begin
  while Start < Stop do
  begin
    var Size := Min(Stop - Start, 127);
    Target.AddByte(Size);
    Target.Add(Data, Start, Size);
    Inc(Start, Size);
  end;
end;

function TDeltaBuilder.IsFull: Boolean;
begin
  Result := Target.Size > Limit;
end;

const
  BlockSize = 16;
  HashPrime = 16777619;
  HashMask = $FFFFFFFF;

function PowerOfPrime: Int64;
begin
  // The factor of the byte that leaves the window
  Result := 1;
  for var I := 1 to BlockSize - 1 do
    Result := Result * HashPrime and HashMask;
end;

function MakeDelta(const Base, Target: TBytes; Limit: Integer): TBytes;
begin
  var BaseSize := Length(Base);
  var TargetSize := Length(Target);
  var Shorter := Min(BaseSize, TargetSize);
  // Versions of a file mostly share the start and the end. Only what is between is searched.
  var Head := 0;
  while (Head < Shorter) and (Base[Head] = Target[Head]) do
    Inc(Head);
  var Tail := 0;
  while (Tail < Shorter - Head) and
      (Base[BaseSize - 1 - Tail] = Target[TargetSize - 1 - Tail]) do
    Inc(Tail);
  if Head < 8 then
    Head := 0;
  if Tail < 8 then
    Tail := 0;

  var Delta := Default(TDeltaBuilder);
  Delta.Target := TByteBuilder.Create;
  Delta.Limit := Limit;
  Delta.AddSize(BaseSize);
  Delta.AddSize(TargetSize);
  if Head > 0 then
    Delta.AddCopy(0, Head);
  var Stop := TargetSize - Tail;
  var Middle := Stop - Head;
  if (Middle < 2 * BlockSize) or (BaseSize < BlockSize) then
    Delta.AddLiteral(Target, Head, Stop)
  else
  begin
    // The blocks of the base by a rolling hash
    var Blocks := TDictionary<Int64, Integer>.Create;
    try
      var At := 0;
      while At + BlockSize <= BaseSize do
      begin
        var Hash: Int64 := 0;
        for var I := At to At + BlockSize - 1 do
          Hash := (Hash * HashPrime + Base[I]) and HashMask;
        Blocks.TryAdd(Hash, At);
        Inc(At, BlockSize);
      end;
      var Power := PowerOfPrime;
      var Literal := Head;
      var Pos := Head;
      var Hash: Int64 := 0;
      var IsReady := False;
      while Pos + BlockSize <= Stop do
      begin
        if not IsReady then
        begin
          Hash := 0;
          for var I := Pos to Pos + BlockSize - 1 do
            Hash := (Hash * HashPrime + Target[I]) and HashMask;
          IsReady := True;
        end;
        var Found: Integer;
        if Blocks.TryGetValue(Hash, Found) then
        begin
          var Size := 0;
          while (Found + Size < BaseSize) and (Pos + Size < Stop) and
              (Base[Found + Size] = Target[Pos + Size]) do
            Inc(Size);
          if Size >= BlockSize then
          begin
            // The match may start earlier
            while (Found > 0) and (Pos > Literal) and (Base[Found - 1] = Target[Pos - 1]) do
            begin
              Dec(Found);
              Dec(Pos);
              Inc(Size);
            end;
            Delta.AddLiteral(Target, Literal, Pos);
            Delta.AddCopy(Found, Size);
            Inc(Pos, Size);
            Literal := Pos;
            IsReady := False;
            if Delta.IsFull then
              Exit([]);
            Continue;
          end;
        end;
        if Pos - Literal > Limit then
          Exit([]);
        if Pos + BlockSize < Stop then
          Hash := (((Hash - Int64(Target[Pos]) * Power and HashMask) and HashMask) * HashPrime +
              Target[Pos + BlockSize]) and HashMask;
        Inc(Pos);
      end;
      Delta.AddLiteral(Target, Literal, Stop);
    finally
      Blocks.Free;
    end;
  end;
  if Tail > 0 then
    Delta.AddCopy(BaseSize - Tail, Tail);
  if Delta.IsFull then
    Exit([]);
  Result := Delta.Target.ToBytes;
end;

{ Writing }

procedure AddHeader(const Target: TByteBuilder; Code: Integer; Size: Integer);
begin
  var First := Code shl 4 or Size and 15;
  Size := Size shr 4;
  while Size > 0 do
  begin
    Target.AddByte(First or $80);
    First := Size and $7F;
    Size := Size shr 7;
  end;
  Target.AddByte(First);
end;

procedure AddDistance(const Target: TByteBuilder; Distance: Integer);
begin
  var Bytes: TArray<Integer>;
  SetLength(Bytes, 10);
  var Used := 1;
  Bytes[0] := Distance and $7F;
  Distance := Distance shr 7;
  while Distance > 0 do
  begin
    Dec(Distance);
    Bytes[Used] := Distance and $7F or $80;
    Inc(Used);
    Distance := Distance shr 7;
  end;
  for var I := Used - 1 downto 0 do
    Target.AddByte(Bytes[I]);
end;

// Sorting numbers is much faster than sorting records with a comparer, and names hardly ever share
// their first 64 bits
function SortedById(const Items: TArray<TIndexItem>): TArray<TIndexItem>;
begin
  var Keys: TArray<UInt64>;
  SetLength(Keys, Length(Items));
  var ByKey := TDictionary<UInt64, Integer>.Create(Length(Items));
  try
    var IsUnique := True;
    for var I := 0 to High(Items) do
    begin
      Keys[I] := Items[I].Id.A;
      if not ByKey.TryAdd(Keys[I], I) then
        IsUnique := False;
    end;
    if IsUnique then
    begin
      TArray.Sort<UInt64>(Keys);
      SetLength(Result, Length(Items));
      for var I := 0 to High(Keys) do
        Result[I] := Items[ByKey[Keys[I]]];
      Exit;
    end;
  finally
    ByKey.Free;
  end;
  Result := Copy(Items, 0, Length(Items));
  TArray.Sort<TIndexItem>(
    Result,
    TComparer<TIndexItem>.Construct(
      function(const X, Y: TIndexItem): Integer
      begin
        Result := X.Id.CompareTo(Y.Id);
      end
    )
  );
end;

function BuildIndex(const Items: TArray<TIndexItem>; const PackHash: TBytes): TBytes;
begin
  var Sorted := SortedById(Items);
  var Target := TByteBuilder.Create;
  Target.AddBE32($FF744F63);
  Target.AddBE32(2);
  var At := 0;
  for var First := 0 to 255 do
  begin
    while (At < Length(Sorted)) and (Integer(Sorted[At].Id.A shr 56) <= First) do
      Inc(At);
    Target.AddBE32(At);
  end;
  for var Item in Sorted do
    Item.Id.AppendTo(Target);
  for var Item in Sorted do
    Target.AddBE32(Int64(Item.Crc));
  // Offsets are below 2 GiB (DECISIONS.md D-08), so the table of 64-bit offsets stays empty
  for var Item in Sorted do
    Target.AddBE32(Item.Offset);
  Target.Add(PackHash);
  Target.Add(ChecksumOf(Target.ToBytes));
  Result := Target.ToBytes;
end;

type
  // What is known about an object while packs are written
  TPackEntryPlan = class(TRefObject)
  public
    Id: TOid;
    Kind: TObjectKind;
    Name: string;
    Size: Integer;
    // Taken over from an existing pack
    Source: TPack;
    SourceEntry: TPackEntry;
    SourceEnd: Integer;
    // A delta to another object
    Base: TPackEntryPlan;
    Delta: TBytes;
    Depth: Integer;
    // 0 until it is written
    Offset: Integer;
  end;

  TPackBuilder = class(TRefObject)
  private
    FObjects: TObjectStore;
    FSettings: TPackSettings;
    FPlans: TDictionary<TOid, TPackEntryPlan>;
    // The offsets of the entries of an existing pack in order
    FEnds: TDictionary<string, TArray<Integer>>;
    FTarget: TByteBuilder;
    FItems: TVec<TIndexItem>;
    FDeltas: Integer;
    function EndOf(const Pack: TPack; Offset: Integer): Integer;
    procedure PlanReuse(const Plan: TPackEntryPlan);
    procedure FindDeltas(const Plans: TArray<TPackEntryPlan>);
    procedure WriteEntry(const Plan: TPackEntryPlan);
  public
    constructor Create(const AObjects: TObjectStore; const ASettings: TPackSettings);
    destructor Destroy; override;
    function Run(const Items: TArray<TPackItem>): TPackResult;
  end;

constructor TPackBuilder.Create(const AObjects: TObjectStore; const ASettings: TPackSettings);
begin
  inherited Create;
  FObjects := AObjects;
  FSettings := ASettings;
  FPlans := TDictionary<TOid, TPackEntryPlan>.Create;
  FEnds := TDictionary<string, TArray<Integer>>.Create;
  FTarget := TByteBuilder.Create;
  FItems := TVec<TIndexItem>.Create;
end;

destructor TPackBuilder.Destroy;
begin
  FPlans.Free;
  FEnds.Free;
  inherited Destroy;
end;

// Where the entry at the offset ends: at the next one
function TPackBuilder.EndOf(const Pack: TPack; Offset: Integer): Integer;
begin
  var Offsets: TArray<Integer>;
  if not FEnds.TryGetValue(Pack.Path, Offsets) then
  begin
    SetLength(Offsets, Pack.Count + 1);
    for var I := 0 to Pack.Count - 1 do
      Offsets[I] := Pack.OffsetAt(I);
    Offsets[Pack.Count] := Length(Pack.Bytes) - OidSize;
    TArray.Sort<Integer>(Offsets);
    FEnds.Add(Pack.Path, Offsets);
  end;
  var At: Integer;
  if not TArray.BinarySearch<Integer>(Offsets, Offset, At) then
    raise EPit.Create('corrupt pack index');
  Result := Offsets[At + 1];
end;

procedure TPackBuilder.PlanReuse(const Plan: TPackEntryPlan);
begin
  var Packs := FObjects.Packs;
  for var Store in FObjects.Alternates do
    Packs := Packs + Store.Packs;
  for var Pack in Packs do
  begin
    var Position := Pack.Find(Plan.Id);
    if Position < 0 then
      Continue;
    var Offset := Pack.OffsetAt(Position);
    Plan.SourceEntry := Pack.ReadEntry(Offset);
    Plan.SourceEnd := EndOf(Pack, Offset);
    Plan.Source := Pack;
    Exit;
  end;
end;

procedure TPackBuilder.FindDeltas(const Plans: TArray<TPackEntryPlan>);
const
  // Larger objects are stored as they are
  MaxDeltaSize = 16 * 1024 * 1024;
begin
  // Similar objects next to each other: by kind, then by the name, then the largest first,
  // because removing takes less than adding
  var Sorted := Copy(Plans, 0, Length(Plans));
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
        else
          Result := Y.Size - X.Size;
      end
    )
  );
  // The last objects with their contents
  var Window: TArray<TPackEntryPlan>;
  SetLength(Window, FSettings.Window);
  var Contents: TArray<TBytes>;
  SetLength(Contents, FSettings.Window);
  var Next := 0;
  for var Plan in Sorted do
  begin
    if (Plan.Size < 50) or (Plan.Size > MaxDeltaSize) then
      Continue;
    // The contents of a base are read when they are needed: most objects come from old packs
    var Data: TBytes := nil;
    if Plan.Source = nil then
    begin
      Data := FObjects.Read(Plan.Id).Data;
      var Limit := Plan.Size div 2 - OidSize;
      for var I := 1 to FSettings.Window do
      begin
        // The nearest one first
        var At := (Next - I + 2 * FSettings.Window) mod FSettings.Window;
        var Base := Window[At];
        if (Base = nil) or (Base.Kind <> Plan.Kind) then
          Break;
        if (Base.Depth >= FSettings.Depth) or (Limit < 8) or (Base.Size < Plan.Size div 32) then
          Continue;
        // An old delta that was taken over may need this object itself
        var Below := Base.Base;
        while (Below <> nil) and (Below <> Plan) do
          Below := Below.Base;
        if Below = Plan then
          Continue;
        if Contents[At] = nil then
          Contents[At] := FObjects.Read(Base.Id).Data;
        var Delta := MakeDelta(Contents[At], Data, Limit);
        if Length(Delta) = 0 then
          Continue;
        Plan.Base := Base;
        Plan.Delta := Delta;
        Plan.Depth := Base.Depth + 1;
        Limit := Length(Delta) - 1;
        // Good enough
        if Length(Delta) < Plan.Size div 16 + 32 then
          Break;
      end;
    end;
    Window[Next] := Plan;
    Contents[Next] := Data;
    Next := (Next + 1) mod FSettings.Window;
  end;
end;

procedure TPackBuilder.WriteEntry(const Plan: TPackEntryPlan);
begin
  if Plan.Offset > 0 then
    Exit;
  // A base comes before its deltas
  var Chain := TVec<TPackEntryPlan>.Create;
  var Current := Plan;
  while (Current <> nil) and (Current.Offset = 0) do
  begin
    Chain.Add(Current);
    Current := Current.Base;
  end;
  for var I := Chain.Count - 1 downto 0 do
  begin
    Current := Chain[I];
    Current.Offset := FTarget.Size;
    var Entry := TByteBuilder.Create;
    if Current.Base <> nil then
    begin
      Inc(FDeltas);
      if Current.Source <> nil then
        AddHeader(Entry, 6, Current.SourceEntry.Size)
      else
        AddHeader(Entry, 6, Length(Current.Delta));
      AddDistance(Entry, Current.Offset - Current.Base.Offset);
    end
    else
      AddHeader(Entry, Ord(Current.Kind), Current.Size);
    if Current.Source <> nil then
    begin
      Entry.Add(
        Current.Source.Bytes,
        Current.SourceEntry.DataOffset,
        Current.SourceEnd - Current.SourceEntry.DataOffset
      );
    end
    else if Current.Base <> nil then
      Entry.Add(Deflate(Current.Delta))
    else
      Entry.Add(Deflate(FObjects.Read(Current.Id).Data));
    Current.Delta := nil;
    var Bytes := Entry.ToBytes;
    var Item := Default(TIndexItem);
    Item.Id := Current.Id;
    Item.Offset := Current.Offset;
    Item.Crc := THashCRC32.GetHashValue(Bytes);
    FItems.Add(Item);
    FTarget.Add(Bytes);
  end;
end;

function TPackBuilder.Run(const Items: TArray<TPackItem>): TPackResult;
begin
  var Plans := TVec<TPackEntryPlan>.Create;
  for var Item in Items do
  begin
    if FPlans.ContainsKey(Item.Id) then
      Continue;
    var Plan := TPackEntryPlan.Create;
    Plan.Id := Item.Id;
    Plan.Name := NameOf(Item.Name);
    FPlans.Add(Item.Id, Plan);
    Plans.Add(Plan);
  end;
  for var Plan in Plans.ToArray do
  begin
    if FSettings.Reuse then
      PlanReuse(Plan);
    if Plan.Source = nil then
    begin
      if not FObjects.TryHead(Plan.Id, Plan.Kind, Plan.Size) then
        raise EPit.CreateFmt('unable to read %s', [Plan.Id.ToHex]);
    end
    else if Plan.SourceEntry.EntryKind = TPackEntryKind.Whole then
    begin
      Plan.Kind := Plan.SourceEntry.Kind;
      Plan.Size := Plan.SourceEntry.Size;
    end
  end;
  // An old delta can be kept when its base is packed too
  for var Plan in Plans.ToArray do
    if (Plan.Source <> nil) and (Plan.SourceEntry.EntryKind <> TPackEntryKind.Whole) then
    begin
      var BaseId := Plan.SourceEntry.BaseId;
      if Plan.SourceEntry.EntryKind = TPackEntryKind.OffsetDelta then
        BaseId := Plan.Source.IdAtOffset(Plan.SourceEntry.BaseOffset);
      var Base: TPackEntryPlan;
      if FPlans.TryGetValue(BaseId, Base) and (Base.Source = Plan.Source) then
        Plan.Base := Base
      else
      begin
        Plan.Source := nil;
        if not FObjects.TryHead(Plan.Id, Plan.Kind, Plan.Size) then
          raise EPit.CreateFmt('unable to read %s', [Plan.Id.ToHex]);
      end;
    end;
  // The kind and the depth of what was taken over come from its base
  var Chain := TVec<TPackEntryPlan>.Create;
  for var Plan in Plans.ToArray do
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
  var NeedsDeltas := False;
  for var Plan in Plans.ToArray do
    if Plan.Source = nil then
      NeedsDeltas := True;
  if NeedsDeltas and (FSettings.Window > 0) then
  begin
    // Only the search needs the sizes of old deltas
    for var Plan in Plans.ToArray do
      if (Plan.Source <> nil) and (Plan.Base <> nil) then
        Plan.Size := Plan.Source.SizeAt(Plan.SourceEntry.Offset);
    FindDeltas(Plans.ToArray);
  end;

  FTarget.AddText('PACK');
  FTarget.AddBE32(2);
  FTarget.AddBE32(Plans.Count);
  for var Plan in Plans.ToArray do
    WriteEntry(Plan);
  var Hash := ChecksumOf(FTarget.ToBytes);
  FTarget.Add(Hash);
  Result := Default(TPackResult);
  Result.Pack := FTarget.ToBytes;
  Result.Index := BuildIndex(FItems.ToArray, Hash);
  Result.Name := BytesToHex(Hash);
  Result.Count := Plans.Count;
  Result.Deltas := FDeltas;
end;

function WritePack(
  const Objects: TObjectStore;
  const Items: TArray<TPackItem>;
  const Settings: TPackSettings
): TPackResult;
begin
  if Objects.Promisor <> nil then
  begin
    var Ids: TArray<TOid> := [];
    for var Item in Items do
      Ids := Ids + [Item.Id];
    Objects.Prefetch(Ids);
  end;
  var Old := Objects.IgnoresReplacements;
  Objects.IgnoresReplacements := True;
  try
    Result := TPackBuilder.Create(Objects, Settings).Run(Items);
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
    Offsets: TDictionary<TOid, Integer>;
    // Bases that are not in the pack
    Borrowed: TDictionary<TOid, TRawObject>;
    constructor Create(const AObjects: TObjectStore);
    destructor Destroy; override;
    function Has(const Id: TOid): Boolean;
    function ReadBase(const Id: TOid): TRawObject; override;
  end;

constructor TIndexSource.Create(const AObjects: TObjectStore);
begin
  inherited Create;
  Objects := AObjects;
  Offsets := TDictionary<TOid, Integer>.Create;
  Borrowed := TDictionary<TOid, TRawObject>.Create;
end;

destructor TIndexSource.Destroy;
begin
  Offsets.Free;
  Borrowed.Free;
  inherited Destroy;
end;

function TIndexSource.Has(const Id: TOid): Boolean;
begin
  if Offsets.ContainsKey(Id) or Borrowed.ContainsKey(Id) then
    Exit(True);
  Result := (Objects <> nil) and Objects.Exists(Id);
end;

function TIndexSource.ReadBase(const Id: TOid): TRawObject;
begin
  var Offset: Integer;
  if Offsets.TryGetValue(Id, Offset) then
    Exit(Pack.ReadAt(Offset));
  if Borrowed.TryGetValue(Id, Result) then
    Exit;
  Result := Objects.ReadBase(Id);
  Borrowed.Add(Id, Result);
end;

type
  // An object with the deltas that are to be applied to it
  TResolved = record
    Item: TRawObject;
    Deltas: TArray<Integer>;
    Next: Integer;
  end;

const
  // Deltas are kept in memory between the passes up to this size
  MaxKeptDeltas = 64 * 1024 * 1024;

function IndexPack(
  const Objects: TObjectStore;
  const Contents: TBytes;
  const Visit: TObjectVisitor
): TPackResult;
begin
  if (Length(Contents) < 12 + OidSize) or (TextOf(Contents, 0, 4) <> 'PACK') then
    raise EPit.Create('pack signature mismatch');
  var Version := BE32(Contents, 4);
  if (Version <> 2) and (Version <> 3) then
    raise EPit.CreateFmt('pack version %d unsupported', [Version]);
  var Count := Integer(BE32(Contents, 8));
  var Body := Length(Contents) - OidSize;
  var Hash := THasher.Create;
  Hash.Update(Contents, Body);
  var PackHash := Hash.Bytes;
  if TOid.FromBytes(PackHash, 0) <> TOid.FromBytes(Contents, Body) then
    raise EPit.Create('pack is corrupted (checksum mismatch)');

  var Source := TIndexSource.Create(Objects);
  var Pack := TPack.CreateFromBytes(Contents, Source);
  Source.Pack := Pack;
  var Entries: TArray<TPackEntry>;
  SetLength(Entries, Count);
  var Items: TArray<TIndexItem>;
  SetLength(Items, Count);
  var Deltas: TArray<TBytes>;
  SetLength(Deltas, Count);
  // The deltas by their base
  var ByOffset := TDictionary<Integer, TVec<Integer>>.Create;
  var ById := TDictionary<TOid, TVec<Integer>>.Create;
  try
    // One pass for the borders of the entries and the objects that are stored whole
    var At := 12;
    var Roots := TVec<Integer>.Create;
    var DeltaBytes := 0;
    for var I := 0 to Count - 1 do
    begin
      Entries[I] := Pack.ReadEntry(At);
      var Data := Pack.ReadStored(Entries[I]);
      var Stop := Pack.Stop;
      if Stop > Body then
        raise EPit.Create('pack is too short');
      Items[I].Offset := At;
      Items[I].Crc := THashCRC32.GetHashValue(Contents, At, Stop - At);
      At := Stop;
      if Entries[I].EntryKind = TPackEntryKind.Whole then
      begin
        Items[I].Id := HashObject(Entries[I].Kind, Data);
        if Assigned(Visit) then
        begin
          var Item := Default(TRawObject);
          Item.Kind := Entries[I].Kind;
          Item.Data := Data;
          Visit(Items[I].Id, Item);
        end;
        Source.Offsets.AddOrSetValue(Items[I].Id, Items[I].Offset);
        Roots.Add(I);
        Continue;
      end;
      if DeltaBytes < MaxKeptDeltas then
      begin
        Deltas[I] := Data;
        Inc(DeltaBytes, Length(Data));
      end;
      var Siblings: TVec<Integer>;
      if Entries[I].EntryKind = TPackEntryKind.OffsetDelta then
      begin
        if not ByOffset.TryGetValue(Entries[I].BaseOffset, Siblings) then
        begin
          Siblings := TVec<Integer>.Create;
          ByOffset.Add(Entries[I].BaseOffset, Siblings);
        end;
      end
      else if not ById.TryGetValue(Entries[I].BaseId, Siblings) then
      begin
        Siblings := TVec<Integer>.Create;
        ById.Add(Entries[I].BaseId, Siblings);
      end;
      Siblings.Add(I);
    end;
    if At <> Body then
      raise EPit.Create('pack has junk at the end');

    // Then from each base to its deltas, so that no object is made twice
    var Resolved := Roots.Count;
    var Pending := TVec<TResolved>.Create;
    var Follow: TProc<Integer, TOid, TRawObject> :=
        procedure(Offset: Integer; Id: TOid; Item: TRawObject)
        begin
          var Next := Default(TResolved);
          Next.Item := Item;
          var Siblings: TVec<Integer>;
          if (Offset > 0) and ByOffset.TryGetValue(Offset, Siblings) then
            Next.Deltas := Siblings.ToArray;
          if ById.TryGetValue(Id, Siblings) then
          begin
            Next.Deltas := Next.Deltas + Siblings.ToArray;
            ById.Remove(Id);
          end;
          if Length(Next.Deltas) > 0 then
            Pending.Add(Next);
        end;
    var Finish: TProc :=
        procedure
        begin
          while Pending.Count > 0 do
          begin
            var Top := Pending.Pop;
            var I := Top.Deltas[Top.Next];
            Inc(Top.Next);
            // The last delta of a base lets go of it
            var Item := Top.Item;
            if Top.Next < Length(Top.Deltas) then
              Pending.Add(Top);
            var Delta := Deltas[I];
            Deltas[I] := nil;
            if Delta = nil then
              Delta := Pack.ReadContents(Entries[I]);
            Item.Data := ApplyDelta(Item.Data, Delta);
            Items[I].Id := HashObject(Item.Kind, Item.Data);
            if Assigned(Visit) then
              Visit(Items[I].Id, Item);
            Source.Offsets.AddOrSetValue(Items[I].Id, Items[I].Offset);
            Inc(Resolved);
            Follow(Items[I].Offset, Items[I].Id, Item);
          end;
        end;
    for var I in Roots.ToArray do
      if ByOffset.ContainsKey(Items[I].Offset) or ById.ContainsKey(Items[I].Id) then
      begin
        var Item := Default(TRawObject);
        Item.Kind := Entries[I].Kind;
        Item.Data := Pack.ReadContents(Entries[I]);
        Follow(Items[I].Offset, Items[I].Id, Item);
        Finish();
      end;
    // What is left has a base outside of the pack
    for var Id in ById.Keys.ToArray do
      if ById.ContainsKey(Id) and (Objects <> nil) and Objects.Exists(Id) then
      begin
        Follow(0, Id, Source.ReadBase(Id));
        Finish();
      end;
    if Resolved < Count then
      raise EPit.CreateFmt('pack has %d unresolved deltas', [Count - Resolved]);
  finally
    ByOffset.Free;
    ById.Free;
  end;

  Result := Default(TPackResult);
  Result.Pack := Contents;
  var Missing := TVec<TOid>.Create;
  for var Id in Source.Borrowed.Keys do
    if not Source.Offsets.ContainsKey(Id) then
      Missing.Add(Id);
  if Missing.Count > 0 then
  begin
    // Makes a thin pack complete
    var Target := TByteBuilder.Create;
    Target.AddText('PACK');
    Target.AddBE32(2);
    Target.AddBE32(Count + Missing.Count);
    Target.Add(Contents, 12, Body - 12);
    for var Id in Missing.ToArray do
    begin
      var Item := Source.Borrowed[Id];
      var Entry := TByteBuilder.Create;
      AddHeader(Entry, Ord(Item.Kind), Length(Item.Data));
      Entry.Add(Deflate(Item.Data));
      var Bytes := Entry.ToBytes;
      var Extra := Default(TIndexItem);
      Extra.Id := Id;
      Extra.Offset := Target.Size;
      Extra.Crc := THashCRC32.GetHashValue(Bytes);
      Items := Items + [Extra];
      Target.Add(Bytes);
    end;
    PackHash := ChecksumOf(Target.ToBytes);
    Target.Add(PackHash);
    Result.Pack := Target.ToBytes;
  end;
  Result.Index := BuildIndex(Items, PackHash);
  Result.Name := BytesToHex(PackHash);
  Result.Count := Length(Items);
end;

function SavePack(const Objects: TObjectStore; const Pack: TPackResult): string;
begin
  Result := Objects.Directory + '/pack/pack-' + Pack.Name;
  MakeDirectories(ParentOf(Result));
  if not IsFile(Result + '.idx') then
  begin
    // The index last: git looks for it first
    WriteFile(Result + '.pack', Pack.Pack);
    WriteFile(Result + '.idx', Pack.Index);
    SetReadOnly(Result + '.pack');
    SetReadOnly(Result + '.idx');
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
    for var Entry in FObjects.ReadTree(Current.Id) do
    begin
      if Entry.Mode = ModeSubmodule then
        Continue;
      if Entry.IsTree then
      begin
        if not IsHidden and FOptions.Filter.HasTreeDepth and
            (Depth + 1 >= FOptions.Filter.TreeDepth) then
          Continue;
        if not Enter(Entry.Id, Depth + 1) then
          Continue;
        Pending.Add(ItemOf(Entry.Id, Entry.Name));
        Depths.Add(Depth + 1);
      end
      else if FSeen.Add(Entry.Id) and not IsHidden then
        AddBlob(Entry.Id, Entry.Name, Depth + 1);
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
        AddTree(Current, IsHidden, True);
        Exit;
      end;
    else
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
