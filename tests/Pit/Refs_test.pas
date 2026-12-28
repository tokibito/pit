unit Pit.Refs_test;

interface

implementation

uses
  Pit.Harness,
  Pit.Twin,
  Puy.Testing,
  System.IOUtils,
  System.SysUtils;

const
  Start = '''
    git init -q w
    cd w
    write f '1\n'
    git add f
    git commit -qm c1
    write f '2\n'
    git commit -qam c2
    write f '3\n'
    git commit -qam c3
    git tag -a -m t v1
    git tag v2
    git branch topic/v1

    ''';

[Test]
procedure FollowsSymbolicReferences;
begin
  TTwin.Create.Script(
    Start +
        '''
    git symbolic-ref HEAD foo
    git symbolic-ref refs/x bad..name
    git symbolic-ref refs/x foo
    git symbolic-ref refs/x
    git symbolic-ref -d HEAD
    git symbolic-ref -d refs/heads/main
    git symbolic-ref nope
    git symbolic-ref -q nope
    git symbolic-ref refs/heads/main
    git symbolic-ref refs/heads/l1 refs/heads/l2
    git symbolic-ref refs/heads/l2 refs/heads/main
    git symbolic-ref refs/heads/l1
    git symbolic-ref --no-recurse refs/heads/l1
    git symbolic-ref --short refs/heads/l1
    git symbolic-ref -m 'my  reason' HEAD refs/heads/topic/v1
    git symbolic-ref -m '' HEAD refs/heads/main
    git symbolic-ref -d refs/heads/l1
    git symbolic-ref HEAD refs/heads/newb
    git symbolic-ref HEAD refs/heads/main
    git symbolic-ref a b c
    '''
  );
end;

[Test]
procedure ShowsReferences;
begin
  var Options: TArray<string> := [
    '',
    ' --head',
    ' --heads',
    ' --tags -d',
    ' --hash',
    ' --hash=8',
    ' --abbrev',
    ' --abbrev=5 -d',
    ' v1',
    ' s/v1',
    ' tags/v1',
    ' --head v1',
    ' --heads --tags v1',
    ' nope',
    ' -q v1',
    ' --verify v1',
    ' --verify -d refs/tags/v1',
    ' --verify HEAD',
    ' --verify -q nope',
    ' --verify',
    ' --verify refs/heads/s1',
    ' --verify refs/x..y',
    ' --exists refs/tags/v1',
    ' --exists refs/tags/v9',
    ' --exists refs/heads/s1',
    ' --exists refs/heads',
    ' --exists',
    ' --exists a b',
    ' --exists --verify HEAD'
  ];
  var Lines := Start + 'git symbolic-ref refs/heads/s1 refs/heads/none'#10;
  for var Text in Options do
    Lines := Lines + 'git show-ref' + Text + #10;
  TTwin.Create.Script(Lines);
end;

[Test]
procedure LeavesOutKnownReferences;
begin
  var Pair := TPair.Create;
  Pair.CompareOutput := True;
  Pair.Write('a', '1');
  Pair.Ok('add a');
  Pair.Ok('commit -q -m one');
  Pair.Ok('tag v1');
  const Input = 'refs/tags/v1'#10'refs/tags/v7'#10'abc refs/heads/zz^{}'#10'refs/x y..z'#10'bad'#10;
  Pair.Run(['show-ref', '--exclude-existing'], Input);
  Pair.Run(['show-ref', '--exclude-existing=refs/heads/'], Input);
end;

[Test]
procedure PacksSomeReferences;
begin
  TTwin.Create.Script(
    Start +
        '''
    git pack-refs
    git pack-refs --all --no-prune
    git branch k1
    git branch k2
    git tag k3
    git pack-refs --include 'refs/heads/k*' --exclude refs/heads/k2
    git pack-refs --all --exclude 'refs/heads/*'
    git pack-refs --all
    git branch -d k1
    git for-each-ref
    '''
  );
end;

[Test]
procedure ReplacesObjects;
begin
  TTwin.Create.Script(
    Start +
        '''
    git replace HEAD~1 HEAD
    git replace
    git replace -l --format=medium
    git replace --format=long -l
    git replace --format=foo
    git replace HEAD~1 HEAD
    git replace -f HEAD~1 HEAD
    git log --oneline
    git --no-replace-objects log --oneline
    git -c core.useReplaceRefs=false log --oneline
    git cat-file -p HEAD~1
    git fsck
    git replace -d HEAD~1
    git replace -d HEAD~1
    git replace -d nope
    git replace --graft HEAD
    git log --oneline
    git replace --graft HEAD HEAD~1 HEAD~2
    git replace -f --graft HEAD v1 v2
    git replace -d HEAD
    git replace HEAD HEAD:f
    git replace nope HEAD
    git replace HEAD
    git replace --graft HEAD HEAD~1
    '''
  );
end;

// A pack must have what its objects are called, not what stands in for them
[Test]
procedure KeepsReplacedObjectsInPacks;
begin
  var Box := TSandbox.Create;
  Box.Git('', ['init', '-q', 'r']);
  for var I := 1 to 3 do
  begin
    Box.WriteFile('r/a', I.ToString);
    Box.Git('r', ['add', 'a']);
    Box.Git('r', ['commit', '-q', '-m', 'c' + I.ToString]);
  end;
  Assert(Box.Pit('r', ['replace', 'HEAD~1', 'HEAD~2']).Code = 0);
  Assert(Box.Pit('r', ['gc', '-q', '--prune=now']).Code = 0);
  Assert(Box.Git('r', ['--no-replace-objects', 'fsck', '--strict']).Code = 0);
  Assert(Box.Git('r', ['--no-replace-objects', 'log', '--format=%s']).Text = 'c3'#10'c2'#10'c1');
  Assert(Box.Pit('r', ['log', '--format=%s']).Text = 'c3'#10'c1');
end;

[Test]
procedure FindsBrokenReferences;
begin
  var Box := TSandbox.Create;
  // This is about files
  Box.SetVariable('GIT_DEFAULT_REF_FORMAT', '');
  Box.Git('', ['init', '-q', 'r']);
  Box.WriteFile('r/a', '1');
  Box.Git('r', ['add', 'a']);
  Box.Git('r', ['commit', '-q', '-m', 'one']);
  Assert(Box.Pit('r', ['refs', 'verify', '--strict']).Code = 0);
  var Id := Box.Git('r', ['rev-parse', 'HEAD']).Text;
  Box.WriteFile('r/.git/refs/heads/nonl', Id);
  Box.WriteFile('r/.git/refs/heads/trail', Id + '  x'#10);
  Box.WriteFile('r/.git/refs/heads/garbage', 'nothing'#10);
  Box.WriteFile('r/.git/refs/heads/a..b', Id + #10);
  Box.WriteFile('r/.git/refs/heads/link', 'ref: refs/../x'#10);
  Box.WriteFile(
    'r/.git/packed-refs',
    '# pack-refs with: peeled fully-peeled sorted '#10 + Id + ' refs/heads/z'#10'bad'#10
  );
  var Outcome := Box.Pit('r', ['refs', 'verify']);
  // As git 2.56 says it
  var Wanted: TArray<string> := [
    'warning: refs/heads/nonl: refMissingNewline: misses LF at the end',
    'warning: refs/heads/trail: trailingRefContent: has trailing garbage: ''  x'#10'''',
    'error: refs/heads/garbage: badRefContent: nothing',
    'error: refs/heads/a..b: badRefName: invalid refname format',
    'error: refs/heads/link: badReferentName: points to invalid refname ''refs/../x''',
    'error: packed-refs line 3: badPackedRefEntry: ''bad'' has invalid oid'
  ];
  for var Text in Wanted do
    Assert(Outcome.Error.Contains(Text + #10), Text + #10 + Outcome.Error);
  Assert(Outcome.Code = 255);
end;

// Where files are found under both spellings, a second branch would be the first one
[Test]
procedure RefusesNamesThatDifferOnlyInCase;
begin
  var Box := TSandbox.Create;
  // This is about files
  Box.SetVariable('GIT_DEFAULT_REF_FORMAT', '');
  Box.Git('', ['init', '-q', 'r']);
  Box.WriteFile('r/a', '1');
  Box.Git('r', ['add', 'a']);
  Box.Git('r', ['commit', '-q', '-m', 'one']);
  Box.Git('r', ['config', 'core.ignorecase', 'true']);
  Assert(Box.Pit('r', ['branch', 'Topic']).Code = 0);
  Assert(Box.Pit('r', ['branch', 'topic']).Code <> 0);
  Assert(Box.Pit('r', ['branch', 'other']).Code = 0);
  // Its own other spelling is all right once it is gone
  Assert(Box.Pit('r', ['branch', '-m', 'Topic', 'TOPIC']).Code = 0);
  Assert(Box.Git('r', ['branch', '--format=%(refname:short)']).Text = 'TOPIC'#10'main'#10'other');
end;

end.
