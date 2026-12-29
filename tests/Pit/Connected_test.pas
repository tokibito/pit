unit Pit.Connected_test;

// What the commands of the history and of patches do together with signatures, submodules, notes,
// hooks, partial clones and the files that make a repository fast.

interface

implementation

uses
  Pit.Harness,
  Pit.Platform,
  Puy.Testing,
  System.SysUtils;

procedure Answer(const Pair: TPair; const Line, Input: string);
begin
  Pair.CompareOutput := True;
  Pair.Run(Line.Split([' ']), Input);
  Pair.Compare;
end;

function MakeSpaces: TPair;
begin
  Result := TPair.Create;
  Result.Script(
    '''
    write f 'a\nb\n'
    git add .
    git commit -m one
    '''
  );
  Result.Write('f', 'a '#10'b'#10#9'x '#10'        y'#10#10);
end;

[TestCase('warn')]
[TestCase('error')]
[TestCase('fix')]
[TestCase('nowarn')]
procedure WatchesSpacesOfHunks(const Action: string);
begin
  var Pair := MakeSpaces;
  Pair.Ok('config apply.whitespace ' + Action);
  Answer(Pair, 'add -p', 'y'#10);
  Answer(Pair, 'diff --cached', '');
  Answer(Pair, 'reset -p', 'y'#10);
  Answer(Pair, 'checkout -p', 'y'#10);
end;

[Test]
procedure FollowsWhitespaceAttributes;
begin
  var Pair := MakeSpaces;
  Pair.Write('.gitattributes', 'f whitespace=-trailing-space,indent-with-non-tab'#10);
  Pair.CompareOutput := True;
  Pair.Run(['diff', '--check']);
  var Patch := Pair.Run(['diff']).Output;
  Pair.Ok('checkout f');
  for var Action in ['warn', 'error', 'fix'] do
  begin
    Pair.Run(['apply', '--whitespace=' + Action], Patch);
    Pair.Compare;
    Pair.Ok('checkout f');
  end;
end;

// Patches of files whose line breaks are converted
[Test]
procedure AppliesToConvertedFiles;
begin
  var Pair := TPair.Create;
  Pair.Write('.gitattributes', '*.txt text'#10);
  Pair.Script(
    '''
    git config core.eol crlf
    write a.txt 'one\ntwo\nthree\n'
    git add .
    git commit -m one
    rm a.txt
    git checkout -- a.txt
    git checkout -b side
    write a.txt 'one\r\n2\r\nthree\r\n'
    git commit -a -m two
    '''
  );
  Pair.CompareOutput := True;
  var Mail := Pair.Run(['format-patch', '-1', '--stdout']).Output;
  Pair.Ok('checkout main');
  Pair.Run(['am'], Mail);
  Pair.Compare;
  Pair.Ok('ls-files --eol');
  Pair.Ok('reset --hard HEAD~1');
  Pair.Run(['apply'], Mail);
  Pair.Compare;
  Pair.Ok('ls-files --eol');
end;

[TestCase('concatenate')]
[TestCase('overwrite')]
[TestCase('ignore')]
[TestCase('cat_sort_uniq')]
procedure KeepsNotesOfNewCommits(const Mode: string);
begin
  var Pair := TPair.Create;
  Pair.Ok('config notes.rewriteRef refs/notes/*');
  Pair.Ok('config notes.rewriteMode ' + Mode);
  Pair.Sandbox.SetVariable('GIT_SEQUENCE_EDITOR', 'sed -i 2s/pick/fixup/');
  Pair.Script(
    '''
    write a 'a\n'
    git add .
    git commit -m one
    git branch side
    write b 'b\n'
    git add .
    git commit -m two
    git notes add -m 'b\na'
    write c 'c\n'
    git add .
    git commit -m three
    git notes add -m 'c\na'
    git notes --ref=x add -m other
    git commit --amend -m 'three again'
    git log --format=%s%n%N --notes=*
    git rebase -i HEAD~2
    git log --format=%s%n%N --notes=*
    git checkout side
    write d 'd\n'
    git add .
    git commit -m four
    git rebase side main
    git log --format=%s%n%N --notes=*
    git log --format=%s refs/notes/commits
    '''
  );
end;

[Test]
procedure ColorsStatistics;
begin
  var Pair := TPair.Create;
  Pair.Script(
    '''
    git config color.ui always
    write a '1\n2\n3\n4\n5\n'
    git add .
    git commit -m one
    git branch side
    write a '1\n2\nx\n4\n5\n6\n'
    git commit -a -m two
    git checkout side
    git merge main
    append a 'z\n'
    git status -v
    git status -v -v
    '''
  );
  // git 2.43 cannot stash with SHA-256
  if not UsesSha256 then
    Pair.Script(
      '''
      git stash
      git stash show
      git stash pop
      '''
    );
  Pair.Script(
    '''
    git add .
    git commit -m three
    git checkout -b other HEAD~1
    append a 'zz\n'
    git commit -a -m four
    git range-diff --creation-factor=900 side~1..side other~1..other
    git range-diff --creation-factor=900 --no-dual-color side~1..side other~1..other
    git range-diff side~1..side other~1..other
    '''
  );
end;

// The files that a program makes for commits, which can change them, or refuse
[Test]
procedure RunsHooksOfMails;
begin
  if IsWindows then
    Exit;
  var Pair := TPair.Create;
  Pair.Script(
    '''
    write a '1\n'
    git add .
    git commit -m one
    git checkout -b side
    append a '2\n'
    git commit -a -m two
    '''
  );
  var Mail := Pair.Run(['format-patch', '-1', '--stdout']).Output;
  Pair.Ok('checkout main');
  Pair.CompareOutput := True;
  Pair.Write('.git/hooks/applypatch-msg', '#!/bin/sh'#10'echo "Seen: yes" >> "$1"'#10);
  Pair.Write('.git/hooks/post-applypatch', '#!/bin/sh'#10'git tag seen'#10);
  Pair.SetMode('.git/hooks/applypatch-msg', '755');
  Pair.SetMode('.git/hooks/post-applypatch', '755');
  Pair.Run(['am', '--signoff'], Mail);
  Pair.Compare;
  Pair.Ok('log --format=%B');
  Pair.Ok('reset --hard HEAD~1');
  Pair.Write('.git/hooks/pre-applypatch', '#!/bin/sh'#10'exit 3'#10);
  Pair.SetMode('.git/hooks/pre-applypatch', '755');
  Pair.Run(['am'], Mail);
  Pair.Compare;
  Pair.Ok('am --abort');
  Pair.Run(['am', '-n'], Mail);
  Pair.Compare;
end;

// The text is the same in the usual encodings of Japanese mails
[TestCase('iso-2022-jp', 'GyRCRnxLXBsoQg==')]
[TestCase('shift_jis', 'k/qWew==')]
[TestCase('euc-jp', 'xvzL3A==')]
procedure ReadsJapaneseMails(const Charset, Text: string);
begin
  var Pair := TPair.Create;
  Pair.Script(
    '''
    write a '1\n'
    git add .
    git commit -m one
    '''
  );
  Pair.Run(
    ['am'],
    'From x Mon Sep 17 00:00:00 2001'#10'From: =?' + Charset + '?B?' + Text +
        '?= <n@example.com>'#10'Date: Tue, 14 Nov 2023 22:13:20 +0000'#10 +
        'Subject: [PATCH] =?' + Charset + '?B?' + Text + '?='#10'MIME-Version: 1.0'#10 +
        'Content-Type: text/plain; charset=' + Charset + #10#10'---'#10 +
        'diff --git a/a b/a'#10'--- a/a'#10'+++ b/a'#10'@@ -1 +1,2 @@'#10' 1'#10'+2'#10
  );
  Pair.Compare;
  Pair.Ok('log --format=%an%n%B');
end;

[Test]
procedure BundlesSelections;
begin
  var Pair := TPair.Create;
  Pair.Script(
    '''
    write a '1\n'
    git add .
    git commit -m one
    git branch old
    append a '2\n'
    git commit -a -m two
    git tag -a -m tag v1
    append a '3\n'
    git commit -a -m three
    git bundle create .git/b1 --all
    git bundle create .git/b2 --branches --not old
    git bundle create .git/b3 -1 main
    git bundle create .git/b4 --glob=refs/heads/m* --grep=three
    git? bundle create .git/b5 old..old
    git bundle list-heads .git/b1
    git bundle list-heads .git/b2
    git bundle list-heads .git/b3
    git bundle list-heads .git/b4
    '''
  );
end;

[Test]
procedure MaintainsARepository;
begin
  var Pair := TPair.Create;
  Pair.Script(
    '''
    git config maintenance.autoDetach false
    write a '1\n'
    git add .
    git commit -m one
    append a '2\n'
    git commit -a -m two
    git remote add self .
    git maintenance run --task=prefetch
    git for-each-ref
    git maintenance run --task=commit-graph --task=pack-refs --quiet
    git commit-graph verify
    git? maintenance run --task=loose-objects --quiet
    git? maintenance run --task=loose-objects --quiet
    append a '3\n'
    git commit -a -m three
    git? maintenance run --task=loose-objects --quiet
    git maintenance run --task=incremental-repack --quiet
    git maintenance run --task=incremental-repack --quiet
    git multi-pack-index verify --no-progress
    git maintenance run --auto
    git? maintenance run --task=nothing
    git? maintenance run --schedule=never
    git config maintenance.strategy incremental
    git maintenance run --schedule=weekly
    git maintenance run --schedule=hourly
    git fsck
    '''
  );
  if Pair.Has('.git/objects/info/commit-graph') then
    raise EMismatch.Create('the graph has to be a chain');
end;

[Test]
procedure ChangesManyReferences;
begin
  var Pair := TPair.Create;
  Pair.Script(
    '''
    write a '1\n'
    git add .
    git commit -m one
    git branch b
    git branch c
    '''
  );
  Pair.CompareOutput := True;
  Pair.Run(
    ['update-ref', '--stdin'],
    '''
    update refs/heads/n HEAD
    delete refs/heads/b
    verify refs/heads/c HEAD
    create refs/x/y HEAD

    '''
  );
  Pair.Compare;
  Pair.Run(
    ['update-ref', '--stdin'],
    '''
    start
    update refs/heads/m HEAD
    prepare
    abort

    '''
  );
  Pair.Compare;
  Pair.Run(
    ['update-ref', '--stdin'],
    '''
    start
    update refs/heads/m HEAD
    prepare
    commit

    '''
  );
  Pair.Compare;
end;

[Test]
procedure MarksEntriesForScripts;
begin
  var Pair := TPair.Create;
  Pair.Script(
    '''
    write a '1\n'
    write b '2\n'
    git add .
    git commit -m one
    git update-index --skip-worktree a
    git update-index --assume-unchanged b
    git ls-files -t
    git ls-files -v
    git update-index --index-version 4
    git update-index --show-index-version
    git update-index --no-skip-worktree a
    git update-index --no-assume-unchanged b
    git ls-files -v
    git rev-parse --git-common-dir
    git rev-parse --git-path index
    git rev-parse --is-shallow-repository
    git config --worktree x.y z
    git config --list --show-scope --local
    git config extensions.worktreeConfig true
    git config --worktree x.y w
    git config x.y
    git config --worktree --list
    git -c x.y=v config x.y
    '''
  );
end;

end.
