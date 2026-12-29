unit Pit.Input;

// The standard input of commands that read lists or whole files from it.

interface

uses
  System.SysUtils;

function ReadInput: TBytes;
// The lines without their line breaks
function InputLines: TArray<string>;
// The paths of a text, one to a line, where they can be in quotes, or before zero bytes
function SplitItems(const Text: string; WithZeros: Boolean): TArray<string>;
// The same for the input
function InputItems(WithZeros: Boolean): TArray<string>;
// The next line, or False at the end. Reads no more than it needs when the input is a pipe that
// another program writes to while it waits for answers
function ReadInputLine(out Line: string): Boolean;
// As ReadInputLine, or up to the next zero byte
function ReadInputItem(WithZeros: Boolean; out Item: string): Boolean;

implementation

uses
  Pit.Base,
  Puy.Console,
  System.Classes;

var
  // Read, but not given out yet
  Rest: TBytes;
  At: Integer;

function FillRest: Boolean;
begin
  var Buffer: TBytes;
  SetLength(Buffer, 65536);
  var Count := TConsole.Input.Read(Buffer, Length(Buffer));
  if Count <= 0 then
    Exit(False);
  Rest := Copy(Rest, At, Length(Rest)) + Copy(Buffer, 0, Count);
  At := 0;
  Result := True;
end;

function ReadInput: TBytes;
begin
  var Data := TMemoryStream.Create;
  var Buffer: TBytes := Copy(Rest, At, Length(Rest));
  Rest := [];
  At := 0;
  if Length(Buffer) > 0 then
    Data.WriteBuffer(Buffer, Length(Buffer));
  SetLength(Buffer, 65536);
  while True do
  begin
    var Count := TConsole.Input.Read(Buffer, Length(Buffer));
    if Count <= 0 then
      Break;
    Data.WriteBuffer(Buffer, Count);
  end;
  Result := Data.ToBytes;
end;

// The parts before Stop, which can be missing after the last one
function SplitText(const Text, Stop: string): TArray<string>;
begin
  if Text = '' then
    Exit([]);
  Result := Text.Split([Stop]);
  if Text.EndsWith(Stop) then
    SetLength(Result, Length(Result) - 1);
end;

function InputLines: TArray<string>;
begin
  Result := SplitText(TextOf(ReadInput), NewLine);
end;

function InputItems(WithZeros: Boolean): TArray<string>;
begin
  Result := SplitItems(TextOf(ReadInput), WithZeros);
end;

function SplitItems(const Text: string; WithZeros: Boolean): TArray<string>;
begin
  if WithZeros then
    Exit(SplitText(Text, #0));
  Result := SplitText(Text, NewLine);
  for var I := 0 to High(Result) do
  begin
    if Result[I].EndsWith(#13) then
      Result[I] := Copy(Result[I], 1, Length(Result[I]) - 1);
    var Value: string;
    var Rest := Result[I];
    if TakeQuoted(Rest, Value) and (Rest = '') then
      Result[I] := Value;
  end;
end;

function ReadInputLine(out Line: string): Boolean;
begin
  Result := ReadInputItem(False, Line);
end;

function ReadInputItem(WithZeros: Boolean; out Item: string): Boolean;
begin
  Item := '';
  var StopByte := 10;
  if WithZeros then
    StopByte := 0;
  while True do
  begin
    var Stop := IndexOfByte(Rest, StopByte, At);
    if Stop >= 0 then
    begin
      Item := TextOf(Rest, At, Stop - At);
      At := Stop + 1;
      Exit(True);
    end;
    if not FillRest then
    begin
      Result := At < Length(Rest);
      if Result then
        Item := TextOf(Rest, At, Length(Rest) - At);
      At := Length(Rest);
      Exit;
    end;
  end;
  Result := False;
end;

end.
