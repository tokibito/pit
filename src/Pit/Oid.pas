unit Pit.Oid;

// Object names (SHA-1 or SHA-256). Kept as numbers in big-endian order: they compare in the order
// of the bytes, and are much cheaper to hash and to copy than text or an array.
// A process works on repositories of one format only: UseObjectFormat sets it when one is opened.

interface

uses
  Pit.Base,
  System.Hash,
  System.SysUtils;

type
  TOid = record
    // SHA-1 has its last 32 bits in the upper half of C, and D is 0
    A, B, C, D: UInt64;
    class function Zero: TOid; static;
    class function FromBytes(const Bytes: TBytes; Offset: Integer): TOid; static;
    // From a file read as numbers
    class function FromWords(const Words: TArray<Cardinal>; Offset: Integer): TOid; static;
    class function TryParse(const Hex: string; out Value: TOid): Boolean; static;
    class function Parse(const Hex: string): TOid; static;
    // The digits at the offset of a text in bytes
    class function FromHexBytes(const Bytes: TBytes; Offset: Integer): TOid; static;
    function IsZero: Boolean;
    function ToHex: string;
    function Short(Digits: Integer = 7): string;
    procedure AppendTo(const Target: TByteBuilder);
    // Puts the numbers of FromWords there
    procedure ToWords(var Words: TArray<Cardinal>; Offset: Integer);
    function CompareTo(const Other: TOid): Integer;
    function GetHashCode: Int64;
    class operator Equal(const X, Y: TOid): Boolean;
    class operator NotEqual(const X, Y: TOid): Boolean;
    class operator LessThan(const X, Y: TOid): Boolean;
  end;

  // Sorted names in a file. They are made into numbers in blocks when they are needed, which takes
  // a fraction of the time of reading them byte by byte.
  TOidTable = class(TRefObject)
  private
    FData: TBytes;
    FOffset: Integer;
    FCount: Integer;
    FBlocks: TArray<TArray<Cardinal>>;
    function BlockOf(Position: Integer): TArray<Cardinal>;
  public
    // The table starts at the offset of the file
    constructor Create(const Data: TBytes; Offset, ACount: Integer);
    function At(Position: Integer): TOid;
    // The first 32 bits
    function HeadAt(Position: Integer): Cardinal;
    // The first position from Low to High (which is not looked at) that is not below Id
    function LowerBound(const Id: TOid; Low, High: Integer): Integer;
    // The position, or -1
    function Find(const Id: TOid): Integer;
    property Count: Integer read FCount;
  end;

  // Computes object names and the checksums of files
  THasher = record
  private
    FSha1: THashSHA1;
    FSha256: THashSHA2;
  public
    class function Create: THasher; static;
    procedure Update(const Data: TBytes); overload;
    procedure Update(const Data: TBytes; Count: Integer); overload;
    function Bytes: TBytes;
    function Id: TOid;
  end;

var
  // The bytes of a name (20 or 32), and its hexadecimal digits
  OidSize: Integer;
  HexSize: Integer;

// Name is sha1 or sha256
procedure UseObjectFormat(const Name: string);
// Sets the format for a repository. It can not be another one than that of a repository before
procedure FixObjectFormat(const Name: string);
function ObjectFormat: string;
function IsObjectFormat(const Name: string): Boolean;
function EmptyTree: TOid;
function ChecksumOf(const Data: TBytes): TBytes;
// The positions of the names in their order
function SortedOrder(const Ids: TArray<TOid>): TArray<Integer>;
procedure SortOids(var Ids: TArray<TOid>);

// The value of a hexadecimal digit, or -1
function HexDigit(C: Char): Integer;
function IsHex(const Text: string): Boolean;
function BytesToHex(const Bytes: TBytes): string;

implementation

uses
  Puy.Bytes,
  System.Generics.Collections;

const
  Digits = '0123456789abcdef';

procedure UseObjectFormat(const Name: string);
begin
  case Name.ToLower of
    'sha1': OidSize := 20;
    'sha256': OidSize := 32;
  else
    raise EPit.CreateFmt('unknown hash algorithm ''%s''', [Name]);
  end;
  HexSize := 2 * OidSize;
end;

var
  IsFixed: Boolean;

procedure FixObjectFormat(const Name: string);
begin
  if IsFixed and (Name.ToLower <> ObjectFormat) then
    raise EPit.CreateFmt('mismatched algorithms: %s and %s', [ObjectFormat, Name]);
  UseObjectFormat(Name);
  IsFixed := True;
end;

function ObjectFormat: string;
begin
  Result := 'sha1';
  if OidSize = 32 then
    Result := 'sha256';
end;

function IsObjectFormat(const Name: string): Boolean;
begin
  Result := (Name.ToLower = 'sha1') or (Name.ToLower = 'sha256');
end;

function EmptyTree: TOid;
begin
  if OidSize = 32 then
    Exit(TOid.Parse('6ef19b41225c5369f1c104d45d8d85efa9b057b53b14b4b9b939dd74decc5321'));
  Result := TOid.Parse('4b825dc642cb6eb9a060e54bf8d69288fbee4904');
end;

{ TOidTable }

const
  BlockBits = 8;

constructor TOidTable.Create(const Data: TBytes; Offset, ACount: Integer);
begin
  inherited Create;
  FData := Data;
  FOffset := Offset;
  FCount := ACount;
  SetLength(FBlocks, ACount shr BlockBits + 1);
end;

function TOidTable.BlockOf(Position: Integer): TArray<Cardinal>;
begin
  var Block := Position shr BlockBits;
  Result := FBlocks[Block];
  if Result <> nil then
    Exit;
  var First := Block shl BlockBits;
  var Size := FCount - First;
  if Size > 1 shl BlockBits then
    Size := 1 shl BlockBits;
  Result := BytesToCardinals(
    FData,
    FOffset + First * OidSize,
    Size * (OidSize shr 2),
    TByteOrder.BigEndian
  );
  FBlocks[Block] := Result;
end;

function TOidTable.At(Position: Integer): TOid;
begin
  Result := TOid.FromWords(
    BlockOf(Position),
    (Position and (1 shl BlockBits - 1)) * (OidSize shr 2)
  );
end;

function TOidTable.HeadAt(Position: Integer): Cardinal;
begin
  Result := BlockOf(Position)[(Position and (1 shl BlockBits - 1)) * (OidSize shr 2)];
end;

function TOidTable.LowerBound(const Id: TOid; Low, High: Integer): Integer;
begin
  var Head := Cardinal(Id.A shr 32);
  if High - Low > 64 then
  begin
    // The names are spread evenly, so that the place can be guessed: all in the range have the
    // same first byte (or the range is the whole table)
    var Share := Int64(Head and $FFFFFF);
    var Bits := 24;
    if High - Low = FCount then
    begin
      Share := Int64(Head);
      Bits := 32;
    end;
    var Guess := Low + Integer(Int64(High - Low) * Share shr Bits);
    var Step := 8;
    var Found := HeadAt(Guess);
    if Found < Head then
    begin
      Low := Guess + 1;
      while (Low + Step < High) and (HeadAt(Low + Step) < Head) do
      begin
        Inc(Low, Step + 1);
        Step := 2 * Step;
      end;
      if (Low + Step < High) and (HeadAt(Low + Step) > Head) then
        High := Low + Step;
    end
    else if Found > Head then
    begin
      High := Guess;
      while (High - Step > Low) and (HeadAt(High - Step) > Head) do
      begin
        Dec(High, Step);
        Step := 2 * Step;
      end;
      if (High - Step > Low) and (HeadAt(High - Step) < Head) then
        Low := High - Step + 1;
    end;
  end;
  while Low < High do
  begin
    var Middle := (Low + High) shr 1;
    var Block := FBlocks[Middle shr BlockBits];
    if Block = nil then
      Block := BlockOf(Middle);
    var Word := Block[(Middle and (1 shl BlockBits - 1)) * (OidSize shr 2)];
    if (Word < Head) or (Word = Head) and (At(Middle).CompareTo(Id) < 0) then
      Low := Middle + 1
    else
      High := Middle;
  end;
  Result := Low;
end;

function TOidTable.Find(const Id: TOid): Integer;
begin
  Result := LowerBound(Id, 0, FCount);
  if (Result = FCount) or (At(Result) <> Id) then
    Result := -1;
end;

{ THasher }

class function THasher.Create: THasher;
begin
  Result := Default(THasher);
  if OidSize = 32 then
    Result.FSha256 := THashSHA2.Create
  else
    Result.FSha1 := THashSHA1.Create;
end;

procedure THasher.Update(const Data: TBytes);
begin
  if OidSize = 32 then
    FSha256.Update(Data)
  else
    FSha1.Update(Data);
end;

procedure THasher.Update(const Data: TBytes; Count: Integer);
begin
  if OidSize = 32 then
    FSha256.Update(Data, Count)
  else
    FSha1.Update(Data, Count);
end;

function THasher.Bytes: TBytes;
begin
  if OidSize = 32 then
    Exit(FSha256.HashAsBytes);
  Result := FSha1.HashAsBytes;
end;

function THasher.Id: TOid;
begin
  Result := TOid.FromBytes(Bytes, 0);
end;

function ChecksumOf(const Data: TBytes): TBytes;
begin
  var Hash := THasher.Create;
  Hash.Update(Data);
  Result := Hash.Bytes;
end;

function SortedOrder(const Ids: TArray<TOid>): TArray<Integer>;
begin
  // Numbers are sorted much faster than records with a comparer. The first bits of the names and
  // the positions go into one number.
  var Bits := 1;
  while Length(Ids) shr Bits > 0 do
    Inc(Bits);
  var Mask := UInt64(1) shl Bits - 1;
  var Keys: TArray<UInt64>;
  SetLength(Keys, Length(Ids));
  for var I := 0 to High(Ids) do
    Keys[I] := Ids[I].A and not Mask or UInt64(I);
  TArray.Sort<UInt64>(Keys);
  SetLength(Result, Length(Ids));
  for var I := 0 to High(Keys) do
  begin
    var Position := Integer(Keys[I] and Mask);
    // The few names with the same first bits
    var At := I;
    while (At > 0) and (Keys[At - 1] and not Mask = Keys[I] and not Mask) and
        (Ids[Position].CompareTo(Ids[Result[At - 1]]) < 0) do
    begin
      Result[At] := Result[At - 1];
      Dec(At);
    end;
    Result[At] := Position;
  end;
end;

procedure SortOids(var Ids: TArray<TOid>);
begin
  var Order := SortedOrder(Ids);
  var Sorted: TArray<TOid>;
  SetLength(Sorted, Length(Ids));
  for var I := 0 to High(Order) do
    Sorted[I] := Ids[Order[I]];
  Ids := Sorted;
end;

function HexDigit(C: Char): Integer;
begin
  case C of
    '0'..'9': Result := Ord(C) - Ord('0');
    'a'..'f': Result := Ord(C) - Ord('a') + 10;
    'A'..'F': Result := Ord(C) - Ord('A') + 10;
  else
    Result := -1;
  end;
end;

function IsHex(const Text: string): Boolean;
begin
  for var C in Text do
    if HexDigit(C) < 0 then
      Exit(False);
  Result := Text <> '';
end;

function BytesToHex(const Bytes: TBytes): string;
begin
  SetLength(Result, 2 * Length(Bytes));
  for var I := 0 to High(Bytes) do
  begin
    Result[2 * I + 1] := Digits[Bytes[I] shr 4 + 1];
    Result[2 * I + 2] := Digits[Bytes[I] and 15 + 1];
  end;
end;

class function TOid.Zero: TOid;
begin
  Result := Default(TOid);
end;

class function TOid.FromBytes(const Bytes: TBytes; Offset: Integer): TOid;
begin
  Result := Default(TOid);
  Result.A := BE64(Bytes, Offset);
  Result.B := BE64(Bytes, Offset + 8);
  if OidSize = 20 then
    Result.C := UInt64(BE32(Bytes, Offset + 16)) shl 32
  else
  begin
    Result.C := BE64(Bytes, Offset + 16);
    Result.D := BE64(Bytes, Offset + 24);
  end;
end;

class function TOid.FromWords(const Words: TArray<Cardinal>; Offset: Integer): TOid;
begin
  Result := Default(TOid);
  Result.A := UInt64(Words[Offset]) shl 32 or UInt64(Words[Offset + 1]);
  Result.B := UInt64(Words[Offset + 2]) shl 32 or UInt64(Words[Offset + 3]);
  Result.C := UInt64(Words[Offset + 4]) shl 32;
  if OidSize = 32 then
  begin
    Result.C := Result.C or UInt64(Words[Offset + 5]);
    Result.D := UInt64(Words[Offset + 6]) shl 32 or UInt64(Words[Offset + 7]);
  end;
end;

procedure TOid.ToWords(var Words: TArray<Cardinal>; Offset: Integer);
begin
  Words[Offset] := Cardinal(A shr 32);
  Words[Offset + 1] := Cardinal(A and $FFFFFFFF);
  Words[Offset + 2] := Cardinal(B shr 32);
  Words[Offset + 3] := Cardinal(B and $FFFFFFFF);
  Words[Offset + 4] := Cardinal(C shr 32);
  if OidSize = 20 then
    Exit;
  Words[Offset + 5] := Cardinal(C and $FFFFFFFF);
  Words[Offset + 6] := Cardinal(D shr 32);
  Words[Offset + 7] := Cardinal(D and $FFFFFFFF);
end;

function ParseHex(const Hex: string; First, Count: Integer; out Value: UInt64): Boolean;
begin
  Value := 0;
  for var I := First to First + Count - 1 do
  begin
    var Digit := HexDigit(Hex[I]);
    if Digit < 0 then
      Exit(False);
    Value := Value shl 4 or UInt64(Digit);
  end;
  Result := True;
end;

class function TOid.TryParse(const Hex: string; out Value: TOid): Boolean;
begin
  Value := Default(TOid);
  if Length(Hex) <> HexSize then
    Exit(False);
  if not (ParseHex(Hex, 1, 16, Value.A) and ParseHex(Hex, 17, 16, Value.B)) then
    Exit(False);
  if HexSize = 64 then
    Exit(ParseHex(Hex, 33, 16, Value.C) and ParseHex(Hex, 49, 16, Value.D));
  Result := ParseHex(Hex, 33, 8, Value.C);
  Value.C := Value.C shl 32;
end;

var
  // The values of hexadecimal digits by character, or 16
  HexValues: TArray<Integer>;

function ReadHex(const Bytes: TBytes; Offset, Count: Integer): UInt64;
begin
  var Values := HexValues;
  Result := 0;
  var Bad := 0;
  for var I := Offset to Offset + Count - 1 do
  begin
    var Value := Values[Bytes[I]];
    Bad := Bad or Value;
    Result := Result shl 4 or UInt64(Value and 15);
  end;
  if Bad > 15 then
    raise EPit.Create('malformed object name');
end;

class function TOid.FromHexBytes(const Bytes: TBytes; Offset: Integer): TOid;
begin
  if HexValues = nil then
  begin
    SetLength(HexValues, 256);
    for var I := 0 to 255 do
    begin
      var Value := HexDigit(Chr(I));
      if Value < 0 then
        Value := 16;
      HexValues[I] := Value;
    end;
  end;
  if Offset + HexSize > Length(Bytes) then
    raise EPit.Create('malformed object name');
  Result := Default(TOid);
  Result.A := ReadHex(Bytes, Offset, 16);
  Result.B := ReadHex(Bytes, Offset + 16, 16);
  if HexSize = 40 then
    Result.C := ReadHex(Bytes, Offset + 32, 8) shl 32
  else
  begin
    Result.C := ReadHex(Bytes, Offset + 32, 16);
    Result.D := ReadHex(Bytes, Offset + 48, 16);
  end;
end;

class function TOid.Parse(const Hex: string): TOid;
begin
  if not TryParse(Hex, Result) then
    raise EPit.CreateFmt('not a valid object name: ''%s''', [Hex]);
end;

function TOid.IsZero: Boolean;
begin
  Result := (A = 0) and (B = 0) and (C = 0) and (D = 0);
end;

function TOid.ToHex: string;
begin
  // Faster than a loop over the digits
  Result := IntToHex(Int64.Truncate(A), 16) + IntToHex(Int64.Truncate(B), 16);
  if OidSize = 32 then
    Result := Result + IntToHex(Int64.Truncate(C), 16) + IntToHex(Int64.Truncate(D), 16)
  else
    Result := Result + IntToHex(Int64(C shr 32), 8);
  Result := LowerCase(Result);
end;

function TOid.Short(Digits: Integer): string;
begin
  Result := Copy(ToHex, 1, Digits);
end;

procedure TOid.AppendTo(const Target: TByteBuilder);
begin
  Target.AddBE32(Int64(A shr 32));
  Target.AddBE32(Int64(A and $FFFFFFFF));
  Target.AddBE32(Int64(B shr 32));
  Target.AddBE32(Int64(B and $FFFFFFFF));
  Target.AddBE32(Int64(C shr 32));
  if OidSize = 20 then
    Exit;
  Target.AddBE32(Int64(C and $FFFFFFFF));
  Target.AddBE32(Int64(D shr 32));
  Target.AddBE32(Int64(D and $FFFFFFFF));
end;

// The name is a hash already
function TOid.GetHashCode: Int64;
begin
  Result := Int64(A shr 1);
end;

function TOid.CompareTo(const Other: TOid): Integer;
begin
  if A <> Other.A then
  begin
    if A < Other.A then
      Exit(-1);
    Exit(1);
  end;
  if B <> Other.B then
  begin
    if B < Other.B then
      Exit(-1);
    Exit(1);
  end;
  if C <> Other.C then
  begin
    if C < Other.C then
      Exit(-1);
    Exit(1);
  end;
  if D = Other.D then
    Exit(0);
  if D < Other.D then
    Exit(-1);
  Result := 1;
end;

class operator TOid.Equal(const X, Y: TOid): Boolean;
begin
  Result := (X.A = Y.A) and (X.B = Y.B) and (X.C = Y.C) and (X.D = Y.D);
end;

class operator TOid.NotEqual(const X, Y: TOid): Boolean;
begin
  Result := (X.A <> Y.A) or (X.B <> Y.B) or (X.C <> Y.C) or (X.D <> Y.D);
end;

class operator TOid.LessThan(const X, Y: TOid): Boolean;
begin
  Result := X.CompareTo(Y) < 0;
end;

initialization
  UseObjectFormat('sha1');
end.
