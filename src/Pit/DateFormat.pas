unit Pit.DateFormat;

// The formats of `--date` (git-log), and dates in words such as `2 weeks ago`.

interface

uses
  Pit.Base;

type
  TDateStyle = (Default_, Iso, IsoStrict, Rfc, Short, Raw, Unix, Relative, Human, Custom);

  TDateMode = record
    Style: TDateStyle;
    // In the time zone of the user
    Local: Boolean;
    // The text after `format:`
    Template: string;
    // Raises an exception when there is no such format
    class function Parse(const Text: string): TDateMode; static;
    function Show(const Seconds: Int64; const Zone: string): string;
    // Of `Name <email> seconds zone`
    function ShowIdent(const Ident: string): string;
  end;

// `3 weeks ago`
function RelativeDate(const Seconds, Now: Int64): string;
// A date in any of the ways git-log understands for `--since`, as seconds since 1970
function ParseLooseDate(const Text: string): Int64;
function CurrentSeconds: Int64;

implementation

uses
  Pit.Dates,
  Pit.Objects,
  Puy.Console,
  Puy.Time,
  System.DateUtils,
  System.SysUtils;

const
  DayNames: array[0..6] of string = (
    'Sunday',
    'Monday',
    'Tuesday',
    'Wednesday',
    'Thursday',
    'Friday',
    'Saturday'
  );
  ShortDays: array[0..6] of string = ('Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat');
  ShortMonths: array[1..12] of string = (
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
  MonthNames: array[1..12] of string = (
    'January',
    'February',
    'March',
    'April',
    'May',
    'June',
    'July',
    'August',
    'September',
    'October',
    'November',
    'December'
  );

type
  TMoment = record
    Year, Month, Day, Hour, Minute, Second, WeekDay: Integer;
    // Since 1970
    Days: Int64;
    function DayOfYear: Integer;
    function Clock: string;
  end;

function CurrentSeconds: Int64;
begin
  Result := TInstant.Now.ToUnixSeconds;
end;

function LocalMinutes(const Seconds: Int64): Integer;
begin
  Result := Round(TInstant.FromUnixSeconds(Seconds).UtcOffset(TTimeZone.Local).TotalMinutes);
end;

function LocalZone(const Seconds: Int64): string;
begin
  var Minutes := LocalMinutes(Seconds);
  Result := '+';
  if Minutes < 0 then
    Result := '-';
  Result := Result + PadNumber(Abs(Minutes) div 60, 2) + PadNumber(Abs(Minutes) mod 60, 2);
end;

var
  // The answer of MomentOf before: commits next to each other are often of one day
  LastMoment: TMoment;

function MomentOf(const Seconds: Int64; const Zone: string): TMoment;
begin
  Result := Default(TMoment);
  var Local := Seconds + OffsetMinutes(Zone) * 60;
  Result.Days := Local div 86400;
  var Rest := Integer(Local mod 86400);
  if Rest < 0 then
  begin
    Inc(Rest, 86400);
    Dec(Result.Days);
  end;
  // Year 0 is no answer yet
  if (Result.Days = LastMoment.Days) and (LastMoment.Year > 0) then
  begin
    Result.Year := LastMoment.Year;
    Result.Month := LastMoment.Month;
    Result.Day := LastMoment.Day;
  end
  else
  begin
    var Date: TDateTime := UnixDateDelta + Result.Days;
    Result.Year := Date.Year;
    Result.Month := Date.Month;
    Result.Day := Date.Day;
  end;
  Result.Hour := Rest div 3600;
  Result.Minute := Rest div 60 mod 60;
  Result.Second := Rest mod 60;
  // 1970-01-01 was a Thursday
  Result.WeekDay := Integer((Result.Days mod 7 + 11) mod 7);
  LastMoment := Result;
end;

function TMoment.DayOfYear: Integer;
begin
  Result := Integer(Days - (Round(EncodeDate(Year, 1, 1)) - UnixDateDelta));
end;

function TMoment.Clock: string;
begin
  Result := PadNumber(Hour, 2) + ':' + PadNumber(Minute, 2) + ':' + PadNumber(Second, 2);
end;

function CountText(const Count: Int64; const Name: string): string;
begin
  Result := Count.ToString + ' ' + Name;
  if Count <> 1 then
    Result := Result + 's';
end;

function RelativeDate(const Seconds, Now: Int64): string;
begin
  if Seconds > Now then
    Exit('in the future');
  var Passed := Now - Seconds;
  if Passed < 90 then
    Exit(CountText(Passed, 'second') + ' ago');
  Passed := (Passed + 30) div 60;
  if Passed < 90 then
    Exit(CountText(Passed, 'minute') + ' ago');
  Passed := (Passed + 30) div 60;
  if Passed < 36 then
    Exit(CountText(Passed, 'hour') + ' ago');
  Passed := (Passed + 12) div 24;
  if Passed < 14 then
    Exit(CountText(Passed, 'day') + ' ago');
  if Passed < 70 then
    Exit(CountText((Passed + 3) div 7, 'week') + ' ago');
  if Passed < 365 then
    Exit(CountText((Passed + 15) div 30, 'month') + ' ago');
  if Passed >= 5 * 365 then
    Exit(CountText((Passed + 183) div 365, 'year') + ' ago');
  var Months := (Passed * 24 + 365) div 730;
  Result := CountText(Months div 12, 'year');
  if Months mod 12 > 0 then
    Result := Result + ', ' + CountText(Months mod 12, 'month');
  Result := Result + ' ago';
end;

{ TDateMode }

class function TDateMode.Parse(const Text: string): TDateMode;
begin
  Result := Default(TDateMode);
  var Name := Text;
  if Name.StartsWith('auto:') then
  begin
    // Only for a terminal
    if not TConsole.IsTerminal(TStandardStream.Output) and not HasEnvVar('GIT_PAGER_IN_USE') then
      Exit;
    Name := Name.Substring(5);
  end;
  if Name.StartsWith('format:') or Name.StartsWith('format-local:') then
  begin
    Result.Style := TDateStyle.Custom;
    Result.Local := Name.StartsWith('format-local:');
    Result.Template := Name.Substring(Name.IndexOf(':') + 1);
    Exit;
  end;
  if Name = 'local' then
  begin
    Result.Local := True;
    Exit;
  end;
  if Name.EndsWith('-local') then
  begin
    Result.Local := True;
    Name := Name.Substring(0, Length(Name) - 6);
  end;
  case Name of
    'default': Result.Style := TDateStyle.Default_;
    'iso', 'iso8601': Result.Style := TDateStyle.Iso;
    'iso-strict', 'iso8601-strict': Result.Style := TDateStyle.IsoStrict;
    'rfc', 'rfc2822': Result.Style := TDateStyle.Rfc;
    'short': Result.Style := TDateStyle.Short;
    'raw': Result.Style := TDateStyle.Raw;
    'unix': Result.Style := TDateStyle.Unix;
    'relative': Result.Style := TDateStyle.Relative;
    'human': Result.Style := TDateStyle.Human;
  else
    raise EPit.CreateFmt('unknown date format %s', [Text]);
  end;
end;

// Weeks of ISO 8601: the first one has the first Thursday
procedure IsoWeek(const Moment: TMoment; out Year, Week: Integer);
begin
  var Thursday := Moment.Days - (Moment.WeekDay + 6) mod 7 + 3;
  var Middle := MomentOf(Thursday * 86400, '+0000');
  Year := Middle.Year;
  Week := Middle.DayOfYear div 7 + 1;
end;

function StandardText(const Moment: TMoment): string;
begin
  Result := ShortDays[Moment.WeekDay] + ' ' + ShortMonths[Moment.Month] +
      ' ' + Moment.Day.ToString.PadLeft(2) + ' ' + Moment.Clock + ' ' + Moment.Year.ToString;
end;

function FormatCustom(
  const Template: string;
  const Moment: TMoment;
  const Seconds: Int64;
  const Zone: string;
  Local: Boolean
): string;
begin
  Result := '';
  var I := 1;
  while I <= Length(Template) do
  begin
    var C := Template[I];
    Inc(I);
    if (C <> '%') or (I > Length(Template)) then
    begin
      Result := Result + C;
      Continue;
    end;
    C := Template[I];
    Inc(I);
    var Hour := (Moment.Hour + 11) mod 12 + 1;
    var Noon := 'AM';
    if Moment.Hour >= 12 then
      Noon := 'PM';
    var ShortDate := PadNumber(Moment.Month, 2) + '/' + PadNumber(Moment.Day, 2) + '/' +
        PadNumber(Moment.Year mod 100, 2);
    var Year: Integer;
    var Week: Integer;
    IsoWeek(Moment, Year, Week);
    var Part := '';
    case C of
      'a': Part := ShortDays[Moment.WeekDay];
      'A': Part := DayNames[Moment.WeekDay];
      'b', 'h': Part := ShortMonths[Moment.Month];
      'B': Part := MonthNames[Moment.Month];
      'c': Part := StandardText(Moment);
      'C': Part := PadNumber(Moment.Year div 100, 2);
      'd': Part := PadNumber(Moment.Day, 2);
      'D', 'x': Part := ShortDate;
      'e': Part := Moment.Day.ToString.PadLeft(2);
      'F':
        Part := PadNumber(Moment.Year, 4) + '-' + PadNumber(Moment.Month, 2) + '-' +
            PadNumber(Moment.Day, 2);
      'g': Part := PadNumber(Year mod 100, 2);
      'G': Part := Year.ToString;
      'H': Part := PadNumber(Moment.Hour, 2);
      'I': Part := PadNumber(Hour, 2);
      'j': Part := PadNumber(Moment.DayOfYear + 1, 3);
      'k': Part := Moment.Hour.ToString.PadLeft(2);
      'l': Part := Hour.ToString.PadLeft(2);
      'm': Part := PadNumber(Moment.Month, 2);
      'M': Part := PadNumber(Moment.Minute, 2);
      'n': Part := NewLine;
      'p': Part := Noon;
      'P': Part := Noon.ToLower;
      'r': Part := PadNumber(Hour, 2) + Moment.Clock.Substring(2) + ' ' + Noon;
      'R': Part := Moment.Clock.Substring(0, 5);
      's': Part := Seconds.ToString;
      'S': Part := PadNumber(Moment.Second, 2);
      't': Part := #9;
      'T', 'X': Part := Moment.Clock;
      'u': Part := ((Moment.WeekDay + 6) mod 7 + 1).ToString;
      'U': Part := PadNumber((Moment.DayOfYear + 7 - Moment.WeekDay) div 7, 2);
      'V': Part := PadNumber(Week, 2);
      'w': Part := Moment.WeekDay.ToString;
      'W': Part := PadNumber((Moment.DayOfYear + 7 - (Moment.WeekDay + 6) mod 7) div 7, 2);
      'y': Part := PadNumber(Moment.Year mod 100, 2);
      'Y': Part := Moment.Year.ToString;
      'z': Part := Zone;
      'Z':
        // The name of the zone of a commit is not known
        if Local then
          Part := TTimeZone.Local.GetAbbreviation(TInstant.FromUnixSeconds(Seconds).ToLocal);
      '%': Part := '%';
    else
      Part := '%' + C;
    end;
    Result := Result + Part;
  end;
end;

function HumanText(const Moment: TMoment; const Seconds: Int64; const Zone: string): string;
begin
  var Now := CurrentSeconds;
  var NowZone := LocalZone(Now);
  var Today := MomentOf(Now, NowZone);
  var Months := ShortMonths[Moment.Month] + ' ' + Moment.Day.ToString;
  if Moment.Year <> Today.Year then
    Exit(Months + ' ' + Moment.Year.ToString);
  var WeekDay := ShortDays[Moment.WeekDay];
  var Clock := Moment.Clock.Substring(0, 5);
  if Moment.Month = Today.Month then
  begin
    if Moment.Day = Today.Day then
      Exit(RelativeDate(Seconds, Now));
    if (Moment.Day < Today.Day) and (Moment.Day + 5 > Today.Day) then
    begin
      Result := WeekDay + ' ' + Clock;
      if Zone <> NowZone then
        Result := Result + ' ' + Zone;
      Exit;
    end;
  end;
  Result := WeekDay + ' ' + Months + ' ' + Clock;
end;

function TDateMode.Show(const Seconds: Int64; const Zone: string): string;
begin
  var ShownZone := Zone;
  if Local then
    ShownZone := LocalZone(Seconds);
  var Moment := MomentOf(Seconds, ShownZone);
  var Day := '';
  if Style in [TDateStyle.Iso, TDateStyle.IsoStrict, TDateStyle.Short] then
    Day := PadNumber(Moment.Year, 4) + '-' + PadNumber(Moment.Month, 2) + '-' +
        PadNumber(Moment.Day, 2);
  case Style of
    TDateStyle.Iso: Result := Day + ' ' + Moment.Clock + ' ' + ShownZone;
    TDateStyle.IsoStrict:
    begin
      Result := Day + 'T' + Moment.Clock;
      if Length(ShownZone) = 5 then
        Result := Result + ShownZone.Substring(0, 3) + ':' + ShownZone.Substring(3)
      else
        Result := Result + ShownZone;
    end;
    TDateStyle.Rfc:
      Result := ShortDays[Moment.WeekDay] + ', ' + Moment.Day.ToString + ' ' +
          ShortMonths[Moment.Month] + ' ' + Moment.Year.ToString + ' ' + Moment.Clock +
          ' ' +
          ShownZone;
    TDateStyle.Short: Result := Day;
    TDateStyle.Raw: Result := Seconds.ToString + ' ' + ShownZone;
    TDateStyle.Unix: Result := Seconds.ToString;
    TDateStyle.Relative: Result := RelativeDate(Seconds, CurrentSeconds);
    TDateStyle.Human: Result := HumanText(Moment, Seconds, ShownZone);
    TDateStyle.Custom: Result := FormatCustom(Template, Moment, Seconds, ShownZone, Local);
  else
    Result := ShortDays[Moment.WeekDay] + ' ' +
        ShortMonths[Moment.Month] + ' ' + Moment.Day.ToString + ' ' + Moment.Clock +
        ' ' + Moment.Year.ToString;
    if not Local then
      Result := Result + ' ' + ShownZone;
  end;
end;

function TDateMode.ShowIdent(const Ident: string): string;
begin
  var Seconds: Int64;
  var Zone: string;
  SplitTime(Ident, Seconds, Zone);
  Result := Show(Seconds, Zone);
end;

{ Dates in words }

function UnitSeconds(const Name: string): Int64;
begin
  case Name of
    'second', 'sec': Result := 1;
    'minute', 'min': Result := 60;
    'hour': Result := 3600;
    'day': Result := 86400;
    'week': Result := 604800;
  else
    Result := 0;
  end;
end;

function NumberOf(const Word: string): Integer;
const
  Names: array[1..10] of string = (
    'one',
    'two',
    'three',
    'four',
    'five',
    'six',
    'seven',
    'eight',
    'nine',
    'ten'
  );
begin
  if IsDigits(Word) then
    Exit(StrToIntDef(Word, 0));
  if (Word = 'last') or (Word = 'a') or (Word = 'an') then
    Exit(1);
  for var I := 1 to 10 do
    if Names[I] = Word then
      Exit(I);
  Result := -1;
end;

// Words of letters, and of digits with what belongs to them
function SplitWords(const Text: string): TArray<string>;
begin
  Result := [];
  var Word := '';
  for var C in Text.ToLower + ' ' do
  begin
    var IsLetter := (C >= 'a') and (C <= 'z');
    var IsNumber := (C >= '0') and (C <= '9') or (C = ':');
    var Joins := (Word <> '') and
        (IsLetter and CharInSet(Word[1], ['a'..'z']) or
        IsNumber and not CharInSet(Word[1], ['a'..'z']));
    if not Joins and (Word <> '') then
    begin
      Result := Result + [Word];
      Word := '';
    end;
    if IsLetter or IsNumber then
      Word := Word + C;
  end;
end;

function IsMonth(const Word: string): Boolean;
begin
  Result := False;
  if Length(Word) >= 3 then
    for var Name in MonthNames do
      Result := Result or Name.ToLower.StartsWith(Word);
end;

function ParseLooseDate(const Text: string): Int64;
begin
  // The dates that are written in full, also without a time
  try
    var Exact := ParseDate(Text).Split([' '])[0];
    if Text.Contains(':') or Text.Trim.StartsWith('@') or IsDigits(Text.Trim) then
      Exit(Int64.Parse(Exact));
  except
    on Exception do
    begin
      // One in words
    end;
  end;
  var Now := CurrentSeconds;
  var Moment := MomentOf(Now, LocalZone(Now));
  var Clock := Now + LocalMinutes(Now) * 60 - Moment.Days * 86400;
  var Offset: Int64 := 0;
  var Count := -1;
  var Year := Moment.Year;
  var Month := Moment.Month;
  var Day := Moment.Day;
  // A time of the day that is still to come is the one of the day before
  var IsPast := False;
  var HasDay := False;
  var Date: TDateTime;
  // Dates such as 2026-11-30
  for var Item in Text.Replace('T', ' ').Split([' ']) do
  begin
    var Parts := Item.Split(['-', '/', '.']);
    if (Length(Parts) <> 3) or not IsDigits(Parts[0]) or not IsDigits(Parts[1]) or
        not IsDigits(Parts[2]) then
      Continue;
    // Also `12/25/2026` and `25.12.2026`
    if Length(Parts[2]) = 4 then
      if Item.Contains('.') or (StrToInt(Parts[0]) > 12) then
        Parts := [Parts[2], Parts[1], Parts[0]]
      else
        Parts := [Parts[2], Parts[0], Parts[1]];
    if Length(Parts[0]) = 4 then
      if TryEncodeDate(StrToInt(Parts[0]), StrToInt(Parts[1]), StrToInt(Parts[2]), Date) then
      begin
        Year := StrToInt(Parts[0]);
        Month := StrToInt(Parts[1]);
        Day := StrToInt(Parts[2]);
        HasDay := True;
      end;
  end;
  var Words := SplitWords(Text);
  if HasDay then
    Words := [];
  for var I := 0 to High(Words) do
  begin
    var Word := Words[I];
    var Name := Word;
    if (Length(Name) > 3) and Name.EndsWith('s') then
      Name := Name.Substring(0, Length(Name) - 1);
    if NumberOf(Word) >= 0 then
    begin
      // A number without a unit is a day or a year
      Count := NumberOf(Word);
      if (I > 0) and IsMonth(Words[I - 1]) and IsDigits(Word) and (Count <= 31) then
      begin
        Day := Count;
        Count := -1;
        Continue;
      end;
      if I = High(Words) then
        if (Length(Word) = 4) and IsDigits(Word) and (Count >= 1970) and (Count < 2100) then
          Year := Count
        else if IsDigits(Word) and (Count >= 1) and (Count <= 31) then
          Day := Count;
      if (I < High(Words)) and IsDigits(Word) and (Count >= 1) and (Count <= 31) and
          IsMonth(Words[I + 1]) then
        Day := Count;
      Continue;
    end;
    if (Word = 'am') or (Word = 'pm') then
    begin
      if (Count >= 0) and (Count <= 12) then
        Clock := (Count mod 12 + 12 * Ord(Word = 'pm')) * 3600;
      Count := -1;
      Continue;
    end;
    if Word.Contains(':') then
    begin
      var Parts := Word.Split([':']);
      Clock := StrToIntDef(Parts[0], 0) * 3600 + StrToIntDef(Parts[1], 0) * 60;
      if Length(Parts) > 2 then
        Inc(Clock, StrToIntDef(Parts[2], 0));
      Continue;
    end;
    case Word of
      'never': Exit(0);
      'yesterday': Inc(Offset, 86400);
      'noon', 'midnight', 'tea':
      begin
        var Wanted := 0;
        if Word = 'noon' then
          Wanted := 12 * 3600
        else if Word = 'tea' then
          Wanted := 17 * 3600;
        IsPast := (Wanted > Clock) and (Offset = 0);
        Clock := Wanted;
      end;
    end;
    if UnitSeconds(Name) > 0 then
    begin
      if Count > 0 then
        Inc(Offset, Count * UnitSeconds(Name));
      Count := -1;
    end
    else if (Name = 'month') and (Count > 0) then
    begin
      Dec(Month, Count);
      Count := -1;
    end
    else if (Name = 'year') and (Count > 0) then
    begin
      Dec(Year, Count);
      Count := -1;
    end
    else if Length(Word) >= 3 then
    begin
      for var D := 0 to 6 do
        if (Count > 0) and DayNames[D].ToLower.StartsWith(Word) then
        begin
          var Back := (Moment.WeekDay - D + 7) mod 7;
          if Back = 0 then
            Back := 7;
          Inc(Offset, (Back + 7 * (Count - 1)) * 86400);
          Count := -1;
        end;
      for var M := 1 to 12 do
        if MonthNames[M].ToLower.StartsWith(Word) then
        begin
          Month := M;
          HasDay := True;
        end;
    end;
  end;
  while Month < 1 do
  begin
    Inc(Month, 12);
    Dec(Year);
  end;
  // A month that is still to come is the one of the year before
  if HasDay and (Length(Words) > 0) and (Year = Moment.Year) and (Month > Moment.Month) then
    Dec(Year);
  while not TryEncodeDate(Year, Month, Day, Date) and (Day > 1) do
    Dec(Day);
  if IsPast and (Offset = 0) and not HasDay then
    Inc(Offset, 86400);
  var Days := Int64(Round(EncodeDate(Year, Month, Day)) - UnixDateDelta);
  Result := Days * 86400 + Clock - Offset;
  Dec(Result, LocalMinutes(Result) * 60);
end;

end.
