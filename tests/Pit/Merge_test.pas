unit Pit.Merge_test;

interface

implementation

uses
  Pit.Harness,
  Puy.Testing,
  System.SysUtils;

const
  Start =
      '''
      write a '1\n2\n3\n4\n5\n6\n7\n8\n9\n'
      write b 'x\n'
      write gone 'soon\n'
      git add .
      git commit -m base
      git switch -q -c side
      write a '1\ntwo\n3\n4\n5\n6\n7\n8\n9\n'
      write new 'new\n'
      git add .
      git commit -m 'on the side'

      ''';

[Test]
procedure Merges;
begin
  TPair.Create.Script(
    Start +
        '''
        git switch -q main
        git merge main
        git merge nothing
        git merge side
        git merge side
        git log --oneline
        git reset -q --hard HEAD~1
        git merge --no-ff side
        git show -s
        git reset -q --hard HEAD~1
        write a '1\n2\n3\n4\n5\n6\n7\neight\n9\n'
        git commit -am main
        git merge --ff-only side
        git merge --no-commit side
        git status
        git commit --no-edit
        git log --oneline
        git reset -q --hard HEAD~1
        write a dirty
        git merge side
        git restore a
        write b dirty
        git merge side
        git status -s
        git restore b
        git reset -q --hard HEAD~1
        write new untracked
        git merge side
        rm new
        git merge --squash side
        git status
        git commit -m squashed
        git reflog
        '''
  );
end;

[Test]
procedure StopsAtConflicts;
begin
  TPair.Create.Script(
    Start +
        '''
        git rm -q gone
        git commit -q -m gone
        git switch -q main
        write a '1\nTWO\n3\n4\n5\n6\n7\neight\n9\n'
        append gone 'changed\n'
        write new 'other\n'
        git add .
        git commit -m main
        git merge side
        git status
        git status -s
        git ls-files -u
        git ls-files -s
        git commit -m no
        git merge side
        git switch side
        git merge --abort
        git status
        git merge side
        write a '1\n2+2\n3\n'
        git add a
        git status
        git rm -q gone
        git checkout --theirs new
        git add new
        git status
        git merge --continue
        git log --oneline
        git show -s --format=raw
        git merge --abort
        git reset -q --hard HEAD~1
        git merge -X theirs side
        git merge -X ours side
        git reset -q --hard
        '''
  );
end;

[Test]
procedure FollowsRenames;
begin
  TPair.Create.Script(
    '''
    write dir/a '1\n2\n3\n4\n5\n6\n7\n8\n9\n'
    write dir/b 'red\ngreen\nblue\nyellow\nwhite\n'
    write c 'one\ntwo\nthree\nfour\nfive\nsix\n'
    write d 'uno\ndue\ntre\nquattro\ncinque\n'
    git add .
    git commit -m base
    git switch -q -c side
    git mv dir/a dir/a2
    git mv c c-side
    git mv d d2
    git commit -m moved
    git switch -q main
    write dir/a '1\n2\n3\n4\n5\n6\n7\n8\nnine\n'
    git mv c c-main
    git rm -q d
    git commit -am changed
    git merge side
    git status -s
    git ls-files -s
    git merge --abort
    git switch side
    git merge main
    git status
    git merge --abort
    git rebase main
    git status
    git rebase --abort
    '''
  );
end;

[Test]
procedure SeparatesFilesAndDirectories;
begin
  TPair.Create.Script(
    '''
    write a 'base\n'
    write keep 'x\n'
    git add .
    git commit -m base
    git switch -q -c side
    rm a
    write a/file 'inside\n'
    git add -A
    git commit -m directory
    git switch -q main
    write a 'changed\n'
    git commit -am changed
    git merge side
    git status -s
    git ls-files -s
    git merge --abort
    git switch side
    git merge main
    git status -s
    git merge --abort
    '''
  );
end;

[Test]
procedure Picks;
begin
  TPair.Create.Script(
    Start +
        '''
        append a 'ten\n'
        git commit -am ten
        append b 'y\n'
        git commit -am y
        git switch -q main
        git cherry-pick side
        git cherry-pick side~1
        git cherry-pick side~2
        git log --format='%s %an %ad'
        git cherry-pick side
        git status
        git cherry-pick --skip
        git revert HEAD~1
        git revert --no-edit HEAD
        git show
        git reset -q --hard HEAD~5
        git reset -q --hard main~2
        write a '1\nTWO\n3\n'
        git commit -am conflict
        git cherry-pick side~2..side
        git status
        git cherry-pick --abort
        git cherry-pick side~3..side
        write a '1\n2+2\n3\n'
        git add a
        git cherry-pick --continue
        write a '1\n2+2\n3\nten\n'
        git add a
        git cherry-pick --continue
        git status
        git log --oneline
        git cherry-pick -x side
        git cherry-pick -n side~1
        git reset -q --hard
        git reflog
        '''.Replace('git reset -q --hard HEAD~5', '')
  );
end;

[Test]
procedure Rebases;
begin
  TPair.Create.Script(
    Start +
        '''
        append b 'y\n'
        git commit -am y
        git switch -q main
        write c 'c\n'
        git add c
        git commit -m c
        git switch -q side
        git rebase main
        git rebase main
        git log --oneline
        git reset -q --hard ORIG_HEAD
        git switch -q main
        write a '1\nTWO\n3\n'
        git commit -am conflict
        git cherry-pick side
        git switch -q side
        git rebase main
        git status
        git rebase main
        git rebase --abort
        git status
        git rebase main
        write a '1\n2+2\n3\n'
        git rebase --continue
        git add a
        git status
        git rebase --continue
        git log --format='%s|%ad|%cd'
        git reflog
        git reflog side
        git switch -q -c topic main~1
        write t 't\n'
        git add t
        git commit -m t
        git rebase --onto main main~1 topic
        git rebase --onto main~2 topic~1
        git log --oneline
        git rebase main side
        write dirty 1
        git rebase main
        git add dirty
        git rebase main
        '''
  );
end;

[Test]
procedure MergesCrissCross;
begin
  TPair.Create.Script(
    '''
    write a '1\n2\n3\n4\n5\n6\n7\n8\n9\n'
    git add .
    git commit -m base
    git switch -q -c x
    write a '1x\n2\n3\n4\n5\n6\n7\n8\n9\n'
    git commit -am x1
    git switch -q -c y main
    write a '1\n2\n3\n4\n5\n6\n7\n8\n9y\n'
    git commit -am y1
    git branch y1
    git merge -q --no-edit x
    git switch -q x
    git merge -q --no-edit y1
    git merge-base --all x y
    write a '1x\n2\n3\n4\nfive\n6\n7\n8\n9y\n'
    git commit -am x2
    git switch -q y
    write a '1x\n2y\n3\n4\n5\n6\n7\n8\n9y\n'
    git commit -am y2
    git merge x
    git show -s
    '''
  );
end;

end.
