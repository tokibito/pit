unit Pit.Trailers;

// The `Key: value` lines at the end of a message (git-interpret-trailers), and `%(trailers)`.

interface

type
  TTrailer = record
    // Empty for a line that is no trailer
    Key: string;
    // With the line breaks of a folded value
    Value: string;
    // As it is in the message
    Text: string;
  end;

function TrailersOf(const Message: string): TArray<TTrailer>;

// What `%(trailers:OPTIONS)` stands for. False when the options are not known
function ExpandTrailers(const Message, Options: string; out Text: string): Boolean;

implementation

uses
  Pit.Base,
  Pit.Config,
  System.SysUtils;

function KeyEnd(const Line: string): Integer;
begin
  Result := 0;
  for var I := 1 to Length(Line) do
  begin
    var C := Line[I];
    if C = ':' then
      Exit(I);
    if CharInSet(C, ['a'..'z', 'A'..'Z', '0'..'9', '-']) and
        ((I = 1) or (Line[I - 1] <> ' ')) then
      Continue;
    if (C = ' ') and (I > 1) then
      Continue;
    Exit(0);
  end;
end;

function TrailersOf(const Message: string): TArray<TTrailer>;
begin
  Result := [];
  var Lines := Message.TrimRight.Split([NewLine]);
  // The last paragraph, which is not the first one
  var Start := High(Lines);
  while (Start >= 0) and (Lines[Start].Trim <> '') do
    Dec(Start);
  var HasTitle := False;
  for var I := 0 to Start do
    HasTitle := HasTitle or (Lines[I].Trim <> '');
  if not HasTitle then
    Exit;
  var Known := 0;
  var Others := 0;
  var IsMade := False;
  for var I := Start + 1 to High(Lines) do
  begin
    var Line := Lines[I];
    if Line.StartsWith('#') then
      Continue;
    if (Line.StartsWith(' ') or Line.StartsWith(#9)) and (Length(Result) > 0) then
    begin
      Result[High(Result)].Value := Result[High(Result)].Value + NewLine + Line;
      Result[High(Result)].Text := Result[High(Result)].Text + NewLine + Line;
      Continue;
    end;
    var Item := Default(TTrailer);
    Item.Text := Line;
    var Stop := KeyEnd(Line);
    if Stop > 1 then
    begin
      Item.Key := Copy(Line, 1, Stop - 1).Trim;
      Item.Value := Copy(Line, Stop + 1, Length(Line)).Trim;
      Inc(Known);
    end
    else
      Inc(Others);
    if Line.StartsWith('Signed-off-by: ') or Line.StartsWith('(cherry picked from commit ') then
    begin
      IsMade := True;
      if Item.Key = '' then
      begin
        Dec(Others);
        Inc(Known);
      end;
    end;
    Result := Result + [Item];
  end;
  if (Others > 0) and not (IsMade and (Known * 3 >= Others)) or (Known = 0) then
    Result := [];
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

function Unfold(const Text: string): string;
begin
  Result := '';
  for var Line in Text.Split([NewLine]) do
  begin
    if Result <> '' then
      Result := Result + ' ';
    Result := Result + Line.Trim;
  end;
end;

function ExpandTrailers(const Message, Options: string; out Text: string): Boolean;
begin
  Text := '';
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
  Result := True;
  var IsFirst := True;
  for var Item in TrailersOf(Message) do
  begin
    if (Item.Key = '') and Only then
      Continue;
    if Length(Keys) > 0 then
    begin
      var IsWanted := False;
      for var Key in Keys do
        IsWanted := IsWanted or (Key = Item.Key.ToLower);
      if not IsWanted then
        Continue;
    end;
    var Value := Item.Value;
    if Unfolds then
      Value := Unfold(Value);
    var Line := Item.Text;
    if Item.Key <> '' then
      if KeyOnly and ValueOnly then
        Line := ''
      else if KeyOnly then
        Line := Item.Key
      else if ValueOnly then
        Line := Value
      else
        Line := Item.Key + Between + Value;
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
