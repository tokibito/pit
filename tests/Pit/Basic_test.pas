unit Pit.Basic_test;

interface

implementation

uses
  Pit.Harness,
  Pit.Platform,
  Puy.Testing,
  System.IOUtils,
  System.SysUtils;

[Test]
procedure AddsAndCommits;
begin
  TPair.Create.Script(
    '''
    git status
    git log
    git commit -m nothing
    write a.txt 'one\ntwo\n'
    write dir/b.txt 'b\n'
    write dir/deep/c.txt 'c\n'
    git status
    git status --short
    git status --short -u
    git add missing
    git add a.txt
    git status
    git status -s -b
    git commit -m first
    git status
    git log
    git add .
    git status --porcelain
    git commit -m 'second line'
    append a.txt 'three\n'
    rm dir/b.txt
    git status
    git status -s
    git add dir
    git status
    git commit -am 'third\n\nwith a body  \n\n\nand more'
    git log
    git log --oneline
    git log -n 2 --format=%H
    git log -1 --pretty=fuller
    git log --reverse --format='%h %an <%ae> %ad|%cn %ct %s|%b'
    git log --format=format:%s
    git log --oneline -- dir
    git log --oneline a.txt
    git log --stat
    git log -p
    git log --name-status --oneline
    git show
    git show HEAD~1 --stat
    git show HEAD:a.txt
    git rev-list HEAD
    git rev-list --count HEAD
    git status
    '''
  );
end;

[Test]
procedure ShowsModesLinksAndTypes;
begin
  TPair.Create.Script(
    '''
    write run '#!/bin/sh\n'
    write file 'text\n'
    link file sym
    chmod 755 run
    git add -A
    git commit -m start
    chmod 644 run
    chmod 755 file
    git status
    git diff
    git commit -am modes
    rm sym
    write sym 'a file now\n'
    git status
    git diff
    git commit -am types
    rm file
    link run file
    git status -s
    git diff --stat
    git add file
    git diff --cached
    git commit -m 'to a link'
    git show --stat --summary
    '''
  );
end;

[Test]
procedure Ignores;
begin
  TPair.Create.Script(
    '''
    write .gitignore '*.o\n/top\nbuild/\n!keep.o\ndoc/*.txt\n**/cache\na/**/z\n\\\\#x\n'
    write x.o x
    write keep.o x
    write top x
    write sub/top x
    write build/out x
    write sub/build/out x
    write sub/build2/out.o x
    write doc/a.txt x
    write doc/sub/a.txt x
    write some/deep/cache/file x
    write a/z x
    write a/b/c/z x
    write a/b/c/y x
    write sub/.gitignore '!x.o\n*.log\n'
    write sub/x.o x
    write sub/deep/file.log x
    write file.log x
    git status --porcelain
    git status --porcelain -uall
    git status --porcelain --ignored
    git add x.o
    git add .
    git status --porcelain
    git ls-files --others --exclude-standard
    git commit -m start
    git add -f x.o
    git status -s
    write x.o changed
    git status -s
    git check-ignore x.o top sub/top build/out sub/build keep.o
    git rm --cached keep.o
    git status -s
    '''
  );
end;

[Test]
procedure MovesWithOptions;
begin
  TPair.Create.Script(
    '''
    write d/a 'a\n'
    write d/b 'b\n'
    write e/keep 'k\n'
    write f 'f\n'
    write g 'g\n'
    git add .
    git commit -m start
    git mv -n f d e
    git mv -k -v untracked f missing e
    git mv g e/f
    git mv -f -v g e/f
    git mv e/f nope/x
    git mv e/f nope/
    git mv e/f e/f d
    git mv -k e/f e/keep
    git mv d d/x
    git mv -v d new
    git ls-files -s
    git status -s
    rm new/a
    git mv new e
    git mv -k new e
    git ls-files -s
    git status -s
    '''
  );
end;

[Test]
procedure ResetsAndKeepsChanges;
begin
  TPair.Create.Script(
    '''
    write a '1\n'
    write same '1\n'
    git add .
    git commit -m one
    write a '2\n'
    write n 'n\n'
    git add .
    git commit -m two
    append same 'more\n'
    git reset --keep HEAD~1
    git status -s
    git reset --hard HEAD@{1}
    append a 'more\n'
    git reset --keep HEAD~1
    git add a
    git reset --keep HEAD~1
    git status -s
    git reset --hard
    git rm --cached n
    git reset --keep HEAD~1
    git reset -q
    git rm --cached a
    git reset --keep HEAD~1
    git reset --keep HEAD a
    git status -s
    '''
  );
end;

[Test]
procedure ListsWhatWasAskedFor;
begin
  TPair.Create.Script(
    '''
    git branch --contains HEAD
    git branch --merged
    write a '1\n'
    write s/b '1\n'
    git add .
    git commit -m one
    git tag -m note t1
    git switch -c x
    write s/b '2\n'
    git commit -a -m two
    git tag t2
    git branch --contains t1
    git branch --contains t2
    git branch --no-contains t2
    git branch --merged main
    git branch --no-merged main
    git branch --sort=-refname
    git tag --merged main
    git tag --points-at t2
    git tag --sort=-refname
    git for-each-ref --sort=-refname --contains HEAD
    git rev-list --objects x
    git rev-list --objects x ^main
    git rev-list --objects t1 -- s
    git rev-list --objects --count x
    git rev-list x --not main
    git rev-list --not main --not x
    git rev-list x --not --all
    git log --oneline --not ^x main
    rm a
    append s/b 'more\n'
    git ls-files -m -d
    git ls-files -m -d -c
    git ls-files -m -o -s
    git switch --detach
    git branch --no-merged main
    git branch --merged main
    '''
  );
end;

[Test]
procedure FindsRenamesInTheWorkTree;
begin
  TPair.Create.Script(
    '''
    write a 'one\ntwo\nthree\nfour\nfive\nsix\n'
    write b 'red\ngreen\nblue\n'
    git add .
    git commit -m start
    rm a
    rm b
    write c 'one\ntwo\nthree\nfour\nfive\nsix\nseven\n'
    write d 'red\ngreen\nblue\n'
    git add -N c d
    git status
    git status -s
    git diff
    git diff --raw
    git diff --numstat HEAD
    git diff --name-status HEAD
    git switch --detach
    git switch main
    git switch -c x
    git checkout -b y
    git checkout -B x
    '''
  );
end;

[Test]
procedure RefusesIgnoredDirectories;
begin
  TPair.Create.Script(
    '''
    write doc/x '1\n'
    write doc/y '2\n'
    write t.o '1\n'
    git add .
    git commit -m start
    write .gitignore 'doc/\n*.o\n'
    git add doc
    write doc/n 'new\n'
    write doc/x '3\n'
    git add doc
    git status -s
    git add -v doc/x
    git add 'doc/*'
    git add doc/n doc/x .gitignore
    git status -s
    git add t.o
    git add -u doc
    git add -A doc
    write doc/x '5\n'
    git add -v .
    git status -s
    git add -f doc/n
    git status -s
    git add -n doc
    '''
  );
end;

[Test]
procedure ShowsFilesThatWereOnlyAnnounced;
begin
  TPair.Create.Script(
    '''
    write e ''
    write f '1\n'
    git add -N e f
    git diff
    rm e
    git diff
    git diff --raw
    git status
    git diff --stat --summary
    write k 'k\n'
    git add k
    git commit -m k
    git diff HEAD
    git add f
    rm f
    git switch --detach
    git checkout --detach
    git status -s -- f
    git add -u
    git ls-files
    '''
  );
end;

[Test]
procedure ListsUntrackedFilesOfAPath;
begin
  TPair.Create.Script(
    '''
    write src/deep/x.c '1\n'
    write src/y.c '1\n'
    write src/z '2\n'
    git status -s -- src
    git status -s -- src/deep
    git status -s -- 'src/*'
    git status -s -- '*.c'
    git status -s -- 'src/d*'
    git status -s -- src/deep/x.c
    git status -s -- src/nope
    git status -s -- '*/deep'
    git status -s -- .
    '''
  );
end;

[Test]
procedure RemovesAndMoves;
begin
  TPair.Create.Script(
    '''
    write a 'a\nb\nc\nd\n'
    write b 'one\ntwo\nthree\nfour\n'
    write d/x 'x\n'
    write d/y 'y\n'
    git add .
    git commit -m start
    git mv a c
    git status
    git status -s
    git diff --cached
    git commit -m moved
    git show --stat
    git mv d e
    git mv b e
    git status -s
    git commit -m moved
    git show --name-status --oneline
    git mv missing x
    git rm e
    git rm -r e
    git status
    git reset -q --hard
    append c 'more\n'
    git rm c
    git rm --cached c
    git status -s
    git reset
    git rm -f c
    git commit -m removed
    git status
    write new 'new\n'
    git add new
    git rm new
    write new 'newer\n'
    git rm new
    git rm --cached new
    git rm -f new
    '''
  );
end;

[Test]
procedure Amends;
begin
  TPair.Create.Script(
    '''
    write a 1
    git add a
    git commit -m one
    git commit --amend -m 'one again'
    write a 2
    git commit -a --amend --no-edit
    git commit --allow-empty -m empty
    git commit -m 'nothing here'
    git commit --amend -m x
    git commit --amend --allow-empty -m x --author 'Some One <one@example.com>'
    git commit --allow-empty -m dated --date '2005-04-07T22:13:13 +0200'
    git log --format=fuller
    write a 3
    write b 3
    git add b
    git commit -m 'only a' a
    git status -s
    git commit -q -m 'and b'
    git log --stat --format=%s
    '''
  );
end;

[Test]
procedure Resets;
begin
  TPair.Create.Script(
    '''
    write a 1
    write b 1
    git add .
    git commit -m one
    write a 2
    git commit -am two
    write a 3
    write c 3
    git add .
    git commit -m three
    git reset --soft HEAD~1
    git status -s
    git reset
    git status -s
    git add c
    git reset -- c
    git reset --hard HEAD~1
    git status -s
    write a 9
    git add a
    write a 10
    git reset --hard
    git reset HEAD@{1}
    git reset --hard ORIG_HEAD
    git reset nothing
    git reflog
    '''
  );
end;

[Test]
procedure WorksInSubdirectories;
begin
  TPair.Create.Script(
    '''
    write a 1
    write sub/b 1
    write sub/deep/c 1
    git -C sub add .
    git -C sub status
    git -C sub status -s
    git -C sub status --porcelain
    git -C sub/deep add ../../a
    git -C sub ls-files
    git -C sub commit -m start
    git -C sub rev-parse --show-prefix
    append a 2
    append sub/b 2
    git -C sub status
    git -C sub diff
    git -C sub diff --stat -- .
    git -C sub diff --name-only
    git -C sub restore b
    git -C sub rm ../a
    git -C sub mv b deep/b
    git -C sub status -s
    '''
  );
end;

[Test]
procedure FindsChangesOfTheSameSecond;
begin
  // The time of the file stays in the second of its entry, and the index becomes newer
  var Pair := TPair.Create;
  Pair.Script(
    '''
    write a 1
    write b 1
    git add a
    git commit -m one
    '''
  );
  var Sides: TArray<string> := ['g', 'p'];
  var Stamp: TArray<string> := ['-r', 'a', 'stamp'];
  var Back: TArray<string> := ['-r', 'stamp', 'a'];
  for var Side in Sides do
    Pair.Sandbox.Tool('touch', Side, Stamp);
  Pair.Write('a', '2');
  for var Side in Sides do
    Pair.Sandbox.Tool('touch', Side, Back);
  Pair.Remove('stamp');
  Sleep(1100);
  Pair.Script('git status -s');
  Pair.Ok('add b');
  // Windows keeps no time that would tell, and git misses the change there too
  if not IsWindows then
    Assert(Pair.Sandbox.Git('p', ['status', '-s']).Output.Contains(' M a'));
end;

[Test]
procedure FindsChangesThatKeepTheTime;
begin
  // As cp -p and rsync -t do it, long after the index was written
  var Pair := TPair.Create;
  Pair.Script(
    '''
    write a 1
    write b 1
    '''
  );
  Sleep(1100);
  Pair.Script(
    '''
    git add a
    git commit -m one
    '''
  );
  var Sides: TArray<string> := ['g', 'p'];
  var Stamp: TArray<string> := ['-r', 'a', 'stamp'];
  var Back: TArray<string> := ['-r', 'stamp', 'a'];
  for var Side in Sides do
    Pair.Sandbox.Tool('touch', Side, Stamp);
  Pair.Write('a', '2');
  for var Side in Sides do
    Pair.Sandbox.Tool('touch', Side, Back);
  Pair.Remove('stamp');
  Pair.Script('git status -s');
  // The next index is newer than the change
  Pair.Ok('add b');
  Pair.Script(
    '''
    git status -s
    git diff
    '''
  );
  // Windows keeps no time that would tell, and git misses the change there too
  if not IsWindows then
    Assert(Pair.Sandbox.Git('p', ['status', '-s']).Output.Contains(' M a'));
end;

[Test]
procedure KeepsWhatStatSays;
begin
  // The times and numbers that git writes for the same files, so that it need not read them again
  var Pair := TPair.Create;
  Pair.Script(
    '''
    write a 1
    write b/c 2
    write run.sh 3
    chmod 755 run.sh
    '''
  );
  Pair.Link('a', 'link');
  Pair.Ok('add .');
  var Debug: TArray<string> := ['ls-files', '--debug'];
  var Stat := Pair.Sandbox.Git('p', Debug).Output;
  TFile.Delete(Pair.Sandbox.PathOf('p/.git/index'));
  Pair.Sandbox.Git('p', ['add', '.']);
  Assert(Pair.Sandbox.Git('p', Debug).Output = Stat);

  // Also for files that pit has written
  Pair.Ok('commit -m one');
  Pair.Sandbox.Tool('rm', 'p', ['-rf', 'a', 'b', 'run.sh', 'link']);
  Assert(Pair.Sandbox.Pit('p', ['reset', '--hard']).Code = 0);
  Stat := Pair.Sandbox.Git('p', Debug).Output;
  TFile.Delete(Pair.Sandbox.PathOf('p/.git/index'));
  Pair.Sandbox.Git('p', ['add', '.']);
  Assert(Pair.Sandbox.Git('p', Debug).Output = Stat);
end;

[Test]
procedure NeedsNoOtherPrograms;
begin
  // There are no executable bits, and links need a privilege
  if IsWindows then
    Exit;
  var Box := TSandbox.Create;
  var Run: TProc<TArray<string>> :=
      procedure(Args: TArray<string>)
      begin
        var Outcome := Box.Pit('r', Args);
        Assert(Outcome.Code = 0, Outcome.Error);
      end;
  Box.Git('', ['init', '-q', 'r']);
  Box.WriteFile('r/run.sh', '1');
  Box.Tool('chmod', 'r', ['+x', 'run.sh']);
  TFile.CreateSymLink(Box.PathOf('r/link'), 'run.sh');
  Box.SetVariable('PATH', '/nonexistent');
  Run(['add', '.']);
  Run(['commit', '-m', 'one']);
  TFile.Delete(Box.PathOf('r/run.sh'));
  TFile.Delete(Box.PathOf('r/link'));
  Run(['reset', '--hard']);
  Assert('' = Box.Pit('r', ['status', '--porcelain']).Output);
  Assert(TFilePermission.fpOwnerExecute in TFile.GetPermissions(Box.PathOf('r/run.sh')));
  Assert('run.sh' = TFile.GetSymLinkTarget(Box.PathOf('r/link')));
end;

[Test]
procedure RemovesWhatHasChangedItsKind;
begin
  TPair.Create.Script(
    '''
    write src 'a\n'
    write k 'k\n'
    git add .
    git commit -m one
    rm src
    write src/n 'n\n'
    git rm -- src
    git status --short
    git rm -f src k
    git status --short
    git rm -f k src
    git status --short
    git reset -q --hard
    write new '1\n'
    git add -N new
    git rm new
    git rm --cached new
    git status --short
    '''
  );
end;

[Test]
procedure RespectsTheLockOfTheIndex;
begin
  var Box := TSandbox.Create;
  Box.Git('', ['init', '-q', 'r']);
  Box.WriteFile('r/a', '1');
  Box.WriteFile('r/.git/index.lock', 'other');
  var Outcome := Box.Pit('r', ['add', 'a']);
  Assert(Outcome.Code = 128);
  Assert(Outcome.Error.Contains('index.lock'': File exists.'), Outcome.Error);
  // The lock belongs to the other process
  Assert('other' = Box.ReadFile('r/.git/index.lock'));
end;

end.
