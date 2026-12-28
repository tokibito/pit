unit Pit.Credentials;

// Names and passwords for servers (gitcredentials, git-credential): asks the helpers of the
// configuration and then the user. `store` and `cache` are part of pit, so that they work without
// git.

interface

uses
  Pit.Base,
  Pit.Config;

type
  TCredential = class(TRefObject)
  private
    FHelpers: TArray<string>;
    FConfig: TConfig;
    FConfigured: Boolean;
    // Takes what applies to the URL from the configuration
    procedure Configure;
    procedure RunHelper(const Helper, Action: string);
    procedure RunHelpers(const Action: string);
    function Ask(const What: string; Hidden: Boolean): string;
  public
    Protocol: string;
    Host: string;
    HasHost: Boolean;
    Path: string;
    User: string;
    Password: string;
    // Seconds since 1970, or 0
    Expiry: Int64;
    RefreshToken: string;
    // The headers `WWW-Authenticate` of the server
    Challenges: TArray<string>;
    Quit: Boolean;
    constructor Create(const AConfig: TConfig);
    procedure SetUrl(const Url: string);
    // Reads lines `key=value` up to an empty one. False when one of them is wrong
    function Read(const Text: string): Boolean;
    function ToText: string;
    // `https://user@host/path`, for questions
    function Description: string;
    // Gets both the name and the password, or raises
    procedure Fill;
    procedure Approve;
    // Forgets the password here and in the helpers
    procedure Reject;
  end;

procedure RegisterCredentials;

implementation

uses
  Pit.Command,
  Pit.Files,
  Pit.Output,
  Pit.Platform,
  Pit.Urls,
  Puy.Console,
  Puy.Net.Sockets,
  Puy.OS,
  Puy.Process,
  Puy.Time,
  System.Classes,
  System.IOUtils,
  System.SysUtils;

function NowSeconds: Int64;
begin
  Result := TInstant.Now.ToUnixSeconds;
end;

{ store }

function StorePaths(const Given: string): TArray<string>;
begin
  if Given <> '' then
    Exit([Given]);
  var Folder := EnvVar('XDG_CONFIG_HOME');
  if Folder = '' then
    Folder := JoinPath(HomeDirectory, '.config');
  Result := [JoinPath(HomeDirectory, '.git-credentials'), JoinPath(Folder, 'git/credentials')];
end;

function MatchesStored(const Wanted: TCredential; const Line: string; out Stored: TUrl): Boolean;
begin
  if not TUrl.TryParse(Line, Stored) then
    Exit(False);
  Result := Stored.HasUser and Stored.HasPassword and
      ((Wanted.Protocol = '') or (Wanted.Protocol = Stored.Scheme)) and
      (not Wanted.HasHost or (Wanted.Host.ToLower = PercentDecode(Stored.Host))) and
      ((Wanted.Path = '') or (Wanted.Path = PercentDecode(Stored.Path))) and
      ((Wanted.User = '') or (Wanted.User = Stored.User));
end;

function StoreLines(const Path: string): TArray<string>;
begin
  Result := [];
  if not IsFile(Path) then
    Exit;
  var Text := Chomp(ReadText(Path));
  if Text <> '' then
    Result := Text.Split([NewLine]);
end;

// Lines that match are replaced by Line, which goes to the start; empty to remove only
procedure RewriteStore(const Path: string; const Wanted: TCredential; const Line: string);
const
  Timeout = 1000;
begin
  MakeDirectories(ParentOf(Path));
  var Lock := TLockFile.Create(Path, Timeout);
  var Kept: TArray<string> := [];
  if Line <> '' then
    Kept := [Line];
  var Lines := StoreLines(Path);
  var Url: TUrl;
  for var Item in Lines do
    if not MatchesStored(Wanted, Item, Url) then
      Kept := Kept + [Item];
  if (Line = '') and (Length(Kept) = Length(Lines)) then
  begin
    Lock.Release;
    Exit;
  end;
  var Contents: TBytes := [];
  if Length(Kept) > 0 then
    Contents := BytesOf(string.Join(NewLine, Kept) + NewLine);
  // Only the owner may read the file, already before anything is in it
  if not IsWindows then
    TFile.SetPermissions(
      Path + '.lock',
      [TFilePermission.fpOwnerRead, TFilePermission.fpOwnerWrite]
    );
  Lock.Commit(Contents);
end;

procedure RunStore(const Item: TCredential; const Action, Given: string);
begin
  var Paths := StorePaths(Given);
  case Action of
    'get':
      for var Path in Paths do
        for var Line in StoreLines(Path) do
        begin
          var Found: TUrl;
          if not MatchesStored(Item, Line, Found) then
            Continue;
          Item.User := Found.User;
          Item.Password := Found.Password;
          Exit;
        end;
    'store':
    begin
      if (Item.Protocol = '') or not Item.HasHost and (Item.Path = '') or (Item.User = '') or
          (Item.Password = '') then
        Exit;
      var Line := Item.Protocol + '://' + PercentEncode(Item.User) + ':' +
          PercentEncode(Item.Password) + '@' + PercentEncode(Item.Host);
      if Item.Path <> '' then
        Line := Line + '/' + PercentEncode(Item.Path, '/?');
      // The first file that exists, else the first one
      var Target := Paths[0];
      for var Path in Paths do
        if IsFile(Path) then
        begin
          Target := Path;
          Break;
        end;
      RewriteStore(Target, Item, Line);
    end;
    'erase':
      if (Item.Protocol <> '') or Item.HasHost or (Item.Path <> '') or (Item.User <> '') then
        for var Path in Paths do
          if IsFile(Path) then
            RewriteStore(Path, Item, '');
  end;
end;

{ cache }

const
  MaxSocketPath = 100;

function CacheSocket: string;
begin
  var Old := JoinPath(HomeDirectory, '.git-credential-cache');
  if IsDirectory(Old) then
    Exit(Old + '/socket');
  Result := EnvVar('XDG_CACHE_HOME');
  if Result = '' then
    Result := JoinPath(HomeDirectory, '.cache');
  Result := JoinPath(Result, 'git/credential/socket');
end;

// The path of a socket has room for about 100 bytes: a longer one is used from its directory
function ConnectTo(const Socket: string): TUnixClient;
begin
  if Length(BytesOf(Socket)) <= MaxSocketPath then
    Exit(TUnixClient.Connect(Socket, 5000));
  var Here := TDirectory.GetCurrentDirectory;
  TDirectory.SetCurrentDirectory(ParentOf(Socket));
  try
    Result := TUnixClient.Connect(NameOf(Socket), 5000);
  finally
    TDirectory.SetCurrentDirectory(Here);
  end;
end;

// Sends a request to the daemon and returns its answer. False when there is no daemon.
function AskCache(const Socket, Text: string; out Answer: string): Boolean;
begin
  Answer := '';
  Result := False;
  try
    var Client := ConnectTo(Socket);
    var Bytes := BytesOf(Text);
    Client.WriteBuffer(Bytes, 0, Length(Bytes));
    Client.ShutdownWrite;
    var Target := TMemoryStream.Create;
    var Buffer: TBytes;
    SetLength(Buffer, 4096);
    while True do
    begin
      var Got := Client.Read(Buffer, 0, Length(Buffer));
      if Got <= 0 then
        Break;
      Target.WriteBuffer(Buffer, 0, Got);
    end;
    Answer := TextOf(Target.ToBytes);
    Result := True;
  except
    on EInOutError do
      Exit(False);
  end;
end;

procedure StartCacheDaemon(const Socket: string);
begin
  var Folder := ParentOf(Socket);
  MakeDirectories(Folder);
  TFile.SetPermissions(
    Folder,
    [TFilePermission.fpOwnerRead, TFilePermission.fpOwnerWrite, TFilePermission.fpOwnerExecute]
  );
  var Child := TCommand.CreateSelf
      .Args(['credential-cache--daemon', Socket])
      .Stdin(TStdio.Null)
      .Stdout(TStdio.Pipe)
      .Stderr(TStdio.Null)
      .NewProcessGroup
      .Spawn;
  // It says `ok` when it listens
  var Buffer: TBytes;
  SetLength(Buffer, 3);
  if Child.Stdout.Read(Buffer, 0, 3) <= 0 then
    raise EPit.Create('unable to start the cache daemon');
end;

procedure RunCache(const Item: TCredential; const Action, GivenSocket: string; Timeout: Integer);
begin
  if IsWindows then
    raise EPit.Create('credential-cache unavailable; no unix socket support');
  var Socket := GivenSocket;
  if Socket = '' then
    Socket := CacheSocket;
  var Text := 'action=' + Action + #10'timeout=' + Timeout.ToString + NewLine + Item.ToText;
  var Answer: string;
  case Action of
    'exit', 'get', 'erase':
    begin
      if AskCache(Socket, Text, Answer) and (Action = 'get') then
        Item.Read(Answer);
    end;
    'store':
      if not AskCache(Socket, Text, Answer) then
      begin
        StartCacheDaemon(Socket);
        if not AskCache(Socket, Text, Answer) then
          raise EPit.Create('unable to connect to cache daemon');
      end;
  end;
end;

type
  TCached = record
    Item: TCredential;
    Until_: Int64;
  end;

function SameTarget(const Wanted, Known: TCredential): Boolean;
begin
  Result := (Wanted.Protocol = Known.Protocol) and (Wanted.Host = Known.Host) and
      ((Wanted.Path = '') or (Wanted.Path = Known.Path)) and
      ((Wanted.User = '') or (Wanted.User = Known.User));
end;

function RunCacheDaemon(const Context: TContext): Integer;
const
  FirstWait = 30;
begin
  Result := 0;
  if Length(Context.Arguments) <> 1 then
    raise EPit.CreateError('usage: pit credential-cache--daemon <socket_path>', 129);
  var Socket := Context.Arguments[0];
  if Length(BytesOf(Socket)) > MaxSocketPath then
  begin
    TDirectory.SetCurrentDirectory(ParentOf(Socket));
    Socket := NameOf(Socket);
  end;
  RemoveFile(Socket);
  var Listener := TUnixListener.Listen(Socket);
  EmitLine('ok');
  FlushOutput;
  var Known: TArray<TCached> := [];
  // It ends when nothing is left to keep
  var Ends := NowSeconds + FirstWait;
  while True do
  begin
    var Left: TArray<TCached> := [];
    for var Entry in Known do
      if Entry.Until_ > NowSeconds then
      begin
        Left := Left + [Entry];
        if Entry.Until_ > Ends then
          Ends := Entry.Until_;
      end;
    Known := Left;
    if (Length(Known) = 0) and (NowSeconds >= Ends) then
      Break;
    var Wake := Ends;
    for var Entry in Known do
      if Entry.Until_ < Wake then
        Wake := Entry.Until_;
    var Client: TUnixClient := nil;
    try
      Client := Listener.Accept(Integer((Wake - NowSeconds) * 1000 + 100));
    except
      on ETimeoutError do
        Continue;
    end;
    try
      Client.ReadTimeout := 5000;
      var Source := TMemoryStream.Create;
      var Buffer: TBytes;
      SetLength(Buffer, 4096);
      while True do
      begin
        var Got := Client.Read(Buffer, 0, Length(Buffer));
        if Got <= 0 then
          Break;
        Source.WriteBuffer(Buffer, 0, Got);
      end;
      var Text := TextOf(Source.ToBytes);
      var Item := TCredential.Create(nil);
      var Action := '';
      var Timeout := 900;
      for var Line in Text.Split([NewLine]) do
        if Line.StartsWith('action=') then
          Action := Line.Substring(7)
        else if Line.StartsWith('timeout=') then
          Timeout := StrToIntDef(Line.Substring(8), 900);
      Item.Read(Text);
      if Action = 'exit' then
      begin
        Client.Close;
        Break;
      end;
      var Answer := '';
      Left := [];
      for var Entry in Known do
        if not SameTarget(Item, Entry.Item) then
          Left := Left + [Entry]
        else if Action = 'get' then
        begin
          Left := Left + [Entry];
          if Answer = '' then
            Answer := 'username=' + Entry.Item.User + #10'password=' + Entry.Item.Password +
                NewLine;
        end;
      Known := Left;
      if (Action = 'store') and (Item.User <> '') and (Item.Password <> '') then
      begin
        var Entry := Default(TCached);
        Entry.Item := Item;
        Entry.Until_ := NowSeconds + Timeout;
        Known := Known + [Entry];
      end
      else if (Action = 'erase') and (Length(Known) = 0) then
        Ends := NowSeconds;
      var Bytes := BytesOf(Answer);
      Client.WriteBuffer(Bytes, 0, Length(Bytes));
      Client.Close;
    except
      // One client that fails does not end the others
      on EInOutError do
        Continue;
    end;
  end;
  Listener.Close;
  RemoveFile(Socket);
end;

{ TCredential }

constructor TCredential.Create(const AConfig: TConfig);
begin
  inherited Create;
  FConfig := AConfig;
end;

procedure TCredential.SetUrl(const Url: string);
begin
  var Parts: TUrl;
  if not TUrl.TryParse(Url, Parts) then
  begin
    Note('warning: url has no scheme: ' + Url);
    raise EPit.Create('credential url cannot be parsed: ' + Url);
  end;
  Protocol := Parts.Scheme;
  Host := PercentDecode(Parts.Host);
  HasHost := True;
  User := Parts.User;
  Password := Parts.Password;
  Path := PercentDecode(Parts.Path);
  while Path.EndsWith('/') do
    Path := Path.Substring(0, Length(Path) - 1);
  // The lines of the protocol cannot have them
  if (Protocol + Host + User + Password + Path).IndexOfAny([#10, #0]) >= 0 then
    raise EPit.Create('credential url cannot be parsed: ' + PercentEncode(Url, ':/@%?=&'));
end;

function TCredential.Read(const Text: string): Boolean;
begin
  for var Line in Text.Split([NewLine]) do
  begin
    var Item := Line.TrimRight([#13]);
    if Item = '' then
      Break;
    var Equal := Item.IndexOf('=');
    if Equal < 0 then
    begin
      Note('warning: invalid credential line: ' + Item);
      Exit(False);
    end;
    var Value := Item.Substring(Equal + 1);
    case Item.Substring(0, Equal) of
      'protocol': Protocol := Value;
      'host':
      begin
        Host := Value;
        HasHost := True;
      end;
      'path': Path := Value;
      'username': User := Value;
      'password': Password := Value;
      'password_expiry_utc': Expiry := StrToInt64Def(Value, 0);
      'oauth_refresh_token': RefreshToken := Value;
      'wwwauth[]':
        if Value = '' then
          Challenges := []
        else
          Challenges := Challenges + [Value];
      'url': SetUrl(Value);
      'quit': Quit := (Value = '1') or (Value.ToLower = 'true');
    end;
  end;
  Result := True;
end;

function TCredential.ToText: string;
begin
  Result := '';
  if Protocol <> '' then
    Result := Result + 'protocol=' + Protocol + NewLine;
  if HasHost then
    Result := Result + 'host=' + Host + NewLine;
  if Path <> '' then
    Result := Result + 'path=' + Path + NewLine;
  if User <> '' then
    Result := Result + 'username=' + User + NewLine;
  if Password <> '' then
    Result := Result + 'password=' + Password + NewLine;
  if RefreshToken <> '' then
    Result := Result + 'oauth_refresh_token=' + RefreshToken + NewLine;
  if Expiry <> 0 then
    Result := Result + 'password_expiry_utc=' + Expiry.ToString + NewLine;
  for var Item in Challenges do
    Result := Result + 'wwwauth[]=' + Item + NewLine;
end;

function TCredential.Description: string;
begin
  Result := Protocol + '://';
  if User <> '' then
    Result := Result + PercentEncode(User, '', True) + '@';
  Result := Result + Host;
  if Path <> '' then
    Result := Result + '/' + PercentEncode(Path, '/', True);
end;

// Whether `credential.PATTERN.name` applies. Unlike for http the parts can be left out.
function AppliesTo(const Item: TCredential; const Pattern: string): Boolean;
begin
  var Text := Pattern;
  if not Text.Contains('://') then
    Text := Item.Protocol + '://' + Text;
  var Url := Item.Protocol + '://';
  if Item.User <> '' then
    Url := Url + PercentEncode(Item.User) + '@';
  Url := Url + Item.Host + '/' + PercentEncode(Item.Path, '/');
  var Weight: Int64;
  Result := MatchesUrl(Text, Url, Weight);
end;

procedure TCredential.Configure;
begin
  if FConfigured then
    Exit;
  FConfigured := True;
  if Protocol = '' then
    raise EPit.Create('refusing to work with credential missing protocol field');
  if not HasHost then
    raise EPit.Create('refusing to work with credential missing host field');
  var KeepsPath := False;
  var Name := '';
  if FConfig <> nil then
    for var Entry in FConfig.Entries do
    begin
      if not Entry.Key.StartsWith('credential.') then
        Continue;
      var Dot := Entry.Key.LastIndexOf('.');
      if (Dot > 10) and not AppliesTo(Self, Entry.Key.Substring(11, Dot - 11)) then
        Continue;
      case Entry.Key.Substring(Dot + 1) of
        'helper':
          // An empty one drops those before
          if Entry.Value = '' then
            FHelpers := []
          else
            FHelpers := FHelpers + [Entry.Value];
        'username': Name := Entry.Value;
        'usehttppath':
          if Entry.Bare then
            KeepsPath := True
          else
            ParseConfigBool(Entry.Value, KeepsPath);
      end;
    end;
  if User = '' then
    User := Name;
  if ((Protocol = 'http') or (Protocol = 'https')) and not KeepsPath then
    Path := '';
end;

// The program of a helper called NAME. git has its own ones in a directory that is not in PATH.
function HelperProgram(const Name: string): string;
begin
  Result := FindProgram('git-credential-' + Name);
  if Result <> '' then
    Exit;
  var Folders: TArray<string> := [
    EnvVar('GIT_EXEC_PATH'),
    '/usr/lib/git-core',
    '/usr/libexec/git-core',
    '/usr/local/libexec/git-core',
    '/opt/homebrew/opt/git/libexec/git-core',
    '/Library/Developer/CommandLineTools/usr/libexec/git-core',
    '/Applications/Xcode.app/Contents/Developer/usr/libexec/git-core'
  ];
  if IsWindows then
  begin
    var Base := SlashPath(EnvVar('ProgramFiles')) + '/Git/mingw64/';
    Folders := [EnvVar('GIT_EXEC_PATH'), Base + 'bin', Base + 'libexec/git-core'];
  end;
  for var Folder in Folders do
    if Folder <> '' then
    begin
      Result := FindProgram(SlashPath(Folder) + '/git-credential-' + Name);
      if Result <> '' then
        Exit;
    end;
end;

procedure TCredential.RunHelper(const Helper, Action: string);
begin
  var Command: TCommand := nil;
  if Helper.StartsWith('!') then
    Command := ShellCommand(Helper.Substring(1), [Action])
  else if IsRooted(Helper) then
    Command := ShellCommand(Helper, [Action])
  else
  begin
    var Words := SplitCommandLine(Helper);
    if Length(Words) = 0 then
      Exit;
    var Rest := Copy(Words, 1, Length(Words));
    // `~` is left to the shell otherwise
    for var I := 0 to High(Rest) do
      if Rest[I].StartsWith('--file=~') then
        Rest[I] := '--file=' + ExpandHome(Rest[I].Substring(7))
      else
        Rest[I] := ExpandHome(Rest[I]);
    if Words[0] = 'store' then
    begin
      var Args := TArgs.Create(Rest, 'file=');
      RunStore(Self, Action, Args.Get('file'));
      Exit;
    end;
    if (Words[0] = 'cache') and not IsWindows then
    begin
      var Args := TArgs.Create(Rest, 'timeout= socket=');
      RunCache(Self, Action, Args.Get('socket'), Args.GetInt('timeout', 900));
      Exit;
    end;
    var Path := HelperProgram(Words[0]);
    if Path = '' then
    begin
      Note('git: ''credential-' + Words[0] + ''' is not a git command. See ''git --help''.');
      Exit;
    end;
    Command := TCommand.Create(Path).Args(Rest + [Action]);
  end;
  var Io := TStdio.Null;
  if Action = 'get' then
    Io := TStdio.Pipe;
  var Outcome := Command
      .Stdin(TStdio.Pipe)
      .Stdout(Io)
      .Stderr(TStdio.Inherit)
      .Spawn
      .Communicate(BytesOf(ToText));
  if (Action = 'get') and Outcome.Status.Success then
    Read(Outcome.StdoutText);
end;

procedure TCredential.RunHelpers(const Action: string);
begin
  for var Helper in FHelpers do
  begin
    try
      RunHelper(Helper, Action);
    except
      // A helper that does not work only means one question more
      on E: EPit do
        Note('error: ' + E.Message);
      on E: EInOutError do
        Note('error: cannot run ' + Helper + ': ' + E.Message);
    end;
    if Action <> 'get' then
      Continue;
    if (Expiry <> 0) and (Expiry <= NowSeconds) then
    begin
      Password := '';
      Expiry := 0;
    end;
    if Quit then
      raise EPit.CreateFmt('credential helper ''%s'' told us to quit', [Helper]);
    if (User <> '') and (Password <> '') then
      Exit;
  end;
end;

// A line from the terminal. What is typed is not shown when Hidden is set.
function ReadFromTerminal(const Question: string; Hidden: Boolean): string;
begin
  FlushOutput;
  Write(ErrOutput, Question);
  if not Hidden then
    Exit(TConsole.ReadLine.TrimRight([#13]));
  var Typed: TBytes := [];
  var Canceled := False;
  TConsole.WithRawMode(
    procedure
    begin
      var Buffer: TBytes;
      SetLength(Buffer, 1);
      while TConsole.Input.Read(Buffer, 0, 1) = 1 do
        case Buffer[0] of
          10, 13: Break;
          8, 127:
          begin
            // A whole character of UTF-8
            while (Length(Typed) > 0) and (Typed[High(Typed)] and $C0 = $80) do
              Typed := Copy(Typed, 0, Length(Typed) - 1);
            Typed := Copy(Typed, 0, Length(Typed) - 1);
          end;
          21: Typed := [];
          3, 4:
          begin
            Canceled := True;
            Break;
          end;
        else
          Typed := Typed + [Buffer[0]];
        end;
    end,
    [TRawModeOption.CtrlCAsByte]
  );
  WriteLn(ErrOutput);
  if Canceled then
    raise EPit.CreateSilent(130);
  Result := TextOf(Typed);
end;

function TCredential.Ask(const What: string; Hidden: Boolean): string;
begin
  var Question := What + ' for ''' + Description + ''': ';
  var Program_ := EnvVar('GIT_ASKPASS');
  if (Program_ = '') and (FConfig <> nil) then
    Program_ := ExpandHome(FConfig.Get('core.askpass'));
  if Program_ = '' then
    Program_ := EnvVar('SSH_ASKPASS');
  if Program_ <> '' then
    try
      var Outcome := TCommand.Create(Program_)
          .Args([Question])
          .Stdin(TStdio.Null)
          .Stdout(TStdio.Pipe)
          .Stderr(TStdio.Inherit)
          .Spawn
          .Communicate;
      if Outcome.Status.Success then
        Exit(FirstLine(Outcome.StdoutText).TrimRight([#13]));
      Note('error: unable to read askpass response from ''' + Program_ + '''');
    except
      on E: EInOutError do
        Note('error: cannot run ' + Program_ + ': ' + E.Message);
    end;
  var Allowed := True;
  if HasEnvVar('GIT_TERMINAL_PROMPT') then
    if not ParseConfigBool(EnvVar('GIT_TERMINAL_PROMPT'), Allowed) then
      Allowed := True;
  if not Allowed then
    raise EPit.CreateFmt(
      'could not read %s for ''%s'': terminal prompts disabled',
      [What, Description]
    );
  // The echo can only be turned off for the standard input
  if not TConsole.IsTerminal(TStandardStream.Input) then
    raise EPit.CreateFmt(
      'could not read %s for ''%s'': No such device or address',
      [What, Description]
    );
  Result := ReadFromTerminal(Question, Hidden);
end;

procedure TCredential.Fill;
begin
  if (User <> '') and (Password <> '') then
    Exit;
  Configure;
  RunHelpers('get');
  if (User <> '') and (Password <> '') then
    Exit;
  if User = '' then
    User := Ask('Username', False);
  if Password = '' then
    Password := Ask('Password', True);
  if (User = '') and (Password = '') then
    raise EPit.Create('unable to get password from user');
end;

procedure TCredential.Approve;
begin
  if (User = '') or (Password = '') or (Expiry <> 0) and (Expiry <= NowSeconds) then
    Exit;
  Configure;
  RunHelpers('store');
end;

procedure TCredential.Reject;
begin
  Configure;
  RunHelpers('erase');
  User := '';
  Password := '';
  Expiry := 0;
  RefreshToken := '';
end;

{ Commands }

function ReadAll: string;
begin
  var Target := TMemoryStream.Create;
  var Buffer: TBytes;
  SetLength(Buffer, 4096);
  while True do
  begin
    var Got := TConsole.Input.Read(Buffer, 0, Length(Buffer));
    if Got <= 0 then
      Break;
    Target.WriteBuffer(Buffer, 0, Got);
  end;
  Result := TextOf(Target.ToBytes);
end;

// The lines up to an empty one, so that a terminal can be asked for more after them
function ReadRequest: string;
begin
  if not TConsole.IsTerminal(TStandardStream.Input) then
    Exit(ReadAll);
  Result := '';
  while True do
  begin
    var Line := TConsole.ReadLine;
    if Line = '' then
      Break;
    Result := Result + Line + NewLine;
  end;
end;

function RunCredential(const Context: TContext): Integer;
begin
  Result := 0;
  var Action := '';
  if Length(Context.Arguments) = 1 then
    Action := Context.Arguments[0];
  if (Action <> 'fill') and (Action <> 'approve') and (Action <> 'reject') then
    raise EPit.CreateError('usage: pit credential (fill|approve|reject)', 129);
  var Item := TCredential.Create(Context.Config);
  if not Item.Read(ReadRequest) then
    raise EPit.Create('unable to read credential from stdin');
  case Action of
    'fill':
    begin
      Item.Fill;
      Emit(Item.ToText);
    end;
    'approve': Item.Approve;
  else
    Item.Reject;
  end;
end;

function RunCredentialStore(const Context: TContext): Integer;
begin
  Result := 0;
  var Args := TArgs.Create(Context.Arguments, 'file=');
  if Length(Args.All) <> 1 then
    raise EPit.CreateError('usage: pit credential-store [<options>] <action>', 129);
  var Item := TCredential.Create(nil);
  if not Item.Read(ReadAll) then
    raise EPit.Create('unable to read credential');
  var Path := Args.Get('file');
  if Path <> '' then
    Path := Context.FullPath(Path);
  RunStore(Item, Args.All[0], Path);
  if (Args.All[0] = 'get') and (Item.Password <> '') then
    Emit('username=' + Item.User + #10'password=' + Item.Password + NewLine);
end;

function RunCredentialCache(const Context: TContext): Integer;
begin
  Result := 0;
  var Args := TArgs.Create(Context.Arguments, 'timeout= socket=');
  if Length(Args.All) <> 1 then
    raise EPit.CreateError('usage: pit credential-cache [<options>] <action>', 129);
  var Item := TCredential.Create(nil);
  if Args.All[0] <> 'exit' then
    if not Item.Read(ReadAll) then
      raise EPit.Create('unable to read credential');
  RunCache(Item, Args.All[0], Args.Get('socket'), Args.GetInt('timeout', 900));
  if (Args.All[0] = 'get') and (Item.Password <> '') then
    Emit('username=' + Item.User + #10'password=' + Item.Password + NewLine);
end;

procedure RegisterCredentials;
begin
  RegisterCommand('credential', 'Get and keep names and passwords', RunCredential);
  RegisterCommand('credential-store', 'Keep passwords in a file', RunCredentialStore);
  RegisterCommand('credential-cache', 'Keep passwords in memory for a while', RunCredentialCache);
  RegisterCommand('credential-cache--daemon', 'The process that has them', RunCacheDaemon);
end;

end.
