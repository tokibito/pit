unit Pit.LineRange;

// The values of `-L` of blame and log: `START,END`, where both can be numbers or `/REGEX/`, and
// `:FUNCTION`.

interface

uses
  Pit.Base,
  Pit.Diff;

type
  TLineRange = record
    // Lines from 0; Stop is after the last one
    Start, Stop: Integer;
  end;

// After is where the range before has ended, from which on `/REGEX/` looks. Name is for messages.
function ParseLineRange(
  const Text: string;
  const Lines: TTextLines;
  After: Integer;
  const Name: string;
  const Finder: THeadingFinder
): TLineRange;
// Sorts ranges and joins those that touch
function JoinRanges(const Ranges: TArray<TLineRange>): TArray<TLineRange>;

implementation

uses
  Pit.Regex,
  System.Generics.Collections,
  System.Generics.Defaults,
  System.SysUtils;

function FindLine(const Pattern, Name: string; const Lines: TTextLines; From: Integer): Integer;
begin
  var Expression := TPattern.Create(Pattern, TPatternKind.Basic);
  for var I := From to Lines.Count - 1 do
    if Expression.Matches(Chomp(Lines.LineText(I))) then
      Exit(I);
  raise EPit.CreateFmt('-L parameter ''%s'' starting at line %d: No match', [Pattern, From + 1]);
end;

// Takes `/REGEX/` or a number off the start of the text
function TakePlace(var Text: string; out Pattern: string; out Number: Integer): Boolean;
begin
  Pattern := '';
  Number := 0;
  if Text.StartsWith('/') then
  begin
    var I := 2;
    while (I <= Length(Text)) and (Text[I] <> '/') do
    begin
      if Text[I] = '\' then
        Inc(I);
      Inc(I);
    end;
    if I > Length(Text) then
      raise EPit.CreateFmt('malformed -L argument ''%s''', [Text]);
    Pattern := Copy(Text, 2, I - 2);
    Text := Copy(Text, I + 1, Length(Text));
    Exit(True);
  end;
  var Size := 0;
  while (Size < Length(Text)) and CharInSet(Text[Size + 1], ['0'..'9']) do
    Inc(Size);
  Result := (Size > 0) and TryStrToInt(Copy(Text, 1, Size), Number);
  if Result then
    Text := Copy(Text, Size + 1, Length(Text));
end;

function ParseLineRange(
  const Text: string;
  const Lines: TTextLines;
  After: Integer;
  const Name: string;
  const Finder: THeadingFinder
): TLineRange;
begin
  Result := Default(TLineRange);
  var Rest := Text;
  var FromStart := Rest.StartsWith('^');
  if FromStart then
  begin
    Rest := Rest.Substring(1);
    After := 0;
  end;
  if Rest.StartsWith(':') then
  begin
    // From the heading that matches to the next one
    var Pattern := TPattern.Create(Rest.Substring(1), TPatternKind.Basic);
    var At := After;
    while (At < Lines.Count) and
        not (IsHeading(Lines, At, Finder) and Pattern.Matches(Chomp(Lines.LineText(At)))) do
      Inc(At);
    if At >= Lines.Count then
      raise EPit.CreateFmt(
        '-L parameter ''%s'' starting at line %d: no match',
        [Rest.Substring(1), After + 1]
      );
    Result.Start := At;
    Inc(At);
    while (At < Lines.Count) and not IsHeading(Lines, At, Finder) do
      Inc(At);
    Result.Stop := At;
    Exit;
  end;
  var Pattern: string;
  var Number: Integer;
  var First := 1;
  if not Rest.StartsWith(',') then
  begin
    if not TakePlace(Rest, Pattern, Number) then
      raise EPit.CreateFmt('malformed -L argument ''%s''', [Text]);
    if Pattern <> '' then
      First := FindLine(Pattern, Name, Lines, After) + 1
    else
      First := Number;
    if First = 0 then
      raise EPit.CreateFmt('-L invalid line number: %d', [First]);
  end;
  var Last := Lines.Count;
  if Rest.StartsWith(',') and (Rest <> ',') then
  begin
    Rest := Rest.Substring(1);
    var Sign := Rest[1];
    if (Sign = '+') or (Sign = '-') then
    begin
      Rest := Rest.Substring(1);
      if not TakePlace(Rest, Pattern, Number) or (Pattern <> '') then
        raise EPit.CreateFmt('malformed -L argument ''%s''', [Text]);
      if Number = 0 then
        raise EPit.Create('-L invalid empty range');
      if Sign = '+' then
        Last := First + Number - 1
      else
      begin
        Last := First;
        First := First - Number + 1;
        if First < 1 then
          First := 1;
      end;
    end
    else
    begin
      if not TakePlace(Rest, Pattern, Number) then
        raise EPit.CreateFmt('malformed -L argument ''%s''', [Text]);
      if Pattern <> '' then
        Last := FindLine(Pattern, Name, Lines, First) + 1
      else
        Last := Number;
    end;
    if Rest <> '' then
      raise EPit.CreateFmt('malformed -L argument ''%s''', [Text]);
  end
  else if (Rest <> '') and (Rest <> ',') then
    raise EPit.CreateFmt('malformed -L argument ''%s''', [Text]);
  if (Last < First) and not Text.EndsWith(',') and Text.Contains(',') then
  begin
    var Turn := First;
    First := Last;
    Last := Turn;
  end;
  if (First > Lines.Count) or (First < 1) then
    if Lines.Count = 1 then
      raise EPit.CreateFmt('file %s has only 1 line', [Name])
    else
      raise EPit.CreateFmt('file %s has only %d lines', [Name, Lines.Count]);
  if Last > Lines.Count then
    Last := Lines.Count;
  Result.Start := First - 1;
  Result.Stop := Last;
end;

function JoinRanges(const Ranges: TArray<TLineRange>): TArray<TLineRange>;
begin
  var Sorted := Copy(Ranges);
  TArray.Sort<TLineRange>(
    Sorted,
    TComparer<TLineRange>.Construct(
      function(const X, Y: TLineRange): Integer
      begin
        Result := X.Start - Y.Start;
        if Result = 0 then
          Result := X.Stop - Y.Stop;
      end
    )
  );
  Result := [];
  for var Range in Sorted do
  begin
    if Range.Start >= Range.Stop then
      Continue;
    if (Length(Result) > 0) and (Range.Start <= Result[High(Result)].Stop) then
    begin
      if Range.Stop > Result[High(Result)].Stop then
        Result[High(Result)].Stop := Range.Stop;
    end
    else
      Result := Result + [Range];
  end;
end;

end.
