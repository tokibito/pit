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
    // system, global, local or command
    Scope: string;
    // The file, or an empty string for the command line
    Origin: string;
  end;

  TConfig = class(TRefObject)
  private
    FEntries: TVec<TConfigEntry>;
    FLocalPath: string;
    FScope: string;
    // For the conditions of includes
    FGitDir: string;
    FUrls: TArray<string>;
    // There was a condition about the addresses of remotes, which are only known at the end
    FNeedsUrls: Boolean;
    FDepth: Integer;
    procedure Include(const Condition, Path, From: string);
    function Holds(const Condition, From: string): Boolean;
    procedure LoadFiles;
    function Shown(const Path: string): string;
  public
    // Follow include.path and includeIf
    FollowsIncludes: Boolean;
    // Messages show paths from here on
    Base: string;
    constructor Create;
    procedure LoadFile(const Path: string);
    procedure LoadText(const Text, Origin: string);
    // LoadFile for one file of a kind
    procedure LoadScope(const Path, Scope: string);
    // Reads the global files, then the one of the repository, which may be empty, and then what
    // the environment and the command line have
    // GitDir is the one of a linked work tree, which can have its own file too
    procedure LoadAll(const LocalPath: string; const GitDir: string = '');
    procedure LoadParameters;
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

type
  // Whether a value is one of those to change
  TValueFilter = reference to function(const Value: string): Boolean;

  TConfigEdit = record
    // Take the values away instead of setting one
    Unset: Boolean;
    // All that match, not only one
    All: Boolean;
    Value: string;
    // nil for any
    Filter: TValueFilter;
  end;

// Changes the values of a key. Returns how many there were; nothing is done when that are more
// than one and All is not set.
function EditConfigValues(const Path, Key: string; const Edit: TConfigEdit): Integer;
// Raises EPit for a name that no variable can have
procedure CheckConfigKey(const Key: string);
// A number with k, m or g at its end
function ParseConfigInt(const Text: string; out Value: Int64): Boolean;
// Adds a setting for this process and the ones it starts
procedure AddConfigParameter(const Text: string);
function UnsetConfigValue(const Path, Key: string): Boolean;
function RemoveConfigSection(const Path, Section: string): Boolean;
function RenameConfigSection(const Path, OldSection, NewSection: string): Boolean;

function GlobalConfigPath: string;
function SystemConfigPath: string;

implementation

uses
  Pit.Files,
  Pit.Platform,
  Pit.Wild,
  Puy.OS;

procedure CheckConfigKey(const Key: string);
begin
  var Last := Key.LastIndexOf('.');
  if Last <= 0 then
    raise EPit.CreateError('key does not contain a section: ' + Key);
  if Last = Length(Key) - 1 then
    raise EPit.CreateError('key does not contain variable name: ' + Key);
  var Section := Key.Substring(0, Key.IndexOf('.'));
  var Name := Key.Substring(Last + 1);
  var IsGood := CharInSet(Name[1], ['A'..'Z', 'a'..'z']);
  for var C in Section + Name do
    IsGood := IsGood and CharInSet(C, ['A'..'Z', 'a'..'z', '0'..'9', '-']);
  if Key.Contains(#10) then
    raise EPit.CreateError('invalid key (newline): ' + Key);
  if not IsGood then
    raise EPit.CreateError('invalid key: ' + Key);
end;

function ParseConfigInt(const Text: string; out Value: Int64): Boolean;
begin
  var Digits := Text.Trim;
  var Factor: Int64 := 1;
  case Digits.ToLower.Substring(Length(Digits) - 1) of
    'k': Factor := 1024;
    'm': Factor := 1024 * 1024;
    'g': Factor := 1024 * 1024 * 1024;
  end;
  if Factor > 1 then
    Digits := Copy(Digits, 1, Length(Digits) - 1);
  Result := Int64.TryParse(Digits, Value);
  if Result then
    Value := Value * Factor;
end;

procedure AddConfigParameter(const Text: string);
begin
  var Quoted := QuoteForShell(Text);
  var Equal := Text.IndexOf('=');
  if Equal >= 0 then
    Quoted := QuoteForShell(Text.Substring(0, Equal)) + '=' +
        QuoteForShell(Text.Substring(Equal + 1));
  var Old := EnvVar('GIT_CONFIG_PARAMETERS');
  if Old <> '' then
    Quoted := Old + ' ' + Quoted;
  SetEnvironmentVariable('GIT_CONFIG_PARAMETERS', Quoted);
end;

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
function ParseValue(
  const Lines: TArray<string>;
  var At: Integer;
  const Start, Origin: string
): string;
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
        '\', '"': Result := Result + Text[I];
      else
        raise EPit.CreateFmt('bad config line %d in file %s', [At + 1, Origin]);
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
  if Quoted then
    raise EPit.CreateFmt('bad config line %d in file %s', [At + 1, Origin]);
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
      Item.IsEntry := True;
      var Equal := Pos('=', Line);
      var Name := Line;
      if Equal > 0 then
      begin
        Name := Copy(Line, 1, Equal - 1).Trim;
        Item.Entry.Value := ParseValue(Lines, At, Copy(Line, Equal + 1, Length(Line)), Origin);
      end
      else
      begin
        Item.Entry.Bare := True;
        var Comment := Name.IndexOfAny(['#', ';']);
        if Comment >= 0 then
          Name := Name.Substring(0, Comment).TrimRight;
      end;
      var IsGood := (Name <> '') and CharInSet(Name[1], ['A'..'Z', 'a'..'z']);
      for var C in Name do
        IsGood := IsGood and CharInSet(C, ['A'..'Z', 'a'..'z', '0'..'9', '-']);
      if not IsGood then
        raise EPit.CreateFmt('bad config line %d in file %s', [Item.First + 1, Origin]);
      Item.Entry.Key := Name.ToLower;
      if Section <> '' then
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
  FollowsIncludes := True;
end;

function TConfig.Shown(const Path: string): string;
begin
  Result := Path;
  if (Base <> '') and Path.StartsWith(Base + '/') then
    Result := Path.Substring(Length(Base) + 1);
end;

procedure TConfig.LoadText(const Text, Origin: string);
begin
  for var Line in ParseConfig(Text, Shown(Origin)) do
    if Line.IsEntry then
    begin
      var Entry := Line.Entry;
      Entry.Scope := FScope;
      Entry.Origin := Origin;
      FEntries.Add(Entry);
      if not FollowsIncludes then
        Continue;
      if Entry.Key = 'include.path' then
        Include('', Entry.Value, Origin)
      else if Entry.Key.StartsWith('includeif.') and Entry.Key.EndsWith('.path') and
          (Length(Entry.Key) > 15) then
        Include(Entry.Key.Substring(10, Length(Entry.Key) - 15), Entry.Value, Origin);
    end;
end;

procedure TConfig.LoadFile(const Path: string);
begin
  if IsFile(Path) then
    LoadText(ReadText(Path), Path);
end;

procedure TConfig.LoadScope(const Path, Scope: string);
begin
  FScope := Scope;
  if Scope = 'local' then
    FGitDir := ParentOf(Path);
  LoadFile(Path);
end;

procedure TConfig.Include(const Condition, Path, From: string);
const
  MaxDepth = 10;
begin
  if (Path = '') or (Condition <> '') and not Holds(Condition, From) then
    Exit;
  var Target := ExpandHome(SlashPath(Path));
  if not IsRooted(Target) then
    Target := JoinPath(ParentOf(From), Target);
  if FDepth >= MaxDepth then
    raise EPit.CreateFmt(
      'exceeded maximum include depth (%d) while including'#10#9'%s'#10'from'#10#9'%s'#10 +
          'This might be due to circular includes.',
      [MaxDepth, Shown(Target), Shown(From)]
    );
  Inc(FDepth);
  LoadFile(Target);
  Dec(FDepth);
end;

// The conditions of git-config, "Conditional includes"
function TConfig.Holds(const Condition, From: string): Boolean;
begin
  Result := False;
  var Kind := Condition.Substring(0, Condition.IndexOf(':'));
  var Pattern := Condition.Substring(Length(Kind) + 1);
  case Kind of
    'gitdir', 'gitdir/i':
    begin
      if FGitDir = '' then
        Exit;
      Pattern := ExpandHome(Pattern);
      if Pattern.StartsWith('./') then
        Pattern := ParentOf(From) + Pattern.Substring(1)
      else if not IsRooted(Pattern) then
        Pattern := '**/' + Pattern;
      if Pattern.EndsWith('/') then
        Pattern := Pattern + '**';
      var Path := FGitDir;
      if Kind = 'gitdir/i' then
      begin
        Pattern := Pattern.ToLower;
        Path := Path.ToLower;
      end;
      Result := WildMatch(Pattern, Path, True);
    end;
    'onbranch':
    begin
      if (FGitDir = '') or not IsFile(FGitDir + '/HEAD') then
        Exit;
      var Head := ReadText(FGitDir + '/HEAD').Trim;
      if not Head.StartsWith('ref: refs/heads/') then
        Exit;
      if Pattern.EndsWith('/') then
        Pattern := Pattern + '**';
      Result := WildMatch(Pattern, Head.Substring(16), True);
    end;
    'hasconfig':
    begin
      if not Pattern.StartsWith('remote.*.url:') then
        Exit;
      FNeedsUrls := True;
      for var Url in FUrls do
        if WildMatch(Pattern.Substring(13), Url, True) then
          Exit(True);
    end;
  end;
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

procedure TConfig.LoadFiles;
begin
  FScope := 'system';
  if EnvVar('GIT_CONFIG_NOSYSTEM') = '' then
    LoadFile(SystemConfigPath);
  FScope := 'global';
  if (EnvVar('GIT_CONFIG_GLOBAL') = '') and (HomeDirectory <> '') then
  begin
    var Home := EnvVar('XDG_CONFIG_HOME');
    if Home = '' then
      Home := JoinPath(HomeDirectory, '.config');
    LoadFile(JoinPath(Home, 'git/config'));
  end;
  if GlobalConfigPath <> '' then
    LoadFile(GlobalConfigPath);
  FScope := 'local';
  if FLocalPath <> '' then
    LoadFile(FLocalPath);
  if (FGitDir <> '') and GetBool('extensions.worktreeconfig', False) then
  begin
    FScope := 'worktree';
    LoadFile(FGitDir + '/config.worktree');
  end;
  LoadParameters;
end;

procedure TConfig.LoadAll(const LocalPath, GitDir: string);
begin
  FLocalPath := LocalPath;
  FGitDir := GitDir;
  if FGitDir = '' then
    FGitDir := ParentOf(LocalPath);
  if (Base = '') and (NameOf(FGitDir) = '.git') then
    Base := ParentOf(FGitDir);
  LoadFiles;
  if not FNeedsUrls then
    Exit;
  // Once more, now that the addresses are known
  for var Entry in FEntries.ToArray do
    if Entry.Key.StartsWith('remote.') and Entry.Key.EndsWith('.url') then
      FUrls := FUrls + [Entry.Value];
  FEntries.Clear;
  LoadFiles;
end;

procedure TConfig.LoadParameters;
begin
  FScope := 'command';
  var Add: TProc<string, string, Boolean> :=
      procedure(Key, Value: string; Bare: Boolean)
      begin
        var Entry := Default(TConfigEntry);
        try
          CheckConfigKey(Key);
        except
          on E: EPit do
          begin
            WriteLn(ErrOutput, 'error: ', E.Message);
            raise EPit.Create('unable to parse command-line config');
          end;
        end;
        Entry.Key := NormalizeKey(Key);
        Entry.Value := Value;
        Entry.Bare := Bare;
        Entry.Scope := FScope;
        FEntries.Add(Entry);
        if FollowsIncludes and (Entry.Key = 'include.path') and
            IsRooted(ExpandHome(Value)) then
          Include('', Value, '');
        FScope := 'command';
      end;
  var CountText := EnvVar('GIT_CONFIG_COUNT');
  if CountText <> '' then
  begin
    var Count: Integer;
    if not TryStrToInt(CountText, Count) or (Count < 0) then
      raise EPit.Create('bogus count in GIT_CONFIG_COUNT');
    for var I := 0 to Count - 1 do
    begin
      var Key := EnvVar('GIT_CONFIG_KEY_' + I.ToString);
      if Key = '' then
      begin
        WriteLn(ErrOutput, 'error: missing config key GIT_CONFIG_KEY_', I);
        raise EPit.Create('unable to parse command-line config');
      end;
      Add(Key, EnvVar('GIT_CONFIG_VALUE_' + I.ToString), False);
    end;
  end;
  for var Item in SplitCommandLine(EnvVar('GIT_CONFIG_PARAMETERS')) do
  begin
    var Equal := Item.IndexOf('=');
    // The key can have `=` in its middle part, when it was quoted alone
    if Equal < 0 then
      Add(Item, '', True)
    else
      Add(Item.Substring(0, Equal), Item.Substring(Equal + 1), False);
  end;
end;

procedure TConfig.Override(const Key, Value: string);
begin
  var Entry := Default(TConfigEntry);
  Entry.Key := NormalizeKey(Key);
  Entry.Value := Value;
  Entry.Scope := 'command';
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
  var Number: Int64;
  if ParseConfigInt(Value, Number) and (Abs(Number) <= MaxInt) then
    Result := Integer(Number)
  else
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

// OpenEnd is set when the last line had no line break and is still the same
procedure SaveLines(
  const Lock: TLockFile;
  const Lines: TArray<string>;
  OpenEnd: Boolean = False
);
begin
  if Length(Lines) = 0 then
    Lock.Commit([])
  else if OpenEnd then
    Lock.Commit(BytesOf(string.Join(NewLine, Lines)))
  else
    Lock.Commit(BytesOf(string.Join(NewLine, Lines) + NewLine));
end;

// The header of a line that also has an entry
function HeaderPart(const Line: string): string;
begin
  var Rest: string;
  ParseHeader(Line.TrimLeft, '', 0, Rest);
  Result := Copy(Line, 1, Length(Line) - Length(Rest));
end;

function EditConfigValues(const Path, Key: string; const Edit: TConfigEdit): Integer;
begin
  CheckConfigKey(Key);
  var Wanted := NormalizeKey(Key);
  var Section := Wanted.Substring(0, Wanted.LastIndexOf('.'));
  // Name as the user wrote it
  var Text := #9 + Key.Substring(Key.LastIndexOf('.') + 1) + ' = ' + QuoteValue(Edit.Value);
  var Lock := LockConfig(Path);
  var Lines := LoadLines(Path);
  var LastLine := '';
  if (Length(Lines) > 0) and not ReadText(Path).EndsWith(NewLine) then
    LastLine := Lines[High(Lines)];
  var IsOpen: TFunc<Boolean> :=
      function: Boolean
      begin
        Result := (LastLine <> '') and (Length(Lines) > 0) and (Lines[High(Lines)] = LastLine);
      end;
  var Parsed := ParseConfig(string.Join(NewLine, Lines), Path);
  var After := -1;
  var Found: TArray<Integer> := [];
  for var I := 0 to High(Parsed) do
  begin
    var Line := Parsed[I];
    if (Line.Section = Section) and (Line.IsHeader or Line.IsEntry) then
      After := Line.Last;
    if Line.IsEntry and (Line.Entry.Key = Wanted) and
        (not Assigned(Edit.Filter) or Edit.Filter(Line.Entry.Value)) then
      Found := Found + [I];
  end;
  Result := Length(Found);
  if (Result > 1) and not Edit.All or (Result = 0) and Edit.Unset then
    Exit;
  if Result = 0 then
  begin
    if After >= 0 then
      Lines := Copy(Lines, 0, After + 1) + [Text] + Copy(Lines, After + 1, Length(Lines))
    else
      Lines := Lines + [HeaderOf(Key.Substring(0, Key.LastIndexOf('.'))), Text];
    SaveLines(Lock, Lines, IsOpen());
    Exit;
  end;
  // From the end on, so that the numbers of the lines stay right
  for var J := High(Found) downto 0 do
  begin
    var Line := Parsed[Found[J]];
    var New: TArray<string> := [];
    var HasHeader := (Found[J] > 0) and Parsed[Found[J] - 1].IsHeader and
        (Parsed[Found[J] - 1].First = Line.First);
    if HasHeader then
      New := [HeaderPart(Lines[Line.First])];
    // The new value takes the place of the last one
    if not Edit.Unset and (J = High(Found)) then
      New := New + [Text];
    Lines := Copy(Lines, 0, Line.First) + New + Copy(Lines, Line.Last + 1, Length(Lines));
    if not Edit.Unset then
      Continue;
    // A section goes away with its last entry, unless something else is in it
    var Rest := ParseConfig(string.Join(NewLine, Lines), Path);
    var Start := -1;
    for var I := 0 to High(Rest) do
      if Rest[I].IsHeader and (Rest[I].First <= Line.First - Ord(not HasHeader)) then
        Start := Rest[I].First;
    if Start < 0 then
      Continue;
    var Stop := Start + 1;
    while (Stop < Length(Lines)) and (Lines[Stop].Trim = '') do
      Inc(Stop);
    if (Lines[Start].TrimRight = HeaderPart(Lines[Start]).TrimRight) and
        ((Stop = Length(Lines)) or Lines[Stop].TrimLeft.StartsWith('[')) then
      Lines := Copy(Lines, 0, Start) + Copy(Lines, Stop, Length(Lines));
  end;
  SaveLines(Lock, Lines, IsOpen());
end;

procedure SetConfigValue(const Path, Key, Value: string; Add: Boolean);
begin
  var Edit := Default(TConfigEdit);
  Edit.Value := Value;
  Edit.All := True;
  if Add then
    Edit.Filter :=
        function(const Old: string): Boolean
        begin
          Result := False;
        end;
  EditConfigValues(Path, Key, Edit);
end;

function UnsetConfigValue(const Path, Key: string): Boolean;
begin
  var Edit := Default(TConfigEdit);
  Edit.Unset := True;
  Edit.All := True;
  Result := EditConfigValues(Path, Key, Edit) > 0;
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
      var Rest := Lines[Item.First].Substring(Length(HeaderPart(Lines[Item.First]))).Trim;
      Lines[Item.First] := HeaderOf(NewSection);
      if Rest <> '' then
        Lines[Item.First] := Lines[Item.First] + NewLine + #9 + Rest;
      Result := True;
    end;
  if Result then
    SaveLines(Lock, Lines);
end;

end.
