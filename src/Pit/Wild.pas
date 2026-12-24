unit Pit.Wild;

// The patterns of gitignore and of path specifications (gitignore, "PATTERN FORMAT").

interface

// Whether Text matches Pattern. With PathName, `*`, `?` and `[...]` do not match `/`, and `**`
// between slashes matches any number of directories.
function WildMatch(const Pattern, Text: string; PathName: Boolean): Boolean;
function HasWildcards(const Pattern: string): Boolean;

implementation

uses
  System.Character,
  System.SysUtils;

function HasWildcards(const Pattern: string): Boolean;
begin
  Result := Pattern.IndexOfAny(['*', '?', '[', '\']) >= 0;
end;

function InClass(const Name: string; C: Char): Boolean;
begin
  var Letter := (C >= 'a') and (C <= 'z') or (C >= 'A') and (C <= 'Z');
  var Digit := (C >= '0') and (C <= '9');
  case Name of
    'alnum': Result := Letter or Digit;
    'alpha': Result := Letter;
    'blank': Result := (C = ' ') or (C = #9);
    'cntrl': Result := (C < ' ') or (C = #127);
    'digit': Result := Digit;
    'graph': Result := (C > ' ') and (C < #127);
    'lower': Result := (C >= 'a') and (C <= 'z');
    'print': Result := (C >= ' ') and (C < #127);
    'punct': Result := (C > ' ') and (C < #127) and not Letter and not Digit;
    'space': Result := (C = ' ') or (C >= #9) and (C <= #13);
    'upper': Result := (C >= 'A') and (C <= 'Z');
    'xdigit': Result := Digit or (C >= 'a') and (C <= 'f') or (C >= 'A') and (C <= 'F');
  else
    Result := False;
  end;
end;

// P is at `[`. Moves P after `]`. Returns False when there is no `]`.
function MatchSet(const Pattern: string; var P: Integer; C: Char; out Matched: Boolean): Boolean;
begin
  Matched := False;
  var At := P + 1;
  var Negated := (At <= Length(Pattern)) and ((Pattern[At] = '!') or (Pattern[At] = '^'));
  if Negated then
    Inc(At);
  var First := True;
  while (At <= Length(Pattern)) and (First or (Pattern[At] <> ']')) do
  begin
    First := False;
    if (Pattern[At] = '[') and (At < Length(Pattern)) and (Pattern[At + 1] = ':') then
    begin
      var Stop := Pattern.IndexOf(':]', At + 1);
      if Stop >= 0 then
      begin
        if InClass(Pattern.Substring(At + 1, Stop - At - 1), C) then
          Matched := True;
        At := Stop + 3;
        Continue;
      end;
    end;
    if (Pattern[At] = '\') and (At < Length(Pattern)) then
      Inc(At);
    var Low := Pattern[At];
    var High := Low;
    if (At + 2 <= Length(Pattern)) and (Pattern[At + 1] = '-') and (Pattern[At + 2] <> ']') then
    begin
      Inc(At, 2);
      if (Pattern[At] = '\') and (At < Length(Pattern)) then
        Inc(At);
      High := Pattern[At];
    end;
    if (C >= Low) and (C <= High) then
      Matched := True;
    Inc(At);
  end;
  if At > Length(Pattern) then
    Exit(False);
  P := At + 1;
  if Negated then
    Matched := not Matched;
  Result := True;
end;

function MatchFrom(const Pattern, Text: string; P, T: Integer; PathName: Boolean): Boolean;
begin
  while P <= Length(Pattern) do
  begin
    case Pattern[P] of
      '?':
      begin
        if (T > Length(Text)) or (PathName and (Text[T] = '/')) then
          Exit(False);
        Inc(P);
        Inc(T);
      end;
      '*':
      begin
        var Start := P;
        while (P <= Length(Pattern)) and (Pattern[P] = '*') do
          Inc(P);
        var Deep := not PathName;
        if PathName and (P - Start >= 2) and ((Start = 1) or (Pattern[Start - 1] = '/')) and
            ((P > Length(Pattern)) or (Pattern[P] = '/')) then
        begin
          if P > Length(Pattern) then
            // `dir/**` is everything inside
            Exit(T <= Length(Text));
          // `**/` also matches no directory at all
          if MatchFrom(Pattern, Text, P + 1, T, PathName) then
            Exit(True);
          Deep := True;
        end;
        if P > Length(Pattern) then
          Exit(Deep or (Text.IndexOf('/', T - 1) < 0));
        while T <= Length(Text) + 1 do
        begin
          if MatchFrom(Pattern, Text, P, T, PathName) then
            Exit(True);
          if (T <= Length(Text)) and (Text[T] = '/') and not Deep then
            Exit(False);
          Inc(T);
        end;
        Exit(False);
      end;
      '[':
      begin
        if (T > Length(Text)) or (PathName and (Text[T] = '/')) then
          Exit(False);
        var Matched: Boolean;
        if not MatchSet(Pattern, P, Text[T], Matched) or not Matched then
          Exit(False);
        Inc(T);
      end;
    else
      if (Pattern[P] = '\') and (P < Length(Pattern)) then
        Inc(P);
      if (T > Length(Text)) or (Text[T] <> Pattern[P]) then
        Exit(False);
      Inc(P);
      Inc(T);
    end;
  end;
  Result := T > Length(Text);
end;

function WildMatch(const Pattern, Text: string; PathName: Boolean): Boolean;
begin
  Result := MatchFrom(Pattern, Text, 1, 1, PathName);
end;

end.
