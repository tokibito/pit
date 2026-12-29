unit Pit.Keeping_test;

// What must not get lost: local changes, files that are not tracked, and commits.

interface

implementation

uses
  Pit.Harness,
  Pit.Platform,
  Puy.Testing,
  System.SysUtils;

[Test]
procedure KeepsChangesWhenOperationsAreAborted;
begin
  TPair.Create.Script(
    '''
    write a '1\n'
    write b '1\n'
    write c '1\n'
    git add .
    git commit -m one
    git tag start
    git switch -c side
    write a 'side\n'
    write c 'side\n'
    write new 'new\n'
    rm b
    git add -A
    git commit -m side
    write d 'd\n'
    git add d
    git commit -m d
    git switch main
    write a 'main\n'
    git commit -a -m main
    git tag main1
    # A change after the merge, one that was there before, and files at old places
    git? merge side
    write new 'mine\n'
    git? merge --abort
    git? reset --merge
    git reset -q --hard
    git? merge side
    write b 'mine\n'
    git? merge --abort
    rm b
    git? merge --abort
    write c 'mine\n'
    git? cherry-pick side~1
    write b 'mine\n'
    git? cherry-pick --abort
    git? cherry-pick --skip
    git reset -q --hard
    git? cherry-pick side~1 side
    write a 'solved\n'
    git? commit -a -m solved
    git? cherry-pick --abort
    git? cherry-pick --abort
    git reset -q --hard main1
    git? cherry-pick -x side~1 side
    write a 'solved\n'
    git add -A
    git? cherry-pick --continue
    git log --format=%B -n 3
    git reset -q --hard main1
    write c 'staged\n'
    git add c
    write c 'later\n'
    git? reset --merge
    git? reset --merge start
    git? reset --soft start
    '''
  );
end;

[Test]
procedure KeepsFilesInTheWay;
begin
  TPair.Create.Script(
    '''
    write .gitignore '*.o\n'
    write a '1\n'
    write d/b '1\n'
    git add .
    git commit -m one
    git switch -c side
    write n 'n\n'
    write e/f 'f\n'
    git add .
    git commit -m side
    git switch main
    write n 'mine\n'
    write e 'mine\n'
    git? switch --discard-changes side
    git? switch side
    git? checkout side
    git? merge side
    git? read-tree -m -u HEAD side
    git? reset --merge side
    git? checkout -f side
    git? checkout -f main
    rm d
    write d 'mine\n'
    git? switch side
    git? switch --discard-changes side
    git? checkout-index -a
    git? checkout-index -q d/b
    git? clean -f
    rm d
    git checkout -- d
    # A directory where a tracked file was
    rm a
    write a/x 'mine\n'
    git? clean -f -d
    git? clean -f -d -x
    git? switch side
    git? stash push --staged
    rm a
    git? checkout -- a
    git checkout --orphan none side
    '''
  );
end;

[Test]
procedure KeepsWhatIsBehindLinks;
begin
  if IsWindows then
    Exit;
  TPair.Create.Script(
    '''
    write a '1\n'
    write d/b '1\n'
    git add .
    git commit -m one
    git tag start
    git rm -q -r d
    git commit -m two
    git checkout -q start
    rm d
    write other/b 'other\n'
    link other d
    git status -s
    git? checkout main
    git? add d/b
    git reset -q --hard main
    git status -s
    '''
  );
end;

[Test]
procedure CleansNothingThatIsIgnored;
begin
  TPair.Create.Script(
    '''
    write doc/a 'a\n'
    write doc/n/b 'b\n'
    git add .
    git commit -m one
    write .gitignore 'doc/\n!doc/c\n'
    write doc/c 'c\n'
    write doc/d 'd\n'
    write doc/n/e 'e\n'
    write f 'f\n'
    git clean -n
    git clean -n -d
    git clean -n -d -X
    git clean -n -d -x
    git clean -n -d doc
    git clean -n -d -e f
    git clean -f -d
    git clean -f -X
    '''
  );
end;

[Test]
procedure KeepsFilesOutsideOfTheCone;
begin
  TPair.Create.Script(
    '''
    write a '1\n'
    write d/b '1\n'
    write e/f '1\n'
    git add .
    git commit -m one
    write e/f '2\n'
    git commit -a -m two
    git sparse-checkout set d
    git restore --source HEAD --staged --worktree .
    git ls-files -t
    git restore --source HEAD~1 --staged .
    git ls-files -t
    git reset -q --hard
    git reset -q HEAD~1 -- .
    git ls-files -t
    git reset -q --hard
    git sparse-checkout reapply
    write e 'mine\n'
    git? sparse-checkout disable
    git ls-files -t
    rm e
    git checkout -- .
    write .gitignore '*.o\n'
    write e/x.o 'x\n'
    git sparse-checkout set d
    git sparse-checkout disable
    write e/y 'y\n'
    git? sparse-checkout set d
    git commit -a -m three
    '''
  );
end;

[Test]
procedure KeepsChangesOfAStash;
begin
  // git 2.43 cannot stash there
  if UsesSha256 then
    Exit;
  TPair.Create.Script(
    '''
    write a '1\n'
    write b '1\n'
    write d/b '1\n'
    git add .
    git commit -m one
    # Only taken out of the index
    git rm -q --cached b
    write b 'mine\n'
    git stash
    git stash show -p
    git stash pop
    git reset -q --hard
    # Changes outside of a sparse checkout, which only the stash has
    write d/b 'mine\n'
    write b 'mine\n'
    git stash
    git? sparse-checkout set --no-cone /b
    git? stash pop
    git sparse-checkout disable
    git reset -q --hard
    # The untracked files come back also when the others cannot
    write a '2\n'
    write n 'n\n'
    git stash -u
    write a '3\n'
    git? stash pop
    git? stash pop --index
    git reset -q --hard
    git? stash drop
    rm n
    # Something else at the place of a file that comes back
    git rm -q a
    write a/x 'mine\n'
    git? stash push --staged
    git status -s
    rm a
    git reset -q --hard
    git rm -q --cached b
    write b 'mine\n'
    git? rebase --autostash HEAD
    git? merge --autostash HEAD
    '''
  );
end;

[Test]
procedure KeepsChangesWhenAMailIsPutOff;
begin
  var Pair := TPair.Create;
  Pair.Script(
    '''
    write a '1\n'
    write n '1\n'
    git add .
    git commit -m one
    write n '2\n'
    write a '2\n'
    git commit -a -m two
    write b 'b\n'
    git add b
    git commit -m three
    git branch side
    git reset -q --hard HEAD~2
    write a '3\n'
    git commit -a -m main
    '''
  );
  var Mails := Pair.Sandbox.Git('g', ['format-patch', '--stdout', '-2', 'side']).Output;
  for var Way in ['--abort', '--skip'] do
  begin
    Pair.Run(['am'], Mails);
    Pair.Write('n', 'mine'#10);
    Pair.Do_('am ' + Way);
    Pair.Compare;
    Pair.Do_('reset -q --hard');
    Pair.Do_('am --quit');
    // Changes that were staged before
    Pair.Write('n', 'staged'#10);
    Pair.Do_('add n');
    Pair.Run(['am'], Mails);
    Pair.Do_('am --continue');
    Pair.Compare;
    Pair.Do_('am --quit');
    Pair.Do_('reset -q --hard');
  end;
  Pair.Fsck;
end;

[Test]
procedure StopsAtCommandsThatFail;
begin
  var Pair := TPair.Create;
  Pair.Script(
    '''
    write a '1\n'
    git add .
    git commit -m one
    write b '1\n'
    git add .
    git commit -m two
    write c '1\n'
    git add .
    git commit -m three
    write c '2\n'
    git commit -a -m 'fixup! three'
    write c '1\n'
    git commit -a -m four
    '''
  );
  var Commit: TFunc<string, string> :=
      function(Name: string): string
      begin
        Result := Pair.Sandbox.Git('g', ['rev-parse', Name]).Text;
      end;
  var Lists: TArray<string> := [
    'reset nowhere'#10'pick ' + Commit('HEAD') + #10,
    'merge nowhere'#10'pick ' + Commit('HEAD') + #10,
    'label a..b'#10,
    'drop ' + Commit('HEAD~2') + #10'fixup ' + Commit('HEAD') + #10,
    // Nothing is left of the first commit
    'pick ' + Commit('HEAD~1') + #10'fixup ' + Commit('HEAD') + #10,
    'pick ' + Commit('HEAD~2') + #10'fixup -C ' + Commit('HEAD~1') + #10'fixup ' +
        Commit('HEAD') + #10
  ];
  Pair.Do_('tag start');
  for var List in Lists do
  begin
    Pair.Sandbox.WriteFile('todo', List);
    Pair.Sandbox.SetVariable(
      'GIT_SEQUENCE_EDITOR',
      'cp ' + QuoteForShell(Pair.Sandbox.PathOf('todo'))
    );
    Pair.Do_('rebase -i HEAD~3');
    Pair.Compare;
    Pair.Do_('rebase --continue');
    Pair.Compare;
    Pair.Do_('rebase --skip');
    Pair.Compare;
    Pair.Do_('rebase --abort');
    Pair.Do_('log --format=%B');
    Pair.Compare;
    Pair.Do_('reset -q --hard start');
  end;
  Pair.Fsck;
end;

end.
