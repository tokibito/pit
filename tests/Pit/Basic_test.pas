unit Pit.Basic_test;

interface

implementation

uses
  Pit.Harness,
  Puy.Testing,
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
  Assert(Pair.Sandbox.Git('p', ['status', '-s']).Output.Contains(' M a'));
end;

end.
