unit Pit.Encodings;

// The character sets of `working-tree-encoding` and of `encoding` headers.

interface

uses
  System.SysUtils;

type
  TCharset = (
    Unknown,
    Utf8,
    // With a byte order mark, which is written in the order of this computer
    Utf16,
    Utf16LE,
    Utf16BE,
    Utf16LEBom,
    Utf16BEBom,
    Utf32,
    Utf32LE,
    Utf32BE,
    Latin1,
    Ascii,
    ShiftJis,
    // Shift_JIS as Windows has it (code page 932)
    Windows31J,
    EucJp
  );

function CharsetOf(const Name: string): TCharset;
// The bytes as UTF-8. Returns False when they are not valid
function DecodeText(const Data: TBytes; Charset: TCharset; out Text: TBytes): Boolean;
// UTF-8 as bytes of the set. Returns False when the set does not have all the characters
function EncodeText(const Text: TBytes; Charset: TCharset; out Data: TBytes): Boolean;
// The byte order mark at the start: Utf16LE, Utf16BE, Utf32LE, Utf32BE, or Unknown for none
function BomOf(const Data: TBytes; Wide: Boolean): TCharset;

implementation

uses
  Pit.Base,
  Pit.JapaneseTable,
  Pit.Platform,
  System.Generics.Collections;

function CharsetOf(const Name: string): TCharset;
begin
  case Name.ToUpper of
    'UTF-8', 'UTF8': Result := TCharset.Utf8;
    'UTF-16', 'UTF16': Result := TCharset.Utf16;
    'UTF-16LE', 'UTF16LE': Result := TCharset.Utf16LE;
    'UTF-16BE', 'UTF16BE': Result := TCharset.Utf16BE;
    'UTF-16LE-BOM', 'UTF16LE-BOM': Result := TCharset.Utf16LEBom;
    'UTF-16BE-BOM', 'UTF16BE-BOM': Result := TCharset.Utf16BEBom;
    'UTF-32', 'UTF32': Result := TCharset.Utf32;
    'UTF-32LE', 'UTF32LE': Result := TCharset.Utf32LE;
    'UTF-32BE', 'UTF32BE': Result := TCharset.Utf32BE;
    'ISO-8859-1', 'ISO8859-1', 'ISO_8859-1', 'LATIN1', 'LATIN-1', 'L1': Result := TCharset.Latin1;
    'ASCII', 'US-ASCII': Result := TCharset.Ascii;
    'SHIFT-JIS', 'SHIFT_JIS', 'SJIS', 'MS_KANJI', 'CSSHIFTJIS': Result := TCharset.ShiftJis;
    'CP932', 'MS932', 'IBM932', 'IBM-932', 'WINDOWS-31J', 'CSWINDOWS31J', 'SJIS-WIN', 'SJIS-OPEN':
      Result := TCharset.Windows31J;
    'EUC-JP', 'EUCJP': Result := TCharset.EucJp;
  else
    Result := TCharset.Unknown;
  end;
end;

function BomOf(const Data: TBytes; Wide: Boolean): TCharset;
begin
  Result := TCharset.Unknown;
  if Wide then
  begin
    if Length(Data) >= 4 then
      if BE32(Data, 0) = $FFFE0000 then
        Result := TCharset.Utf32LE
      else if BE32(Data, 0) = $FEFF then
        Result := TCharset.Utf32BE;
  end
  else if Length(Data) >= 2 then
    if BE16(Data, 0) = $FFFE then
      Result := TCharset.Utf16LE
    else if BE16(Data, 0) = $FEFF then
      Result := TCharset.Utf16BE;
end;

procedure AddUtf8(const Target: TByteBuilder; Code: Integer);
begin
  if Code < $80 then
    Target.AddByte(Code)
  else if Code < $800 then
  begin
    Target.AddByte($C0 or Code shr 6);
    Target.AddByte($80 or Code and $3F);
  end
  else if Code < $10000 then
  begin
    Target.AddByte($E0 or Code shr 12);
    Target.AddByte($80 or Code shr 6 and $3F);
    Target.AddByte($80 or Code and $3F);
  end
  else
  begin
    Target.AddByte($F0 or Code shr 18);
    Target.AddByte($80 or Code shr 12 and $3F);
    Target.AddByte($80 or Code shr 6 and $3F);
    Target.AddByte($80 or Code and $3F);
  end;
end;

{ Japanese }

const
  // Where Shift_JIS and EUC-JP are not as in the table of Windows: the place and the character
  StandardPlaces: array[0..5] of Integer = (32, 33, 60, 80, 81, 137);
  StandardCodes: array[0..5] of Integer = ($301C, $2016, $2212, $A2, $A3, $AC);
  // The rows of Windows for characters of the user
  FirstUserRow = 94;
  LastUserRow = 113;
  UserCodes = $E000;

var
  // The places of the characters, for each of the two tables. Made when they are needed
  Places: array[Boolean] of TDictionary<Integer, Integer>;

// The character at a place, or -1
function CodeAt(Place: Integer; IsWindows: Boolean): Integer;
begin
  Result := -1;
  var Row := Place div RowSize;
  if (Row > High(JapaneseRows)) or not IsWindows and VendorRow(Row) then
    Exit;
  if (Row >= FirstUserRow) and (Row <= LastUserRow) then
    Exit(UserCodes + Place - FirstUserRow * RowSize);
  if not IsWindows then
    for var I := 0 to High(StandardPlaces) do
      if StandardPlaces[I] = Place then
        Exit(StandardCodes[I]);
  var Column := Place mod RowSize;
  if Column >= Length(JapaneseRows[Row]) then
    Exit;
  var C := JapaneseRows[Row][Column + 1];
  if C <> Missing then
    Result := Ord(C);
end;

function PlacesOf(IsWindows: Boolean): TDictionary<Integer, Integer>;
begin
  Result := Places[IsWindows];
  if Result <> nil then
    Exit;
  Result := TDictionary<Integer, Integer>.Create;
  Places[IsWindows] := Result;
  // Characters that are there more than once: the standard rows and then the ones of IBM count
  var Add: TProc<Integer, Integer> :=
      procedure(First, Last: Integer)
      begin
        for var Place := First * RowSize to (Last + 1) * RowSize - 1 do
        begin
          var Code := CodeAt(Place, IsWindows);
          if (Code >= 0) and not PlacesOf(IsWindows).ContainsKey(Code) then
            PlacesOf(IsWindows).Add(Code, Place);
        end;
      end;
  Add(0, 83);
  Add(94, 118);
  Add(88, 91);
end;

function DecodeJapanese(
  const Data: TBytes;
  Charset: TCharset;
  const Target: TByteBuilder
): Boolean;
begin
  var IsWindows := Charset = TCharset.Windows31J;
  var I := 0;
  while I < Length(Data) do
  begin
    var B := Integer(Data[I]);
    Inc(I);
    if B < 128 then
    begin
      if (Charset = TCharset.ShiftJis) and (B = $5C) then
        AddUtf8(Target, $A5)
      else if (Charset = TCharset.ShiftJis) and (B = $7E) then
        AddUtf8(Target, $203E)
      else
        AddUtf8(Target, B);
      Continue;
    end;
    var Kana := B;
    var Second := -1;
    if I < Length(Data) then
      Second := Data[I];
    if Charset = TCharset.EucJp then
    begin
      // One of half the width after a shift
      Kana := -1;
      if B = $8E then
        Kana := Second;
      if Kana >= 0 then
        Inc(I);
    end;
    if (Kana >= $A1) and (Kana <= $DF) then
    begin
      AddUtf8(Target, $FF61 + Kana - $A1);
      Continue;
    end;
    if Second < 0 then
      Exit(False);
    Inc(I);
    var Place := -1;
    if Charset = TCharset.EucJp then
    begin
      if (B >= $A1) and (Second >= $A1) and (Second < $FF) then
        Place := (B - $A1) * RowSize + Second - $A1;
    end
    else if ((B >= $81) and (B < $A0) or (B >= $E0) and (B <= $FC)) and (Second >= $40) and
        (Second <> $7F) and (Second <= $FC) then
    begin
      Place := B - $81;
      if B >= $E0 then
        Place := B - $C1;
      Place := Place * 2 * RowSize + Second - $40;
      if Second > $7F then
        Dec(Place);
    end;
    var Code := -1;
    if Place >= 0 then
      Code := CodeAt(Place, IsWindows);
    if Code < 0 then
      Exit(False);
    AddUtf8(Target, Code);
  end;
  Result := True;
end;

function EncodeJapanese(Code: Integer; Charset: TCharset; const Target: TByteBuilder): Boolean;
begin
  Result := True;
  // The backslash and the tilde have the places of other characters in Shift_JIS, which most
  // programs do not care about
  if Code < 128 then
    Target.AddByte(Code)
  else if (Charset = TCharset.ShiftJis) and (Code = $A5) then
    Target.AddByte($5C)
  else if (Charset = TCharset.ShiftJis) and (Code = $203E) then
    Target.AddByte($7E)
  else if (Code >= $FF61) and (Code <= $FF9F) then
  begin
    if Charset = TCharset.EucJp then
      Target.AddByte($8E);
    Target.AddByte(Code - $FF61 + $A1);
  end
  else
  begin
    var Place: Integer;
    if not PlacesOf(Charset = TCharset.Windows31J).TryGetValue(Code, Place) then
      Exit(False);
    var Row := Place div RowSize;
    var Column := Place mod RowSize;
    if Charset = TCharset.EucJp then
    begin
      Target.AddByte(Row + $A1);
      Target.AddByte(Column + $A1);
      Exit;
    end;
    var Lead := Row div 2 + $81;
    if Lead >= $A0 then
      Inc(Lead, $40);
    var Trail := Column + Row mod 2 * RowSize + $40;
    if Trail >= $7F then
      Inc(Trail);
    Target.AddByte(Lead);
    Target.AddByte(Trail);
  end;
end;

function DecodeUtf16(
  const Data: TBytes;
  Start: Integer;
  BigEndian: Boolean;
  const Target: TByteBuilder
): Boolean;
begin
  if (Length(Data) - Start) mod 2 <> 0 then
    Exit(False);
  var High := 0;
  var I := Start;
  while I < Length(Data) do
  begin
    var Code := BE16(Data, I);
    if not BigEndian then
      Code := (Code and $FF) shl 8 or Code shr 8;
    Inc(I, 2);
    if High <> 0 then
    begin
      if (Code < $DC00) or (Code > $DFFF) then
        Exit(False);
      AddUtf8(Target, $10000 + (High - $D800) shl 10 + Code - $DC00);
      High := 0;
    end
    else if (Code >= $D800) and (Code < $DC00) then
      High := Code
    else if (Code >= $DC00) and (Code < $E000) then
      Exit(False)
    else
      AddUtf8(Target, Code);
  end;
  Result := High = 0;
end;

function DecodeUtf32(
  const Data: TBytes;
  Start: Integer;
  BigEndian: Boolean;
  const Target: TByteBuilder
): Boolean;
begin
  if (Length(Data) - Start) mod 4 <> 0 then
    Exit(False);
  var I := Start;
  while I < Length(Data) do
  begin
    var Code := BE32(Data, I);
    if not BigEndian then
      Code := Int64(Data[I + 3]) shl 24 or Int64(Data[I + 2]) shl 16 or
          Int64(Data[I + 1]) shl 8 or Data[I];
    if (Code > $10FFFF) or (Code >= $D800) and (Code < $E000) then
      Exit(False);
    AddUtf8(Target, Integer(Code));
    Inc(I, 4);
  end;
  Result := True;
end;

function DecodeText(const Data: TBytes; Charset: TCharset; out Text: TBytes): Boolean;
begin
  Text := [];
  Result := False;
  var Target := TByteBuilder.Create;
  case Charset of
    TCharset.Utf8:
    begin
      Text := Data;
      Exit(IsUtf8(Data));
    end;
    TCharset.Utf16, TCharset.Utf16LEBom, TCharset.Utf16BEBom:
    begin
      var Bom := BomOf(Data, False);
      var Start := 2;
      if Bom = TCharset.Unknown then
        Start := 0;
      Result := DecodeUtf16(
        Data,
        Start,
        (Bom = TCharset.Utf16BE) or (Start = 0) and (Charset = TCharset.Utf16BEBom),
        Target
      );
    end;
    TCharset.Utf16LE: Result := DecodeUtf16(Data, 0, False, Target);
    TCharset.Utf16BE: Result := DecodeUtf16(Data, 0, True, Target);
    TCharset.Utf32:
    begin
      var Bom := BomOf(Data, True);
      var Start := 4;
      if Bom = TCharset.Unknown then
        Start := 0;
      Result := DecodeUtf32(Data, Start, Bom = TCharset.Utf32BE, Target);
    end;
    TCharset.Utf32LE: Result := DecodeUtf32(Data, 0, False, Target);
    TCharset.Utf32BE: Result := DecodeUtf32(Data, 0, True, Target);
    TCharset.Latin1:
    begin
      for var B in Data do
        AddUtf8(Target, B);
      Result := True;
    end;
    TCharset.Ascii:
    begin
      for var B in Data do
        if B > 127 then
          Exit;
      Text := Data;
      Exit(True);
    end;
    TCharset.ShiftJis, TCharset.Windows31J, TCharset.EucJp:
      Result := DecodeJapanese(Data, Charset, Target);
  end;
  if Result then
    Text := Target.ToBytes;
end;

function EncodeText(const Text: TBytes; Charset: TCharset; out Data: TBytes): Boolean;
begin
  Data := [];
  if (Charset = TCharset.Unknown) or not IsUtf8(Text) then
    Exit(False);
  if Charset = TCharset.Utf8 then
  begin
    Data := Text;
    Exit(True);
  end;
  var Target := TByteBuilder.Create;
  var BigEndian := (Charset in [TCharset.Utf16BE, TCharset.Utf16BEBom, TCharset.Utf32BE]) or
      // The library that git uses there writes the names without an order so
      (Charset in [TCharset.Utf16, TCharset.Utf32]) and (IsWindows or IsMacOS);
  var IsWide := Charset in [TCharset.Utf32, TCharset.Utf32LE, TCharset.Utf32BE];
  var Add16: TProc<Integer> :=
      procedure(Code: Integer)
      begin
        if BigEndian then
          Target.AddBE16(Code)
        else
        begin
          Target.AddByte(Code and $FF);
          Target.AddByte(Code shr 8);
        end;
      end;
  var Add: TProc<Integer> :=
      procedure(Code: Integer)
      begin
        if IsWide then
        begin
          if BigEndian then
            Target.AddBE32(Code)
          else
          begin
            Add16(Code and $FFFF);
            Add16(Code shr 16);
          end;
        end
        else if Code < $10000 then
          Add16(Code)
        else
        begin
          Add16($D800 + (Code - $10000) shr 10);
          Add16($DC00 + (Code - $10000) and $3FF);
        end;
      end;
  if Charset in [TCharset.Utf16, TCharset.Utf16LEBom, TCharset.Utf16BEBom, TCharset.Utf32] then
    Add($FEFF);
  var I := 0;
  while I < Length(Text) do
  begin
    var Code := Integer(Text[I]);
    var More := 0;
    if Code >= $F0 then
    begin
      Code := Code and 7;
      More := 3;
    end
    else if Code >= $E0 then
    begin
      Code := Code and 15;
      More := 2;
    end
    else if Code >= $C0 then
    begin
      Code := Code and 31;
      More := 1;
    end;
    Inc(I);
    for var K := 1 to More do
    begin
      Code := Code shl 6 or Text[I] and $3F;
      Inc(I);
    end;
    if Charset in [TCharset.ShiftJis, TCharset.Windows31J, TCharset.EucJp] then
    begin
      if not EncodeJapanese(Code, Charset, Target) then
        Exit(False);
    end
    else if Charset in [TCharset.Latin1, TCharset.Ascii] then
    begin
      if (Code > 255) or (Charset = TCharset.Ascii) and (Code > 127) then
        Exit(False);
      Target.AddByte(Code);
    end
    else
      Add(Code);
  end;
  Data := Target.ToBytes;
  Result := True;
end;

finalization
  Places[False].Free;
  Places[True].Free;
end.
