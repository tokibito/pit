unit Pit.Sparse_test;

interface

implementation

uses
  Pit.Harness,
  Pit.Sparse,
  Puy.Testing,
  System.SysUtils;

const
  Files = '''
    write top one\n
    write a/f 1\n2\n3\n4\n5\n
    write a/b/f 1\n2\n3\n4\n5\n
    write a/b/c/f deep\n
    write a/d/f other\n
    write x/f 1\n2\n3\n4\n5\n
    write x/y/f y\n
    write z/f 1\n2\n3\n4\n5\n
    write 'w s/日本/f' s\n
    git add .
    git commit -q -m first
    ''';

// The patterns and the configuration too
procedure Same(const Pair: TPair; const Name: string);
begin
  var Left := '';
  var Right := '';
  if FileExists(Pair.Sandbox.PathOf('g/.git/' + Name)) then
    Left := Pair.Sandbox.ReadFile('g/.git/' + Name);
  if FileExists(Pair.Sandbox.PathOf('p/.git/' + Name)) then
    Right := Pair.Sandbox.ReadFile('p/.git/' + Name);
  if Left <> Right then
    raise EMismatch.Create(Name + #10'--- git'#10 + Left + #10'--- pit'#10 + Right);
end;

procedure Run(const Pair: TPair; const Text: string);
begin
  for var Line in Text.Split([#10]) do
  begin
    if Line.Trim = '' then
      Continue;
    Pair.Script(Line + #10'git ls-files -t');
    Same(Pair, 'info/sparse-checkout');
    Same(Pair, 'config.worktree');
  end;
end;

[Test]
procedure ChoosesDirectories;
begin
  var Pair := TPair.Create;
  Pair.Script(Files);
  Run(
    Pair,
    '''
    git sparse-checkout list
    git sparse-checkout add a
    git sparse-checkout reapply
    git sparse-checkout
    git sparse-checkout nonsense
    git sparse-checkout init
    git sparse-checkout list
    git status
    git sparse-checkout set a/b x
    git sparse-checkout list
    git sparse-checkout add a/d
    git status
    git status --short
    git sparse-checkout set 'w s/日本' a a/b
    git sparse-checkout list
    git sparse-checkout set top
    git sparse-checkout set /a
    git sparse-checkout set 'a*'
    git sparse-checkout set '!a'
    git sparse-checkout set --skip-checks 'a*'
    git sparse-checkout list
    git sparse-checkout set missing
    git -C a sparse-checkout list
    git sparse-checkout set a/d
    git -C a sparse-checkout set b
    git sparse-checkout list
    git sparse-checkout reapply
    git log --oneline
    git sparse-checkout set
    git sparse-checkout disable
    git sparse-checkout list
    git status
    git sparse-checkout init
    '''
  );
end;

[Test]
procedure ChoosesByPatterns;
begin
  var Pair := TPair.Create;
  Pair.Script(Files);
  Run(
    Pair,
    '''
    git sparse-checkout set --no-cone '/*' '!/a/' 'a/b/f'
    git sparse-checkout list
    git sparse-checkout add 'x/*' '!x/y'
    git sparse-checkout list
    git status
    git -C x sparse-checkout set y
    git sparse-checkout set '*f' '!z/'
    git sparse-checkout init --cone
    git sparse-checkout set --cone x
    git sparse-checkout set --no-cone
    git sparse-checkout disable
    '''
  );
  Pair.CompareOutput := True;
  Pair.Do_('sparse-checkout set a');
  Pair.Run(['sparse-checkout', 'set', '--stdin'], 'x'#10'"w s/\346\227\245\346\234\254"'#10);
  Pair.Compare;
  Same(Pair, 'info/sparse-checkout');
  Pair.Run(
    ['sparse-checkout', 'check-rules'],
    'a/f'#10'x/f'#10'top'#10'"w s/\346\227\245\346\234\254/f"'#10
  );
  Pair.Run(['sparse-checkout', 'check-rules', '-z'], 'a/f'#0'x/f'#0'top'#0);
  Pair.Write('rules', '/a/'#10'!/a/b/'#10);
  Pair.Run(
    ['sparse-checkout', 'check-rules', '--no-cone', '--rules-file', 'rules'],
    'a/f'#10'a/b/f'#10'x'#10
  );
  Pair.Write('rules', 'a/b'#10);
  Pair.Run(
    ['sparse-checkout', 'check-rules', '--cone', '--rules-file', 'rules'],
    'a/f'#10'a/b/f'#10'a/d/f'#10'x'#10
  );
end;

[Test]
procedure KeepsChangedFiles;
begin
  var Pair := TPair.Create;
  Pair.Script(Files);
  Run(
    Pair,
    '''
    git sparse-checkout set a
    append a/d/f changed\n
    git sparse-checkout set x
    git status --short
    git status
    git checkout a/d/f
    git sparse-checkout reapply
    write z/f changed\n
    git status --short
    git add z/f
    git add .
    git add -A
    git add top z
    git add --sparse z/f
    git status --short
    git commit -q -m second
    write z/new new\n
    git add z/new
    git add .
    git add --sparse .
    git commit -q -m third
    git sparse-checkout reapply
    '''
  );
end;

[Test]
procedure StaysSparse;
begin
  var Pair := TPair.Create;
  Pair.Script(Files);
  Pair.Script(
    '''
    git switch -q -c side
    write x/f one\n2\n3\n4\n5\n
    write z/f one\n2\n3\n4\n5\n
    write z/new new\n
    write a/new new\n
    git add .
    git commit -q -m side
    git switch -q main
    write x/f eins\n2\n3\n4\n5\n
    write z/f 1\n2\n3\n4\nfive\n
    git commit -q -a -m main
    '''
  );
  Run(
    Pair,
    '''
    git sparse-checkout set a
    git switch side
    git switch main
    git merge -q -X ours -m merged side
    git status --short
    git reset -q --hard HEAD^
    git? merge side
    git status --short
    git status
    write x/f solved\n
    git add x/f
    git add -A
    git commit -q -m solved
    git add --sparse x/f
    git commit -q -m solved
    git log --oneline --stat
    git reset --hard HEAD^
    git rm x/f
    git rm -r x
    git rm -r -q .
    git reset -q --hard
    git rm --sparse x/f
    git reset -q
    git status --short
    git mv a/f x/g
    git mv --sparse a/f x/g
    git reset -q --hard
    git restore x
    git checkout -- x/f
    git checkout HEAD -- x/f
    git checkout side -- z/f
    git reset -q --hard
    git checkout .
    git restore .
    git reset -q HEAD^
    git reset -q --hard
    git? cherry-pick side
    git status --short
    git cherry-pick --abort
    git status
    git diff
    git diff HEAD~1
    '''
  );
end;

[Test]
procedure GoesBackToASparseCheckout;
begin
  var Pair := TPair.Create;
  Pair.Script(Files);
  Pair.Script(
    '''
    write x/.gitignore *.log\n
    write x/gone gone\n
    git add .
    git commit -q -m ignore
    git switch -q -c side
    git rm -q x/gone
    write x/f one\n2\n3\n4\n5\n
    write z/f one\n2\n3\n4\n5\n
    write z/new new\n
    git add .
    git commit -q -m side
    git switch -q main
    write x/f eins\n2\n3\n4\n5\n
    git commit -q -a -m main
    '''
  );
  Run(
    Pair,
    '''
    git sparse-checkout set a
    git? merge side
    git merge --abort
    git status --short
    git sparse-checkout reapply
    write x/a.log log
    write x/y/b.log log
    write x/c.txt text
    git status --short
    git status --short --ignored
    git check-ignore x/a.log x/y/b.log
    '''
  );
end;

[Test]
procedure ClonesSparsely;
begin
  var Pair := TPair.Create;
  Pair.Script(Files);
  var Box := Pair.Sandbox;
  Assert(Box.Git('', ['clone', '-q', '--sparse', 'g', 'one']).Code = 0);
  var Outcome := Box.Pit('', ['clone', '-q', '--sparse', 'g', 'two']);
  if Outcome.Code <> 0 then
    raise EMismatch.Create(Outcome.Error);
  var Commands: TArray<string> := ['ls-files -t', 'status', 'sparse-checkout list', 'config -l'];
  for var Line in Commands do
  begin
    var Left := Box.Git('one', Line.Split([' '])).Output;
    var Right := Box.Git('two', Line.Split([' '])).Output;
    if Left <> Right then
      raise EMismatch.Create(Line + #10 + Left + #10 + Right);
  end;
  Assert(not DirectoryExists(Box.PathOf('two/a')));
  // A sparse index is read as if it had all files
  Assert(Box.Git('one', ['sparse-checkout', 'set', '--sparse-index', 'a/b']).Code = 0);
  for var Line in ['ls-files -t', 'ls-files -s', 'status', 'diff --cached'] do
    Assert(
      Box.Git('one', Line.Split([' '])).Output = Box.Pit('one', Line.Split([' '])).Output
    );
  Box.WriteFile('one/a/b/new', 'x');
  Assert(Box.Pit('one', ['add', '.']).Code = 0);
  Assert(Box.Pit('one', ['commit', '-q', '-m', 'new']).Code = 0);
  Assert(Box.Git('one', ['status', '--short']).Output = '');
  Assert(Box.Git('one', ['fsck', '--strict']).Code = 0);
end;

[Test]
procedure KnowsWhatIsIncluded;
begin
  var Cone := TSparse.Create(ConeLines(['a/b', 'x', 'q*r']), True);
  Assert(Cone.IsCone);
  Assert(Cone.Includes('top') and Cone.Includes('a/f') and Cone.Includes('a/b/c/f'));
  Assert(Cone.Includes('q*r/f') and not Cone.Includes('qxr/f') and not Cone.Includes('a/d/f'));
  Assert(string.Join(',', Cone.Directories) = 'a/b,q*r,x');
end;

end.
