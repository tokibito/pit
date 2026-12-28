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
    pit init -q w
    cd w
    write f '1\n'
    pit add f
    pit commit -qm c1
    write f '2\n'
    pit commit -qam c2
    write f '3\n'
    pit commit -qam c3
    pit tag -a -m t v1
    pit tag v2
    pit branch topic/v1

    ''';

[Test]
procedure FollowsSymbolicReferences;
begin
  TTwin.Create.Run(
    Start +
        '''
    pit symbolic-ref HEAD foo
    pit symbolic-ref refs/x bad..name
    pit symbolic-ref refs/x foo
    pit symbolic-ref refs/x
    pit symbolic-ref -d HEAD
    pit symbolic-ref -d refs/heads/main
    pit symbolic-ref nope
    pit symbolic-ref -q nope
    pit symbolic-ref refs/heads/main
    pit symbolic-ref refs/heads/l1 refs/heads/l2
    pit symbolic-ref refs/heads/l2 refs/heads/main
    pit symbolic-ref refs/heads/l1
    pit symbolic-ref --no-recurse refs/heads/l1
    pit symbolic-ref --short refs/heads/l1
    pit symbolic-ref -m 'my  reason' HEAD refs/heads/topic/v1
    pit symbolic-ref -m '' HEAD refs/heads/main
    pit symbolic-ref -d refs/heads/l1
    pit symbolic-ref HEAD refs/heads/newb
    pit symbolic-ref HEAD refs/heads/main
    pit symbolic-ref a b c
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
  var Lines := Start + 'pit symbolic-ref refs/heads/s1 refs/heads/none'#10;
  for var Text in Options do
    Lines := Lines + 'pit show-ref' + Text + #10;
  TTwin.Create.Run(Lines);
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
  TTwin.Create.Run(
    Start +
        '''
    pit pack-refs
    pit pack-refs --all --no-prune
    pit branch k1
    pit branch k2
    pit tag k3
    pit pack-refs --include 'refs/heads/k*' --exclude refs/heads/k2
    pit pack-refs --all --exclude 'refs/heads/*'
    pit pack-refs --all
    pit branch -d k1
    pit for-each-ref
    '''
  );
end;

[Test]
procedure ReplacesObjects;
begin
  TTwin.Create.Run(
    Start +
        '''
    pit replace HEAD~1 HEAD
    pit replace
    pit replace -l --format=medium
    pit replace --format=long -l
    pit replace --format=foo
    pit replace HEAD~1 HEAD
    pit replace -f HEAD~1 HEAD
    pit log --oneline
    pit --no-replace-objects log --oneline
    pit -c core.useReplaceRefs=false log --oneline
    pit cat-file -p HEAD~1
    pit fsck
    pit replace -d HEAD~1
    pit replace -d HEAD~1
    pit replace -d nope
    pit replace --graft HEAD
    pit log --oneline
    pit replace --graft HEAD HEAD~1 HEAD~2
    pit replace -f --graft HEAD v1 v2
    pit replace -d HEAD
    pit replace HEAD HEAD:f
    pit replace nope HEAD
    pit replace HEAD
    pit replace --graft HEAD HEAD~1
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

[Test]
procedure SendsRealObjects;
begin
  // Replacements are for reading only: packs and checks have what is stored
  TTwin.Create.Run(
    Start +
        '''
    git commit -q --allow-empty -m last
    git replace --graft HEAD
    x log --format=%s
    cd .
    git init -q --bare b.git
    x -C w push -q ../b.git main
    x -C b.git log --format=%s
    x -C w push -q ../b.git refs/replace/*:refs/replace/*
    x -C b.git log --format=%s
    state b.git
    x clone -q --shared w s
    x -C s log --format=%s
    x clone -q --mirror w m
    x -C m log --format=%s
    x -C m repack -adq
    state m

    '''
  );
end;

end.
