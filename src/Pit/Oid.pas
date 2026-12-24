unit Pit.Oid;

// Object names (SHA-1). Kept as numbers in big-endian order: they compare in the order of the
// bytes, and are much cheaper to hash and to copy than text or an array.

interface

uses
  Pit.Base,
  System.SysUtils;

type
  TOid = record
    A, B: UInt64;
    C: Cardinal;
    class function Zero: TOid; static;
    class function FromBytes(const Bytes: TBytes; Offset: Integer): TOid; static;
    class function TryParse(const Hex: string; out Value: TOid): Boolean; static;
    class function Parse(const Hex: string): TOid; static;
    // 40 digits at the offset of a text in bytes
    class function FromHexBytes(const Bytes: TBytes; Offset: Integer): TOid; static;
    function IsZero: Boolean;
    function ToHex: string;
    function Short(Digits: Integer = 7): string;
    procedure AppendTo(const Target: TByteBuilder);
    function CompareTo(const Other: TOid): Integer;
    function GetHashCode: Int64;
    class operator Equal(const X, Y: TOid): Boolean;
    class operator NotEqual(const X, Y: TOid): Boolean;
    class operator LessThan(const X, Y: TOid): Boolean;
  end;

const
  EmptyTreeHex = '4b825dc642cb6eb9a060e54bf8d69288fbee4904';

// The value of a hexadecimal digit, or -1
function HexDigit(C: Char): Integer;
function IsHex(const Text: string): Boolean;
function BytesToHex(const Bytes: TBytes): string;

implementation

const
  Digits = '0123456789abcdef';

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
  Result.C := Cardinal(BE32(Bytes, Offset + 16));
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
  if Length(Hex) <> 40 then
    Exit(False);
  var Last: UInt64;
  Result := ParseHex(Hex, 1, 16, Value.A) and ParseHex(Hex, 17, 16, Value.B) and
      ParseHex(Hex, 33, 8, Last);
  if Result then
    Value.C := Cardinal(Last);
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
  if Offset + 40 > Length(Bytes) then
    raise EPit.Create('malformed object name');
  Result := Default(TOid);
  Result.A := ReadHex(Bytes, Offset, 16);
  Result.B := ReadHex(Bytes, Offset + 16, 16);
  Result.C := Cardinal(ReadHex(Bytes, Offset + 32, 8));
end;

class function TOid.Parse(const Hex: string): TOid;
begin
  if not TryParse(Hex, Result) then
    raise EPit.CreateFmt('not a valid object name: ''%s''', [Hex]);
end;

function TOid.IsZero: Boolean;
begin
  Result := (A = 0) and (B = 0) and (C = 0);
end;

function TOid.ToHex: string;
begin
  // Faster than one loop over 40 digits that shifts by a variable amount
  Result := LowerCase(
    IntToHex(Int64(A shr 32), 8) + IntToHex(Int64(A and $FFFFFFFF), 8) +
        IntToHex(Int64(B shr 32), 8) + IntToHex(Int64(B and $FFFFFFFF), 8) + IntToHex(Int64(C), 8)
  );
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
  Target.AddBE32(Int64(C));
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
  if C = Other.C then
    Exit(0);
  if C < Other.C then
    Exit(-1);
  Result := 1;
end;

class operator TOid.Equal(const X, Y: TOid): Boolean;
begin
  Result := (X.A = Y.A) and (X.B = Y.B) and (X.C = Y.C);
end;

class operator TOid.NotEqual(const X, Y: TOid): Boolean;
begin
  Result := (X.A <> Y.A) or (X.B <> Y.B) or (X.C <> Y.C);
end;

class operator TOid.LessThan(const X, Y: TOid): Boolean;
begin
  Result := X.CompareTo(Y) < 0;
end;

end.
