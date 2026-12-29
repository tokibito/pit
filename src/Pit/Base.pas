unit Pit.Base;

// The helpers every other unit uses: errors, bytes, text and a reference counted list.

interface

uses
  System.Classes,
  System.SysUtils;

type
  // An error that ends the command. The message is written as `fatal: MESSAGE` (exit code 128) or
  // `error: MESSAGE` (exit code 1) as git does.
  EPit = class(Exception)
  public
    ExitCode: Integer;
    Prefix: string;
    constructor Create(const Message: string);
    constructor CreateFmt(const Message: string; const Args: array of const);
    constructor CreateError(const Message: string; AExitCode: Integer = 1);
    // Ends the command without a message of its own
    constructor CreateSilent(AExitCode: Integer);
  end;

  // A growing list that is freed with its last reference, unlike TList<T>
  TVec<T> = class(TRefObject)
  private
    FItems: TArray<T>;
    FCount: Integer;
    function GetItem(Index: Integer): T;
    procedure SetItem(Index: Integer; const Value: T);
  public
    procedure Add(const Value: T);
    procedure AddRange(const Values: TArray<T>);
    procedure Clear;
    procedure Truncate(NewCount: Integer);
    function Last: T;
    function Pop: T;
    function ToArray: TArray<T>;
    property Count: Integer read FCount;
    property Items[Index: Integer]: T read GetItem write SetItem; default;
  end;

  // Builds a byte array. A class, so that it can be handed on to the routines that write to it.
  TByteBuilder = class(TRefObject)
  private
    FStream: TMemoryStream;
    FSmall: TBytes;
    FUsed: Integer;
    procedure Spill;
    function GetSize: Integer;
  public
    constructor Create;
    procedure AddByte(Value: Integer);
    procedure Add(const Bytes: TBytes); overload;
    procedure Add(const Bytes: TBytes; Offset, Count: Integer); overload;
    procedure AddText(const Text: string);
    procedure AddLine(const Text: string);
    procedure AddBE16(Value: Integer);
    procedure AddBE32(const Value: Int64);
    procedure AddBE64(const Value: Int64);
    procedure Clear;
    function ToBytes: TBytes;
    property Size: Integer read GetSize;
  end;

const
  NewLine = #10;

function BytesOf(const Text: string): TBytes;
// Bytes that are not UTF-8 become U+FFFD: only for text that is shown or that is ASCII
function TextOf(const Bytes: TBytes): string; overload;
function TextOf(const Bytes: TBytes; Offset, Count: Integer): string; overload;

function BE16(const B: TBytes; Offset: Integer): Integer;
function BE32(const B: TBytes; Offset: Integer): Int64;
function BE64(const B: TBytes; Offset: Integer): UInt64;

function SameBytes(const A, B: TBytes): Boolean;
// The index of the byte from Offset on, or -1
function IndexOfByte(const B: TBytes; Value: Integer; Offset: Integer): Integer;

// Bytes as text and back without loss: as UTF-8 when all the given bytes are valid, else with one
// character for each byte
function IsUtf8(const Bytes: TBytes): Boolean;
function ToLossless(const Bytes: TBytes; Utf8: Boolean): string;
function FromLossless(const Text: string; Utf8: Boolean): TBytes;

// Text without the last line break, if there is one
function Chomp(const Text: string): string;
function FirstLine(const Text: string): string;
function PadNumber(Value, Digits: Integer): string;
function IsDigits(const Text: string): Boolean;
function OctalToInt(const Text: string): Integer;
function IntToOctal(Value: Integer): string;
function EnvVar(const Name: string): string;
// Whether it has a value
function HasEnvVar(const Name: string): Boolean;
// Whether it is there, even if it is empty
function IsEnvSet(const Name: string): Boolean;
// While they are hidden, GIT_DIR and the like are as if they were not set: for another repository
procedure HideRepoVariables(Hide: Boolean);

// A path as git shows it: in quotes with C escapes when it has special characters
function QuotePath(const Path: string; AlsoSpaces: Boolean = False): string;
// Each line with Indent before it
function IndentText(const Text, Indent: string): string;
// Takes a text in quotes with C escapes from the start of Text. Returns False when it is not one.
function TakeQuoted(var Text: string; out Value: string): Boolean;

var
  // Characters that are not ASCII are escaped too, unless core.quotePath is off
  QuotesAll: Boolean = True;

implementation

uses
  Puy.Bytes,
  Puy.OS,
  System.Generics.Collections;

{ EPit }

constructor EPit.Create(const Message: string);
begin
  inherited Create(Message);
  ExitCode := 128;
  Prefix := 'fatal: ';
end;

constructor EPit.CreateFmt(const Message: string; const Args: array of const);
begin
  inherited Create(Format(Message, Args));
  ExitCode := 128;
  Prefix := 'fatal: ';
end;

constructor EPit.CreateError(const Message: string; AExitCode: Integer);
begin
  inherited Create(Message);
  ExitCode := AExitCode;
  Prefix := 'error: ';
end;

constructor EPit.CreateSilent(AExitCode: Integer);
begin
  inherited Create('');
  ExitCode := AExitCode;
  Prefix := '';
end;

{ TVec }

function TVec<T>.GetItem(Index: Integer): T;
begin
  Assert(Index < FCount);
  Result := FItems[Index];
end;

procedure TVec<T>.SetItem(Index: Integer; const Value: T);
begin
  Assert(Index < FCount);
  FItems[Index] := Value;
end;

procedure TVec<T>.Add(const Value: T);
begin
  if FCount = Length(FItems) then
    SetLength(FItems, FCount * 2 + 8);
  FItems[FCount] := Value;
  Inc(FCount);
end;

procedure TVec<T>.AddRange(const Values: TArray<T>);
begin
  for var Value in Values do
    Add(Value);
end;

procedure TVec<T>.Clear;
begin
  FItems := nil;
  FCount := 0;
end;

procedure TVec<T>.Truncate(NewCount: Integer);
begin
  if NewCount < FCount then
  begin
    SetLength(FItems, NewCount);
    FCount := NewCount;
  end;
end;

function TVec<T>.Last: T;
begin
  Result := GetItem(FCount - 1);
end;

function TVec<T>.Pop: T;
begin
  Result := GetItem(FCount - 1);
  FItems[FCount - 1] := Default(T);
  Dec(FCount);
end;

function TVec<T>.ToArray: TArray<T>;
begin
  Result := Copy(FItems, 0, FCount);
end;

{ TByteBuilder }

const
  SmallSize = 512;

constructor TByteBuilder.Create;
begin
  inherited Create;
  FStream := TMemoryStream.Create;
  SetLength(FSmall, SmallSize);
end;

procedure TByteBuilder.Spill;
begin
  if FUsed > 0 then
    FStream.WriteBuffer(FSmall, 0, FUsed);
  FUsed := 0;
end;

function TByteBuilder.GetSize: Integer;
begin
  Result := Integer(FStream.Size) + FUsed;
end;

procedure TByteBuilder.AddByte(Value: Integer);
begin
  if FUsed = SmallSize then
    Spill;
  FSmall[FUsed] := Value;
  Inc(FUsed);
end;

procedure TByteBuilder.Add(const Bytes: TBytes);
begin
  Add(Bytes, 0, Length(Bytes));
end;

procedure TByteBuilder.Add(const Bytes: TBytes; Offset, Count: Integer);
begin
  if Count <= 0 then
    Exit;
  if FUsed + Count <= SmallSize then
  begin
    // Below about 16 bytes the loop is faster
    if Count < 16 then
      for var I := 0 to Count - 1 do
        FSmall[FUsed + I] := Bytes[Offset + I]
    else
      TArray.Copy<Byte>(Bytes, FSmall, Offset, FUsed, Count);
    Inc(FUsed, Count);
    Exit;
  end;
  Spill;
  FStream.WriteBuffer(Bytes, Offset, Count);
end;

procedure TByteBuilder.AddText(const Text: string);
begin
  if Text <> '' then
    Add(TEncoding.UTF8.GetBytes(Text));
end;

procedure TByteBuilder.AddLine(const Text: string);
begin
  AddText(Text + NewLine);
end;

procedure TByteBuilder.AddBE16(Value: Integer);
begin
  AddByte((Value shr 8) and $FF);
  AddByte(Value and $FF);
end;

procedure TByteBuilder.AddBE32(const Value: Int64);
begin
  AddByte(Integer((Value shr 24) and $FF));
  AddByte(Integer((Value shr 16) and $FF));
  AddByte(Integer((Value shr 8) and $FF));
  AddByte(Integer(Value and $FF));
end;

procedure TByteBuilder.AddBE64(const Value: Int64);
begin
  AddBE32((Value shr 32) and $FFFFFFFF);
  AddBE32(Value and $FFFFFFFF);
end;

procedure TByteBuilder.Clear;
begin
  FStream := TMemoryStream.Create;
  FUsed := 0;
end;

function TByteBuilder.ToBytes: TBytes;
begin
  if FStream.Size = 0 then
    Exit(Copy(FSmall, 0, FUsed));
  Spill;
  Result := FStream.ToBytes;
end;

function BytesOf(const Text: string): TBytes;
begin
  Result := TEncoding.UTF8.GetBytes(Text);
end;

function TextOf(const Bytes: TBytes): string;
begin
  Result := TEncoding.UTF8.GetString(Bytes);
end;

function TextOf(const Bytes: TBytes; Offset, Count: Integer): string;
begin
  if Count = 0 then
    Exit('');
  Result := TEncoding.UTF8.GetString(Bytes, Offset, Count);
end;

function BE16(const B: TBytes; Offset: Integer): Integer;
begin
  Result := Integer(B[Offset]) shl 8 or B[Offset + 1];
end;

function BE32(const B: TBytes; Offset: Integer): Int64;
begin
  Result := Int64(B[Offset]) shl 24 or Int64(B[Offset + 1]) shl 16 or
      Int64(B[Offset + 2]) shl 8 or B[Offset + 3];
end;

function BE64(const B: TBytes; Offset: Integer): UInt64;
begin
  Result := UInt64(B[Offset]) shl 56 or UInt64(B[Offset + 1]) shl 48 or
      UInt64(B[Offset + 2]) shl 40 or UInt64(B[Offset + 3]) shl 32 or
      UInt64(B[Offset + 4]) shl 24 or UInt64(B[Offset + 5]) shl 16 or
      UInt64(B[Offset + 6]) shl 8 or UInt64(B[Offset + 7]);
end;

function SameBytes(const A, B: TBytes): Boolean;
begin
  Result := KeyEquals(A, B);
end;

function IndexOfByte(const B: TBytes; Value: Integer; Offset: Integer): Integer;
begin
  Result := -1;
  if Offset < Length(B) then
    Result := BytesIndexOf(B, Byte(Value), Offset);
end;

function IsUtf8(const Bytes: TBytes): Boolean;
begin
  try
    TEncoding.UTF8Strict.GetCharCount(Bytes);
    Result := True;
  except
    on Exception do
      Result := False;
  end;
end;

function ToLossless(const Bytes: TBytes; Utf8: Boolean): string;
begin
  if Utf8 then
    Exit(TextOf(Bytes));
  SetLength(Result, Length(Bytes));
  for var I := 0 to High(Bytes) do
    Result[I + 1] := Chr(Bytes[I]);
end;

function FromLossless(const Text: string; Utf8: Boolean): TBytes;
begin
  if Utf8 then
    Exit(BytesOf(Text));
  SetLength(Result, Length(Text));
  for var I := 1 to Length(Text) do
    Result[I - 1] := Ord(Text[I]);
end;

function Chomp(const Text: string): string;
begin
  if Text.EndsWith(NewLine) then
    Result := Copy(Text, 1, Length(Text) - 1)
  else
    Result := Text;
end;

function FirstLine(const Text: string): string;
begin
  var At := Pos(NewLine, Text);
  if At = 0 then
    Result := Text
  else
    Result := Copy(Text, 1, At - 1);
end;

var
  TwoDigits: TArray<string>;

function PadNumber(Value, Digits: Integer): string;
begin
  // Mostly a part of a time
  if (Digits = 2) and (Value >= 0) and (Value < 100) then
  begin
    if TwoDigits = nil then
      for var I := 0 to 99 do
        TwoDigits := TwoDigits + [I.ToString.PadLeft(2, '0')];
    Exit(TwoDigits[Value]);
  end;
  Result := Value.ToString.PadLeft(Digits, '0');
end;

function IsDigits(const Text: string): Boolean;
begin
  Result := Text <> '';
  for var C in Text do
    if (C < '0') or (C > '9') then
      Exit(False);
end;

function OctalToInt(const Text: string): Integer;
begin
  Result := 0;
  for var C in Text do
  begin
    if (C < '0') or (C > '7') then
      raise EPit.CreateFmt('invalid mode ''%s''', [Text]);
    Result := Result * 8 + Ord(C) - Ord('0');
  end;
end;

function IntToOctal(Value: Integer): string;
begin
  // The modes of files, of which there are many
  case Value of
    $81A4: Exit('100644');
    $81ED: Exit('100755');
    $4000: Exit('40000');
  end;
  Result := '';
  repeat
    Result := Chr(Ord('0') + Value and 7) + Result;
    Value := Value shr 3;
  until Value = 0;
end;

const
  RepoVariables: array[0..11] of string = (
    'GIT_DIR',
    'GIT_WORK_TREE',
    'GIT_COMMON_DIR',
    'GIT_INDEX_FILE',
    'GIT_PREFIX',
    'GIT_OBJECT_DIRECTORY',
    'GIT_ALTERNATE_OBJECT_DIRECTORIES',
    'GIT_NO_REPLACE_OBJECTS',
    'GIT_REPLACE_REF_BASE',
    'GIT_SHALLOW_FILE',
    'GIT_GRAFT_FILE',
    'GIT_NAMESPACE'
  );

var
  AreHidden: Boolean = False;

procedure HideRepoVariables(Hide: Boolean);
begin
  AreHidden := Hide;
end;

function EnvVar(const Name: string): string;
begin
  if AreHidden then
    for var Item in RepoVariables do
      if Item = Name then
        Exit('');
  Result := GetEnvironmentVariable(Name);
end;

function HasEnvVar(const Name: string): Boolean;
begin
  Result := EnvVar(Name) <> '';
end;

function IsEnvSet(const Name: string): Boolean;
begin
  Result := False;
  for var Item in GetEnvironmentVariables do
    Result := Result or (Item.Name = Name);
end;

function QuotePath(const Path: string; AlsoSpaces: Boolean): string;
begin
  var Special := False;
  for var C in Path do
    if (C < ' ') or (C = '"') or (C = '\') or (C = #127) or QuotesAll and (C > #127) or
        (AlsoSpaces and (C = ' ')) then
    begin
      Special := True;
      Break;
    end;
  if not Special then
    Exit(Path);
  Result := '"';
  for var C in Path do
  begin
    if (C > #127) and not QuotesAll then
    begin
      Result := Result + C;
      Continue;
    end;
    for var B in BytesOf(C.ToString) do
      case B of
        7: Result := Result + '\a';
        8: Result := Result + '\b';
        9: Result := Result + '\t';
        10: Result := Result + '\n';
        11: Result := Result + '\v';
        12: Result := Result + '\f';
        13: Result := Result + '\r';
        34: Result := Result + '\"';
        92: Result := Result + '\\';
      else
        if (B < 32) or (B >= 127) then
          Result := Result + '\' + IntToOctal(B).PadLeft(3, '0')
        else
          Result := Result + Chr(B);
      end;
  end;
  Result := Result + '"';
end;

function TakeQuoted(var Text: string; out Value: string): Boolean;
begin
  Value := '';
  if not Text.StartsWith('"') then
    Exit(False);
  var Target := TByteBuilder.Create;
  var I := 2;
  while I <= Length(Text) do
  begin
    var C := Text[I];
    Inc(I);
    if C = '"' then
    begin
      Value := TextOf(Target.ToBytes);
      Text := Copy(Text, I, Length(Text));
      Exit(True);
    end;
    if (C <> '\') or (I > Length(Text)) then
    begin
      Target.AddText(C.ToString);
      Continue;
    end;
    C := Text[I];
    Inc(I);
    case C of
      'a': Target.AddByte(7);
      'b': Target.AddByte(8);
      't': Target.AddByte(9);
      'n': Target.AddByte(10);
      'v': Target.AddByte(11);
      'f': Target.AddByte(12);
      'r': Target.AddByte(13);
      '"', '\': Target.AddByte(Ord(C));
      '0'..'3':
      begin
        if (I + 1 > Length(Text)) or not CharInSet(Text[I], ['0'..'7']) or
            not CharInSet(Text[I + 1], ['0'..'7']) then
          Exit(False);
        Target.AddByte(
          (Ord(C) - 48) * 64 + (Ord(Text[I]) - 48) * 8 + Ord(Text[I + 1]) - 48
        );
        Inc(I, 2);
      end;
    else
      Exit(False);
    end;
  end;
  Result := False;
end;

function IndentText(const Text, Indent: string): string;
begin
  if Text = '' then
    Exit('');
  var Lines := Chomp(Text);
  if Lines.Contains(NewLine) then
    Lines := Lines.Replace(NewLine, NewLine + Indent);
  Result := Indent + Lines + NewLine;
end;

end.
