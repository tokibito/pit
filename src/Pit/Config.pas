unit Pit.Config;

// Git configuration files (git-config, "CONFIGURATION FILE").

interface

uses
  Pit.Base,
  System.Generics.Collections,
  System.SysUtils;

type
  TConfigEntry = record
    // section.subsection.name; the section and the name in lowercase
    Key: string;
    Value: string;
    // `name` without `=`, which means true
    Bare: Boolean;
  end;

  TConfig = class(TRefObject)
  private
    FEntries: TVec<TConfigEntry>;
    FLocalPath: string;
  public
    constructor Create;
    procedure LoadFile(const Path: string);
    procedure LoadText(const Text, Origin: string);
    // Reads the global files and then the one of the repository, which may be empty
    procedure LoadAll(const LocalPath: string);
    // `-c name=value`
    procedure Override(const Key, Value: string);
    function TryGet(const Key: string; out Value: string): Boolean;
    function Get(const Key: string; const DefaultValue: string = ''): string;
    function GetAll(const Key: string): TArray<string>;
    function GetBool(const Key: string; DefaultValue: Boolean): Boolean;
    function GetInt(const Key: string; DefaultValue: Integer): Integer;
    function Entries: TArray<TConfigEntry>;
    // The names between `Section.` and `.Name`
    function Subsections(const Section: string): TArray<string>;
    property LocalPath: string read FLocalPath;
  end;

function NormalizeKey(const Key: string): string;
function ParseConfigBool(const Value: string; out Flag: Boolean): Boolean;

// Change one file and keep the rest of it as it is. Add adds a value besides the existing ones.
procedure SetConfigValue(const Path, Key, Value: string; Add: Boolean = False);
function UnsetConfigValue(const Path, Key: string): Boolean;
function RemoveConfigSection(const Path, Section: string): Boolean;
function RenameConfigSection(const Path, OldSection, NewSection: string): Boolean;

function GlobalConfigPath: string;
function SystemConfigPath: string;

implementation

uses
  Pit.Files,
  Pit.Platform;

function NormalizeKey(const Key: string): string;
begin
  var First := Key.IndexOf('.');
  var Last := Key.LastIndexOf('.');
  if (First <= 0) or (Last = Length(Key) - 1) then
    raise EPit.CreateError('key does not contain a section: ' + Key);
  Result := Key.Substring(0, First).ToLower + Key.Substring(First, Last - First) +
      Key.Substring(Last).ToLower;
end;

function ParseConfigBool(const Value: string; out Flag: Boolean): Boolean;
begin
  Result := True;
  Flag := False;
  case Value.ToLower of
    'true', 'yes', 'on', '1': Flag := True;
    'false', 'no', 'off', '0', '': Flag := False;
  else
    Result := False;
  end;
end;

type
  // A line of a file as the parser reads it
  TConfigLine = record
    // The lines of the file it takes: more than one with `\` at the end
    First, Last: Integer;
    IsHeader: Boolean;
    // section or section.subsection
    Section: string;
    IsEntry: Boolean;
    Entry: TConfigEntry;
  end;

function ParseHeader(const Line, Origin: string; Number: Integer; out Rest: string): string;
begin
  var Close := 0;
  var Quoted := False;
  var I := 2;
  while I <= Length(Line) do
  begin
    if Quoted and (Line[I] = '\') then
      Inc(I)
    else if Line[I] = '"' then
      Quoted := not Quoted
    else if (Line[I] = ']') and not Quoted then
    begin
      Close := I;
      Break;
    end;
    Inc(I);
  end;
  if Close = 0 then
    raise EPit.CreateFmt('bad config line %d in file %s', [Number, Origin]);
  Rest := Copy(Line, Close + 1, Length(Line));
  var Inner := Copy(Line, 2, Close - 2);
  var Quote := Pos('"', Inner);
  if Quote = 0 then
    Exit(Inner.Trim.ToLower);
  Result := Copy(Inner, 1, Quote - 1).Trim.ToLower + '.';
  I := Quote + 1;
  while (I <= Length(Inner)) and (Inner[I] <> '"') do
  begin
    if (Inner[I] = '\') and (I < Length(Inner)) then
      Inc(I);
    Result := Result + Inner[I];
    Inc(I);
  end;
end;

// The value after `=`, which may go on in the next lines
function ParseValue(const Lines: TArray<string>; var At: Integer; const Start: string): string;
begin
  Result := '';
  var Text := Start.TrimLeft;
  var Quoted := False;
  // Spaces at the end of the value outside of quotes do not count
  var Keep := 0;
  var I := 1;
  while True do
  begin
    if I > Length(Text) then
      Break;
    var C := Text[I];
    if C = '\' then
    begin
      if I = Length(Text) then
      begin
        Inc(At);
        if At > High(Lines) then
          Break;
        Text := Lines[At];
        I := 1;
        Continue;
      end;
      Inc(I);
      case Text[I] of
        'n': Result := Result + #10;
        't': Result := Result + #9;
        'b': Result := Result + #8;
      else
        Result := Result + Text[I];
      end;
      Keep := Length(Result);
    end
    else if C = '"' then
      Quoted := not Quoted
    else if not Quoted and ((C = '#') or (C = ';')) then
      Break
    else
    begin
      Result := Result + C;
      if Quoted or ((C <> ' ') and (C <> #9) and (C <> #13)) then
        Keep := Length(Result);
    end;
    Inc(I);
  end;
  Result := Copy(Result, 1, Keep);
end;

function ParseConfig(const Text, Origin: string): TArray<TConfigLine>;
begin
  var Parsed := TVec<TConfigLine>.Create;
  var Lines := Chomp(Text).Split([NewLine]);
  var Section := '';
  var At := 0;
  while At <= High(Lines) do
  begin
    var Item := Default(TConfigLine);
    Item.First := At;
    var Line := Lines[At].Trim;
    if Line.StartsWith('[') then
    begin
      var Rest: string;
      Section := ParseHeader(Line, Origin, At + 1, Rest);
      var Header := Item;
      Header.IsHeader := True;
      Header.Section := Section;
      Header.Last := At;
      Parsed.Add(Header);
      Line := Rest.Trim;
    end;
    if (Line <> '') and not Line.StartsWith('#') and not Line.StartsWith(';') then
    begin
      if Section = '' then
        raise EPit.CreateFmt('bad config line %d in file %s', [At + 1, Origin]);
      Item.IsEntry := True;
      var Equal := Pos('=', Line);
      var Name := Line;
      if Equal > 0 then
      begin
        Name := Copy(Line, 1, Equal - 1).Trim;
        Item.Entry.Value := ParseValue(Lines, At, Copy(Line, Equal + 1, Length(Line)));
      end
      else
        Item.Entry.Bare := True;
      Item.Entry.Key := Section + '.' + Name.ToLower;
    end;
    Item.Section := Section;
    Item.Last := At;
    Parsed.Add(Item);
    Inc(At);
  end;
  Result := Parsed.ToArray;
end;

{ TConfig }

constructor TConfig.Create;
begin
  inherited Create;
  FEntries := TVec<TConfigEntry>.Create;
end;

procedure TConfig.LoadText(const Text, Origin: string);
begin
  for var Line in ParseConfig(Text, Origin) do
    if Line.IsEntry then
      FEntries.Add(Line.Entry);
end;

procedure TConfig.LoadFile(const Path: string);
begin
  if IsFile(Path) then
    LoadText(ReadText(Path), Path);
end;

function SystemConfigPath: string;
begin
  Result := EnvVar('GIT_CONFIG_SYSTEM');
  if Result <> '' then
    Exit;
  if IsWindows then
    Exit(SlashPath(EnvVar('ProgramFiles')) + '/Git/etc/gitconfig');
  Result := '/etc/gitconfig';
end;

function GlobalConfigPath: string;
begin
  Result := EnvVar('GIT_CONFIG_GLOBAL');
  if (Result = '') and (HomeDirectory <> '') then
    Result := JoinPath(HomeDirectory, '.gitconfig');
end;

procedure TConfig.LoadAll(const LocalPath: string);
begin
  FLocalPath := LocalPath;
  if EnvVar('GIT_CONFIG_NOSYSTEM') = '' then
    LoadFile(SystemConfigPath);
  if (EnvVar('GIT_CONFIG_GLOBAL') = '') and (HomeDirectory <> '') then
  begin
    var Home := EnvVar('XDG_CONFIG_HOME');
    if Home = '' then
      Home := JoinPath(HomeDirectory, '.config');
    LoadFile(JoinPath(Home, 'git/config'));
  end;
  if GlobalConfigPath <> '' then
    LoadFile(GlobalConfigPath);
  if LocalPath <> '' then
    LoadFile(LocalPath);
end;

procedure TConfig.Override(const Key, Value: string);
begin
  var Entry := Default(TConfigEntry);
  Entry.Key := NormalizeKey(Key);
  Entry.Value := Value;
  FEntries.Add(Entry);
end;

function TConfig.TryGet(const Key: string; out Value: string): Boolean;
begin
  Value := '';
  Result := False;
  var Wanted := NormalizeKey(Key);
  for var I := FEntries.Count - 1 downto 0 do
    if FEntries[I].Key = Wanted then
    begin
      Value := FEntries[I].Value;
      if FEntries[I].Bare then
        Value := 'true';
      Exit(True);
    end;
end;

function TConfig.Get(const Key, DefaultValue: string): string;
begin
  if not TryGet(Key, Result) then
    Result := DefaultValue;
end;

function TConfig.GetAll(const Key: string): TArray<string>;
begin
  Result := [];
  var Wanted := NormalizeKey(Key);
  for var Entry in FEntries.ToArray do
    if Entry.Key = Wanted then
      Result := Result + [Entry.Value];
end;

function TConfig.GetBool(const Key: string; DefaultValue: Boolean): Boolean;
begin
  var Value: string;
  if not TryGet(Key, Value) then
    Exit(DefaultValue);
  if not ParseConfigBool(Value, Result) then
    raise EPit.CreateFmt('bad boolean config value ''%s'' for ''%s''', [Value, Key.ToLower]);
end;

function TConfig.GetInt(const Key: string; DefaultValue: Integer): Integer;
begin
  var Value: string;
  if not TryGet(Key, Value) then
    Exit(DefaultValue);
  if not TryStrToInt(Value, Result) then
    raise EPit.CreateFmt('bad numeric config value ''%s'' for ''%s''', [Value, Key.ToLower]);
end;

function TConfig.Entries: TArray<TConfigEntry>;
begin
  Result := FEntries.ToArray;
end;

function TConfig.Subsections(const Section: string): TArray<string>;
begin
  Result := [];
  var Seen := THashSet<string>.Create;
  try
    for var Entry in FEntries.ToArray do
    begin
      var Last := Entry.Key.LastIndexOf('.');
      if Entry.Key.StartsWith(Section + '.') and (Last > Length(Section)) then
      begin
        var Name := Entry.Key.Substring(Length(Section) + 1, Last - Length(Section) - 1);
        if Seen.Add(Name) then
          Result := Result + [Name];
      end;
    end;
  finally
    Seen.Free;
  end;
end;

function QuoteValue(const Value: string): string;
begin
  Result := Value.Replace('\', '\\').Replace('"', '\"').Replace(#10, '\n').Replace(#9, '\t');
  if (Value <> Value.Trim) or Value.Contains('#') or Value.Contains(';') then
    Result := '"' + Result + '"';
end;

function HeaderOf(const Section: string): string;
begin
  var Dot := Section.IndexOf('.');
  if Dot < 0 then
    Exit('[' + Section + ']');
  Result := '[' + Section.Substring(0, Dot) + ' "' +
      Section.Substring(Dot + 1).Replace('\', '\\').Replace('"', '\"') + '"]';
end;

function LoadLines(const Path: string): TArray<string>;
begin
  Result := [];
  if not IsFile(Path) then
    Exit;
  var Text := Chomp(ReadText(Path));
  if Text <> '' then
    Result := Text.Split([NewLine]);
end;

// Taken before the lines are loaded, so that no change of another process is lost
function LockConfig(const Path: string): TLockFile;
const
  Timeout = 1000;
begin
  Result := TLockFile.Create(Path, Timeout);
end;

procedure SaveLines(const Lock: TLockFile; const Lines: TArray<string>);
begin
  if Length(Lines) = 0 then
    Lock.Commit([])
  else
    Lock.Commit(BytesOf(string.Join(NewLine, Lines) + NewLine));
end;

procedure SetConfigValue(const Path, Key, Value: string; Add: Boolean);
begin
  var Wanted := NormalizeKey(Key);
  var Section := Wanted.Substring(0, Wanted.LastIndexOf('.'));
  // Name as the user wrote it
  var Text := #9 + Key.Substring(Key.LastIndexOf('.') + 1) + ' = ' + QuoteValue(Value);
  var Lock := LockConfig(Path);
  var Lines := LoadLines(Path);
  var After := -1;
  var Found := Default(TConfigLine);
  var Exists := False;
  for var Line in ParseConfig(string.Join(NewLine, Lines), Path) do
  begin
    if Line.Section = Section then
      After := Line.Last;
    if Line.IsEntry and (Line.Entry.Key = Wanted) then
    begin
      Found := Line;
      Exists := True;
    end;
  end;
  if Exists and not Add then
    Lines := Copy(Lines, 0, Found.First) + [Text] + Copy(Lines, Found.Last + 1, Length(Lines))
  else if After >= 0 then
    Lines := Copy(Lines, 0, After + 1) + [Text] + Copy(Lines, After + 1, Length(Lines))
  else
    Lines := Lines + [HeaderOf(Section), Text];
  SaveLines(Lock, Lines);
end;

function UnsetConfigValue(const Path, Key: string): Boolean;
begin
  Result := False;
  var Wanted := NormalizeKey(Key);
  var Lock := LockConfig(Path);
  var Lines := LoadLines(Path);
  var Parsed := ParseConfig(string.Join(NewLine, Lines), Path);
  for var I := High(Parsed) downto 0 do
    if Parsed[I].IsEntry and (Parsed[I].Entry.Key = Wanted) then
    begin
      Lines := Copy(Lines, 0, Parsed[I].First) + Copy(Lines, Parsed[I].Last + 1, Length(Lines));
      Result := True;
    end;
  if Result then
    SaveLines(Lock, Lines);
end;

function RemoveConfigSection(const Path, Section: string): Boolean;
begin
  Result := False;
  var Lock := LockConfig(Path);
  var Lines := LoadLines(Path);
  var Kept: TArray<string> := [];
  var Last := -1;
  for var Item in ParseConfig(string.Join(NewLine, Lines), Path) do
  begin
    // A header with an entry in the same line comes twice
    if Item.First = Last then
      Continue;
    Last := Item.First;
    if Item.Section = Section then
      Result := True
    else
      Kept := Kept + Copy(Lines, Item.First, Item.Last - Item.First + 1);
  end;
  if Result then
    SaveLines(Lock, Kept);
end;

function RenameConfigSection(const Path, OldSection, NewSection: string): Boolean;
begin
  Result := False;
  var Lock := LockConfig(Path);
  var Lines := LoadLines(Path);
  for var Item in ParseConfig(string.Join(NewLine, Lines), Path) do
    if Item.IsHeader and (Item.Section = OldSection) then
    begin
      Lines[Item.First] := HeaderOf(NewSection);
      Result := True;
    end;
  if Result then
    SaveLines(Lock, Lines);
end;

end.
