unit Pit.Dates;

// The dates of commits: `seconds zone`.

interface

// Reads the date formats of git (git-commit, "DATE FORMATS") and gives `seconds zone`
function ParseDate(const Text: string): string;
// The seconds since 1970 of a date, or of one like `2 weeks ago` or `yesterday`
function SecondsAgo(const Text: string): Int64;
// The current time, or the one of the environment variable when it is set
// The time of now as it is stored in a commit
function CurrentTime: string;
function DateFrom(const Variable: string): string;
function OffsetMinutes(const Zone: string): Integer;
// The offset of this computer at the time
function LocalZone(const Seconds: Int64): string;
// `Thu Apr 7 22:13:13 2005 +0200`
function FormatDefaultDate(const Seconds: Int64; const Zone: string): string;
// `2005-04-07 22:13:13 +0200`
function FormatIsoDate(const Seconds: Int64; const Zone: string): string;

implementation

uses
  Pit.Base,
  Puy.Time,
  System.DateUtils,
  System.SysUtils;

const
  DayNames: array[0..6] of string = ('Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat');
  MonthNames: array[1..12] of string = (
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec'
  );

var
  // The answer before: mostly the next date is in the same zone
  LastZone: string;
  LastMinutes: Integer;

function OffsetMinutes(const Zone: string): Integer;
begin
  if Zone = LastZone then
    Exit(LastMinutes);
  Result := 0;
  var Value: Integer;
  if (Length(Zone) = 5) and TryStrToInt(Zone.Substring(1), Value) then
  begin
    Result := Value div 100 * 60 + Value mod 100;
    if Zone.StartsWith('-') then
      Result := -Result;
  end;
  LastZone := Zone;
  LastMinutes := Result;
end;

function ZoneText(Minutes: Integer): string;
begin
  var Sign := '+';
  if Minutes < 0 then
    Sign := '-';
  Result := Sign + PadNumber(Abs(Minutes) div 60, 2) + PadNumber(Abs(Minutes) mod 60, 2);
end;

function LocalZone(const Seconds: Int64): string;
begin
  var Offset := TInstant.FromUnixSeconds(Seconds).UtcOffset(TTimeZone.Local);
  Result := ZoneText(Round(Offset.TotalMinutes));
end;

// Days since 1970-01-01 in the Gregorian calendar
function DaysOf(Year, Month, Day: Integer): Int64;
begin
  Result := Round(EncodeDate(Year, Month, Day)) - UnixDateDelta;
end;

function IsZone(const Text: string): Boolean;
begin
  Result := (Length(Text) = 5) and ((Text[1] = '+') or (Text[1] = '-')) and
      IsDigits(Text.Substring(1));
end;

function SecondsAgo(const Text: string): Int64;
const
  Minute = 60;
  Day = 86400;
begin
  var Now := TInstant.Now.ToUnixSeconds;
  var Words := Text.Trim.ToLower.Replace('.', ' ').Replace('_', ' ').Split([' ']);
  if Words[0] = 'now' then
    Exit(Now);
  if Words[0] = 'yesterday' then
    Exit(Now - Day);
  var Count: Int64;
  if (Length(Words) >= 2) and IsDigits(Words[0]) and Int64.TryParse(Words[0], Count) then
  begin
    var Name := Words[1];
    if Name.EndsWith('s') then
      Name := Name.Substring(0, Length(Name) - 1);
    var Factor: Int64 := 0;
    case Name of
      'second': Factor := 1;
      'minute': Factor := Minute;
      'hour': Factor := 60 * Minute;
      'day': Factor := Day;
      'week': Factor := 7 * Day;
      'month': Factor := 30 * Day;
      'year': Factor := 365 * Day;
    end;
    if Factor > 0 then
      Exit(Now - Count * Factor);
  end;
  Result := StrToInt64(ParseDate(Text).Split([' '])[0]);
end;

function ParseDate(const Text: string): string;
begin
  var Source := Text.Trim;
  if Source.StartsWith('@') then
    Source := Source.Substring(1);
  var Words := Source.Split([' ']);
  var Seconds: Int64;
  if (Length(Words) >= 1) and IsDigits(Words[0]) and (Length(Words[0]) > 4) and
      Int64.TryParse(Words[0], Seconds) then
  begin
    if Length(Words) = 1 then
      Exit(Words[0] + ' ' + LocalZone(Seconds));
    if (Length(Words) = 2) and IsZone(Words[1]) then
      Exit(Words[0] + ' ' + Words[1]);
  end;

  var Year := 0;
  var Month := 0;
  var Day := 0;
  var Clock: Int64 := 0;
  var Zone := '';
  for var Item in Source.Replace('T', ' ').Replace(',', ' ').Split([' ']) do
  begin
    var Word := Item;
    if Word = '' then
      Continue;
    if Word = 'Z' then
    begin
      Zone := '+0000';
      Continue;
    end;
    if Word.Contains(':') then
    begin
      if Word.EndsWith('Z') then
      begin
        Zone := '+0000';
        Word := Word.Substring(0, Length(Word) - 1);
      end;
      var Sign := Word.LastIndexOfAny(['+', '-']);
      if Sign > 0 then
      begin
        Zone := Word.Substring(Sign).Replace(':', '');
        if Length(Zone) = 3 then
          Zone := Zone + '00';
        Word := Word.Substring(0, Sign);
      end;
      var Parts := Word.Split([':', '.']);
      var Factor := 3600;
      for var I := 0 to 2 do
      begin
        if (I <= High(Parts)) and IsDigits(Parts[I]) then
          Inc(Clock, StrToInt(Parts[I]) * Factor);
        Factor := Factor div 60;
      end;
      Continue;
    end;
    if IsZone(Word) then
    begin
      Zone := Word;
      Continue;
    end;
    var Parts := Word.Split(['-', '/', '.']);
    if (Length(Parts) = 3) and IsDigits(Parts[0]) and IsDigits(Parts[1]) and IsDigits(Parts[2]) then
    begin
      Year := StrToInt(Parts[0]);
      Month := StrToInt(Parts[1]);
      Day := StrToInt(Parts[2]);
      Continue;
    end;
    if IsDigits(Word) then
    begin
      if Length(Word) = 4 then
        Year := StrToInt(Word)
      else
        Day := StrToInt(Word);
      Continue;
    end;
    // Not `s`, which upper case T of the ISO format has split
    for var I := 1 to 12 do
      if Word.ToLower.StartsWith(MonthNames[I].ToLower) then
        Month := I;
  end;
  var Date: TDateTime;
  if (Year < 1970) or not TryEncodeDate(Year, Month, Day, Date) then
    raise EPit.CreateFmt('invalid date format: %s', [Text]);
  Seconds := DaysOf(Year, Month, Day) * 86400 + Clock;
  if Zone = '' then
    Zone := LocalZone(Seconds);
  Dec(Seconds, OffsetMinutes(Zone) * 60);
  Result := Seconds.ToString + ' ' + Zone;
end;

function CurrentTime: string;
begin
  var Seconds := TInstant.Now.ToUnixSeconds;
  Result := Seconds.ToString + ' ' + LocalZone(Seconds);
end;

function DateFrom(const Variable: string): string;
begin
  var Text := EnvVar(Variable);
  if Text <> '' then
    Exit(ParseDate(Text));
  Result := CurrentTime;
end;

procedure Split(const Seconds: Int64; const Zone: string; out Date: TDateTime; out Clock: string);
begin
  var Local := Seconds + OffsetMinutes(Zone) * 60;
  var Days := Local div 86400;
  var Rest := Integer(Local mod 86400);
  if Rest < 0 then
  begin
    Inc(Rest, 86400);
    Dec(Days);
  end;
  Date := UnixDateDelta + Days;
  Clock := PadNumber(Rest div 3600, 2) + ':' + PadNumber(Rest div 60 mod 60, 2) + ':' +
      PadNumber(Rest mod 60, 2);
end;

function FormatDefaultDate(const Seconds: Int64; const Zone: string): string;
begin
  var Date: TDateTime;
  var Clock: string;
  Split(Seconds, Zone, Date, Clock);
  // 1970-01-01 was a Thursday
  var WeekDay := Integer(((Round(Date) - UnixDateDelta) mod 7 + 11) mod 7);
  Result := DayNames[WeekDay] + ' ' + MonthNames[Date.Month] + ' ' + Integer(Date.Day).ToString +
      ' ' + Clock + ' ' + Integer(Date.Year).ToString + ' ' + Zone;
end;

function FormatIsoDate(const Seconds: Int64; const Zone: string): string;
begin
  var Date: TDateTime;
  var Clock: string;
  Split(Seconds, Zone, Date, Clock);
  Result := PadNumber(Date.Year, 4) + '-' + PadNumber(Date.Month, 2) + '-' +
      PadNumber(Date.Day, 2) + ' ' + Clock + ' ' + Zone;
end;

end.
