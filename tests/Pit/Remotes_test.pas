unit Pit.Remotes_test;

interface

implementation

uses
  Pit.Harness,
  Pit.Platform,
  Pit.Server,
  Puy.Testing,
  System.NetEncoding,
  System.SysUtils;

type
  // The same bare repositories for git and for pit behind one server, and clones of them
  TNet = class(TRefObject)
  public
    Box: TSandbox;
    Server: TGitServer;
    constructor Create;
    procedure MakeSource;
    // Runs a command in the clone of git and in the one of pit
    procedure Both(const Line: string; MustWork: Boolean = True);
    // Compares the clones, and the servers behind them
    procedure Compare;
    // Commits on the servers behind both clones
    procedure CommitAtServers(const Name, Text: string);
    destructor Destroy; override;
  end;

const
  Servers: array[0..1] of string = ('g.git', 'p.git');
  Targets: array[0..1] of string = ('../g.git', '../p.git');
  Sides: array[0..1] of string = ('g', 'p');

constructor TNet.Create;
begin
  inherited Create;
  Box := TSandbox.Create;
  Server := TGitServer.Create(Box.Root);
end;

destructor TNet.Destroy;
begin
  Server.Stop;
  inherited Destroy;
end;

function Must(const Outcome: TRunResult; const What: string): string;
begin
  if Outcome.Code <> 0 then
    raise EMismatch.Create(What + ' failed: ' + Outcome.Output + Outcome.Error);
  Result := Outcome.Output;
end;

procedure TNet.MakeSource;
begin
  Box.Git('', ['init', '-q', 'source']);
  for var I := 1 to 5 do
  begin
    Box.Tick;
    Box.WriteFile('source/a', 'version ' + I.ToString + #10);
    Box.WriteFile('source/dir/' + I.ToString, 'file'#10);
    Box.Git('source', ['add', '.']);
    Box.Git('source', ['commit', '-q', '-m', 'commit ' + I.ToString]);
  end;
  Box.Git('source', ['branch', 'side', 'HEAD~2']);
  Box.Git('source', ['tag', 'light', 'HEAD~1']);
  Box.Git('source', ['tag', '-m', 'annotated', 'v1', 'HEAD~3']);
  // `g.git` and `p.git`, so that pushes of both can be compared
  for var Name in Servers do
    Must(Box.Git('', ['clone', '-q', '--bare', 'source', Name]), 'clone --bare');
end;

procedure TNet.Both(const Line: string; MustWork: Boolean);
begin
  Box.Tick;
  var Words := Line.Split([' ']);
  var Left := Box.Git('g', Words);
  var Right := Box.Pit('p', Words);
  if (Left.Code = 0) <> (Right.Code = 0) then
    raise EMismatch.Create(
      Format(
        '%s: git %d, pit %d'#10'%s'#10'---'#10'%s',
        [Line, Left.Code, Right.Code, Left.Error, Right.Error]
      )
    );
  if MustWork and (Left.Code <> 0) then
    raise EMismatch.Create(Line + ' failed: ' + Left.Error);
  if Left.Output.Replace('/g.git', '/p.git') <> Right.Output then
    raise EMismatch.Create(
      Line + ': output differs'#10 + Left.Output + '---'#10 + Right.Output + Right.Error
    );
end;

procedure TNet.Compare;
begin
  var Same: TProc<string, string> :=
      procedure(Left, Right: string)
      begin
        if Left.Replace('/g.git', '/p.git') <> Right then
          raise EMismatch.Create('git:'#10 + Left + #10'pit:'#10 + Right);
      end;
  var Lines: TArray<string> := [
    'for-each-ref',
    'status --porcelain -b',
    'symbolic-ref HEAD',
    'ls-files -s',
    'config --local --list'
  ];
  for var Line in Lines do
    Same(Box.Git('g', Line.Split([' '])).Output, Box.Git('p', Line.Split([' '])).Output);
  Same(Box.Git('g.git', ['for-each-ref']).Output, Box.Git('p.git', ['for-each-ref']).Output);
  var Logs: TArray<string> := ['-c', 'cd .git/logs && find . -type f | sort | xargs tail -n +1'];
  Same(Box.Tool('sh', 'g', Logs).Output, Box.Tool('sh', 'p', Logs).Output);
  Must(Box.Git('p', ['fsck', '--strict', '--full']), 'fsck');
  Must(Box.Git('p.git', ['fsck', '--strict', '--full']), 'fsck of the server');
end;

procedure TNet.CommitAtServers(const Name, Text: string);
begin
  Box.Tick;
  Box.WriteFile('source/' + Name, Text);
  Box.Git('source', ['add', '.']);
  Box.Git('source', ['commit', '-q', '-m', Text]);
  for var Target in Targets do
    Must(Box.Git('source', ['push', '-q', '-f', Target, 'main']), 'push to the server');
end;

procedure CloneBoth(const Net: TNet; const Options: TArray<string>);
begin
  var Start: TArray<string> := ['clone', '-q'];
  Must(Net.Box.Git('', Start + Options + [Net.Server.Url + '/g.git', 'g']), 'git clone');
  Must(Net.Box.Pit('', Start + Options + [Net.Server.Url + '/p.git', 'p']), 'pit clone');
end;

[TestCase(False)]
[TestCase(True)]
procedure Clones(OnlyVersion0: Boolean);
begin
  var Net := TNet.Create;
  Net.Server.OnlyVersion0 := OnlyVersion0;
  Net.MakeSource;
  CloneBoth(Net, []);
  Net.Compare;
  Net.Both('status');
  Net.Both('branch -a');
  Net.Both('remote -v');
  Net.Both('ls-remote');
  Net.Both('ls-remote --tags origin');
end;

[Test]
procedure ClonesInOtherWays;
begin
  var Net := TNet.Create;
  Net.MakeSource;
  CloneBoth(Net, ['-b', 'side', '-o', 'upstream']);
  Net.Compare;
  Net.Box.Tool('rm', '', ['-rf', 'g', 'p']);
  CloneBoth(Net, ['-b', 'v1']);
  Assert(
    Net.Box.Git('g', ['rev-parse', 'HEAD']).Output = Net.Box.Git('p', ['rev-parse', 'HEAD']).Output
  );
  Net.Box.Tool('rm', '', ['-rf', 'g', 'p']);
  Must(
    Net.Box.Pit('', ['clone', '-q', '--bare', Net.Server.Url + '/p.git', 'bare']),
    'clone --bare'
  );
  Assert(
    Net.Box.Git('bare', ['for-each-ref']).Output = Net.Box.Git('p.git', ['for-each-ref']).Output
  );
  Must(Net.Box.Git('bare', ['fsck', '--strict']), 'fsck');
  // What fails leaves nothing
  Assert(Net.Box.Pit('', ['clone', Net.Server.Url + '/none.git', 'none']).Code <> 0);
  Assert(not DirectoryExists(Net.Box.PathOf('none')));
end;

[Test]
procedure ClonesAnEmptyRepository;
begin
  var Net := TNet.Create;
  Net.Box.Git('', ['init', '-q', '--bare', '-b', 'trunk', 'g.git']);
  Net.Box.Git('', ['init', '-q', '--bare', '-b', 'trunk', 'p.git']);
  CloneBoth(Net, []);
  Assert(Net.Box.ReadFile('p/.git/HEAD') = Net.Box.ReadFile('g/.git/HEAD'));
  for var Side in Sides do
    Net.Box.WriteFile(Side + '/a', 'first'#10);
  Net.Both('add a');
  Net.Both('commit -q -m first');
  Net.Both('push -q');
  Net.Compare;
end;

[TestCase(False)]
[TestCase(True)]
procedure Fetches(OnlyVersion0: Boolean);
begin
  var Net := TNet.Create;
  Net.Server.OnlyVersion0 := OnlyVersion0;
  Net.MakeSource;
  CloneBoth(Net, []);
  Net.Both('fetch');
  Net.CommitAtServers('b', 'new');
  Net.Box.Git('source', ['tag', '-m', 'second', 'v2']);
  for var Target in Targets do
    Net.Box.Git('source', ['push', '-q', Target, 'v2', 'side~1:refs/heads/other']);
  Net.Both('fetch');
  Net.Compare;
  Net.Both('status');
  Net.Both('pull');
  Net.Compare;
  // A branch that was moved back, and one that is gone
  for var Target in Targets do
  begin
    Net.Box.Git('source', ['push', '-q', '-f', Target, 'HEAD~2:main']);
    Net.Box.Git('source', ['push', '-q', Target, ':other']);
  end;
  Net.Both('fetch -p origin');
  Net.Compare;
  Net.Both('fetch origin side:local side');
  Net.Both('fetch origin main:local', False);
  Net.Both('fetch origin nothing', False);
  Net.Both('switch side');
  Net.Compare;
end;

[Test]
procedure Pulls;
begin
  var Net := TNet.Create;
  Net.MakeSource;
  CloneBoth(Net, []);
  Net.CommitAtServers('b', 'theirs');
  for var Side in Sides do
    Net.Box.WriteFile(Side + '/c', 'ours'#10);
  Net.Both('add c');
  Net.Both('commit -q -m ours');
  Net.Both('pull', False);
  Net.Both('pull --ff-only', False);
  Net.Both('pull -q --no-rebase --no-edit');
  // The message has the URL, so the names of the commits differ
  var Message: TArray<string> := ['log', '--format=%s %an %T'];
  Assert(
    Net.Box.Pit('p', Message).Output =
        Net.Box.Git('g', Message).Output.Replace(Net.Server.Url + '/g', Net.Server.Url + '/p')
  );
  Net.Both('push -q');
  Net.Both('reset -q --hard HEAD~1');
  Net.Both('pull -q');
  Assert(
    Net.Box.Pit('p', ['rev-parse', 'HEAD']).Output =
        Net.Box.Git('p.git', ['rev-parse', 'main']).Output
  );
end;

[Test]
procedure Pushes;
begin
  var Net := TNet.Create;
  Net.MakeSource;
  CloneBoth(Net, []);
  Net.Both('push');
  for var Side in Sides do
    Net.Box.WriteFile(Side + '/a', 'changed'#10);
  Net.Both('commit -q -am changed');
  Net.Both('push');
  Net.Compare;
  Net.Both('switch -c topic');
  Net.Both('push', False);
  Net.Both('push -u origin topic');
  Net.Compare;
  Net.Both('tag v3');
  Net.Both('push origin v3 HEAD~1:refs/heads/older');
  Net.Both('push origin HEAD~3:older', False);
  Net.Both('push origin +HEAD~3:older');
  Net.Both('push -f origin HEAD~4:older');
  Net.Both('push --tags');
  Net.Both('push origin --delete older');
  Net.Both('push origin :topic');
  Net.Both('push origin :nothing', False);
  Net.Both('push origin nothing', False);
  Net.Compare;
  // The other side is ahead
  Net.Box.Git('source', ['fetch', '-q', '../g.git', 'main']);
  Net.Box.Git('source', ['reset', '-q', '--hard', 'FETCH_HEAD']);
  Net.CommitAtServers('b', 'theirs');
  Net.Both('switch main');
  for var Side in Sides do
    Net.Box.WriteFile(Side + '/a', 'ours'#10);
  Net.Both('commit -q -am ours');
  Net.Both('push', False);
  Net.Both('pull --rebase');
  Net.Both('push');
  Net.Compare;
end;

[Test]
procedure SendsThePassword;
begin
  var Net := TNet.Create;
  Net.MakeSource;
  Net.Server.Password := 'me:p@ss';
  var Address := Net.Server.Url.Replace('http://', '');
  Assert(Net.Box.Pit('', ['clone', 'http://' + Address + '/p.git', 'no']).Code <> 0);
  Must(Net.Box.Pit('', ['clone', '-q', 'http://me:p%40ss@' + Address + '/p.git', 'yes']), 'clone');
  // It is not in what others may see
  Assert(not Net.Box.ReadFile('yes/.git/logs/HEAD').Contains('p%40ss'));
end;

function BasicOf(const Credential: string): string;
begin
  Result := 'Basic ' + TNetEncoding.Base64.Encode(Credential);
end;

[Test]
procedure AsksHelpersForThePassword;
begin
  var Net := TNet.Create;
  Net.MakeSource;
  Net.Server.Password := 'me:p@ss';
  var Url := Net.Server.Url + '/p.git';
  var Stored := Url.Replace('http://', 'http://me:p%40ss@').Replace(
    ':' + Url.Split([':'])[2],
    '%3a' + Url.Split([':'])[2]
  );
  Net.Box.WriteFile('home/.git-credentials', Stored.Replace('/p.git', '') + #10);
  Must(
    Net.Box.Pit('', ['-c', 'credential.helper=store', 'clone', '-q', Url, 'p']),
    'clone with the store'
  );
  // One that is wrong is forgotten, and one that is right is kept
  var Helper := '!f() { echo "$1" >> ' + Net.Box.PathOf('calls') +
      '; [ $1 = get ] && echo username=me && echo password=$PW; }; f';
  Net.Box.SetVariable('PW', 'wrong');
  var Outcome := Net.Box.Pit('', ['-c', 'credential.helper=' + Helper, 'clone', '-q', Url, 'q']);
  Assert(Outcome.Code = 128);
  Assert(Outcome.Error.Contains('Authentication failed'));
  Assert(not Outcome.Error.Contains('wrong'));
  Assert(Net.Box.ReadFile('calls') = 'get'#10'erase'#10);
  Net.Box.SetVariable('PW', 'p@ss');
  Must(
    Net.Box.Pit('', ['-c', 'credential.helper=' + Helper, 'clone', '-q', Url, 'q']),
    'clone with a helper'
  );
  Assert(Net.Box.ReadFile('calls') = 'get'#10'erase'#10'get'#10'store'#10);
  // Without any the message of git
  Outcome := Net.Box.Pit('', ['clone', '-q', Url, 'r']);
  Assert(Outcome.Error.Contains('could not read Username for ''' + Net.Server.Url + ''''));
  // The file that curl reads too
  var NetrcName := '.netrc';
  if IsWindows then
    NetrcName := '_netrc';
  Net.Box.WriteFile('home/' + NetrcName, 'machine 127.0.0.1'#10'login me'#10'password p@ss'#10);
  Must(Net.Box.Pit('', ['clone', '-q', Url, 'r']), 'clone with .netrc');
end;

[Test]
procedure KeepsThePasswordFromOtherServers;
begin
  var Net := TNet.Create;
  Net.MakeSource;
  var Other := TGitServer.Create(Net.Box.Root);
  try
    Net.Server.RedirectFrom := '/moved/';
    Net.Server.RedirectTo := Other.Url + '/';
    var Url := Net.Server.Url.Replace('http://', 'http://me:secret@') + '/moved/p.git';
    var Outcome := Net.Box.Pit(
      '',
      [
        '-c',
        'http.extraHeader=Authorization: Basic abc',
        '-c',
        'http.extraHeader=X-Extra: 1',
        'clone',
        Url,
        'p'
      ]
    );
    Must(Outcome, 'clone');
    Assert(Outcome.Error.Contains('warning: redirecting to ' + Other.Url + '/p.git/'));
    Assert(Net.Server.Authorizations[0] = 'Basic abc');
    for var Text in Other.Authorizations do
      Assert(Text = '');
    Assert(Other.Extras[0].StartsWith('1|'));
    Assert(Net.Box.Pit('', ['clone', '-q', Url, 'q']).Code = 0);
    Assert(Net.Server.Authorizations[High(Net.Server.Authorizations)] = BasicOf('me:secret'));
    for var Text in Other.Authorizations do
      Assert(Text = '');
    Assert(
      Net.Box.Pit('', ['-c', 'http.followRedirects=false', 'clone', '-q', Url, 'r']).Code = 128
    );
  finally
    Other.Stop;
  end;
end;

[Test]
procedure SendsLargePacksInChunks;
begin
  var Net := TNet.Create;
  Net.MakeSource;
  CloneBoth(Net, []);
  for var Side in Sides do
    Net.Box.WriteFile(Side + '/big', StringOfChar('x', 5000) + 'y');
  Net.Both('add big');
  Net.Both('commit -q -m big');
  Must(Net.Box.Pit('p', ['-c', 'http.postBuffer=100', 'push', '-q']), 'push');
  Assert(Net.Server.Extras[High(Net.Server.Extras)] = '||chunked');
  Must(Net.Box.Git('g', ['push', '-q']), 'push');
  Net.Compare;
  // A long request is compressed
  for var I := 1 to 60 do
    Net.Box.Git('p', ['commit', '-q', '--allow-empty', '-m', I.ToString]);
  for var I := 1 to 30 do
  begin
    Net.Box.Git('source', ['commit', '-q', '--allow-empty', '-m', I.ToString]);
    Net.Box.Git('source', ['branch', 'b' + I.ToString]);
  end;
  Must(Net.Box.Git('source', ['push', '-q', '../p.git', 'refs/heads/b*:refs/heads/b*']), 'push');
  Must(Net.Box.Pit('p', ['fetch', '-q']), 'fetch');
  Assert(Net.Server.Extras[High(Net.Server.Extras)] = '|gzip|');
  Must(Net.Box.Git('p', ['fsck', '--strict']), 'fsck');
end;

[TestCase(False)]
[TestCase(True)]
procedure LimitsTheHistory(OnlyVersion0: Boolean);
begin
  var Net := TNet.Create;
  Net.Server.OnlyVersion0 := OnlyVersion0;
  Net.MakeSource;
  CloneBoth(Net, ['--depth', '2']);
  Net.Compare;
  Net.Both('fetch --deepen 1');
  Net.Both('log --oneline');
  Net.CommitAtServers('b', 'new');
  Net.Both('fetch');
  Net.Compare;
  Net.Both('fetch --unshallow');
  Net.Both('log --oneline origin/main');
  Net.Both('rev-parse --is-shallow-repository');
end;

[Test]
procedure WorksWithDirectories;
begin
  var Net := TNet.Create;
  Net.MakeSource;
  Must(Net.Box.Pit('', ['clone', '-q', 'p.git', 'p']), 'clone');
  Must(Net.Box.Git('', ['clone', '-q', 'g.git', 'g']), 'clone');
  Net.Compare;
  for var Side in Sides do
    Net.Box.WriteFile(Side + '/a', 'changed'#10);
  Net.Both('commit -q -am changed');
  Net.Both('push');
  Net.Compare;
  Net.CommitAtServers('b', 'theirs');
  Net.Both('fetch');
  Net.Compare;
end;

// git says nothing; pit names the setting in one line, however many requests there are
[Test]
procedure UnverifiedCertificates;
begin
  var Box := TSandbox.Create;
  var Server := TGitServer.Create(Box.Root, True);
  try
    Box.Git('', ['init', '-q', 'source']);
    Box.WriteFile('source/a', 'text'#10);
    Box.Git('source', ['add', '.']);
    Box.Git('source', ['commit', '-q', '-m', 'one']);
    var Url := Server.Url + '/source/.git';
    var Warning := 'warning: TLS certificate verification is disabled for ' +
        Server.Url.Substring(Length('https://')) + ' (%s)'#10;

    // Nothing is turned off: both refuse the certificate
    Assert(Box.Git('', ['clone', '-q', Url, 'g0']).Code <> 0);
    var Outcome := Box.Pit('', ['clone', '-q', Url, 'p0']);
    Assert(Outcome.Code = 128, Outcome.Error);
    Assert(not Outcome.Error.Contains('verification is disabled'), Outcome.Error);

    var Off: TArray<string> := ['-c', 'http.sslVerify=false', 'clone', '-q', Url];
    Must(Box.Git('', Off + ['g1']), 'git clone');
    Outcome := Box.Pit('', Off + ['p1']);
    Must(Outcome, 'pit clone');
    Assert(Outcome.Error = Format(Warning, ['http.sslVerify is false']), Outcome.Error);
    Assert(
      Box.Git('g1', ['rev-parse', 'HEAD']).Output = Box.Git('p1', ['rev-parse', 'HEAD']).Output
    );

    Box.SetVariable('GIT_SSL_NO_VERIFY', '1');
    Must(Box.Git('', ['ls-remote', Url]), 'git ls-remote');
    Outcome := Box.Pit('', ['ls-remote', Url]);
    Must(Outcome, 'pit ls-remote');
    Assert(Outcome.Error = Format(Warning, ['GIT_SSL_NO_VERIFY is set']), Outcome.Error);
  finally
    Server.Stop;
  end;
end;

end.
