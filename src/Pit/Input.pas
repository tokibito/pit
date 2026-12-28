unit Pit.Input;

// The standard input of commands that read lists or whole files from it.

interface

uses
  System.SysUtils;

function ReadInput: TBytes;
// The lines without their line breaks
function InputLines: TArray<string>;
// The parts between zero bytes when WithZeros is set, else as InputLines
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

function InputLines: TArray<string>;
begin
  Result := InputItems(False);
end;

function InputItems(WithZeros: Boolean): TArray<string>;
begin
  var Stop := NewLine;
  if WithZeros then
    Stop := #0;
  var Text := TextOf(ReadInput);
  if Text.EndsWith(Stop) then
    Text := Copy(Text, 1, Length(Text) - 1);
  if Text = '' then
    Exit([]);
  Result := Text.Split([Stop]);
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
