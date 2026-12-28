unit Pit.Color;

// Colors on the terminal: when to use them, and which (git-config, `color.*`).

interface

uses
  Pit.Base,
  Pit.Config,
  System.Generics.Collections;

type
  TColors = class(TRefObject)
  private
    FConfig: TConfig;
    FEnabled: Boolean;
    FKnown: TDictionary<string, string>;
  public
    constructor Create(const AConfig: TConfig; AEnabled: Boolean);
    destructor Destroy; override;
    // The escape sequence of a setting such as `diff.old`, or an empty string without colors
    function Start(const Slot: string): string;
    // Ends a color
    function Stop: string;
    // Text in the color. A setting that is empty leaves the text as it is
    function Paint(const Slot, Text: string): string;
    // The colors of the lines of `log --graph`
    function GraphColors: TArray<string>;
    property Enabled: Boolean read FEnabled;
  end;

// Setting is the command, as in `color.diff`. Given is the value of `--color`, or an empty string
function WantsColor(const Config: TConfig; const Setting, Given: string): Boolean;
// The colors of a command as the settings want them
function ColorsFor(const Config: TConfig; const Setting: string; const Given: string = ''): TColors;
// The escape sequence for `bold red`, or an empty string for `normal`
function ParseColor(const Text: string): string;

const
  ColorReset = #27'[m';

var
  // What is written goes through a pager to a terminal
  PagerRuns: Boolean;

implementation

uses
  Pit.Platform,
  Puy.Console,
  System.SysUtils;

const
  Names: array[0..7] of string = (
    'black',
    'red',
    'green',
    'yellow',
    'blue',
    'magenta',
    'cyan',
    'white'
  );

function ColorCode(const Word: string; IsBack: Boolean): string;
begin
  var Base := 30;
  if IsBack then
    Base := 40;
  for var I := 0 to 7 do
  begin
    if Names[I] = Word then
      Exit((Base + I).ToString);
    if 'bright' + Names[I] = Word then
      Exit((Base + 60 + I).ToString);
  end;
  if Word = 'default' then
    Exit((Base + 9).ToString);
  var Number: Integer;
  if (Length(Word) = 7) and (Word[1] = '#') and TryStrToInt('$' + Word.Substring(1), Number) then
    Exit(
      Format('%d;2;%d;%d;%d', [Base + 8, Number shr 16, Number shr 8 and 255, Number and 255])
    );
  if IsDigits(Word) and TryStrToInt(Word, Number) and (Number < 256) then
    if Number < 8 then
      Exit((Base + Number).ToString)
    else if Number < 16 then
      Exit((Base + 60 + Number - 8).ToString)
    else
      Exit(Format('%d;5;%d', [Base + 8, Number]));
  Result := '';
end;

function AttributeCode(const Word: string): Integer;
const
  Attributes: array[1..7] of string = (
    'bold',
    'dim',
    'italic',
    'ul',
    'blink',
    'reverse',
    'strike'
  );
  Codes: array[1..7] of Integer = (1, 2, 3, 4, 5, 7, 9);
  Ends: array[1..7] of Integer = (22, 22, 23, 24, 25, 27, 29);
begin
  for var I := 1 to 7 do
  begin
    if Attributes[I] = Word then
      Exit(Codes[I]);
    if ('no' + Attributes[I] = Word) or ('no-' + Attributes[I] = Word) then
      Exit(Ends[I]);
  end;
  Result := 0;
end;

function ParseColor(const Text: string): string;
begin
  var Attributes: TArray<Integer> := [];
  var Colors: TArray<string> := [];
  var Count := 0;
  var IsReset := False;
  for var Item in Text.ToLower.Split([' ']) do
  begin
    var Word := Item.Trim;
    if Word = '' then
      Continue;
    if Word = 'reset' then
    begin
      IsReset := True;
      Continue;
    end;
    if (Word = 'normal') or (Word = '-1') then
    begin
      Inc(Count);
      Continue;
    end;
    var Attribute := AttributeCode(Word);
    if Attribute > 0 then
    begin
      if not TArray.Contains<Integer>(Attributes, Attribute) then
        Attributes := Attributes + [Attribute];
      Continue;
    end;
    var Code := ColorCode(Word, Count = 1);
    if (Code = '') or (Count > 1) then
      raise EPit.CreateFmt('invalid color value: %s', [Text]);
    Colors := Colors + [Code];
    Inc(Count);
  end;
  TArray.Sort<Integer>(Attributes);
  var Parts: TArray<string> := [];
  if IsReset then
    Parts := [''];
  for var Attribute in Attributes do
    Parts := Parts + [Attribute.ToString];
  Parts := Parts + Colors;
  if Length(Parts) = 0 then
    Exit('');
  Result := #27'[' + string.Join(';', Parts) + 'm';
end;

function WantsColor(const Config: TConfig; const Setting, Given: string): Boolean;
begin
  var Value := Given;
  if Value = '' then
    Value := Config.Get('color.' + Setting, Config.Get('color.ui', 'auto'));
  Value := Value.ToLower;
  if Value = 'always' then
    Exit(True);
  var Flag := True;
  if (Value = 'never') or (Value <> 'auto') and ParseConfigBool(Value, Flag) and not Flag then
    Exit(False);
  // Only for a terminal
  if HasEnvVar('GIT_PAGER_IN_USE') or PagerRuns then
    Exit(Config.GetBool('color.pager', True));
  Result := TConsole.IsTerminal(TStandardStream.Output) and (EnvVar('TERM') <> 'dumb') and
      (HasEnvVar('TERM') or IsWindows);
end;

function ColorsFor(const Config: TConfig; const Setting, Given: string): TColors;
begin
  Result := TColors.Create(Config, WantsColor(Config, Setting, Given));
end;

{ TColors }

constructor TColors.Create(const AConfig: TConfig; AEnabled: Boolean);
begin
  inherited Create;
  FConfig := AConfig;
  FEnabled := AEnabled;
  FKnown := TDictionary<string, string>.Create;
end;

destructor TColors.Destroy;
begin
  FKnown.Free;
  inherited Destroy;
end;

function DefaultColor(const Slot: string): string;
begin
  case Slot of
    'diff.meta': Result := 'bold';
    'diff.frag': Result := 'cyan';
    'diff.old': Result := 'red';
    'diff.new': Result := 'green';
    'diff.commit': Result := 'yellow';
    'diff.whitespace': Result := 'normal red';
    'diff.oldmoved': Result := 'bold magenta';
    'diff.oldmovedalternative': Result := 'bold blue';
    'diff.newmoved': Result := 'bold cyan';
    'diff.newmovedalternative': Result := 'bold yellow';
    'diff.oldmoveddimmed', 'diff.newmoveddimmed': Result := 'dim';
    'diff.oldmovedalternativedimmed', 'diff.newmovedalternativedimmed': Result := 'dim italic';
    'diff.contextdimmed': Result := 'dim';
    'diff.olddimmed': Result := 'dim red';
    'diff.newdimmed': Result := 'dim green';
    'diff.contextbold': Result := 'bold';
    'diff.oldbold': Result := 'bold red';
    'diff.newbold': Result := 'bold green';
    'decorate.branch': Result := 'bold green';
    'decorate.remotebranch': Result := 'bold red';
    'decorate.tag': Result := 'bold yellow';
    'decorate.stash': Result := 'bold magenta';
    'decorate.head': Result := 'bold cyan';
    'decorate.grafted': Result := 'bold blue';
    'branch.current': Result := 'green';
    'branch.remote': Result := 'red';
    'branch.upstream': Result := 'blue';
    'branch.worktree': Result := 'cyan';
    'grep.match', 'grep.matchcontext', 'grep.matchselected': Result := 'bold red';
    'grep.filename': Result := 'magenta';
    'grep.linenumber', 'grep.column': Result := 'green';
    'grep.separator': Result := 'cyan';
    'status.added', 'status.localbranch': Result := 'green';
    'status.changed', 'status.untracked', 'status.nobranch', 'status.unmerged', 'status.remotebranch': Result :=
        'red';
  else
    Result := '';
  end;
end;

function TColors.Start(const Slot: string): string;
begin
  if not FEnabled then
    Exit('');
  if FKnown.TryGetValue(Slot, Result) then
    Exit;
  var Value := '';
  if not FConfig.TryGet('color.' + Slot, Value) then
  begin
    Value := DefaultColor(Slot);
    // Other names of the same settings
    case Slot of
      'diff.context': Value := FConfig.Get('color.diff.plain', Value);
      'status.added': Value := FConfig.Get('color.status.updated', Value);
      'grep.matchcontext', 'grep.matchselected': Value := FConfig.Get('color.grep.match', Value);
    end;
  end;
  Result := ParseColor(Value);
  FKnown.Add(Slot, Result);
end;

function TColors.Stop: string;
begin
  Result := '';
  if FEnabled then
    Result := ColorReset;
end;

function TColors.Paint(const Slot, Text: string): string;
begin
  var Color := Start(Slot);
  if Color = '' then
    Exit(Text);
  Result := Color + Text + ColorReset;
end;

function TColors.GraphColors: TArray<string>;
const
  Defaults = 'red,green,yellow,blue,magenta,cyan,bold red,bold green,bold yellow,bold blue,' +
      'bold magenta,bold cyan';
begin
  Result := [];
  if FEnabled then
    for var Name in FConfig.Get('log.graphcolors', Defaults).Split([',']) do
      Result := Result + [ParseColor(Name)];
end;

end.
