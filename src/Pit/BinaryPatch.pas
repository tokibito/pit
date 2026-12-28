unit Pit.BinaryPatch;

// The contents of binary files in a patch (`--binary`): both directions, each either in full or
// as a delta, compressed and in base 85.

interface

uses
  Pit.Base,
  System.SysUtils;

function BinaryPatchText(const Old, New: TBytes): string;

implementation

uses
  Pit.PackWriter,
  Pit.Zlib,
  System.ZLib;

const
  Digits =
      '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz!#$%&()*+-;<=>?@^_`{|}~';

// Four bytes become five digits
function EncodeLine(const Data: TBytes; Offset, Count: Integer): string;
begin
  Result := '';
  var At := 0;
  while At < Count do
  begin
    var Value: Int64 := 0;
    for var I := 0 to 3 do
    begin
      Value := Value shl 8;
      if At + I < Count then
        Value := Value or Data[Offset + At + I];
    end;
    var Group := '';
    for var I := 1 to 5 do
    begin
      Group := Digits[Integer(Value mod 85) + 1] + Group;
      Value := Value div 85;
    end;
    Result := Result + Group;
    Inc(At, 4);
  end;
end;

function SideText(const Kind: string; Size: Integer; const Data: TBytes): string;
const
  LineSize = 52;
begin
  var Lines := TStringBuilder.Create;
  try
    Lines.Append(Kind + ' ' + Size.ToString + NewLine);
    var At := 0;
    while At < Length(Data) do
    begin
      var Count := Length(Data) - At;
      if Count > LineSize then
        Count := LineSize;
      // The first character tells the number of bytes
      if Count <= 26 then
        Lines.Append(Chr(Ord('A') + Count - 1))
      else
        Lines.Append(Chr(Ord('a') + Count - 27));
      Lines.Append(EncodeLine(Data, At, Count) + NewLine);
      Inc(At, Count);
    end;
    Result := Lines.ToString + NewLine;
  finally
    Lines.Free;
  end;
end;

// git compresses for speed here, which the second byte tells
function Compress(const Data: TBytes): TBytes;
begin
  Result := Deflate(Data, TZCompressionLevel.zcFastest);
  Result[1] := 1;
end;

function BinaryPatchText(const Old, New: TBytes): string;
begin
  Result := 'GIT binary patch' + NewLine;
  for var Turn := 0 to 1 do
  begin
    var Source := Old;
    var Target := New;
    if Turn = 1 then
    begin
      Source := New;
      Target := Old;
    end;
    var Whole := Compress(Target);
    var Delta: TBytes := [];
    if (Length(Source) > 0) and (Length(Target) > 0) then
      Delta := MakeDelta(Source, Target, Length(Whole));
    var Packed_: TBytes := [];
    if Length(Delta) > 0 then
      Packed_ := Compress(Delta);
    if (Length(Packed_) > 0) and (Length(Packed_) < Length(Whole)) then
      Result := Result + SideText('delta', Length(Delta), Packed_)
    else
      Result := Result + SideText('literal', Length(Target), Whole);
  end;
end;

end.
