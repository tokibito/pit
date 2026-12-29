unit Pit.Joined_test;

// What stash, rebase, `add -p` and the merges do together with converted line breaks, hooks,
// attributes and editors.

interface

implementation

uses
  Pit.Harness,
  Puy.Testing,
  System.SysUtils;

procedure Answer(const Pair: TPair; const Args: TArray<string>; const Input: string);
begin
  Pair.CompareOutput := True;
  Pair.Run(Args, Input);
  Pair.Compare;
end;

// Files whose line breaks are converted, and a change of two hunks in one of them
function MakeConverted(const Attributes: string): TPair;
begin
  Result := TPair.Create;
  Result.Write('.gitattributes', Attributes);
  Result.Script(
    '''
    write f '1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n'
    write g 'x\ny\nz\n'
    write mixed 'b\r\nb\n'
    git add .
    git commit -m one
    git config core.autocrlf true
    rm f
    rm g
    git checkout -- .
    write f '1\r\ntwo\r\n3\r\n4\r\n5\r\n6\r\n7\r\n8\r\nnine\r\n10\r\n'
    '''
  );
end;

[TestCase('')]
[TestCase('g conflict-marker-size=12\nf merge=union\n')]
procedure StashesConverted(const Attributes: string);
begin
  // git 2.43 cannot stash there
  if UsesSha256 then
    Exit;
  var Pair := MakeConverted(Attributes.Replace('\n', #10));
  Pair.Script(
    '''
    git stash
    git stash show -p
    git stash pop
    git ls-files --eol
    git add f
    append g 'end\r\n'
    git stash push --staged
    git ls-files --eol
    git stash pop --index
    git stash -k
    write f '1\r\nzwei\r\n3\r\n4\r\n5\r\n6\r\n7\r\n8\r\n9\r\n10\r\n'
    git commit -a -m two
    git stash pop
    git ls-files --eol
    git diff
    git reset -q --hard
    '''
  );
  Pair.Write('f', '1'#13#10'2'#13#10);
  Pair.Write('list', 'g'#0'f'#0);
  Answer(Pair, ['stash', 'push', '--pathspec-from-file=list', '--pathspec-file-nul'], '');
  Answer(Pair, ['stash', 'push', '--pathspec-from-file=-'], 'list'#10);
  Answer(Pair, ['stash', 'pop'], '');
  Answer(Pair, ['stash', '-p'], 'y'#10);
  Answer(Pair, ['ls-files', '--eol'], '');
end;

[Test]
procedure ChoosesConvertedHunks;
begin
  var Pair := MakeConverted('');
  Answer(Pair, ['add', '-p'], 's'#10'y'#10'n'#10);
  Answer(Pair, ['diff', '--cached'], '');
  Answer(Pair, ['checkout', '-p'], 'y'#10);
  Answer(Pair, ['ls-files', '--eol'], '');
  Answer(Pair, ['reset', '-p'], 'y'#10);
  Answer(Pair, ['commit', '-p', '-m', 'two'], 'y'#10);
  Answer(Pair, ['checkout', '-p', 'HEAD~1'], 'y'#10);
  Answer(Pair, ['ls-files', '--eol'], '');
  Pair.Fsck;
end;

[Test]
procedure RebasesConverted;
begin
  var Pair := MakeConverted('');
  Pair.Sandbox.SetVariable('GIT_SEQUENCE_EDITOR', SedInPlace('1{h;d;};2{G;}'));
  Pair.Script(
    '''
    git commit -a -m two
    append g 'more\r\n'
    git commit -a -m three
    git branch side
    git rebase -i HEAD~2
    git rebase -f HEAD~2
    git ls-files --eol
    git checkout -b other HEAD~2
    write f '1\r\nzwei\r\n3\r\n'
    git commit -a -m four
    git rebase side
    git ls-files --eol
    git diff
    write f '1\r\ndeux\r\n3\r\n'
    git add f
    git rebase --continue
    git reset --hard HEAD~2
    git ls-files --eol
    '''
  );
end;

[TestCase('ours')]
[TestCase('theirs')]
[TestCase('ignore-space-change')]
[TestCase('ignore-all-space')]
[TestCase('ignore-space-at-eol')]
[TestCase('ignore-cr-at-eol')]
[TestCase('renormalize')]
[TestCase('patience')]
[TestCase('diff-algorithm=myers')]
[TestCase('find-renames=90')]
[TestCase('rename-threshold=10%')]
[TestCase('no-renames')]
[TestCase('subtree=d')]
[TestCase('nope')]
procedure MergesWithStrategyOptions(const Name: string);
begin
  var Pair := TPair.Create;
  Pair.Script(
    '''
    write f 'a b\nc\nd\ne  f\ng\nh\ni\nj\n'
    write d/r '1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n'
    git add .
    git commit -m one
    git branch side
    write f 'a  b\nc\nd\ne f \nG\nh\ni\nj\n'
    rm d/r
    write d/r2 '1\n2\n3\n4\n5\n6\n7\nq\n'
    git add .
    git commit -m two
    git checkout side
    write f 'a b\nc c\nd\ne  F\ng \nh\r\ni\nJ\n'
    append d/r '11\n'
    git commit -a -m three
    git checkout main
    '''
  );
  Answer(Pair, ['merge', '-X', Name, 'side'], '');
  Answer(Pair, ['reset', '--hard'], '');
  // git does not check the option here
  if Name <> 'nope' then
    Answer(Pair, ['cherry-pick', '-X', Name, 'side'], '');
end;

[Test]
procedure MergesWithOldStrategies;
begin
  TPair.Create.Script(
    '''
    write lib/x/a '1\n'
    write lib/x/b '2\n'
    write f '1\n2\n3\n4\n5\n'
    git add .
    git commit -m one
    git branch side
    write f 'one\n2\n3\n4\n5\n'
    git commit -a -m two
    git checkout side
    write f '1\n2\n3\n4\nfive\n'
    write new 'n\n'
    git add .
    git commit -m three
    git merge -s resolve main
    git log -1 --format=%B%p
    git reset --hard HEAD~1
    git merge -s resolve --no-commit main
    git reset --hard
    git checkout --orphan part
    git rm -rfq .
    write a '1\n'
    write b '2\n'
    git add .
    git commit -m p1
    git checkout side
    git merge -s subtree --allow-unrelated-histories part
    git checkout part
    write b '3\n'
    write c '4\n'
    git add .
    git commit -m p2
    git checkout side
    git merge -s subtree part
    git ls-files -s
    '''
  );
end;

{ Editors }

// Runs a command whose editor keeps what the user sees, and compares it
procedure Look(const Pair: TPair; const Line: string);
begin
  Pair.Do_(Line);
  Pair.Compare;
  var Names: TArray<string> := ['g', 'p'];
  var Seen: TArray<string> := [];
  for var Side in Names do
    Seen := Seen + [Pair.Sandbox.ReadFile(Side + '-seen')];
  if WithoutAdvice(Seen[0]) <> WithoutAdvice(Seen[1]) then
    raise EMismatch.Create(
      'other texts in the editor of ' + Line + ':'#10 + Seen[0] + #10'and'#10 + Seen[1]
    );
end;

[Test]
procedure ExplainsInTheEditor;
begin
  var Pair := TPair.Create;
  // The directories are named like the sides
  Pair.Sandbox.SetVariable(
    'GIT_EDITOR',
    'see() { cat "$1" >> "../$(basename "$PWD")-seen"; }; see'
  );
  Pair.CompareOutput := True;
  Pair.Script(
    '''
    write a '1\n'
    write b '2\n'
    git add .
    git commit -m one
    git branch side
    write a '1\n1\n'
    git commit -a -m two
    git checkout side
    write b '2\n2\n'
    git commit -a -m 'three\n\nbody'
    write b '3\n'
    git commit -a -m four
    write a 'x\n'
    git add a
    write b 'y\n'
    '''
  );
  Look(Pair, 'commit -vv');
  Look(Pair, 'commit --amend -v');
  Look(Pair, 'commit --cleanup=scissors --allow-empty -e -m x');
  Look(Pair, 'commit --allow-empty --fixup=amend:HEAD~2');
  Look(Pair, 'commit --allow-empty --fixup=reword:HEAD~1');
  Look(Pair, 'commit --allow-empty --squash=HEAD~2');
  Look(Pair, 'reset --hard HEAD~4');
  Look(Pair, 'tag -a t1');
  Look(Pair, 'revert -e HEAD');
  Look(Pair, 'checkout -B m main');
  Look(Pair, 'merge -e side~2');
  Look(Pair, 'cherry-pick -e side~3');
  Look(Pair, 'merge --squash side~1');
  Look(Pair, 'checkout -f side');
  Pair.Sandbox.SetVariable(
    'GIT_SEQUENCE_EDITOR',
    SedInPlace('1s/pick/reword/;2s/pick/squash/;3s/pick/edit/')
  );
  Look(Pair, 'rebase -i --root');
  Pair.Write('b', 'edited'#10);
  Look(Pair, 'add b');
  Look(Pair, 'rebase --continue');
  Look(Pair, 'rebase --abort');
end;

[Test]
procedure RebasesWithDatesAndSignoff;
begin
  var Pair := TPair.Create;
  Pair.Script(
    '''
    write a '1\n'
    git add .
    git commit -m one
    git branch side
    write a '2\n'
    git commit -a -m two
    git checkout side
    write b 'b\n'
    git add .
    git commit -m three --date='2001-01-01 00:00 +0000'
    write c 'c\n'
    git add .
    git commit -m four
    git rebase --committer-date-is-author-date main
    git log --format='%ad %cd %s'
    git rebase --signoff main
    git log --format=%B
    git checkout main
    git commit --amend -m other
    git branch -u main side
    git checkout side
    git rebase
    git log --format=%s
    git rebase --ignore-date --foo main
    '''
  );
  // The time of now, which is not the one of the environment
  Pair.Sandbox.Pit('p', ['rebase', '--ignore-date', 'main']);
  Assert(not Pair.Sandbox.Pit('p', ['log', '-1', '--format=%ad']).Text.Contains(' 2001 '));
end;

[Test]
procedure TellsHooksAboutTheRebase;
begin
  var Pair := TPair.Create;
  Pair.Script(
    '''
    write a '1\n'
    git add .
    git commit -m one
    git branch side
    write a '2\n'
    git commit -a -m two
    git checkout side
    write b 'b\n'
    git add .
    git commit -m three
    write c 'c\n'
    git add .
    git commit -m four
    '''
  );
  var Names: TArray<string> := [
    'pre-rebase',
    'post-checkout',
    'pre-commit',
    'prepare-commit-msg',
    'commit-msg',
    'post-commit',
    'post-rewrite'
  ];
  for var Name in Names do
  begin
    Pair.Write(
      '.git/hooks/' + Name,
      '#!/bin/sh'#10'echo "' + Name + ' $@" >> hooks.log'#10
    );
    Pair.SetMode('.git/hooks/' + Name, '755');
  end;
  Pair.Sandbox.SetVariable('GIT_SEQUENCE_EDITOR', SedInPlace('1s/pick/reword/;2s/pick/fixup/'));
  Pair.Script(
    '''
    git rebase -i main
    git restore a
    git bisect start HEAD HEAD~1
    git bisect reset
    '''
  );
end;

end.
