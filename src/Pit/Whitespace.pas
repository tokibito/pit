unit Pit.Whitespace;

// Errors of white space in added lines (git-config, `core.whitespace`).

interface

type
  TSpaceRules = record
    AtLineEnd, AtFileEnd, BeforeTab, SpacesInIndent, TabsInIndent, AllowsReturn: Boolean;
    TabWidth: Integer;
    // The value of core.whitespace; the rules it does not name are as usual
    class function Parse(const Text: string): TSpaceRules; static;
    // What is wrong with a line without its line break, or an empty string
    function Describe(const Line: string): string;
    // The characters at the end that are an error, and the ones of the indentation before the
    // last tab
    function TrailingSize(const Line: string): Integer;
  end;

implementation

uses
  Pit.Base,
  System.SysUtils;

class function TSpaceRules.Parse(const Text: string): TSpaceRules;
begin
  Result := Default(TSpaceRules);
  Result.AtLineEnd := True;
  Result.AtFileEnd := True;
  Result.BeforeTab := True;
  Result.TabWidth := 8;
  for var Item in Text.Replace(' ', ',').Split([',']) do
  begin
    var Name := Item.Trim;
    var Flag := not Name.StartsWith('-');
    if not Flag then
      Name := Name.Substring(1);
    case Name of
      'trailing-space':
      begin
        Result.AtLineEnd := Flag;
        Result.AtFileEnd := Flag;
      end;
      'blank-at-eol': Result.AtLineEnd := Flag;
      'blank-at-eof': Result.AtFileEnd := Flag;
      'space-before-tab': Result.BeforeTab := Flag;
      'indent-with-non-tab': Result.SpacesInIndent := Flag;
      'tab-in-indent': Result.TabsInIndent := Flag;
      'cr-at-eol': Result.AllowsReturn := Flag;
    else
      if Name.StartsWith('tabwidth=') then
        Result.TabWidth := StrToIntDef(Name.Substring(9), 8);
    end;
  end;
  if Result.TabsInIndent and Result.SpacesInIndent then
    raise EPit.Create('cannot enforce both tab-in-indent and indent-with-non-tab');
end;

function TSpaceRules.TrailingSize(const Line: string): Integer;
begin
  Result := 0;
  if not AtLineEnd then
    Exit;
  var Stop := Length(Line);
  if AllowsReturn and (Stop > 0) and (Line[Stop] = #13) then
    Dec(Stop);
  while (Result < Stop) and CharInSet(Line[Stop - Result], [' ', #9, #11, #12, #13]) do
    Inc(Result);
end;

function TSpaceRules.Describe(const Line: string): string;
begin
  var Errors: TArray<string> := [];
  if TrailingSize(Line) > 0 then
    Errors := Errors + ['trailing whitespace'];
  var Indent := 0;
  while (Indent < Length(Line)) and CharInSet(Line[Indent + 1], [' ', #9]) do
    Inc(Indent);
  var Start := Copy(Line, 1, Indent);
  if BeforeTab and Start.Contains(' '#9) then
    Errors := Errors + ['space before tab in indent'];
  if SpacesInIndent and Start.EndsWith(StringOfChar(' ', TabWidth)) then
    Errors := Errors + ['indent with spaces'];
  if TabsInIndent and Start.Contains(#9) then
    Errors := Errors + ['tab in indent'];
  Result := string.Join(', ', Errors);
end;

end.
