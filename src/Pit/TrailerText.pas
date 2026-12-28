unit Pit.TrailerText;

// The lines `Name: value` at the end of messages (git-interpret-trailers), and `%(trailers)`.

interface

type
  TTrailer = record
    Name: string;
    // In one line
    Value: string;
    // With the line breaks it has in the message
    Folded: string;
    // The lines as they are in the message
    Text: string;
  end;

// The trailers of a message, or none when its last part has other text
function TrailersOf(const Message: string): TArray<TTrailer>;
// The message with the trailer at its end, unless it is the last one already
function AddTrailer(const Message, Line: string): string;

// What `%(trailers:OPTIONS)` stands for. False when an option is not known, which is in Unknown
function ExpandTrailers(
  const Message, Options: string;
  out Text, Unknown: string
): Boolean;

implementation

uses
  Pit.Base,
  Pit.Config,
  System.SysUtils;

// The length of the name of a trailer, or 0
function NameLength(const Line: string): Integer;
begin
  Result := 0;
  while (Result < Length(Line)) and
      CharInSet(Line[Result + 1], ['A'..'Z', 'a'..'z', '0'..'9', '-']) do
    Inc(Result);
  var Stop := Result;
  while (Stop < Length(Line)) and ((Line[Stop + 1] = ' ') or (Line[Stop + 1] = #9)) do
    Inc(Stop);
  if (Stop >= Length(Line)) or (Line[Stop + 1] <> ':') then
    Result := 0;
end;

function IsFold(const Line: string): Boolean;
begin
  Result := Line.StartsWith(' ') or Line.StartsWith(#9);
end;

// The last part when it has trailers. Other lines among them have no name
function LinesOf(const Message: string): TArray<TTrailer>;
begin
  Result := [];
  var Lines := Message.TrimRight.Split([NewLine]);
  var Start := High(Lines);
  while (Start >= 0) and (Lines[Start].Trim <> '') do
    Dec(Start);
  // The subject is no trailer
  var HasSubject := False;
  for var I := 0 to Start do
    HasSubject := HasSubject or (Lines[I].Trim <> '');
  if not HasSubject then
    Exit;
  var Count := 0;
  var Others := 0;
  var IsMade := False;
  for var Line in Copy(Lines, Start + 1, Length(Lines)) do
  begin
    if Line.StartsWith('#') then
      Continue;
    if IsFold(Line) and (Length(Result) > 0) then
    begin
      var Last := High(Result);
      Result[Last].Text := Result[Last].Text + NewLine + Line;
      Result[Last].Value := Result[Last].Value + ' ' + Line.Trim;
      Result[Last].Folded := Result[Last].Folded + NewLine + Line.TrimRight;
      Continue;
    end;
    var Item := Default(TTrailer);
    Item.Text := Line;
    var Size := NameLength(Line);
    if Size > 0 then
    begin
      Item.Name := Copy(Line, 1, Size);
      Item.Value := Line.Substring(Line.IndexOf(':') + 1).Trim;
      Item.Folded := Item.Value;
    end;
    if Line.StartsWith('Signed-off-by: ') or Line.StartsWith('(cherry picked from commit ') then
      IsMade := True;
    if (Size > 0) or Line.StartsWith('(cherry picked from commit ') then
      Inc(Count)
    else
      Inc(Others);
    Result := Result + [Item];
  end;
  // Among lines that git has made, up to three quarters can be other ones
  if (Count = 0) or (Others > 0) and not (IsMade and (Count * 3 >= Others)) then
    Result := [];
end;

function TrailersOf(const Message: string): TArray<TTrailer>;
begin
  Result := [];
  for var Item in LinesOf(Message) do
    if Item.Name <> '' then
      Result := Result + [Item];
end;

function AddTrailer(const Message, Line: string): string;
begin
  var Lines := LinesOf(Message);
  if (Length(Lines) > 0) and (Lines[High(Lines)].Text = Line) then
    Exit(Message);
  Result := Message.TrimRight([#10]);
  if Result = '' then
    Exit(NewLine + Line + NewLine);
  Result := Result + NewLine;
  if Length(Lines) = 0 then
    Result := Result + NewLine;
  Result := Result + Line + NewLine;
end;

// `%x2C` and `%n` in the texts of the options
function Unescape(const Text: string): string;
begin
  Result := '';
  var I := 1;
  while I <= Length(Text) do
  begin
    var Code: Integer;
    if (Text[I] = '%') and (I < Length(Text)) and (Text[I + 1] = 'n') then
    begin
      Result := Result + NewLine;
      Inc(I, 2);
    end
    else if (Text[I] = '%') and (Copy(Text, I + 1, 1) = 'x') and
        TryStrToInt('$' + Copy(Text, I + 2, 2), Code) then
    begin
      Result := Result + Chr(Code);
      Inc(I, 4);
    end
    else
    begin
      Result := Result + Text[I];
      Inc(I);
    end;
  end;
end;

function ExpandTrailers(
  const Message, Options: string;
  out Text, Unknown: string
): Boolean;
begin
  Text := '';
  Unknown := '';
  var Keys: TArray<string> := [];
  var Only := False;
  var OnlyGiven := False;
  var Unfolds := False;
  var KeyOnly := False;
  var ValueOnly := False;
  var Separator := '';
  var HasSeparator := False;
  var Between := ': ';
  if Options <> '' then
    for var Item in Options.Split([',']) do
    begin
      if Item = '' then
        Continue;
      Unknown := Item;
      var Name := Item;
      var Value := '';
      var Equal := Item.IndexOf('=');
      if Equal >= 0 then
      begin
        Name := Item.Substring(0, Equal);
        Value := Item.Substring(Equal + 1);
      end;
      var Flag := True;
      if Name = 'key' then
      begin
        if Value.EndsWith(':') then
          Value := Value.Substring(0, Length(Value) - 1);
        Keys := Keys + [Value.ToLower];
        if not OnlyGiven then
          Only := True;
        Continue;
      end;
      if Name = 'separator' then
      begin
        Separator := Unescape(Value);
        HasSeparator := True;
        Continue;
      end;
      if Name = 'key_value_separator' then
      begin
        Between := Unescape(Value);
        Continue;
      end;
      if (Equal >= 0) and not ParseConfigBool(Value, Flag) then
        Exit(False);
      case Name of
        'only':
        begin
          Only := Flag;
          OnlyGiven := True;
        end;
        'unfold': Unfolds := Flag;
        'keyonly': KeyOnly := Flag;
        'valueonly': ValueOnly := Flag;
      else
        Exit(False);
      end;
    end;
  Unknown := '';
  Result := True;
  var IsFirst := True;
  for var Item in LinesOf(Message) do
  begin
    if (Item.Name = '') and Only then
      Continue;
    if Length(Keys) > 0 then
    begin
      var IsWanted := False;
      for var Key in Keys do
        IsWanted := IsWanted or (Key = Item.Name.ToLower);
      if not IsWanted then
        Continue;
    end;
    var Value := Item.Folded;
    if Unfolds then
      Value := Item.Value;
    var Line := Item.Text;
    if Item.Name <> '' then
      if KeyOnly and ValueOnly then
        Line := ''
      else if KeyOnly then
        Line := Item.Name
      else if ValueOnly then
        Line := Value
      else
        Line := Item.Name + Between + Value;
    if HasSeparator then
    begin
      if not IsFirst then
        Text := Text + Separator;
      Text := Text + Line;
    end
    else
      Text := Text + Line + NewLine;
    IsFirst := False;
  end;
end;

end.
