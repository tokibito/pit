unit Pit.Signing_test;

// Signatures. The tests are left out where there is no gpg or ssh-keygen.

interface

implementation

uses
  Pit.Harness,
  Puy.Testing,
  System.SysUtils;

function HasTool(const Pair: TPair; const Name: string): Boolean;
begin
  try
    Result := Pair.Sandbox.Tool('sh', '', ['-c', 'command -v ' + Name]).Code = 0;
  except
    on Exception do
      Result := False;
  end;
end;

// Signs with one program and checks with both
procedure SignAndCheck(const Pair: TPair);
begin
  var Box := Pair.Sandbox;
  Box.WriteFile('p/a', 'a'#10);
  Assert(0 = Box.Pit('p', ['add', 'a']).Code);
  var Lines: TArray<TArray<string>> := [
    ['commit', '-q', '-S', '-m', 'signed é'],
    ['commit', '-q', '--allow-empty', '-m', 'plain'],
    ['tag', '-s', '-m', 'text', 'v1'],
    ['tag', '-a', '-m', 'text', 'v2'],
    ['checkout', '-q', '-b', 'side'],
    ['-c', 'commit.gpgSign=true', 'commit', '-q', '--allow-empty', '-m', 'by setting'],
    ['checkout', '-q', 'main'],
    ['-c', 'commit.gpgSign=true', 'commit', '-q', '--allow-empty', '--no-gpg-sign', '-m', 'not'],
    ['merge', '-q', '-S', '--no-edit', 'side'],
    ['revert', '--no-edit', '-S', '-m', '1', 'HEAD']
  ];
  for var Args in Lines do
  begin
    Box.Tick;
    var Outcome := Box.Pit('p', Args);
    if (Outcome.Code <> 0) and (Args[0] <> 'revert') then
      raise EMismatch.Create(string.Join(' ', Args) + ': ' + Outcome.Error);
  end;
  var Checks: TArray<string> := [
    'verify-commit HEAD',
    'verify-commit HEAD~1',
    'verify-commit -v main~3',
    'verify-commit main~3 HEAD',
    'verify-tag v1',
    'verify-tag v2',
    'verify-tag -v v1',
    'tag -v v1',
    'log --show-signature --format=%s',
    'log --show-signature',
    'log --format=%G?|%GS|%GK|%GF|%GP|%GT|%s',
    'show -s v1',
    'cat-file commit HEAD',
    'fsck --strict'
  ];
  // gpg tells about its database only once
  Box.Git('p', ['verify-tag', 'v1']);
  for var Line in Checks do
  begin
    var Expected := Box.Git('p', Line.Split([' ']));
    var Mine := Box.Pit('p', Line.Split([' ']));
    if (Expected.Code <> Mine.Code) or
        (Expected.Output <> Mine.Output) and
        not Line.StartsWith('fsck') or
        (Expected.Error <> Mine.Error) and not Line.StartsWith('fsck') then
      raise EMismatch.Create(
        Line + #10'--- git'#10 + Expected.Output + Expected.Error + '--- pit'#10 + Mine.Output +
            Mine.Error
      );
  end;
  // One that was changed after it was signed
  var Text := Box.Git('p', ['cat-file', 'commit', 'HEAD']).Output;
  var Id := Box.Git(
    'p',
    ['hash-object', '-t', 'commit', '-w', '--stdin'],
    Text.Replace('Merge', 'MERGE').Replace('Revert', 'REVERT')
  ).Text;
  Assert(1 = Box.Pit('p', ['verify-commit', Id]).Code);
  Assert('B' = Box.Pit('p', ['log', '-1', '--format=%G?', Id]).Text.Substring(0, 1));
  Assert(128 = Box.Pit('p', ['merge', '--verify-signatures', Id]).Code);
end;

[Test]
[TestCase('sha1')]
[TestCase('sha256')]
procedure SignsWithGpg(const Format: string);
begin
  var Pair := TPair.Create(['--object-format=' + Format]);
  if not HasTool(Pair, 'gpg') then
    Exit;
  var Box := Pair.Sandbox;
  // The names of sockets have to be short
  Box.SetVariable('GNUPGHOME', Box.PathOf('gpg'));
  Box.Tool('mkdir', '', ['-m', '700', 'gpg']);
  var Made := Box.Tool(
    'gpg',
    '',
    [
      '--batch',
      '--quiet',
      '--passphrase',
      '',
      '--quick-gen-key',
      'Test User <test@example.com>',
      'ed25519',
      'sign',
      'never'
    ]
  );
  if Made.Code <> 0 then
    Exit;
  try
    SignAndCheck(Pair);
    var Outcome := Box.Pit('p', ['commit', '--allow-empty', '-Snobody', '-m', 'x']);
    Assert(128 = Outcome.Code);
    Assert(Outcome.Error.Contains('gpg failed to sign the data'));
  finally
    Box.Tool('gpgconf', '', ['--kill', 'all']);
  end;
end;

[Test]
procedure SignsWithSsh;
begin
  var Pair := TPair.Create;
  if not HasTool(Pair, 'ssh-keygen') then
    Exit;
  var Box := Pair.Sandbox;
  Box.Tool('ssh-keygen', '', ['-q', '-t', 'ed25519', '-N', '', '-f', 'key', '-C', 'me']);
  Box.WriteFile('allowed', 'test@example.com ' + Box.ReadFile('key.pub'));
  Box.Git('p', ['config', 'gpg.format', 'ssh']);
  Box.Git('p', ['config', 'user.signingkey', Box.PathOf('key')]);
  Box.Git('p', ['config', 'gpg.ssh.allowedSignersFile', Box.PathOf('allowed')]);
  SignAndCheck(Pair);
  // Nobody we know
  Box.WriteFile('allowed', '');
  Assert(1 = Box.Pit('p', ['verify-tag', 'v1']).Code);
  Assert('U' = Box.Pit('p', ['log', '-1', '--format=%G?', 'side']).Text);
end;

end.
