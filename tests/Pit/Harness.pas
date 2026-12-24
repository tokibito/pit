unit Pit.Harness;

// Runs git and pit side by side in temporary directories and compares what they leave behind.
// git is only used here, never by pit itself.

interface

uses
  System.SysUtils;

type
  TRunResult = record
    Code: Integer;
    Output: string;
    Error: string;
    function Text: string;
  end;

  // A mismatch between git and pit
  EMismatch = class(Exception);

  // A temporary directory with a home, and the environment both programs get
  TSandbox = class(TRefObject)
  private
    FRoot: string;
    FClock: Int64;
    FEnvironment: TArray<string>;
    function RunProgram(
      const Name, Directory: string;
      const Args: TArray<string>;
      const Input: TBytes
    ): TRunResult;
  public
    constructor Create;
    destructor Destroy; override;
    // Moves the time of the commits on
    procedure Tick(Seconds: Integer = 1);
    procedure SetVariable(const Name, Value: string);
    function Git(
      const Directory: string;
      const Args: TArray<string>;
      const Input: string = ''
    ): TRunResult;
    function Pit(
      const Directory: string;
      const Args: TArray<string>;
      const Input: string = ''
    ): TRunResult;
    function Tool(const Name, Directory: string; const Args: TArray<string>): TRunResult;
    // A path in the sandbox
    function PathOf(const Name: string): string;
    procedure WriteFile(const Name, Contents: string);
    procedure WriteBytes(const Name: string; const Contents: TBytes);
    function ReadFile(const Name: string): string;
    property Root: string read FRoot;
  end;

  // Two repositories, `g` changed by git and `p` changed by pit
  TPair = class(TRefObject)
  private
    FSandbox: TSandbox;
    FHistory: TArray<string>;
    procedure Init(const Args: TArray<string>);
    procedure Fail(const Message: string);
  public
    // Compares the standard output too
    CompareOutput: Boolean;
    CompareReflogs: Boolean;
    constructor Create; overload;
    constructor Create(const InitArgs: TArray<string>); overload;
    // Runs the same command with both and compares the results. Returns the one of git.
    function Run(const Args: TArray<string>; const Input: string = ''): TRunResult;
    // The arguments separated by spaces
    function Do_(const Line: string): TRunResult;
    // As Do_, for a command that must succeed
    function Ok(const Line: string): TRunResult;
    procedure Write(const Name, Contents: string);
    procedure WriteBytes(const Name: string; const Contents: TBytes);
    procedure Remove(const Name: string);
    procedure SetMode(const Name, Mode: string);
    procedure Link(const Target, Name: string);
    // Compares index, references, HEAD, files and logs
    procedure Compare;
    procedure Fsck;
    function Has(const Name: string): Boolean;
    property Sandbox: TSandbox read FSandbox;
    // What was done, as a shell script
    property History: TArray<string> read FHistory;
  end;

// The program under test: PIT_BIN, or the one `puy build` has made
function PitProgram: string;

implementation

uses
  Puy.OS,
  Puy.Process,
  Puy.Random,
  System.Generics.Collections,
  System.IOUtils;

function PitProgram: string;
begin
  Result := GetEnvironmentVariable('PIT_BIN');
  if Result = '' then
    Result := TPath.GetFullPath('dist/linux-x64/pit');
  if not FileExists(Result) then
    raise Exception.Create('build pit first (puy build): there is no ' + Result);
end;

function TRunResult.Text: string;
begin
  Result := Output.Trim;
end;

{ TSandbox }

constructor TSandbox.Create;
begin
  inherited Create;
  FRoot := TPath.Combine(
    TPath.GetTempPath,
    'pit-test-' + Int64(GetProcessId).ToString + '-' +
        TRandom.Create.NextInt64(High(Int64)).ToString
  );
  TDirectory.CreateDirectory(FRoot + '/home');
  FClock := 1700000000;
  TFile.WriteAllText(
    FRoot + '/home/.gitconfig',
    '[user]'#10#9'name = Test User'#10#9'email = test@example.com'#10 +
        '[init]'#10#9'defaultBranch = main'#10'[gc]'#10#9'auto = 0'#10 +
        '[advice]'#10#9'detachedHead = false'#10
  );
  SetVariable('HOME', FRoot + '/home');
  SetVariable('GIT_CONFIG_NOSYSTEM', '1');
  SetVariable('GIT_CONFIG_GLOBAL', FRoot + '/home/.gitconfig');
  SetVariable('GIT_TERMINAL_PROMPT', '0');
  SetVariable('GIT_EDITOR', 'true');
  SetVariable('LC_ALL', 'C');
  SetVariable('TZ', 'UTC');
  Tick(0);
end;

destructor TSandbox.Destroy;
begin
  // PIT_KEEP=1 keeps the directories to look at them
  if GetEnvironmentVariable('PIT_KEEP') = '' then
    try
      TDirectory.Delete(FRoot, True);
    except
      on E: Exception do
        WriteLn(ErrOutput, 'cannot delete ', FRoot, ': ', E.Message);
    end;
  inherited Destroy;
end;

procedure TSandbox.SetVariable(const Name, Value: string);
begin
  for var I := 0 to High(FEnvironment) do
    if FEnvironment[I].StartsWith(Name + '=') then
    begin
      FEnvironment[I] := Name + '=' + Value;
      Exit;
    end;
  FEnvironment := FEnvironment + [Name + '=' + Value];
end;

procedure TSandbox.Tick(Seconds: Integer);
begin
  Inc(FClock, Seconds);
  SetVariable('GIT_AUTHOR_DATE', '@' + FClock.ToString + ' +0900');
  SetVariable('GIT_COMMITTER_DATE', '@' + FClock.ToString + ' +0900');
end;

function TSandbox.RunProgram(
  const Name, Directory: string;
  const Args: TArray<string>;
  const Input: TBytes
): TRunResult;
begin
  var Command := TCommand.Create(Name).Args(Args).Dir(PathOf(Directory));
  Command.EnvClear;
  Command.Env('PATH', GetEnvironmentVariable('PATH'));
  for var Item in FEnvironment do
    Command.Env(
      Item.Substring(0, Item.IndexOf('=')),
      Item.Substring(Item.IndexOf('=') + 1)
    );
  var Output := Command.Input(Input).Output(False);
  Result := Default(TRunResult);
  Result.Code := Integer(Output.Status.Code);
  if not Output.Status.Success and (Result.Code = 0) then
    Result.Code := -1;
  Result.Output := Output.StdoutText;
  Result.Error := Output.StderrText;
end;

function TSandbox.Git(
  const Directory: string;
  const Args: TArray<string>;
  const Input: string
): TRunResult;
begin
  Result := RunProgram('git', Directory, Args, TEncoding.UTF8.GetBytes(Input));
end;

function TSandbox.Pit(
  const Directory: string;
  const Args: TArray<string>;
  const Input: string
): TRunResult;
begin
  Result := RunProgram(PitProgram, Directory, Args, TEncoding.UTF8.GetBytes(Input));
end;

function TSandbox.Tool(const Name, Directory: string; const Args: TArray<string>): TRunResult;
begin
  Result := RunProgram(Name, Directory, Args, []);
end;

function TSandbox.PathOf(const Name: string): string;
begin
  Result := FRoot;
  if Name <> '' then
    Result := FRoot + '/' + Name;
end;

procedure TSandbox.WriteBytes(const Name: string; const Contents: TBytes);
begin
  var Path := PathOf(Name);
  TDirectory.CreateDirectory(TPath.GetDirectoryName(Path));
  TFile.WriteAllBytes(Path, Contents);
end;

procedure TSandbox.WriteFile(const Name, Contents: string);
begin
  WriteBytes(Name, TEncoding.UTF8.GetBytes(Contents));
end;

function TSandbox.ReadFile(const Name: string): string;
begin
  Result := TEncoding.UTF8.GetString(TFile.ReadAllBytes(PathOf(Name)));
end;

{ TPair }

const
  GitSide = 'g';
  PitSide = 'p';
  Sides: array[0..1] of string = (GitSide, PitSide);

constructor TPair.Create;
begin
  inherited Create;
  Init([]);
end;

constructor TPair.Create(const InitArgs: TArray<string>);
begin
  inherited Create;
  Init(InitArgs);
end;

procedure TPair.Init(const Args: TArray<string>);
begin
  FSandbox := TSandbox.Create;
  CompareReflogs := True;
  var Start: TArray<string> := ['init', '-q'];
  if FSandbox.Git('', Start + Args + [GitSide]).Code <> 0 then
    Fail('git init failed');
  if FSandbox.Pit('', Start + Args + [PitSide]).Code <> 0 then
    Fail('pit init failed');
end;

procedure TPair.Fail(const Message: string);
begin
  var Text := Message + #10'--- history'#10 + string.Join(#10, FHistory);
  raise EMismatch.Create(Text);
end;

function ShellQuote(const Text: string): string;
begin
  for var C in Text do
    if Pos(C, 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_=./:@^~') = 0 then
      Exit('''' + Text.Replace('''', '''\''''') + '''');
  Result := Text;
  if Text = '' then
    Result := '''''';
end;

function TPair.Run(const Args: TArray<string>; const Input: string): TRunResult;
begin
  FSandbox.Tick;
  var Line := 'git';
  for var Item in Args do
    Line := Line + ' ' + ShellQuote(Item);
  FHistory := FHistory + [Line];
  Result := FSandbox.Git(GitSide, Args, Input);
  var Mine := FSandbox.Pit(PitSide, Args, Input);
  if (Result.Code = 0) <> (Mine.Code = 0) then
    Fail(
      Format(
        'exit code of `%s`: git %d, pit %d'#10'--- git'#10'%s%s--- pit'#10'%s%s',
        [Line, Result.Code, Mine.Code, Result.Output, Result.Error, Mine.Output, Mine.Error]
      )
    );
  if CompareOutput then
  begin
    var Expected := Result.Output.Replace(FSandbox.PathOf(GitSide), FSandbox.PathOf(PitSide));
    if Expected <> Mine.Output then
      Fail(
        Format(
          'output of `%s` differs'#10'--- git'#10'%s--- pit'#10'%s%s',
          [Line, Expected, Mine.Output, Mine.Error]
        )
      );
  end;
end;

function TPair.Do_(const Line: string): TRunResult;
begin
  Result := Run(Line.Split([' ']));
end;

function TPair.Ok(const Line: string): TRunResult;
begin
  Result := Do_(Line);
  if Result.Code <> 0 then
    Fail('`git ' + Line + '` failed: ' + Result.Error);
end;

procedure TPair.WriteBytes(const Name: string; const Contents: TBytes);
begin
  FHistory := FHistory +
      [
        'mkdir -p "$(dirname ' + ShellQuote(Name) + ')"; printf %s ' +
            ShellQuote(TEncoding.UTF8.GetString(Contents)) + ' > ' + ShellQuote(Name)
      ];
  FSandbox.WriteBytes(GitSide + '/' + Name, Contents);
  FSandbox.WriteBytes(PitSide + '/' + Name, Contents);
end;

procedure TPair.Write(const Name, Contents: string);
begin
  WriteBytes(Name, TEncoding.UTF8.GetBytes(Contents));
end;

function TPair.Has(const Name: string): Boolean;
begin
  Result := FileExists(FSandbox.PathOf(GitSide + '/' + Name), False);
end;

procedure TPair.Remove(const Name: string);
begin
  FHistory := FHistory + ['rm -rf ' + ShellQuote(Name)];
  for var Side in Sides do
    FSandbox.Tool('rm', Side, ['-rf', Name]);
end;

procedure TPair.SetMode(const Name, Mode: string);
begin
  FHistory := FHistory + ['chmod ' + Mode + ' ' + ShellQuote(Name)];
  for var Side in Sides do
    FSandbox.Tool('chmod', Side, [Mode, Name]);
end;

procedure TPair.Link(const Target, Name: string);
begin
  FHistory := FHistory + ['ln -s ' + ShellQuote(Target) + ' ' + ShellQuote(Name)];
  for var Side in Sides do
    FSandbox.Tool('ln', Side, ['-sfn', Target, Name]);
end;

function ReadLogs(const Folder: string): string;
begin
  Result := '';
  if not DirectoryExists(Folder) then
    Exit;
  var Paths := TDirectory.GetFiles(Folder, TSearchOption.soAllDirectories);
  TArray.Sort<string>(Paths);
  for var Path in Paths do
    Result := Result + Path.Substring(Length(Folder)) + #10 + TFile.ReadAllText(Path);
end;

procedure TPair.Compare;
begin
  var Check: TProc<string, string, string> :=
      procedure(What, Left, Right: string)
      begin
        if Left <> Right then
          Fail(What + ' differ'#10'--- git'#10 + Left + #10'--- pit'#10 + Right);
      end;
  var Both: TProc<string, string> :=
      procedure(What, Line: string)
      begin
        // git reads both repositories, so that pit cannot agree with itself only
        var Left := FSandbox.Git(GitSide, Line.Split([' ']));
        var Right := FSandbox.Git(PitSide, Line.Split([' ']));
        Check(What, Left.Output + Left.Error, Right.Output + Right.Error);
      end;
  Check(
    'values of HEAD',
    FSandbox.ReadFile(GitSide + '/.git/HEAD'),
    FSandbox.ReadFile(PitSide + '/.git/HEAD')
  );
  Both('references', 'for-each-ref');
  Both('indexes', '-c core.quotepath=off ls-files -s');
  var Listing: TArray<string> := [
    '.',
    '-path',
    './.git',
    '-prune',
    '-o',
    '(',
    '-type',
    'f',
    '-printf',
    '%p %m ',
    '-exec',
    'sha1sum',
    '-b',
    '{}',
    ';',
    '-o',
    '-type',
    'l',
    '-printf',
    '%p -> %l\n',
    '-o',
    '-printf',
    '%p/\n',
    ')'
  ];
  var SortedListing: TFunc<string, string> :=
      function(Side: string): string
      begin
        var Lines := FSandbox.Tool('find', Side, Listing).Output.Split([#10]);
        TArray.Sort<string>(Lines);
        Result := string.Join(#10, Lines);
      end;
  Check('files', SortedListing(GitSide), SortedListing(PitSide));
  Both('states', 'status --porcelain');
  if CompareReflogs then
    Check(
      'reflogs',
      ReadLogs(FSandbox.PathOf(GitSide + '/.git/logs')),
      ReadLogs(FSandbox.PathOf(PitSide + '/.git/logs'))
    );
end;

procedure TPair.Fsck;
begin
  var Outcome := FSandbox.Git(PitSide, ['fsck', '--strict', '--no-dangling']);
  if Outcome.Code <> 0 then
    Fail('git fsck --strict fails for the repository of pit'#10 + Outcome.Output + Outcome.Error);
end;

end.
