unit Pit.Trailers;

// The lines `Name: value` at the end of messages (git-interpret-trailers).

interface

type
  TTrailer = record
    Name: string;
    Value: string;
    // With the line breaks it has in the message
    Folded: string;
  end;

// The lines of the last part when they are trailers, others among them included
function TrailerLines(const Message: string): TArray<string>;

// The trailers of a message, or none when its last part has other text
function TrailersOf(const Message: string): TArray<TTrailer>;
// The message with the trailer at its end, unless it is the last one already
function AddTrailer(const Message, Line: string): string;

implementation

uses
  Pit.Base,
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

function TrailerLines(const Message: string): TArray<string>;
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
  Result := Copy(Lines, Start + 1, Length(Lines));
  var Count := 0;
  var Others := 0;
  var IsMade := False;
  var InTrailer := False;
  for var Line in Result do
  begin
    if Line.StartsWith('Signed-off-by: ') or Line.StartsWith('(cherry picked from commit ') then
    begin
      IsMade := True;
      Inc(Count);
      InTrailer := False;
    end
    else if NameLength(Line) > 0 then
    begin
      Inc(Count);
      InTrailer := True;
    end
    else if not IsFold(Line) or not InTrailer then
    begin
      Inc(Others);
      InTrailer := False;
    end;
  end;
  // Among lines that git has made, up to three quarters can be other ones
  if (Count = 0) or (Others > 0) and not (IsMade and (Count * 3 >= Others)) then
    Result := [];
end;

function TrailersOf(const Message: string): TArray<TTrailer>;
begin
  Result := [];
  var InTrailer := False;
  for var Line in TrailerLines(Message) do
  begin
    var Size := NameLength(Line);
    if Size > 0 then
    begin
      var Item := Default(TTrailer);
      Item.Name := Copy(Line, 1, Size);
      Item.Value := Line.Substring(Line.IndexOf(':') + 1).Trim;
      Item.Folded := Item.Value;
      Result := Result + [Item];
      InTrailer := True;
    end
    else if IsFold(Line) and InTrailer then
    begin
      Result[High(Result)].Value := Result[High(Result)].Value + ' ' + Line.Trim;
      Result[High(Result)].Folded := Result[High(Result)].Folded + NewLine + Line.TrimRight;
    end
    else
      InTrailer := False;
  end;
end;

function AddTrailer(const Message, Line: string): string;
begin
  var Lines := TrailerLines(Message);
  if (Length(Lines) > 0) and (Lines[High(Lines)] = Line) then
    Exit(Message);
  Result := Message.TrimRight([#10]);
  if Result = '' then
    Exit(NewLine + Line + NewLine);
  Result := Result + NewLine;
  if Length(Lines) = 0 then
    Result := Result + NewLine;
  Result := Result + Line + NewLine;
end;

end.
