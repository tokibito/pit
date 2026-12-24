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
procedure NestsConflictsOfRenames;
begin
  TPair.Create.Script(
    '''
    write a '1\n2\n3\n4\n5\n6\n7\n8\n9\n'
    git add .
    git commit -m one
    git switch -c x
    git mv a b
    write b '1\n2\n3\n4\nX\n6\n7\n8\n9\n'
    git commit -a -m x
    git switch main
    git mv a c
    write c '1\n2\n3\n4\nM\n6\n7\n8\n9\n'
    git commit -a -m c
    git merge x
    git ls-files -s -d -m
    git reset -q --hard
    git switch -c two HEAD~1
    write a '1\n2\n3\n4\nM\n6\n7\n8\n9\n'
    write b 'another\n'
    git add .
    git commit -m two
    git merge x
    git ls-files -s
    git reset -q --hard
    git switch x
    git merge two
    rm b
    git ls-files -d -m
    '''
  );
end;

[Test]
procedure MergesARenameWithAChangeOfType;
begin
  TPair.Create.Script(
    '''
    write a 'one\ntwo\nthree\nfour\n'
    link nowhere l
    git add .
    git commit -m one
    git switch -c x
    git mv a b
    git mv l k
    git commit -m renamed
    git switch main
    rm a
    link nowhere a
    rm l
    write l 'a file\n'
    git add .
    git commit -m replaced
    git switch -f x
    git merge main
    git ls-files -s
    git status -s
    git reset -q --hard
    git switch -f main
    git merge x
    git ls-files -s
    git status -s
    git reset -q --hard
    '''
  );
end;

[Test]
procedure ComparesDuringAConflict;
begin
  TPair.Create.Script(
    '''
    write a '1\n'
    write b '1\n'
    write m '1\n'
    write e '1\n'
    write z '1\n'
    git add .
    git commit -m one
    git switch -c x
    write b '2\n'
    write m '2\n'
    write n '2\n'
    git rm e
    git add .
    git commit -m x
    git switch main
    git rm b
    write m '3\n'
    write n '3\n'
    write e '3\n'
    git add .
    git commit -m three
    git merge x
    append a 'more\n'
    append z 'more\n'
    git diff
    git diff --stat
    git diff --raw
    git diff --name-status
    git diff -p --stat
    git diff HEAD
    git diff --stat HEAD
    git diff --raw HEAD
    git diff --name-status HEAD
    git diff -p --stat HEAD
    git diff HEAD~1
    git diff --stat HEAD~1
    git diff --raw HEAD~1
    git diff --name-status HEAD~1
    git diff -p --stat HEAD~1
    git diff --cached
    git diff --stat --cached
    git diff --raw --cached
    git diff --name-status --cached
    git diff -p --stat --cached
    git diff --cached HEAD~1
    git diff --stat --cached HEAD~1
    git diff --raw --cached HEAD~1
    git diff --name-status --cached HEAD~1
    git diff -p --stat --cached HEAD~1
    '''
  );
end;

[Test]
procedure RestoresUnmergedPaths;
begin
  TPair.Create.Script(
    '''
    write a '1\n'
    write b '1\n'
    write c '1\n'
    git add .
    git commit -m one
    git switch -c x
    write a '2\n'
    write b '2\n'
    write n '2\n'
    git add .
    git commit -m x
    git switch main
    write a '3\n'
    git rm b
    write n '3\n'
    git add .
    git commit -m three
    git merge x
    git restore --source HEAD --staged --worktree .
    git ls-files -s
    git diff
    git reset -q --hard main
    git merge x
    git restore --source HEAD~1 --staged .
    git ls-files -s
    git diff
    git reset -q --hard main
    git merge x
    git restore --source x --staged --worktree .
    git ls-files -s
    git diff
    git reset -q --hard main
    git merge x
    git restore --source HEAD~1 a
    git ls-files -s
    git diff
    git reset -q --hard main
    git merge x
    git restore --source HEAD~1 n
    git ls-files -s
    git diff
    git reset -q --hard main
    git merge x
    git restore .
    git ls-files -s
    git diff
    git reset -q --hard main
    git merge x
    git restore --ignore-unmerged .
    git ls-files -s
    git diff
    git reset -q --hard main
    git merge x
    git checkout HEAD~1 -- .
    git ls-files -s
    git diff
    git reset -q --hard main
    git merge x
    git checkout --no-overlay HEAD~1 -- .
    git ls-files -s
    git diff
    git reset -q --hard main
    git merge x
    git checkout -f -- a c
    git ls-files -s
    git diff
    git reset -q --hard main
    git merge x
    '''
  );
end;

[Test]
procedure QuitsAndSwitchesDuringAnOperation;
begin
  TPair.Create.Script(
    '''
    write a '1\n'
    git add .
    git commit -m one
    git switch -c x
    write a '2\n'
    git commit -a -m two
    write a '4\n'
    git commit -a -m four
    git switch main
    write a '3\n'
    git commit -a -m three
    git merge --quit
    git cherry-pick --quit
    git revert --quit
    git rebase --quit
    git merge x
    git switch x
    git switch -c y
    git switch --detach
    git merge --quit
    git status
    git switch -c k1
    git reset -q --hard
    git cherry-pick x~1 x
    git switch main
    git cherry-pick --quit
    git status
    git reset -q --hard
    git revert HEAD~1
    git switch main
    git revert --quit
    git status
    git reset -q --hard
    git rebase x
    git switch main
    git checkout -b during
    git status
    git rebase --quit
    git reset -q --hard
    git switch main
    git merge x
    git checkout -b dirty
    git status
    git checkout -B dirty
    git checkout main
    '''
  );
end;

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
procedure ShowsCombinedDifferences;
begin
  TPair.Create.Script(
    '''
    write a '1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n'
    write b 'x\ny\nz\n'
    write gone 'g\n'
    git add .
    git commit -m base
    git switch -q -c side
    write a '1\nB\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\nNINETEEN\n20\n'
    write b 'x\nside\nz\n'
    git rm -q gone
    git commit -am side
    git switch -q main
    write a '1\nA\n3\n4\n5\n6\n7\n8\n9\nTEN\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n'
    write b 'x\nmain\nz\n'
    write gone 'gg\n'
    git commit -am main
    git merge side
    git diff
    git diff --stat
    git diff --numstat
    git diff --name-status
    git diff --cached
    git diff a
    write a '1\nA and B\n3\n4\n5\n6\n7\n8\n9\nTEN\n11\n12\n13\n14\nnew\n15\n16\n17\n18\nNINETEEN\n20\n'
    write b 'x\nmain\nz\n'
    git diff
    git add a b
    git rm -q gone
    git commit -m merged
    git show
    git show --stat
    git log -p --cc
    git log -p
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

const
  Directories =
      '''
      write d/1 'file 1\nline\nmore 1\nxx\nyy\n'
      write d/2 'file 2\nline\nmore 2\nxx\nyy\n'
      write d/3 'file 3\nline\nmore 3\nxx\nyy\n'
      write d/sub/s 's1\ns2\ns3\ns4\n'
      write e/o 'other\ntext\nhere\nfor\nrename\n'
      write k k
      mkdir p
      mkdir q
      git add .
      git commit -m base
      git switch -q -c side

      ''';

[TestCase('git mv d z', 'write d/new n;write d/sub/n2 n2;git mv e/o d/o')]
[TestCase('git mv d/1 y1;git mv d/2 p/2;git mv d/3 q/3;git mv d/sub/s p/s', 'write d/new n')]
[TestCase('git mv d/1 p/1', 'write d/new n')]
[TestCase('git mv d z', 'write d/new n;write z/new z')]
[TestCase('git mv d z', 'git mv d w;write w/new n')]
[TestCase('git mv d z;append e/o tail', 'git mv e/o d/o;append d/1 changed')]
[TestCase('git mv d/1 1;git mv d/2 2;git mv d/3 3;git mv d/sub/s s', 'write d/new n;write d/1x n')]
procedure FollowsRenamedDirectories(const OnSide, OnMain: string);
begin
  var Lines := Directories + OnSide.Replace(';', #10) + #10 +
      '''
      git add -A
      git commit -q -m side
      git switch -q main

      ''' + OnMain.Replace(';', #10) + #10 +
      '''
      git add -A
      git commit -q -m main
      git merge --no-edit side
      git merge --abort
      git switch -q side
      git merge --no-edit main
      ''';
  TPair.Create.Script(Lines);
end;

// What one program has started, the other one finishes
[TestCase('merge --no-edit side', 'commit --no-edit')]
[TestCase('merge --no-edit side', 'merge --continue')]
[TestCase('merge --no-edit side', 'merge --abort')]
[TestCase('rebase side', 'rebase --continue')]
[TestCase('rebase side', 'rebase --skip')]
[TestCase('rebase side', 'rebase --abort')]
[TestCase('cherry-pick side~2..side', 'cherry-pick --continue')]
[TestCase('cherry-pick side~2..side', 'cherry-pick --skip')]
[TestCase('cherry-pick side~2..side', 'cherry-pick --abort')]
[TestCase('revert --no-edit HEAD~2', 'revert --continue')]
[TestCase('revert --no-edit HEAD~2', 'revert --abort')]
procedure ContinuesWhatTheOtherHasStarted(const First, Second: string);
begin
  var Pair := TPair.Create;
  Pair.Script(
    '''
    write a '1\n2\n3\n4\n5\n6\n7\n8\n9\n'
    write b 'b\n'
    git add .
    git commit -q -m base
    git switch -q -c side
    write a '1\nside\n3\n4\n5\n6\n7\n8\n9\n'
    git commit -q -am one
    write c 'c\n'
    git add c
    git commit -q -m two
    git switch -q main
    write a '1\nmain\n3\n4\n5\n6\n7\n8\n9\n'
    git commit -q -am three
    write a '1\nmore\n3\n4\n5\n6\n7\n8\nend\n'
    git commit -q -am four
    write d 'd\n'
    git add d
    git commit -q -m five
    '''
  );
  var Box := Pair.Sandbox;
  Box.Tick;
  Assert(Box.Git('g', First.Split([' '])).Code <> 0);
  Assert(Box.Pit('p', First.Split([' '])).Code <> 0);
  Pair.Compare;
  // Each repository changes hands here
  for var Round := 1 to 4 do
  begin
    if not Second.Contains('--abort') then
    begin
      Pair.Write('a', '1'#10'resolved ' + Round.ToString + #10'3'#10);
      Box.Git('g', ['add', '-A']);
      Box.Git('p', ['add', '-A']);
    end;
    Box.Tick;
    var ByGit := Box.Git('p', Second.Split([' ']));
    var ByPit := Box.Pit('g', Second.Split([' ']));
    if ByGit.Code <> ByPit.Code then
      raise EMismatch.Create(
        Format(
          'git %d, pit %d'#10'%s---'#10'%s',
          [ByGit.Code, ByPit.Code, ByGit.Error, ByPit.Error]
        )
      );
    Pair.Compare;
    if ByGit.Code = 0 then
      Break;
  end;
  Assert(not Box.Git('p', ['status']).Output.Contains('You are currently'));
end;

end.
