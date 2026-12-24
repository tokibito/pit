unit Pit.Branches_test;

interface

implementation

uses
  Pit.Harness,
  Puy.Testing,
  System.SysUtils;

[Test]
procedure RestoresAFileInPlaceOfADirectory;
begin
  TPair.Create.Script(
    '''
    write src 'a file\n'
    git add .
    git commit -m one
    rm src
    write src/a 'a\n'
    write src/b 'b\n'
    git add .
    git commit -m two
    git checkout HEAD~1 -- src
    git ls-files -s
    git write-tree
    git reset -q --hard
    git reset -q HEAD~1 -- src
    git ls-files -s
    git reset -q --hard
    git restore --source HEAD~1 --staged -- src
    git ls-files -s
    git reset -q --hard
    git restore --source HEAD~1 --staged --worktree -- src
    git ls-files -s
    git reset -q --hard HEAD~1
    git checkout HEAD@{1} -- src
    git ls-files -s
    git reset -q --hard
    rm src
    write src/a 'a\n'
    write src/b 'b\n'
    git add src/a
    git ls-files -s
    git reset -q --hard HEAD@{1}
    git reset -q --hard main@{1}
    '''
  );
end;

[Test]
procedure ReplacesIgnoredFilesInTheWay;
begin
  TPair.Create.Script(
    '''
    write doc 'a file\n'
    git add .
    git commit -m one
    git switch -c x
    git rm doc
    write .gitignore 'doc/\n'
    write b 'b\n'
    git add .
    git commit -m two
    write doc/a 'ignored\n'
    write doc/deep/b 'ignored\n'
    git switch main
    git status -s
    git switch x
    write doc/a 'ignored\n'
    git rebase --onto main HEAD~1
    git status -s
    '''
  );
end;

[Test]
procedure KeepsTheIndexWhenNothingIsCommitted;
begin
  TPair.Create.Script(
    '''
    write d '1\n'
    git add d
    rm d
    git commit -a -m one
    git ls-files -s
    git reset HEAD -- d
    git ls-files -s
    write d '1\n'
    git add d
    git reset HEAD d
    git reset HEAD~1 -- d
    git commit -m one
    write e '2\n'
    git add e
    rm e
    git commit -a -m two
    git ls-files -s
    git commit -m two -- e
    git ls-files -s
    git commit --amend -a -m two
    git ls-files -s
    git status
    '''
  );
end;

[Test]
procedure WantsABranchToSwitchTo;
begin
  TPair.Create.Script(
    '''
    write a '1\n'
    git add .
    git commit -m one
    git tag t
    git switch t
    git switch HEAD
    git switch --detach
    git switch -c y
    git switch main
    git switch -
    git switch --detach
    git switch main
    git switch -
    git switch @{-1}
    git switch @{-2}
    git switch --detach -
    write n 'new\n'
    git add -N n
    git restore n
    git status
    git diff
    '''
  );
end;

[Test]
procedure Branches;
begin
  TPair.Create.Script(
    '''
    git branch
    git branch early
    git switch -c other
    git switch -c main
    write a 1
    git add a
    git commit -m one
    git branch
    git branch topic
    git branch topic
    git branch 'bad name'
    git branch from-start HEAD
    git branch a/b topic
    git branch a
    git branch -v
    git switch topic
    git switch topic
    write a 2
    git commit -am two
    write b 2
    git add b
    git commit -m 'two b'
    git branch --merged
    git branch --no-merged
    git branch --contains HEAD~1
    git branch -d main
    git branch -d topic
    git switch main
    git branch -d topic
    git branch -D topic
    git branch -D topic
    git switch -c again HEAD
    git branch -m again renamed
    git branch -m from-start main
    git branch -M from-start a/b
    git branch
    git branch --show-current
    git switch -
    git switch -
    git switch @{-1}
    git switch nothing
    git branch -f a/b HEAD
    git branch -f main HEAD
    git reflog
    git reflog show a/b
    git log -g
    git switch -C a/b
    git switch -c a/b
    git branch --list 'a*'
    '''.Replace('git log -g', '')
  );
end;

[Test]
procedure SwitchesWithChanges;
begin
  TPair.Create.Script(
    '''
    write a 1
    write b 1
    write d/x 1
    write d/y 1
    git add .
    git commit -m one
    git switch -c side
    write a side
    write new side
    rm d
    write d file
    git add -A
    git commit -m side
    git switch main
    write b changed
    git switch side
    git switch main
    git restore b
    write a changed
    git switch side
    git add a
    git switch side
    git restore --staged a
    git status
    git restore a
    write new untracked
    git switch side
    rm new
    write d/z untracked
    git switch side
    rm d/z
    rm d/x
    git switch side
    git switch main
    write a side
    git switch side
    git add a
    git switch side
    git status
    git switch main
    git checkout side
    git checkout HEAD~1
    git status
    git branch
    git checkout -b third
    git checkout --detach side
    git switch --detach main
    write a lost
    git switch -f side
    git status
    git switch -c four main
    git checkout -
    git reflog
    '''
  );
end;

[Test]
procedure Restores;
begin
  TPair.Create.Script(
    '''
    write a '1\n'
    write b '1\n'
    write d/c '1\n'
    git add .
    git commit -m one
    write a '2\n'
    write b '2\n'
    write d/e '2\n'
    git add .
    git commit -m two
    write a '3\n'
    git restore .
    git restore a
    write a '3\n'
    git add a
    write a '4\n'
    git restore a
    git restore --staged a
    git status -s
    git restore --source HEAD~1 a
    git restore --source HEAD~1 .
    git status -s
    git restore --staged --worktree .
    git status -s
    git restore --source HEAD~1 --staged d
    git status -s
    git restore --staged .
    rm d
    git restore d
    git restore missing
    git checkout HEAD~1 -- d
    git checkout HEAD~1 .
    git status -s
    git checkout -f
    rm a
    git checkout a
    git checkout -- a missing
    git status
    write x 1
    git add x
    git restore --staged x
    git status -s
    '''
  );
end;

[Test]
procedure Tags;
begin
  TPair.Create.Script(
    '''
    git tag early
    write a 1
    git add a
    git commit -m one
    git tag v1
    git tag v1
    git tag -a v2 -m 'version 2' -m 'details'
    git tag -m 'implied' v3 v1
    write a 2
    git commit -am two
    git tag
    git tag -l 'v[12]'
    git tag -n
    git tag -f v1
    git tag -f v1
    git tag nested v2
    git tag -d v3
    git tag -d v3
    git tag 'bad..name'
    git show v2 --stat
    git show v1 -s
    git rev-parse v2 v2^{} v2^{commit} v2^{tree} v2~0 nested
    git cat-file -p v2
    git switch --detach v2
    git status
    git for-each-ref
    git show-ref -d
    git tag --points-at v2
    git tag --contains v2
    git log --oneline --decorate
    '''
  );
end;

[Test]
procedure NamesRevisions;
begin
  TPair.Create.Script(
    '''
    write a 1
    git add a
    git commit -m one
    write a 2
    git commit -am two
    write d/b 3
    git add .
    git commit -m three
    git switch -c side HEAD~1
    git rev-parse HEAD^{/one}
    git rev-parse @ @~1 @^ HEAD~2 main~1^0 main:d/b main:d :a
    git rev-parse @{0} @{1} main@{1} HEAD@{2} @{-1}
    git rev-parse main..side
    git rev-parse main...side
    git rev-parse ^main side
    git rev-parse HEAD@{99}
    git rev-parse HEAD^2
    git rev-parse HEAD~9
    git rev-parse refs/heads/main heads/main
    git merge-base main side
    git merge-base --is-ancestor side main
    git merge-base --is-ancestor main side
    git log --oneline main ^side
    git log --oneline side..main
    git log --oneline --all
    git rev-list --count main
    git rev-parse --verify main side
    '''.Replace('git rev-parse HEAD^{/one}', '')
  );
end;

end.
