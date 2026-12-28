unit Pit.Credentials_test;

interface

implementation

uses
  Pit.Config,
  Pit.Harness,
  Pit.Platform,
  Pit.RefSpecs,
  Pit.Twin,
  Pit.Urls,
  Puy.Process,
  Puy.Testing,
  System.SysUtils;

[TestCase('https://example.com/a/b', 'https://example.com', True)]
[TestCase('https://example.com/a/b', 'https://example.com/a', True)]
[TestCase('https://example.com/ab', 'https://example.com/a', False)]
[TestCase('https://example.com/a/b', 'https://*.com', True)]
[TestCase('https://x.example.com/a', 'https://example.com', False)]
[TestCase('https://example.com/a', 'http://example.com', False)]
[TestCase('https://example.com:443/a', 'https://EXAMPLE.com', True)]
[TestCase('https://u@example.com/a', 'https://u@example.com', True)]
[TestCase('https://example.com/a', 'https://u@example.com', False)]
[TestCase('https://example.com/%61/x', 'https://example.com/a/', True)]
procedure MatchesUrls(const Url, Pattern: string; Expected: Boolean);
begin
  var Weight: Int64;
  Assert(MatchesUrl(Pattern, Url, Weight) = Expected);
end;

[Test]
procedure PrefersTheCloserSetting;
begin
  var Config := TConfig.Create;
  Config.LoadText(
    '''
    [http "https://example.com/a"]
      proxy = path
    [http]
      proxy = any
    [http "https://example.com"]
      proxy = host
    [url "https://example.com/"]
      insteadOf = ex:
    [url "ssh://git@example.com/"]
      pushInsteadOf = https://example.com/
    [url "https://example.com/deep/"]
      insteadOf = ex:deep/
    ''',
    'test'
  );
  Assert(HttpValue(Config, 'https://example.com/a/b', 'proxy') = 'path');
  Assert(HttpValue(Config, 'https://example.com/c', 'proxy') = 'host');
  Assert(HttpValue(Config, 'https://other.com/c', 'proxy') = 'any');
  Assert(RewriteUrl(Config, 'ex:x', False) = 'https://example.com/x');
  Assert(RewriteUrl(Config, 'ex:deep/x', False) = 'https://example.com/deep/x');
  Assert(RewriteUrl(Config, 'https://example.com/x', True) = 'ssh://git@example.com/x');
  Assert(RewriteUrl(Config, 'https://example.com/x', False) = 'https://example.com/x');
end;

[TestCase('host:path/x', 'host', '', 'path/x')]
[TestCase('user@host:/abs', 'user@host', '', '/abs')]
[TestCase('[host:22]:x', 'host', '22', 'x')]
[TestCase('[u@host:22]:x', 'u@host', '22', 'x')]
[TestCase('u@[::1]:x', 'u@::1', '', 'x')]
[TestCase('ssh://u@host:2222/~joe/x', 'u@host', '2222', '~joe/x')]
[TestCase('ssh://[::1]:22/x', '::1', '22', '/x')]
[TestCase('ssh://h/%41b', 'h', '', '/Ab')]
procedure FindsTheHost(const Url, Host, Port, Path: string);
begin
  var Location := LocationOf(Url);
  Assert(Location.Kind = TTransportKind.Ssh);
  Assert(Location.Host = Host);
  Assert(Location.Port = Port);
  Assert(Location.Path = Path);
end;

[Test]
procedure HidesPasswords;
begin
  Assert(PublicUrl('https://me:secret@host/x') = 'https://host/x');
  Assert(WithoutPassword('https://me:secret@host/x') = 'https://me@host/x');
  Assert(LocationOf('./a:b').Kind = TTransportKind.Local);
  Assert(PercentDecode(PercentEncode('ü/@: %')) = 'ü/@: %');
end;

[Test]
procedure MapsNames;
begin
  var Specs := ParseRefSpecs(['+refs/heads/*:refs/remotes/o/*', '^refs/heads/no*']);
  Assert(MapRef(Specs, 'refs/heads/a/b') = 'refs/remotes/o/a/b');
  Assert(MapRef(Specs, 'refs/heads/none') = '');
  Assert(MapRef(Specs, 'refs/tags/x') = '');
  Assert(Specs[0].Unmap('refs/remotes/o/a') = 'refs/heads/a');
  Assert(TRefSpec.Parse('refs/heads/a-*-z:refs/x/*').Map('refs/heads/a-m-z') = 'refs/x/m');
  Assert(TRefSpec.Parse('refs/heads/a-*-z:refs/x/*').Map('refs/heads/a-z') = '');
  AssertRaises<Exception>(
    procedure
    begin
      TRefSpec.Parse('refs/*:refs/x');
    end
  );
end;

const
  Echo = '!f() { echo "[$1]" >&2; cat >&2; }; f';
  Request = 'protocol=https'#10'host=e.com'#10'path=a/b.git'#10;

// Runs `credential` or a helper of its own with both programs
procedure Same(const Box: TSandbox; const Args: TArray<string>; const Input: string);
begin
  var Files: TArray<string> := ['', ''];
  var Outcomes: TArray<string> := ['', ''];
  var Before := '';
  if FileExists(Box.PathOf('home/.git-credentials')) then
    Before := Box.ReadFile('home/.git-credentials');
  for var I := 0 to 1 do
  begin
    Box.WriteFile('home/.git-credentials', Before);
    var Outcome: TRunResult;
    if I = 0 then
      Outcome := Box.Git('', Args, Input)
    else
      Outcome := Box.Pit('', Args, Input);
    Outcomes[I] := Outcome.Code.ToString + #10 + Outcome.Output + Outcome.Error;
    Files[I] := Box.ReadFile('home/.git-credentials');
  end;
  if (Outcomes[0] <> Outcomes[1]) or (Files[0] <> Files[1]) then
    raise EMismatch.Create(
      string.Join(' ', Args) + #10 + Input + '--- git'#10 + Outcomes[0] + Files[0] + '--- pit'#10 +
          Outcomes[1] + Files[1]
    );
end;

[Test]
procedure AsksHelpersAsGit;
begin
  var Box := TSandbox.Create;
  var Give := 'credential.helper=!f() { echo password=X; }; f';
  Same(Box, ['-c', Give, '-c', 'credential.username=bob', 'credential', 'fill'], Request);
  Same(Box, ['-c', Give, 'credential', 'fill'], Request);
  for var Pattern in [
    'https://e.com',
    'https://e.com/a',
    'https://*.com',
    'e.com',
    'http://e.com',
    'https://joe@e.com'
  ] do
    Same(
      Box,
      [
        '-c',
        Give.Replace('credential.helper', 'credential.' + Pattern + '.helper'),
        '-c',
        'credential.username=bob',
        'credential',
        'fill'
      ],
      Request
    );
  // An empty one drops those before
  Same(
    Box,
    ['-c', Give, '-c', 'credential.helper=', '-c', 'credential.username=b', 'credential', 'fill'],
    Request
  );
  Same(
    Box,
    ['-c', 'credential.helper=!f() { echo quit=1; }; f', '-c', Give, 'credential', 'fill'],
    Request
  );
  Same(Box, ['-c', 'credential.helper=nosuch', 'credential', 'fill'], Request);
  var Full := Request +
      'username=u'#10'password=p w%'#10'password_expiry_utc=99999999999'#10 +
      'oauth_refresh_token=t'#10'wwwauth[]=Basic realm="x"'#10;
  for var Action in ['fill', 'approve', 'reject'] do
    for var KeepPath in ['true', 'false'] do
      Same(
        Box,
        [
          '-c',
          'credential.helper=' + Echo,
          '-c',
          'credential.useHttpPath=' + KeepPath,
          'credential',
          Action
        ],
        Full
      );
  Same(Box, ['credential', 'fill'], 'protocol=https'#10);
  Same(Box, ['credential', 'fill'], 'url=foo'#10);
  Same(Box, ['credential', 'fill'], 'nonsense'#10);
end;

[Test]
procedure StoresPasswordsAsGit;
begin
  var Box := TSandbox.Create;
  var Helper: TArray<string> := ['-c', 'credential.helper=store', 'credential'];
  Same(Box, Helper + ['approve'], Request + 'username=ü/@:'#10'password=x~!*'#10);
  Same(Box, Helper + ['approve'], 'protocol=https'#10'host=e.com:80'#10'username=2'#10'password=3');
  Same(Box, Helper + ['approve'], 'protocol=https'#10'host=e.com:80'#10'username=2'#10'password=4');
  Same(Box, Helper + ['fill'], Request);
  Same(Box, Helper + ['fill'], 'protocol=https'#10'host=e.com:80'#10);
  Same(Box, ['credential-store', 'get'], 'protocol=https'#10'host=e.com:80'#10);
  Same(Box, ['credential-store', 'erase'], 'protocol=https'#10'host=e.com:80'#10'username=9'#10);
  Same(Box, Helper + ['reject'], 'protocol=https'#10'host=e.com:80'#10'username=2'#10'password=4');
  Same(Box, ['credential-store', 'erase'], #10);
end;

[Test]
procedure RemembersPasswordsForAWhile;
begin
  // The helper needs sockets of Unix
  if IsWindows then
    Exit;
  var Box := TSandbox.Create;
  Box.SetVariable('XDG_CACHE_HOME', Box.PathOf('cache'));
  var Helper: TArray<string> := ['-c', 'credential.helper=cache --timeout=30', 'credential'];
  Assert(Box.Pit('', Helper + ['approve'], Request + 'username=u'#10'password=p'#10).Code = 0);
  try
    var Found := Box.Pit('', Helper + ['fill'], 'protocol=https'#10'host=e.com'#10).Output;
    Assert(Found = 'protocol=https'#10'host=e.com'#10'username=u'#10'password=p'#10);
    // The daemon speaks as the one of git
    Assert(Box.Git('', Helper + ['fill'], 'protocol=https'#10'host=e.com'#10).Output = Found);
    Box.Pit('', Helper + ['reject'], 'protocol=https'#10'host=e.com'#10);
    Assert(Box.Pit('', Helper + ['fill'], 'protocol=https'#10'host=e.com'#10).Code = 128);
  finally
    Box.Pit('', ['credential-cache', 'exit']);
  end;
end;

end.
