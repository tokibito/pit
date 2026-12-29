unit Pit.Harness;

// Runs git and pit side by side in temporary directories and compares what they leave behind.
// git is only used here, never by pit itself.

interface

uses
  Puy.Process,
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
    function CommandFor(
      const Name, Directory: string;
      const Args: TArray<string>
    ): TCommand;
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
    // Makes new repositories with SHA-256
    procedure UseSha256;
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
    // Runs a pit for each of the lists of arguments, all at the same time
    function PitTogether(
      const Directory: string;
      const Lists: TArray<TArray<string>>
    ): TArray<TRunResult>;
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
    IgnoreEmptyFolders: Boolean;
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
    // Runs a script and compares the state after each line:
    //   git ARGUMENTS       both programs, which must agree on success and output
    //   git? ARGUMENTS      as git, without comparing the output
    //   write PATH TEXT     with \n in the text for line breaks, as in all arguments
    //   append PATH TEXT
    //   rm PATH, mkdir PATH, chmod MODE PATH, link TARGET PATH
    // Arguments can be in single quotes. Empty lines and lines with # are left out.
    procedure Script(const Text: string);
    // Compares index, references, HEAD, files and logs
    procedure Compare;
    procedure Fsck;
    // Checks the output of `pit diff`. Several shortest differences can be equally good, so it is
    // not compared with the one of git as text: git must be able to apply it to the index, with
    // the files as the result, and it may not have more lines than the one of git.
    procedure CheckPatch;
    function Has(const Name: string): Boolean;
    property Sandbox: TSandbox read FSandbox;
    // Adds a line to the history, for what is done without these methods
    procedure Remember(const Line: string);
    // What was done, as a shell script
    property History: TArray<string> read FHistory;
  end;

// The program under test: PIT_BIN, or the one `puy build` has made
function PitProgram: string;
// An editor that changes the file with a script of sed: `sed -i` has other arguments on macOS
function SedInPlace(const Script: string): string;
// Puts marks in place of the long advice that pit words in its own way (docs/reports/DECISIONS.md
// D-30), so that the rest can be compared
function WithoutAdvice(const Text: string): string;
// PIT_TEST_FORMAT=sha256 makes all repositories with SHA-256
function UsesSha256: Boolean;

implementation

uses
  Pit.Platform,
  Puy.OS,
  Puy.Random,
  System.Generics.Collections,
  System.IOUtils;

function SedInPlace(const Script: string): string;
begin
  Result := 'f() { sed ' + QuoteForShell(Script) + ' "$1" > "$1.new" && mv "$1.new" "$1"; }; f';
end;

function PitProgram: string;
begin
  Result := GetEnvironmentVariable('PIT_BIN');
  if Result = '' then
  begin
    // The build for this computer
    var Targets: TArray<string> := ['linux-x64', 'linux-arm64'];
    case TOSVersion.Platform of
      TOSVersion.TPlatform.pfMacOS: Targets := ['macos-arm64', 'macos-x64'];
      TOSVersion.TPlatform.pfWindows: Targets := ['windows-x64', 'windows-arm64'];
    end;
    for var Target in Targets do
    begin
      var Path := TPath.GetFullPath('dist/' + Target + '/pit');
      if Target.StartsWith('windows') then
        Path := Path + '.exe';
      if (Result = '') and FileExists(Path) then
        Result := Path;
    end;
  end;
  // For command lines of a shell
  Result := SlashPath(Result);
  if not FileExists(Result) then
    raise Exception.Create('build pit first (puy build): there is no program in dist');
end;

type
  // How a passage starts and how many lines it has, in git and in pit
  TPassage = record
    Git: string;
    GitLines: Integer;
    Pit: string;
    PitLines: Integer;
  end;

const
  Passages: array[0..25] of TPassage = (
    (Git: '# Commands:'; GitLines: 23; Pit: '# Commands:'; PitLines: 20),
    (Git: '# If you remove a line'; GitLines: 1; Pit: '# A COMMIT WHOSE'; PitLines: 1),
    (Git: '# Do not remove any line'; GitLines: 1; Pit: '# Every line has'; PitLines: 1),
    (Git: '# However, if you'; GitLines: 1; Pit: '# An empty list'; PitLines: 1),
    (Git: '# You are editing'; GitLines: 2; Pit: '# This rebase is'; PitLines: 1),
    (Git: '# Please enter a commit'; GitLines: 2; Pit: '# Write a commit'; PitLines: 2),
    (Git: 'No changes - did'; GitLines: 3; Pit: 'No changes - is'; PitLines: 3),
    (Git: 'You still have unmerged'; GitLines: 3; Pit: 'There are still files'; PitLines: 2),
    (Git: 'Recursive merging'; GitLines: 3; Pit: 'Submodules can only'; PitLines: 2),
    (Git: ' - come back to'; GitLines: 1; Pit: ' - go back to'; PitLines: 1),
    (Git: '   to record the'; GitLines: 3; Pit: ' - resolve the other'; PitLines: 2),
    (Git: 'To push the current branch'; GitLines: 1; Pit: 'This pushes it'; PitLines: 1),
    (
      Git: 'the name of your current branch.  To';
      GitLines: 2;
      Pit: 'the name of your current branch.  Say';
      PitLines: 2
    ),
    (Git: 'To push to the branch of'; GitLines: 1; Pit: 'The branch with the same'; PitLines: 1),
    (Git: 'To choose either'; GitLines: 4; Pit: 'The setting push.default'; PitLines: 3),
    (Git: 'error: The destination you'; GitLines: 7; Pit: 'error: The destination '''; PitLines: 6),
    (Git: 'To push the history leading'; GitLines: 2; Pit: 'To push the commits of'; PitLines: 1),
    (Git: 'Either specify the URL'; GitLines: 4; Pit: 'Name a URL'; PitLines: 3),
    (Git: 'fatal: You are pushing to'; GitLines: 3; Pit: 'fatal: The remote '''; PitLines: 2),
    (Git: 'The previous cherry-pick is'; GitLines: 4; Pit: 'Nothing is left of this'; PitLines: 4),
    (Git: 'Your changes are safe'; GitLines: 2; Pit: 'Your changes are in the'; PitLines: 2),
    (Git: 'You asked to amend'; GitLines: 3; Pit: 'Nothing would be left'; PitLines: 3),
    (Git: 'The following paths and/or'; GitLines: 3; Pit: 'These paths and'; PitLines: 2),
    (Git: 'To have this happen'; GitLines: 2; Pit: 'The setting push.auto'; PitLines: 1),
    (Git: 'remote: error: By default'; GitLines: 13; Pit: 'remote: error: This is'; PitLines: 8),
    (Git: 'Use ''--'' to separate'; GitLines: 1; Pit: 'With ''--'' between'; PitLines: 1)
  );
  // The entries that the menus of `add -i` and `clean -i` explain
  MenuEntries: array[0..18] of string = (
    'clean',
    'filter by pattern',
    'select by numbers',
    'ask each',
    'quit',
    'help',
    '?',
    'status',
    'update',
    'revert',
    'patch',
    'diff',
    'add untracked',
    '1',
    '3-5',
    '2-3,6-9',
    'foo',
    '-...',
    '*'
  );

function WithoutAdvice(const Text: string): string;
begin
  var Lines := Text.Split([#10]);
  // Only the text of pit has its own first lines. The list of `rebase -i` starts the same in both.
  var IsPit := Text.Contains(#10'# p, pick <commit> = take');
  var Kept: TArray<string> := [];
  var At := 0;
  while At < Length(Lines) do
  begin
    var Line := Lines[At];
    var Size := 1;
    if Line.StartsWith('hint:') then
    begin
      while (At + Size < Length(Lines)) and Lines[At + Size].StartsWith('hint:') do
        Inc(Size);
      Line := 'hint: (advice)';
    end
    else if Line.StartsWith('           - (empty)') then
      Line := '(empty)'
    else
    begin
      for var I := 0 to High(Passages) do
        if Line.StartsWith(Passages[I].Git) and not (IsPit and (I = 0)) then
        begin
          Size := Passages[I].GitLines;
          Line := '(advice ' + I.ToString + ')';
          Break;
        end
        else if Line.StartsWith(Passages[I].Pit) then
        begin
          Size := Passages[I].PitLines;
          Line := '(advice ' + I.ToString + ')';
          Break;
        end;
      var Prompt := '';
      if Line.StartsWith('What now> ') then
        Prompt := 'What now> ';
      for var Entry in MenuEntries do
        if Line.StartsWith(Prompt + Entry + ' ') and
            Line.Substring(Length(Prompt + Entry)).TrimLeft.StartsWith('- ') then
        begin
          Line := Prompt + Entry + ' - (advice)';
          Break;
        end;
    end;
    Kept := Kept + [Line];
    Inc(At, Size);
  end;
  Result := string.Join(#10, Kept);
end;

function UsesSha256: Boolean;
begin
  Result := GetEnvironmentVariable('PIT_TEST_FORMAT') = 'sha256';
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
    TPath.GetTempPath.Replace('\', '/'),
    'pit-test-' + Int64(GetProcessId).ToString + '-' +
        TRandom.Create.NextInt64(High(Int64)).ToString
  ).Replace('\', '/');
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
  // Runs any test with the other format
  if UsesSha256 then
    UseSha256;
  // The same for the storage of references. It needs a git that knows the format in PATH
  if GetEnvironmentVariable('PIT_TEST_REFS') <> '' then
    SetVariable('GIT_DEFAULT_REF_FORMAT', GetEnvironmentVariable('PIT_TEST_REFS'));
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

procedure TSandbox.UseSha256;
begin
  SetVariable('GIT_DEFAULT_HASH', 'sha256');
end;

procedure TSandbox.Tick(Seconds: Integer);
begin
  Inc(FClock, Seconds);
  SetVariable('GIT_AUTHOR_DATE', '@' + FClock.ToString + ' +0900');
  SetVariable('GIT_COMMITTER_DATE', '@' + FClock.ToString + ' +0900');
end;

function TSandbox.CommandFor(
  const Name, Directory: string;
  const Args: TArray<string>
): TCommand;
begin
  Result := TCommand.Create(Name).Args(Args).Dir(PathOf(Directory));
  Result.EnvClear;
  // Windows needs some of them to start programs
  var Kept: TArray<string> := ['PATH', 'SystemRoot', 'PATHEXT', 'ProgramFiles', 'TEMP', 'TMP'];
  for var Item in Kept do
    if GetEnvironmentVariable(Item) <> '' then
      Result.Env(Item, GetEnvironmentVariable(Item));
  for var Item in FEnvironment do
    if not Item.EndsWith('=') then
      Result.Env(
        Item.Substring(0, Item.IndexOf('=')),
        Item.Substring(Item.IndexOf('=') + 1)
      );
end;

function ResultOf(const Output: TProcessOutput): TRunResult;
begin
  Result := Default(TRunResult);
  Result.Code := Integer(Output.Status.Code);
  if not Output.Status.Success and (Result.Code = 0) then
    Result.Code := -1;
  Result.Output := Output.StdoutText;
  Result.Error := Output.StderrText;
end;

function TSandbox.RunProgram(
  const Name, Directory: string;
  const Args: TArray<string>;
  const Input: TBytes
): TRunResult;
begin
  Result := ResultOf(CommandFor(Name, Directory, Args).Input(Input).Output(False));
end;

function TSandbox.PitTogether(
  const Directory: string;
  const Lists: TArray<TArray<string>>
): TArray<TRunResult>;
begin
  var Children: TArray<TChildProcess> := [];
  for var Args in Lists do
    Children := Children +
        [
          CommandFor(PitProgram, Directory, Args)
              .Stdin(TStdio.Null)
              .Stdout(TStdio.Pipe)
              .Stderr(TStdio.Pipe)
              .Spawn
        ];
  Result := [];
  for var Child in Children do
    Result := Result + [ResultOf(Child.Communicate)];
end;

function TSandbox.Git(
  const Directory: string;
  const Args: TArray<string>;
  const Input: string
): TRunResult;
begin
  Result := RunProgram('git', Directory, Args, TEncoding.UTF8.GetBytes(Input));
  // The version at the end of a mail
  Result.Output := Result.Output.Replace('2.43.0.windows.1', '2.43.0');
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

// The first lines that differ, with a few after them
function Difference(const Left, Right: string): string; forward;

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
  if Input <> '' then
    FHistory := FHistory + ['printf %s ' + ShellQuote(Input) + ' | ' + Line]
  else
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
    if (Expected <> Mine.Output) and (WithoutAdvice(Expected) <> WithoutAdvice(Mine.Output)) then
      Fail(
        'output of `' + Line + '` differs' + Difference(Expected, Mine.Output) + #10 + Mine.Error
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

procedure TPair.Remember(const Line: string);
begin
  FHistory := FHistory + [Line];
end;

procedure TPair.Write(const Name, Contents: string);
begin
  WriteBytes(Name, TEncoding.UTF8.GetBytes(Contents));
end;

procedure TPair.CheckPatch;
begin
  var Left := FSandbox.Git(GitSide, ['diff', '--minimal', '--numstat']);
  var Right := FSandbox.Pit(PitSide, ['diff', '--minimal', '--numstat']);
  var Ours := Right.Output.Split([#10]);
  var Theirs := Left.Output.Split([#10]);
  if Length(Ours) <> Length(Theirs) then
    Fail('files of `git diff` differ' + Difference(Left.Output, Right.Output));
  for var I := 0 to High(Ours) do
  begin
    if Ours[I] = Theirs[I] then
      Continue;
    var A := Theirs[I].Split([#9]);
    var B := Ours[I].Split([#9]);
    if (A[2] <> B[2]) or (StrToInt(B[0]) + StrToInt(B[1]) > StrToInt(A[0]) + StrToInt(A[1])) then
      Fail('`pit diff` is longer than `git diff`' + Difference(Left.Output, Right.Output));
  end;
  var Patch := FSandbox.Pit(PitSide, ['diff']).Output;
  // Combined differences cannot be applied
  if (Patch = '') or Patch.Contains('diff --cc ') or Patch.Contains('* Unmerged path ') then
    Exit;
  FSandbox.WriteBytes('index', TFile.ReadAllBytes(FSandbox.PathOf(PitSide + '/.git/index')));
  FSandbox.SetVariable('GIT_INDEX_FILE', FSandbox.PathOf('index'));
  try
    var Applied := FSandbox.Git(PitSide, ['apply', '--cached', '--whitespace=nowarn', '-'], Patch);
    if Applied.Code <> 0 then
      Fail('git cannot apply the output of `pit diff`: ' + Applied.Error + #10 + Patch);
    var Rest := FSandbox.Git(PitSide, ['diff', '--stat']);
    if Rest.Output <> '' then
      Fail('the output of `pit diff` is not complete'#10 + Rest.Output + #10 + Patch);
  finally
    FSandbox.SetVariable('GIT_INDEX_FILE', '');
  end;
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

// The first lines that differ, with a few after them
function Difference(const Left, Right: string): string;
const
  Shown = 12;
begin
  var A := Left.Split([#10]);
  var B := Right.Split([#10]);
  var At := 0;
  while (At < Length(A)) and (At < Length(B)) and (A[At] = B[At]) do
    Inc(At);
  Result := ' from line ' + (At + 1).ToString + #10'--- git'#10 +
      string.Join(#10, Copy(A, At, Shown)) + #10'--- pit'#10 +
      string.Join(#10, Copy(B, At, Shown));
end;

procedure TPair.Compare;
begin
  var Check: TProc<string, string, string> :=
      procedure(What, Left, Right: string)
      begin
        if Left <> Right then
          Fail(What + ' differ' + Difference(Left, Right));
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
        if IgnoreEmptyFolders then
          for var I := High(Lines) downto 0 do
            if Lines[I].EndsWith('/') then
              Delete(Lines, I, 1);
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

function SplitWords(const Line: string): TArray<string>;
begin
  Result := [];
  var Word := '';
  var Started := False;
  var Quoted := False;
  for var C in Line do
    if C = '''' then
    begin
      Quoted := not Quoted;
      Started := True;
    end
    else if (C = ' ') and not Quoted then
    begin
      if Started then
        Result := Result + [Word];
      Word := '';
      Started := False;
    end
    else
    begin
      Word := Word + C;
      Started := True;
    end;
  if Started then
    Result := Result + [Word];
end;

procedure TPair.Script(const Text: string);
begin
  // Windows has no names with quotes
  for var Item in Text.Split([#10]) do
  begin
    var Line := Item.Trim;
    if IsWindows then
      Line := Line.Replace('q"', 'q~');
    if (Line = '') or Line.StartsWith('#') then
      Continue;
    var Words := SplitWords(Line);
    for var I := 0 to High(Words) do
      Words[I] := Words[I].Replace('\n', #10).Replace('\t', #9).Replace('\0', #0);
    var Contents := '';
    if Length(Words) > 2 then
      Contents := Words[2];
    case Words[0] of
      'git':
      begin
        CompareOutput := True;
        Run(Copy(Words, 1, Length(Words)));
      end;
      'git?':
      begin
        CompareOutput := False;
        Run(Copy(Words, 1, Length(Words)));
      end;
      'write': Write(Words[1], Contents);
      'append': Write(Words[1], FSandbox.ReadFile(GitSide + '/' + Words[1]) + Contents);
      'rm': Remove(Words[1]);
      'mkdir':
        for var Side in Sides do
          FSandbox.Tool('mkdir', Side, ['-p', Words[1]]);
      'chmod': SetMode(Words[2], Words[1]);
      'link': Link(Words[1], Words[2]);
    else
      raise Exception.Create('unknown line in a script: ' + Line);
    end;
    if Words[0].StartsWith('git') then
      Compare;
  end;
  Fsck;
end;

procedure TPair.Fsck;
begin
  var Outcome := FSandbox.Git(PitSide, ['fsck', '--strict', '--no-dangling']);
  if Outcome.Code <> 0 then
    Fail('git fsck --strict fails for the repository of pit'#10 + Outcome.Output + Outcome.Error);
end;

end.
