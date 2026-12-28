unit Pit.Plumbing_test;

interface

implementation

uses
  Pit.Harness,
  Puy.Testing,
  System.SysUtils;

// Checks that git and pit print the same
procedure SameOutput(const Pair: TPair; const Line: string; const Input: string = '');
begin
  Pair.CompareOutput := True;
  Pair.Run(Line.Split([' ']), Input);
end;

[Test]
procedure HashesObjects;
begin
  var Pair := TPair.Create;
  SameOutput(Pair, 'hash-object --stdin', 'hello'#10);
  SameOutput(Pair, 'hash-object --stdin', '');
  SameOutput(Pair, 'hash-object -w --stdin', 'été'#10);
  var Large := '';
  for var I := 1 to 20000 do
    Large := Large + I.ToString + ' line'#10;
  Pair.Write('large.txt', Large);
  var Id := Pair.Do_('hash-object -w large.txt').Text;
  SameOutput(Pair, 'cat-file -s ' + Id);
  SameOutput(Pair, 'cat-file blob ' + Id);
  SameOutput(Pair, 'cat-file -t ' + Id);
  SameOutput(Pair, 'cat-file -p ' + Copy(Id, 1, 8));
  SameOutput(Pair, 'hash-object missing.txt');
  SameOutput(Pair, 'hash-object -t tree --stdin', 'bad');
  Pair.Fsck;
end;

[Test]
procedure WritesTreesAndCommits;
begin
  var Pair := TPair.Create;
  // The order of files and directories with the same start
  Pair.Write('a.txt', 'one'#10);
  Pair.Write('a/x', 'two'#10);
  Pair.Write('a/y/z', 'three'#10);
  Pair.Write('a-b', 'four'#10);
  Pair.Write('a0', 'five'#10);
  Pair.Write('run.sh', '#!/bin/sh'#10);
  Pair.Write('日本語.txt', 'six'#10);
  Pair.SetMode('run.sh', '755');
  Pair.Link('a.txt', 'link');
  Pair.CompareOutput := True;
  Pair.Run([
    'update-index',
    '--add',
    'a.txt',
    'a/x',
    'a/y/z',
    'a-b',
    'a0',
    'run.sh',
    'link',
    '日本語.txt'
  ]);
  Pair.Compare;
  var Tree := Pair.Ok('write-tree').Text;
  Pair.Ok('cat-file -p ' + Tree);
  Pair.Ok('cat-file tree ' + Tree);
  Pair.Ok('ls-tree -r ' + Tree);
  Pair.Ok('ls-tree -r -t ' + Tree);
  Pair.Ok('ls-tree ' + Tree + ' a/');
  Pair.Ok('ls-tree ' + Tree + ' a/y a0');
  var First := Pair.Run(['commit-tree', Tree, '-m', 'first', '-m', 'body']).Text;
  var Second := Pair.Run(['commit-tree', Tree, '-p', First], 'from the input'#10).Text;
  Pair.Ok('cat-file -p ' + Second);
  Pair.Ok('update-ref refs/heads/main ' + Second);
  Pair.Ok(
    'update-ref -m reason refs/heads/other ' + First + ' 0000000000000000000000000000000000000000'
  );
  Pair.Do_('update-ref refs/heads/other ' + Second + ' ' + Second);
  Pair.Ok('rev-parse HEAD HEAD^ HEAD~1 main other HEAD^{tree} HEAD:a/y/z :a0');
  Pair.Do_('rev-parse --verify HEAD~2');
  Pair.Do_('rev-parse --verify -q nothing');
  Pair.Ok('rev-parse --short HEAD');
  Pair.Ok('rev-parse --abbrev-ref HEAD');
  Pair.Ok('symbolic-ref HEAD');
  Pair.Ok('for-each-ref');
  Pair.Ok('show-ref');
  Pair.Do_('commit-tree ' + First + ' -p ' + Tree);
  Pair.Do_('cat-file -p 1234567');
  Pair.Compare;
  Pair.Fsck;
end;

[Test]
procedure ReadsWhatGitWrote;
begin
  var Box := TSandbox.Create;
  Box.Git('', ['init', '-q', 'r']);
  Box.WriteFile('r/a', 'a'#10);
  Box.WriteFile('r/b/c', 'c'#10);
  Box.Git('r', ['add', '.']);
  Box.Git('r', ['commit', '-q', '-m', 'one']);
  Assert(
    Box.Pit('r', ['cat-file', '-p', 'HEAD^{tree}']).Output =
        Box.Git('r', ['cat-file', '-p', 'HEAD^{tree}']).Output
  );
  Assert(Box.Pit('r', ['ls-files', '-s']).Output = Box.Git('r', ['ls-files', '-s']).Output);
  Assert(
    Box.Pit('r', ['cat-file', 'commit', 'HEAD']).Output =
        Box.Git('r', ['cat-file', 'commit', 'HEAD']).Output
  );
  // Damaged contents are an error and not other contents
  var Id := Box.Git('r', ['rev-parse', 'HEAD:a']).Text;
  Box.Tool('chmod', 'r', ['u+w', '.git/objects/' + Copy(Id, 1, 2) + '/' + Copy(Id, 3, 38)]);
  Box.WriteFile('r/.git/objects/' + Copy(Id, 1, 2) + '/' + Copy(Id, 3, 38), 'damaged');
  Assert(Box.Pit('r', ['cat-file', '-p', Id]).Code <> 0);
end;

[Test]
procedure ReadsAndChangesTheConfiguration;
begin
  var Pair := TPair.Create;
  Pair.CompareOutput := True;
  Pair.Ok('config a.b value');
  Pair.Run(['config', 'Remote.Some Name.URL', 'x # y; "z"\']);
  Pair.Run(['config', 'remote.Some Name.url']);
  Pair.Ok('config --add a.b second');
  Pair.Ok('config --get-all a.b');
  Pair.Ok('config a.c third');
  Pair.Ok('config a.c fourth');
  Pair.Ok('config --unset a.c');
  Pair.Do_('config --get a.c');
  Pair.Do_('config nosection');
  Pair.Ok('config core.filemode');
  Pair.Ok('config --bool core.bare');
end;

end.
