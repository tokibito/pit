unit Pit.Delta;

// Finds deltas: the operations that make one object from another (gitformat-pack).

interface

uses
  Pit.Base,
  System.SysUtils;

type
  // The contents of a possible base, with the places where a match can start
  TDeltaBase = class(TRefObject)
  private
    FData: TBytes;
    // The byte after which a match can start, or -1 when they start at every BlockSize bytes
    FAnchor: Integer;
    // By the hash of the bytes that follow: the places, and the next place with the same hash
    FHeads, FPlaces, FNext: TArray<Integer>;
    FMask: Integer;
    FCount: Integer;
    procedure Build;
  public
    constructor Create(const AData: TBytes);
    // The operations that make Target, or an empty array when they take more than Limit bytes
    function DeltaTo(const Target: TBytes; Limit: Integer): TBytes;
    property Data: TBytes read FData;
  end;

// The operations that make Target from Base, or an empty array when they take more than Limit
function MakeDelta(const Base, Target: TBytes; Limit: Integer): TBytes;

// How many bytes are the same from the two places on. Long runs are compared by the library.
function CommonRun(
  const A: TBytes;
  AStart: Integer;
  const B: TBytes;
  BStart, Max: Integer
): Integer;
// The same for the bytes before the two places
function CommonRunBefore(
  const A: TBytes;
  AStop: Integer;
  const B: TBytes;
  BStop, Max: Integer
): Integer;

implementation

uses
  Puy.Bytes,
  System.Generics.Collections,
  System.Math;

const
  BlockSize = 16;
  // With fewer lines than one in this many bytes, matches start at fixed places
  MaxLineSize = 200;
  // How many places with the same hash are tried
  MaxTries = 8;
  HashPrime = 16777619;

type
  TDeltaBuilder = record
    Bytes: TBytes;
    Used: Integer;
    procedure Need(Count: Integer);
    procedure AddSize(Value: Integer);
    procedure AddCopy(Offset, Count: Integer);
    procedure AddLiteral(const Data: TBytes; Start, Stop: Integer);
  end;

procedure TDeltaBuilder.Need(Count: Integer);
begin
  if Used + Count > Length(Bytes) then
    SetLength(Bytes, 2 * Length(Bytes) + Count + 64);
end;

procedure TDeltaBuilder.AddSize(Value: Integer);
begin
  Need(5);
  while Value >= $80 do
  begin
    Bytes[Used] := Value and $7F or $80;
    Inc(Used);
    Value := Value shr 7;
  end;
  Bytes[Used] := Value;
  Inc(Used);
end;

procedure TDeltaBuilder.AddCopy(Offset, Count: Integer);
begin
  while Count > 0 do
  begin
    Need(7);
    var Size := Min(Count, $10000);
    var At := Used;
    Inc(Used);
    var Op := $80;
    for var I := 0 to 3 do
    begin
      var Part := Offset shr (8 * I) and $FF;
      if Part = 0 then
        Continue;
      Op := Op or 1 shl I;
      Bytes[Used] := Part;
      Inc(Used);
    end;
    // No size at all means 65536
    if Size <> $10000 then
      for var I := 0 to 1 do
      begin
        var Part := Size shr (8 * I) and $FF;
        if Part = 0 then
          Continue;
        Op := Op or $10 shl I;
        Bytes[Used] := Part;
        Inc(Used);
      end;
    Bytes[At] := Op;
    Inc(Offset, Size);
    Dec(Count, Size);
  end;
end;

procedure TDeltaBuilder.AddLiteral(const Data: TBytes; Start, Stop: Integer);
begin
  while Start < Stop do
  begin
    var Size := Min(Stop - Start, 127);
    Need(Size + 1);
    Bytes[Used] := Size;
    TArray.Copy<Byte>(Data, Bytes, Start, Used + 1, Size);
    Inc(Used, Size + 1);
    Inc(Start, Size);
  end;
end;

function CommonRun(
  const A: TBytes;
  AStart: Integer;
  const B: TBytes;
  BStart, Max: Integer
): Integer;
begin
  Result := 0;
  var Step := 32;
  while (Max - Result >= Step) and BytesEqual(A, AStart + Result, B, BStart + Result, Step) do
  begin
    Inc(Result, Step);
    if Step < 1 shl 20 then
      Step := 2 * Step;
  end;
  // The difference is in the next Step bytes, or the end is near
  while Step > 8 do
  begin
    Step := Step shr 1;
    if (Max - Result >= Step) and BytesEqual(A, AStart + Result, B, BStart + Result, Step) then
      Inc(Result, Step);
  end;
  while (Result < Max) and (A[AStart + Result] = B[BStart + Result]) do
    Inc(Result);
end;

function CommonRunBefore(
  const A: TBytes;
  AStop: Integer;
  const B: TBytes;
  BStop, Max: Integer
): Integer;
begin
  Result := 0;
  var Step := 32;
  while (Max - Result >= Step) and
      BytesEqual(A, AStop - Result - Step, B, BStop - Result - Step, Step) do
  begin
    Inc(Result, Step);
    if Step < 1 shl 20 then
      Step := 2 * Step;
  end;
  while Step > 8 do
  begin
    Step := Step shr 1;
    if (Max - Result >= Step) and
        BytesEqual(A, AStop - Result - Step, B, BStop - Result - Step, Step) then
      Inc(Result, Step);
  end;
  while (Result < Max) and (A[AStop - Result - 1] = B[BStop - Result - 1]) do
    Inc(Result);
end;

function HashAt(const Data: TBytes; At: Integer): Integer;
begin
  var Word := BE64(Data, At + 8);
  Word := BE64(Data, At) xor (Word shl 7 or Word shr 57);
  Result := Integer((Word xor Word shr 17 xor Word shr 37) and $7FFFFFFF);
end;

{ TDeltaBase }

constructor TDeltaBase.Create(const AData: TBytes);
begin
  inherited Create;
  FData := AData;
  FAnchor := -1;
end;

procedure TDeltaBase.Build;
begin
  if FHeads <> nil then
    Exit;
  var Size := Length(FData);
  // The lines of a text, or the entries of a tree, which have a zero in front of the name
  FAnchor := 10;
  if IndexOfByte(Copy(FData, 0, 300), 0, 0) >= 0 then
    FAnchor := 0;
  var Places := TVec<Integer>.Create;
  Places.Add(0);
  var At := IndexOfByte(FData, FAnchor, 0);
  while At >= 0 do
  begin
    if At + 1 + BlockSize <= Size then
      Places.Add(At + 1);
    At := IndexOfByte(FData, FAnchor, At + 1);
  end;
  if Places.Count < Size div MaxLineSize then
  begin
    FAnchor := -1;
    Places.Clear;
    At := 0;
    while At + BlockSize <= Size do
    begin
      Places.Add(At);
      Inc(At, BlockSize);
    end;
  end;
  FPlaces := Places.ToArray;
  FCount := Length(FPlaces);
  var Slots := 64;
  while Slots < 2 * FCount do
    Slots := 2 * Slots;
  FMask := Slots - 1;
  SetLength(FHeads, Slots);
  SetLength(FNext, FCount);
  if Size < BlockSize then
    Exit;
  // The first place of a hash is found first
  for var I := FCount - 1 downto 0 do
  begin
    var Hash := 0;
    if FAnchor >= 0 then
      Hash := HashAt(FData, FPlaces[I]) and FMask
    else
    begin
      var Rolled: Int64 := 0;
      for var J := FPlaces[I] to FPlaces[I] + BlockSize - 1 do
        Rolled := (Rolled * HashPrime + FData[J]) and $FFFFFFFF;
      Hash := Integer(Rolled and FMask);
    end;
    FNext[I] := FHeads[Hash];
    FHeads[Hash] := I + 1;
  end;
end;

function PowerOfPrime: Int64;
begin
  // The factor of the byte that leaves the window
  Result := 1;
  for var I := 1 to BlockSize - 1 do
    Result := Result * HashPrime and $FFFFFFFF;
end;

function TDeltaBase.DeltaTo(const Target: TBytes; Limit: Integer): TBytes;
begin
  var BaseSize := Length(FData);
  var TargetSize := Length(Target);
  var Shorter := Min(BaseSize, TargetSize);
  // Versions of a file mostly share the start and the end. Only what is between is searched.
  var Head := CommonRun(FData, 0, Target, 0, Shorter);
  var Tail := CommonRunBefore(FData, BaseSize, Target, TargetSize, Shorter - Head);
  if Head < 8 then
    Head := 0;
  if Tail < 8 then
    Tail := 0;

  var Delta := Default(TDeltaBuilder);
  Delta.AddSize(BaseSize);
  Delta.AddSize(TargetSize);
  if Head > 0 then
    Delta.AddCopy(0, Head);
  var Stop := TargetSize - Tail;
  if (Stop - Head < 2 * BlockSize) or (BaseSize < BlockSize) then
    Delta.AddLiteral(Target, Head, Stop)
  else
  begin
    Build;
    var Literal := Head;
    var At := Head;
    var Rolled: Int64 := 0;
    var IsReady := False;
    var Power: Int64 := 0;
    if FAnchor < 0 then
      Power := PowerOfPrime;
    while At + BlockSize <= Stop do
    begin
      var Hash := 0;
      if FAnchor >= 0 then
        Hash := HashAt(Target, At) and FMask
      else
      begin
        if not IsReady then
        begin
          Rolled := 0;
          for var I := At to At + BlockSize - 1 do
            Rolled := (Rolled * HashPrime + Target[I]) and $FFFFFFFF;
          IsReady := True;
        end;
        Hash := Integer(Rolled and FMask);
      end;
      // The longest match of the first ones
      var BestSize := 0;
      var BestPlace := 0;
      var Next := FHeads[Hash];
      var Tries := 0;
      while (Next > 0) and (Tries < MaxTries) do
      begin
        var Place := FPlaces[Next - 1];
        var Size := CommonRun(FData, Place, Target, At, Min(BaseSize - Place, Stop - At));
        if Size > BestSize then
        begin
          BestSize := Size;
          BestPlace := Place;
        end;
        Next := FNext[Next - 1];
        Inc(Tries);
      end;
      if BestSize >= BlockSize then
      begin
        // The match may start earlier
        var Before := CommonRunBefore(
          FData,
          BestPlace,
          Target,
          At,
          Min(BestPlace, At - Literal)
        );
        Delta.AddLiteral(Target, Literal, At - Before);
        Delta.AddCopy(BestPlace - Before, BestSize + Before);
        Inc(At, BestSize);
        Literal := At;
        IsReady := False;
        if Delta.Used > Limit then
          Exit([]);
        if FAnchor < 0 then
          Continue;
        // A match rarely ends just before a place where the next can start
        if (At > 0) and (Target[At - 1] = FAnchor) then
          Continue;
      end
      else if At - Literal > Limit then
        Exit([]);
      if FAnchor >= 0 then
      begin
        At := IndexOfByte(Target, FAnchor, At);
        if At < 0 then
          Break;
        Inc(At);
        Continue;
      end;
      if At + BlockSize < Stop then
        Rolled := (((Rolled - Int64(Target[At]) * Power and $FFFFFFFF) and $FFFFFFFF) *
            HashPrime + Target[At + BlockSize]) and $FFFFFFFF;
      Inc(At);
    end;
    Delta.AddLiteral(Target, Literal, Stop);
  end;
  if Tail > 0 then
    Delta.AddCopy(BaseSize - Tail, Tail);
  if Delta.Used > Limit then
    Exit([]);
  Result := Copy(Delta.Bytes, 0, Delta.Used);
end;

function MakeDelta(const Base, Target: TBytes; Limit: Integer): TBytes;
begin
  Result := TDeltaBase.Create(Base).DeltaTo(Target, Limit);
end;

end.
