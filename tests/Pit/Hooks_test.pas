unit Pit.Hooks_test;

// When hooks run, with what, and what they can keep from happening.

interface

implementation

uses
  Pit.Harness,
  Puy.Testing,
  System.SysUtils;

const
  // Writes its name, its arguments, the input and a part of the environment to `log`
  Recorder =
      '''
      #!/bin/sh
      # The place of the log does not depend on where the hook runs
      log="$(dirname "$0")/../../log"
      {
        echo "$(basename "$0") [$*]"
        echo "index $GIT_INDEX_FILE prefix $GIT_PREFIX editor $GIT_EDITOR" | sed 's/next-index-[0-9]*/next-index/; s,/.*/\.git/,,'
        case $(basename "$0") in post-rewrite|pre-push) cat;; esac
      } >> "$log"
      ''';
  Names: array[0..9] of string = (
    'pre-commit',
    'prepare-commit-msg',
    'commit-msg',
    'post-commit',
    'pre-merge-commit',
    'post-merge',
    'pre-rebase',
    'post-checkout',
    'post-rewrite',
    'pre-push'
  );

function RecordingPair: TPair;
begin
  Result := TPair.Create;
  Result.Write('.gitignore', 'log'#10);
  for var Name in Names do
  begin
    Result.Write('.git/hooks/' + Name, Recorder + #10);
    Result.SetMode('.git/hooks/' + Name, '755');
  end;
end;

[Test]
procedure RunsForCommits;
begin
  RecordingPair.Script(
    '''
    write a '1\n'
    write 'd d/b' '1\n'
    git add .
    git commit -m one
    git -C 'd d' commit --allow-empty -m two
    git commit --amend --no-edit --allow-empty
    git commit --amend -m new --allow-empty
    git commit --no-verify --allow-empty -m three
    append a '2\n'
    git commit -am four
    append a '3\n'
    append 'd d/b' '3\n'
    git commit -m five a
    git commit -e -m six --allow-empty
    git revert --no-edit HEAD~1
    '''
  );
end;

[Test]
procedure RunsForBranches;
begin
  RecordingPair.Script(
    '''
    write a '1\n'
    git add .
    git commit -m one
    git checkout -b side
    write s 's\n'
    git add s
    git commit -m side
    git checkout main
    write m 'm\n'
    git add m
    git commit -m main
    git merge side
    git checkout -- a
    git checkout --detach HEAD~1
    git switch main
    git switch -c ff HEAD~1
    git merge main
    git reset --hard HEAD~1
    git merge --squash main
    git reset --hard
    write t 't\n'
    git add t
    git commit -m t
    git rebase main
    git cherry-pick --allow-empty side~1
    '''
  );
end;

procedure Hook(const Pair: TPair; const Name, Text: string);
begin
  Pair.Write('.git/hooks/' + Name, '#!/bin/sh'#10 + Text + #10);
  Pair.SetMode('.git/hooks/' + Name, '755');
end;

[Test]
procedure RefusesWhatHooksRefuse;
begin
  var Pair := TPair.Create;
  Pair.Script(
    'write a ''1\n'''#10'git add a'#10'git commit -m one'#10'git branch side'#10'git commit --allow-empty -m m'#10'git checkout side'
  );
  Hook(Pair, 'pre-commit', 'exit 1');
  Pair.Script('git commit --allow-empty -m a'#10'git commit --allow-empty -n -m b');
  Pair.SetMode('.git/hooks/pre-commit', '644');
  Pair.Script('git commit --allow-empty -m c');
  Hook(Pair, 'commit-msg', 'grep -q ok "$1"');
  Pair.Script('git commit --allow-empty -m bad'#10'git commit --allow-empty -m ok');
  Hook(Pair, 'commit-msg', 'echo added >> "$1"');
  Hook(Pair, 'prepare-commit-msg', 'echo "from $2" >> "$1"');
  Pair.Script('git commit --allow-empty -m text'#10'git log -1 --format=%B');
  Hook(Pair, 'pre-merge-commit', 'exit 1');
  Pair.Script('git merge main'#10'git merge --abort'#10'git merge --no-verify main');
  Hook(Pair, 'pre-rebase', 'exit 1');
  Pair.Script(
    'write b ''1\n'''#10'git add b'#10'git commit -m b'#10'git checkout -b other HEAD~1'#10'git commit --allow-empty -m o'#10'git rebase side'
  );
  Hook(Pair, 'post-checkout', 'exit 3');
  Pair.Script('git checkout main'#10'git checkout -- a');
  Hook(Pair, 'reference-transaction', 'test "$1" != prepared');
  Pair.Script('git branch no'#10'git commit --allow-empty -m no'#10'git tag no');
end;

[Test]
procedure CommitsWhatPreCommitAdds;
begin
  var Pair := TPair.Create;
  Hook(Pair, 'pre-commit', 'echo made > made$(ls | wc -l); git add made*');
  Pair.Script(
    '''
    write a '1\n'
    git add a
    git commit -m index
    git show --name-status --format=%s
    append a '2\n'
    git commit -am all
    git show --name-status --format=%s
    append a '3\n'
    write b 'b\n'
    git add b
    git commit -m paths a
    git show --name-status --format=%s
    git status -s
    git config core.hooksPath hooks
    git commit -m others
    '''
  );
end;

[Test]
procedure RunsHooksByName;
begin
  var Pair := TPair.Create;
  Hook(Pair, 'mine', 'cat; echo "$@"; exit 4');
  Pair.Script(
    '''
    write in 'input\n'
    git hook run mine -- a 'b c'
    git hook run --to-stdin=in mine
    git hook run other
    git hook run --ignore-missing other
    '''
  );
end;

[Test]
procedure RunsForPushes;
begin
  // Each side has a repository of its own to push to
  var Pair := TPair.Create;
  var Box := Pair.Sandbox;
  Box.Git('', ['init', '-q', '--bare', 'g.git']);
  Box.Git('', ['init', '-q', '--bare', 'p.git']);
  var Sides: TArray<string> := ['g', 'p'];
  var Receivers: TArray<string> := ['pre-receive', 'update', 'post-receive', 'post-update'];
  for var Side in Sides do
  begin
    Box.Git(Side, ['remote', 'add', 'origin', '../' + Side + '.git']);
    for var Name in Receivers do
    begin
      Box.WriteFile(
        Side + '.git/hooks/' + Name,
        '#!/bin/sh'#10'{ echo "' + Name + ' $*"; test $# = 0 && cat; } >> log; echo out'#10 +
            'case "$1 ' + Name + '" in *bad\ update) exit 1;; esac; exit 0'#10
      );
      Box.Tool('chmod', '', ['755', Side + '.git/hooks/' + Name]);
    end;
  end;
  Hook(Pair, 'pre-push', '{ echo "$1"; cat; } >> ../log-$(basename "$PWD")');
  Pair.Script(
    '''
    git commit --allow-empty -m one
    git push origin main
    git commit --allow-empty -m two
    git push origin main main:refs/heads/x
    git push origin :x
    git push origin main:bad
    git push --no-verify origin main:y
    '''
  );
  Assert(Box.ReadFile('log-g') = Box.ReadFile('log-p'));
  Assert(Box.ReadFile('g.git/log') = Box.ReadFile('p.git/log'));
end;

end.
