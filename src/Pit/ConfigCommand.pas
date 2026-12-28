unit Pit.ConfigCommand;

// Shows and changes settings (git-config).

interface

procedure RegisterConfig;

implementation

uses
  Pit.Base,
  Pit.Command,
  Pit.Committing,
  Pit.Config,
  Pit.Dates,
  Pit.Files,
  Pit.Input,
  Pit.Oid,
  Pit.Output,
  Pit.Pager,
  Pit.Platform,
  Pit.Repo,
  Pit.Revisions,
  Pit.Wild,
  Pit.Worktrees,
  System.Generics.Collections,
  System.Generics.Defaults,
  System.RegularExpressions,
  System.SysUtils;

type
  TValueType = (Plain, Bool, Int, BoolOrInt, BoolOrString, Path, ExpiryDate, Color);

function TypeFrom(const Args: TArgs): TValueType;
begin
  Result := TValueType.Plain;
  if Args.Has('bool') then
    Exit(TValueType.Bool);
  if Args.Has('int') then
    Exit(TValueType.Int);
  if Args.Has('bool-or-int') then
    Exit(TValueType.BoolOrInt);
  if Args.Has('bool-or-str') then
    Exit(TValueType.BoolOrString);
  if Args.Has('path') then
    Exit(TValueType.Path);
  if Args.Has('expiry-date') then
    Exit(TValueType.ExpiryDate);
  case Args.Get('type') of
    '': ;
    'bool': Result := TValueType.Bool;
    'int': Result := TValueType.Int;
    'bool-or-int': Result := TValueType.BoolOrInt;
    'bool-or-str': Result := TValueType.BoolOrString;
    'path': Result := TValueType.Path;
    'expiry-date': Result := TValueType.ExpiryDate;
    'color': Result := TValueType.Color;
  else
    raise EPit.CreateFmt('unrecognized --type argument, %s', [Args.Get('type')]);
  end;
end;

// The escape sequence of `red bold` (git-config, "color")
function ColorSequence(const Text: string): string;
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
begin
  var Attributes := '';
  var Colors := '';
  var Count := 0;
  for var Item in Text.ToLower.Split([' ']) do
  begin
    var Word := Item;
    if Word = '' then
      Continue;
    var IsOff := Word.StartsWith('no');
    var Code := '';
    var Attribute := Word;
    if IsOff and (Word <> 'normal') then
      Attribute := Word.Substring(2).TrimLeft(['-']);
    case Attribute of
      'bold': Code := '1';
      'dim': Code := '2';
      'italic': Code := '3';
      'ul': Code := '4';
      'blink': Code := '5';
      'reverse': Code := '7';
      'strike': Code := '9';
    end;
    if Code <> '' then
    begin
      if IsOff then
        if (Code = '1') or (Code = '2') then
          Code := '22'
        else
          Code := '2' + Code;
      Attributes := Attributes + ';' + Code;
      Continue;
    end;
    if Word = 'reset' then
    begin
      Attributes := ';' + Attributes;
      Continue;
    end;
    // The first color is the one of the text, the second the background
    var Base := 30 + 10 * Count;
    Inc(Count);
    if Count > 2 then
      raise EPit.CreateFmt('unable to parse default color value', []);
    if Word = 'normal' then
      Continue;
    if Word = 'default' then
    begin
      Colors := Colors + ';' + (Base + 9).ToString;
      Continue;
    end;
    var Bright := 0;
    if Word.StartsWith('bright') then
    begin
      Bright := 60;
      Word := Word.Substring(6);
    end;
    var Known := False;
    for var I := 0 to High(Names) do
      if Names[I] = Word then
      begin
        Colors := Colors + ';' + (Base + Bright + I).ToString;
        Known := True;
      end;
    var Number: Integer;
    if not Known and TryStrToInt(Word, Number) and (Number >= -1) and (Number <= 255) then
    begin
      Known := True;
      if Number >= 16 then
        Colors := Colors + ';' + (Base + 8).ToString + ';5;' + Number.ToString
      else if Number >= 8 then
        Colors := Colors + ';' + (Base + 60 + Number - 8).ToString
      else if Number >= 0 then
        Colors := Colors + ';' + (Base + Number).ToString;
    end;
    if not Known and Word.StartsWith('#') and (Length(Word) = 7) and IsHex(Word.Substring(1)) then
    begin
      Known := True;
      Colors := Colors + ';' + (Base + 8).ToString + ';2';
      for var I := 0 to 2 do
        Colors := Colors + ';' +
            (HexDigit(Word[I * 2 + 2]) * 16 + HexDigit(Word[I * 2 + 3])).ToString;
    end;
    if not Known then
      raise EPit.CreateFmt('unable to parse default color value', []);
  end;
  Result := Attributes + Colors;
  if Result <> '' then
    Result := #27'[' + Result.Substring(1) + 'm';
end;

type
  TConfigTool = class(TRefObject)
  private
    FContext: TContext;
    FArgs: TArgs;
    FType: TValueType;
    FRepo: TRepo;
    FNames: TArray<string>;
    function FilePath: string;
    function HasFile: Boolean;
    function Load: TConfig;
    function OriginText(const Origin: string): string;
    function Convert(const Entry: TConfigEntry): string;
    function ConvertForFile(const Key, Value: string): string;
    procedure Show(const Entry: TConfigEntry; WithKey: Boolean);
    function FilterAt(Index: Integer): TValueFilter;
    function Get: Integer;
    function GetUrlMatch: Integer;
    function Change(Unset, All: Boolean): Integer;
  public
    constructor Create(const Context: TContext);
    function Run: Integer;
  end;

constructor TConfigTool.Create(const Context: TContext);
begin
  inherited Create;
  FContext := Context;
  FArgs := TArgs.Create(
    Context.Arguments,
    'global system local worktree f|file= blob= get get-all get-regexp get-urlmatch replace-all ' +
        'add unset unset-all rename-section remove-section l|list fixed-value e|edit get-color ' +
        'get-colorbool t|type= bool int bool-or-int bool-or-str path expiry-date no-type z|null ' +
        'name-only includes no-includes show-origin show-scope default='
  );
  FType := TypeFrom(FArgs);
  FNames := FArgs.All;
  try
    FRepo := Context.Repo;
  except
    on E: EPit do
    begin
      FRepo := nil;
      // Only a missing repository does not matter
      if not E.Message.StartsWith('not a git repository') then
        raise;
    end;
  end;
end;

function TConfigTool.HasFile: Boolean;
begin
  Result := False;
  for var Name in ['global', 'system', 'local', 'worktree', 'file', 'blob'] do
    Result := Result or FArgs.Has(Name);
end;

// The file that is meant, or the one of the repository
function TConfigTool.FilePath: string;
begin
  if FArgs.Has('file') then
    Exit(FContext.FullPath(FArgs.Get('file')));
  if FArgs.Has('global') then
  begin
    if GlobalConfigPath = '' then
      raise EPit.Create('$HOME not set');
    // The other place counts when only that file is there
    var Home := EnvVar('XDG_CONFIG_HOME');
    if Home = '' then
      Home := JoinPath(HomeDirectory, '.config');
    if not IsFile(GlobalConfigPath) and (EnvVar('GIT_CONFIG_GLOBAL') = '') and
        IsFile(JoinPath(Home, 'git/config')) then
      Exit(JoinPath(Home, 'git/config'));
    Exit(GlobalConfigPath);
  end;
  if FArgs.Has('system') then
    Exit(SystemConfigPath);
  if FRepo = nil then
    if FArgs.Has('local') or FArgs.Has('worktree') then
      raise EPit.Create('--local can only be used inside a git repository')
    else
      raise EPit.Create('not in a git directory');
  if FArgs.Has('worktree') then
  begin
    if FRepo.Config.GetBool('extensions.worktreeconfig', False) then
      Exit(FRepo.GitPath('config.worktree'));
    if Length(ListWorktrees(FRepo)) > 1 then
      raise EPit.Create(
        '--worktree cannot be used with multiple working trees unless the config'#10 +
            'extension worktreeConfig is enabled. Please read "CONFIGURATION FILE"'#10 +
            'section in "git help worktree" for details'
      );
  end;
  Result := FRepo.GitPath('config');
end;

function TConfigTool.Load: TConfig;
begin
  Result := TConfig.Create;
  Result.Base := FContext.Directory;
  if not HasFile then
  begin
    if (FRepo <> nil) and (FRepo.WorkTree <> '') then
      Result.Base := FRepo.WorkTree;
    Result.FollowsIncludes := not FArgs.Has('no-includes');
    if FRepo = nil then
      Result.LoadAll('')
    else
      Result.LoadAll(FRepo.GitPath('config'), FRepo.GitDir);
    Exit;
  end;
  Result.FollowsIncludes := FArgs.Has('includes');
  if FArgs.Has('blob') then
  begin
    Result.LoadText(
      TextOf(FRepo.Objects.ReadBlob(Resolve(FRepo, FArgs.Get('blob')))),
      'blob:' + FArgs.Get('blob')
    );
    Exit;
  end;
  var Scope := 'command';
  for var Name in ['global', 'system', 'local', 'worktree'] do
    if FArgs.Has(Name) then
      Scope := Name;
  if FArgs.Get('file') = '-' then
    Result.LoadText(TextOf(ReadInput), 'standard input:')
  else
  begin
    if FArgs.Has('list') and FArgs.Has('file') and not IsFile(FilePath) then
      raise EPit.CreateFmt(
        'unable to read config file ''%s'': No such file or directory',
        [FArgs.Get('file')]
      );
    Result.LoadScope(FilePath, Scope);
  end;
end;

function TConfigTool.OriginText(const Origin: string): string;
begin
  if Origin = '' then
    Exit('command line:');
  if Origin.StartsWith('blob:') or (Origin = 'standard input:') then
    Exit(Origin);
  if FArgs.Has('file') and (Origin = FilePath) then
    Exit('file:' + FArgs.Get('file'));
  // The repository as it is seen from the top of the work tree
  if (FRepo <> nil) and (FRepo.WorkTree <> '') and
      Origin.StartsWith(FRepo.WorkTree + '/') then
    Exit('file:' + Origin.Substring(Length(FRepo.WorkTree) + 1));
  if (FRepo <> nil) and (FRepo.WorkTree = '') and (FContext.Directory = FRepo.GitDir) and
      Origin.StartsWith(FRepo.GitDir + '/') then
    Exit('file:' + Origin.Substring(Length(FRepo.GitDir) + 1));
  Result := 'file:' + QuotePath(Origin);
end;

function BadNumber(const Tool: TConfigTool; const Entry: TConfigEntry): EPit;
begin
  var Place := '';
  if Entry.Origin <> '' then
    Place := ' in file ' + Tool.OriginText(Entry.Origin).Substring(5);
  Result := EPit.CreateFmt(
    'bad numeric config value ''%s'' for ''%s''%s: invalid unit',
    [Entry.Value, Entry.Key, Place]
  );
end;

function TConfigTool.Convert(const Entry: TConfigEntry): string;
begin
  Result := Entry.Value;
  var Flag: Boolean;
  var Number: Int64;
  case FType of
    TValueType.Bool:
    begin
      if Entry.Bare then
        Exit('true');
      if ParseConfigBool(Entry.Value, Flag) then
        Exit(LowerCase(Flag.ToString));
      if ParseConfigInt(Entry.Value, Number) then
        Exit(LowerCase((Number <> 0).ToString));
      raise EPit.CreateFmt(
        'bad boolean config value ''%s'' for ''%s''',
        [Entry.Value, Entry.Key]
      );
    end;
    TValueType.Int:
    begin
      if not ParseConfigInt(Entry.Value, Number) then
        raise BadNumber(Self, Entry);
      Result := Number.ToString;
    end;
    TValueType.BoolOrInt:
    begin
      if Entry.Bare then
        Exit('true');
      if ParseConfigInt(Entry.Value, Number) then
        Exit(Number.ToString);
      if not ParseConfigBool(Entry.Value, Flag) then
        raise BadNumber(Self, Entry);
      Result := LowerCase(Flag.ToString);
    end;
    TValueType.BoolOrString:
      if Entry.Bare then
        Result := 'true'
      else if ParseConfigBool(Entry.Value, Flag) then
        Result := LowerCase(Flag.ToString);
    TValueType.Path: Result := ExpandHome(Entry.Value);
    TValueType.ExpiryDate:
      case Entry.Value.ToLower of
        'never', 'false': Result := '0';
        'now', 'all': Result := '18446744073709551615';
      else
        Result := ParseDate(Entry.Value).Split([' '])[0];
      end;
    TValueType.Color: Result := ColorSequence(Entry.Value);
  end;
end;

// The value as it is written for the type
function TConfigTool.ConvertForFile(const Key, Value: string): string;
begin
  Result := Value;
  var Entry := Default(TConfigEntry);
  Entry.Key := Key;
  Entry.Value := Value;
  case FType of
    TValueType.Bool, TValueType.Int, TValueType.BoolOrInt, TValueType.BoolOrString:
      Result := Convert(Entry);
    TValueType.Color, TValueType.ExpiryDate: Convert(Entry);
  end;
end;

procedure TConfigTool.Show(const Entry: TConfigEntry; WithKey: Boolean);
begin
  var Stop: string := NewLine;
  var KeyEnd: string := ' ';
  var FieldEnd: string := #9;
  if FArgs.Has('null') then
  begin
    Stop := #0;
    KeyEnd := NewLine;
    FieldEnd := #0;
  end;
  var Line := '';
  if FArgs.Has('show-scope') then
    Line := Entry.Scope + FieldEnd;
  if FArgs.Has('show-origin') then
    Line := Line + OriginText(Entry.Origin) + FieldEnd;
  if FArgs.Has('list') and not FArgs.Has('null') then
    KeyEnd := '=';
  if WithKey or FArgs.Has('name-only') then
    Line := Line + Entry.Key;
  if not FArgs.Has('name-only') then
  begin
    var Value := Convert(Entry);
    if not WithKey then
      Line := Line + Value
    else if not Entry.Bare or (Value <> '') then
      Line := Line + KeyEnd + Value;
  end;
  Emit(Line + Stop);
end;

// The pattern for the values in the argument, or nil when there is none
function TConfigTool.FilterAt(Index: Integer): TValueFilter;
begin
  if Index > High(FNames) then
    Exit(nil);
  var Pattern := FNames[Index];
  if FArgs.Has('fixed-value') then
    Exit(
      function(const Value: string): Boolean
      begin
        Result := Value = Pattern;
      end
    );
  var IsNegated := Pattern.StartsWith('!');
  if IsNegated then
    Pattern := Pattern.Substring(1);
  var Expression: TRegEx;
  try
    Expression := TRegEx.Create(Pattern);
  except
    on Exception do
      raise EPit.CreateError('invalid pattern: ' + Pattern, 6);
  end;
  Result :=
      function(const Value: string): Boolean
      begin
        Result := Expression.IsMatch(Value) <> IsNegated;
      end;
end;

function TConfigTool.Get: Integer;
begin
  Result := 1;
  var Filter := FilterAt(1);
  var Last := Default(TConfigEntry);
  var IsPattern := FArgs.Has('get-regexp');
  var ShowsAll := IsPattern or FArgs.Has('get-all');
  var Wanted := '';
  var Expression := Default(TRegEx);
  if IsPattern then
  begin
    // The section and the name are compared in lower case
    var Pattern := FNames[0];
    var First := Pattern.IndexOf('.');
    var Final := Pattern.LastIndexOf('.');
    if First >= 0 then
      Pattern := Pattern.Substring(0, First).ToLower +
          Pattern.Substring(First, Final - First) + Pattern.Substring(Final).ToLower
    else
      Pattern := Pattern.ToLower;
    try
      Expression := TRegEx.Create(Pattern);
    except
      on Exception do
      begin
        Note('error: invalid key pattern: ' + FNames[0]);
        Exit(6);
      end;
    end;
  end
  else
  begin
    CheckConfigKey(FNames[0]);
    Wanted := NormalizeKey(FNames[0]);
  end;
  for var Entry in Load.Entries do
  begin
    if IsPattern then
    begin
      if not Expression.IsMatch(Entry.Key) then
        Continue;
    end
    else if Entry.Key <> Wanted then
      Continue;
    if Assigned(Filter) and not Filter(Entry.Value) then
      Continue;
    Result := 0;
    Last := Entry;
    if ShowsAll then
      Show(Entry, IsPattern);
  end;
  if (Result <> 0) and FArgs.Has('default') then
  begin
    Last.Key := Wanted;
    Last.Value := FArgs.Get('default');
    Result := 0;
    if ShowsAll then
      Show(Last, IsPattern);
  end;
  if (Result = 0) and not ShowsAll then
    Show(Last, False);
end;

// How well a section for an address fits: -1 for not at all
function UrlScore(const Pattern, Url: string): Integer;
begin
  var Scheme := Pattern.IndexOf('://');
  if (Scheme < 0) or not Url.ToLower.StartsWith(Pattern.Substring(0, Scheme + 3).ToLower) then
    Exit(-1);
  var Split: TFunc<string, TArray<string>> :=
      function(Text: string): TArray<string>
      begin
        var Rest := Text.Substring(Scheme + 3);
        var Slash := Rest.IndexOf('/');
        if Slash < 0 then
          Slash := Length(Rest);
        var Host := Rest.Substring(0, Slash);
        var User := '';
        if Host.Contains('@') then
        begin
          User := Host.Substring(0, Host.IndexOf('@'));
          Host := Host.Substring(Host.IndexOf('@') + 1);
        end;
        Result := [User, Host.ToLower, Rest.Substring(Slash).TrimRight(['/'])];
      end;
  var A := Split(Pattern);
  var B := Split(Url);
  if (A[0] <> '') and (A[0] <> B[0]) then
    Exit(-1);
  var HostScore := Length(A[1]) * 2 + 1;
  if A[1] <> B[1] then
  begin
    // `*` stands for one part of the name
    var X := A[1].Split(['.']);
    var Y := B[1].Split(['.']);
    if Length(X) <> Length(Y) then
      Exit(-1);
    for var I := 0 to High(X) do
      if (X[I] <> '*') and (X[I] <> Y[I]) then
        Exit(-1);
    Dec(HostScore);
  end;
  if (A[2] <> '') and (B[2] <> A[2]) and not B[2].StartsWith(A[2] + '/') then
    Exit(-1);
  Result := HostScore * 100000 + Length(A[2]) * 10 + Ord(A[0] <> '');
end;

function TConfigTool.GetUrlMatch: Integer;
begin
  Result := 1;
  var Section := FNames[0].ToLower;
  var Name := '';
  if Section.Contains('.') then
  begin
    Name := Section.Substring(Section.IndexOf('.') + 1);
    Section := Section.Substring(0, Section.IndexOf('.'));
  end;
  var Url := FNames[1];
  // The best value of each name
  var Best: TArray<TConfigEntry> := [];
  var Scores: TArray<Integer> := [];
  for var Entry in Load.Entries do
  begin
    if not Entry.Key.StartsWith(Section + '.') then
      Continue;
    var Dot := Entry.Key.LastIndexOf('.');
    var Own := Entry.Key.Substring(Dot + 1);
    if (Name <> '') and (Own <> Name) then
      Continue;
    var Score := 0;
    if Dot > Length(Section) then
      Score := UrlScore(Entry.Key.Substring(Length(Section) + 1, Dot - Length(Section) - 1), Url);
    if Score < 0 then
      Continue;
    var At := -1;
    for var I := 0 to High(Best) do
      if Best[I].Key = Section + '.' + Own then
        At := I;
    var Item := Entry;
    Item.Key := Section + '.' + Own;
    if At < 0 then
    begin
      Best := Best + [Item];
      Scores := Scores + [Score];
    end
    else if Score >= Scores[At] then
    begin
      Best[At] := Item;
      Scores[At] := Score;
    end;
  end;
  TArray.Sort<TConfigEntry>(
    Best,
    TComparer<TConfigEntry>.Construct(
      function(const X, Y: TConfigEntry): Integer
      begin
        Result := Ord(X.Key > Y.Key) - Ord(X.Key < Y.Key);
      end
    )
  );
  for var Item in Best do
  begin
    Show(Item, Name = '');
    Result := 0;
  end;
end;

// Sets or removes values
function TConfigTool.Change(Unset, All: Boolean): Integer;
begin
  Result := 0;
  var Key := FNames[0];
  CheckConfigKey(Key);
  var Edit := Default(TConfigEdit);
  Edit.Unset := Unset;
  Edit.All := All;
  if Unset then
    Edit.Filter := FilterAt(1)
  else
  begin
    Edit.Value := ConvertForFile(Key, FNames[1]);
    Edit.Filter := FilterAt(2);
    if FArgs.Has('add') then
      Edit.Filter :=
          function(const Value: string): Boolean
          begin
            Result := False;
          end;
  end;
  if FArgs.Get('file') = '-' then
    raise EPit.Create('writing to stdin is not supported');
  if FArgs.Has('blob') then
    raise EPit.Create('writing config blobs is not supported');
  if not IsDirectory(ParentOf(FilePath)) then
    raise EPit.CreateError(
      'could not lock config file ' + FArgs.Get('file', FilePath) + ': No such file or directory',
      255
    );
  var Count := EditConfigValues(FilePath, Key, Edit);
  if (Count > 1) and not All then
  begin
    Note('warning: ' + Key + ' has multiple values');
    if not Unset then
      Note(
        'error: cannot overwrite multiple values with a single value'#10 +
            '       Use a regexp, --add or --replace-all to change ' + Key + '.'
      );
    Exit(5);
  end;
  if Unset and (Count = 0) then
    Exit(5);
end;

function TConfigTool.Run: Integer;
begin
  Result := 0;
  var Files := 0;
  for var Name in ['global', 'system', 'local', 'worktree', 'file', 'blob'] do
    Inc(Files, Ord(FArgs.Has(Name)));
  if Files > 1 then
    raise EPit.CreateError('only one config file at a time', 129);
  var Action := '';
  for var Name in [
    'get',
    'get-all',
    'get-regexp',
    'get-urlmatch',
    'replace-all',
    'add',
    'unset',
    'unset-all',
    'rename-section',
    'remove-section',
    'list',
    'edit',
    'get-color',
    'get-colorbool'
  ] do
    if FArgs.Has(Name) then
    begin
      if Action <> '' then
        raise EPit.CreateError('only one action at a time', 129);
      Action := Name;
    end;
  // The newer form with verbs
  if (Action = '') and (Length(FNames) > 0) then
    case FNames[0] of
      'get', 'set', 'unset', 'list':
      begin
        Action := FNames[0];
        FNames := Copy(FNames, 1, Length(FNames));
      end;
    end;
  if Action = '' then
    case Length(FNames) of
      1: Action := 'get';
      2, 3: Action := 'set';
    else
      raise EPit.CreateError('usage: pit config [<options>] <name> [<value>]', 129);
    end;
  var CheckCount: TProc<Integer, Integer> :=
      procedure(Low, High: Integer)
      begin
        if (Length(FNames) >= Low) and (Length(FNames) <= High) then
          Exit;
        if Low = High then
          raise EPit.CreateError(
            Format('wrong number of arguments, should be %d', [Low]),
            129
          );
        raise EPit.CreateError(
          Format('wrong number of arguments, should be from %d to %d', [Low, High]),
          129
        );
      end;
  if CanPage and
      TArray.Contains<string>(['list', 'get-all', 'get-regexp', 'get-urlmatch'], Action) then
  begin
    var Settings := TConfig.Create;
    if FRepo <> nil then
      Settings := FRepo.Config
    else
      Settings.LoadAll('');
    StartPager(Settings, 'config');
  end;
  case Action of
    'list':
    begin
      CheckCount(0, 0);
      for var Entry in Load.Entries do
        Show(Entry, True);
    end;
    'get', 'get-all', 'get-regexp':
    begin
      CheckCount(1, 2);
      Result := Get;
    end;
    'get-urlmatch':
    begin
      CheckCount(2, 2);
      Result := GetUrlMatch;
    end;
    'set', 'add', 'replace-all':
    begin
      CheckCount(2, 3 - Ord(Action = 'add'));
      Result := Change(False, (Action = 'replace-all') or (Action = 'add'));
    end;
    'unset', 'unset-all':
    begin
      CheckCount(1, 2);
      Result := Change(True, Action = 'unset-all');
    end;
    'rename-section':
    begin
      CheckCount(2, 2);
      if (FNames[1] = '') or FNames[1].StartsWith('.') or
          not CharInSet(
            FNames[1][1],
            ['A'..'Z', 'a'..'z', '0'..'9']
          ) then
        raise EPit.CreateError('invalid section name: ' + FNames[1], 128);
      if not RenameConfigSection(FilePath, FNames[0], FNames[1]) then
        raise EPit.CreateFmt('no such section: %s', [FNames[0]]);
    end;
    'remove-section':
    begin
      CheckCount(1, 1);
      if not RemoveConfigSection(FilePath, FNames[0]) then
        raise EPit.CreateFmt('no such section: %s', [FNames[0]]);
    end;
    'edit':
    begin
      CheckCount(0, 0);
      var Path := FilePath;
      // As the user would name it
      if (FRepo <> nil) and not HasFile and (FContext.Directory = FRepo.WorkTree) then
        Path := '.git/config';
      if not IsFile(FContext.FullPath(Path)) then
        WriteText(FContext.FullPath(Path), '');
      RunEditor(Load, Path);
    end;
    'get-color':
    begin
      CheckCount(1, 2);
      var Text := '';
      if not Load.TryGet(FNames[0], Text) and (Length(FNames) = 2) then
        Text := FNames[1];
      Emit(ColorSequence(Text));
    end;
    'get-colorbool':
    begin
      CheckCount(1, 2);
      var Setting := Load.Get(FNames[0], Load.Get('color.ui', 'auto')).ToLower;
      var IsOn := (Setting = 'always') or
          ((Setting = 'auto') or (Setting = 'true')) and (Length(FNames) = 2) and
          (FNames[1] = 'true') and (EnvVar('TERM') <> 'dumb') and (EnvVar('TERM') <> '');
      if Length(FNames) = 2 then
        EmitLine(LowerCase(IsOn.ToString))
      else
        Result := Ord(not IsOn);
    end;
  end;
end;

function RunConfig(const Context: TContext): Integer;
begin
  Result := TConfigTool.Create(Context).Run;
end;

procedure RegisterConfig;
begin
  RegisterCommand('config', 'Show and change settings', RunConfig);
end;

end.
