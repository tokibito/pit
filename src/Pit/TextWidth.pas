unit Pit.TextWidth;

// How many columns text takes on a terminal, and breaking it into lines.

interface

function CharWidth(C: Char): Integer;
// COLUMNS, or the width of the terminal, or 80
function TerminalColumns: Integer;
// Without escape sequences for colors
function DisplayWidth(const Text: string): Integer;
// The longest start of the text that fits in Columns
function TakeColumns(const Text: string; Columns: Integer): string;
// The longest end of the text that fits in Columns
function TakeLastColumns(const Text: string; Columns: Integer): string;
// Breaks lines at spaces so that they fit in Width, and indents the first and the other lines of
// each paragraph. Width 0 or less only indents.
function WrapText(const Text: string; Width, FirstIndent, Indent: Integer): string;

implementation

uses
  Pit.Base,
  Puy.Console,
  System.SysUtils;

function TerminalColumns: Integer;
begin
  if TryStrToInt(EnvVar('COLUMNS'), Result) and (Result > 0) then
    Exit;
  Result := 80;
  if TConsole.IsTerminal(TStandardStream.Output) then
    try
      if TConsole.Size.Columns > 0 then
        Result := TConsole.Size.Columns;
    except
      // A terminal that does not know its size
      on Exception do
      begin
      end;
    end;
end;

function CharWidth(C: Char): Integer;
begin
  var Code := Ord(C);
  if (Code = 0) or (Code < 32) or (Code >= $7F) and (Code < $A0) then
    Exit(0);
  if Code < $300 then
    Exit(1);
  // Marks that combine with the character before
  if (Code <= $36F) or (Code >= $483) and (Code <= $489) or (Code >= $591) and (Code <= $5BD) or
      (Code >= $610) and (Code <= $61A) or (Code >= $64B) and (Code <= $65F) or
      (Code >= $E31) and (Code <= $E3A) and (Code <> $E32) and (Code <> $E33) or
      (Code >= $1AB0) and (Code <= $1AFF) or (Code >= $1DC0) and (Code <= $1DFF) or
      (Code >= $200B) and (Code <= $200F) or (Code >= $20D0) and (Code <= $20FF) or
      (Code >= $302A) and (Code <= $302D) or (Code = $3099) or (Code = $309A) or
      (Code >= $FE00) and (Code <= $FE0F) or (Code >= $FE20) and (Code <= $FE2F) or
      (Code = $FEFF) then
    Exit(0);
  // East Asian wide characters
  if (Code >= $1100) and (Code <= $115F) or (Code = $2329) or (Code = $232A) or
      (Code >= $2E80) and (Code <= $A4CF) and (Code <> $303F) or
      (Code >= $A960) and (Code <= $A97F) or (Code >= $AC00) and (Code <= $D7A3) or
      (Code >= $F900) and (Code <= $FAFF) or (Code >= $FE30) and (Code <= $FE6F) or
      (Code >= $FF00) and (Code <= $FF60) or (Code >= $FFE0) and (Code <= $FFE6) or
      (Code >= $1F300) and (Code <= $1F64F) or (Code >= $1F900) and (Code <= $1F9FF) or
      (Code >= $20000) and (Code <= $3FFFD) then
    Exit(2);
  Result := 1;
end;

// The number of characters of an escape sequence at the place, or 0
function EscapeAt(const Text: string; At: Integer): Integer;
begin
  if (Text[At] <> #27) or (At = Length(Text)) or (Text[At + 1] <> '[') then
    Exit(0);
  var Stop := At + 2;
  while (Stop <= Length(Text)) and CharInSet(Text[Stop], ['0'..'9', ';']) do
    Inc(Stop);
  if (Stop > Length(Text)) or (Text[Stop] <> 'm') then
    Exit(0);
  Result := Stop - At + 1;
end;

function DisplayWidth(const Text: string): Integer;
begin
  Result := 0;
  var I := 1;
  while I <= Length(Text) do
  begin
    var Skip := EscapeAt(Text, I);
    if Skip > 0 then
    begin
      Inc(I, Skip);
      Continue;
    end;
    Inc(Result, CharWidth(Text[I]));
    Inc(I);
  end;
end;

function TakeColumns(const Text: string; Columns: Integer): string;
begin
  var Used := 0;
  for var I := 1 to Length(Text) do
  begin
    Inc(Used, CharWidth(Text[I]));
    if Used > Columns then
      Exit(Copy(Text, 1, I - 1));
  end;
  Result := Text;
end;

function TakeLastColumns(const Text: string; Columns: Integer): string;
begin
  var Used := 0;
  for var I := Length(Text) downto 1 do
  begin
    Inc(Used, CharWidth(Text[I]));
    if Used > Columns then
      Exit(Copy(Text, I + 1, Length(Text)));
  end;
  Result := Text;
end;

function WrapText(const Text: string; Width, FirstIndent, Indent: Integer): string;
begin
  Result := '';
  if Text = '' then
    Exit;
  var Lines := Text.Split([NewLine]);
  if Width <= 0 then
  begin
    for var I := 0 to High(Lines) do
    begin
      if I > 0 then
        Result := Result + NewLine;
      if Lines[I] = '' then
        Continue;
      if I = 0 then
        Result := Result + StringOfChar(' ', FirstIndent) + Lines[I]
      else
        Result := Result + StringOfChar(' ', Indent) + Lines[I];
    end;
    Exit;
  end;
  // A line break is as good as a space, but an empty line or an indented line starts anew
  var Used := FirstIndent;
  var IsStart := True;
  Result := StringOfChar(' ', FirstIndent);
  for var I := 0 to High(Lines) do
  begin
    var Line := Lines[I];
    if I > 0 then
      if (Line = '') or Line.StartsWith(' ') or (Lines[I - 1] = '') then
      begin
        Result := Result + NewLine;
        if (Line = '') and (I = High(Lines)) then
          Exit;
        if Line <> '' then
          Result := Result + StringOfChar(' ', Indent);
        Used := Indent;
        IsStart := True;
      end;
    for var Word in Line.Split([' ']) do
    begin
      if Word = '' then
      begin
        if IsStart and (Line <> '') then
        begin
          Result := Result + ' ';
          Inc(Used);
        end;
        Continue;
      end;
      var Size := DisplayWidth(Word);
      if not IsStart and (Used + 1 + Size > Width) then
      begin
        Result := Result + NewLine + StringOfChar(' ', Indent);
        Used := Indent;
        IsStart := True;
      end;
      if not IsStart then
      begin
        Result := Result + ' ';
        Inc(Used);
      end;
      Result := Result + Word;
      Inc(Used, Size);
      IsStart := False;
    end;
  end;
end;

end.
