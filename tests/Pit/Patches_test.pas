unit Pit.Patches_test;

// Patches and mails: apply, format-patch, am, and what compares and describes series of commits.

interface

implementation

uses
  Pit.Harness,
  Pit.Platform,
  Puy.Testing,
  System.SysUtils;

// Runs commands that change nothing and compares what they print
procedure Look(const Pair: TPair; const Lines: string; const Input: string = '');
begin
  Pair.CompareOutput := True;
  for var Item in Lines.Split([#10]) do
    if Item.Trim <> '' then
      Pair.Run(Item.Trim.Split([' ']), Input);
end;

function Numbers(First, Last: Integer): string;
begin
  Result := '';
  for var I := First to Last do
    Result := Result + I.ToString + '\n';
end;

// Three commits on `topic` after the only one of `main`
procedure MakeSeries(const Pair: TPair);
begin
  Pair.Script(
    'write f ' + Numbers(1, 30) + #10 + 'write d/g ''one\ntwo\n'''#10 +
        'git add .'#10 +
        'git? commit -q -m base'#10 +
        'git? switch -q -c topic'#10 +
        'write f ' + Numbers(1, 4) + 'five\n' + Numbers(6, 30) + #10 +
        'git? commit -q -a -m ''change five\n\nWith a body.\n'''#10 +
        'write ''日 本'' ''new\n'''#10 +
        'write bin ''a\0b'''#10 +
        'git add .'#10 +
        'git? commit -q -m ''日本語の件名です\n\n本文\n'''#10 +
        'git mv d/g d/h'#10 +
        'chmod 755 d/h'#10 +
        'git? commit -q -a -m ''[tool] move it, please'''
  );
end;

// Puts the output of a command of git into files of both sides
procedure Save(const Pair: TPair; const Command, Name: string);
begin
  var Patch := Pair.Sandbox.Git('g', Command.Split([' '])).Output;
  Pair.Sandbox.WriteFile('g/.git/' + Name, Patch);
  Pair.Sandbox.WriteFile('p/.git/' + Name, Patch);
end;

[Test]
procedure AppliesPatches;
begin
  var Pair := TPair.Create;
  MakeSeries(Pair);
  Save(Pair, 'diff --binary -M main topic', 'all.patch');
  Save(Pair, 'diff main topic -- f', 'f.patch');
  Look(
    Pair,
    'apply --stat .git/all.patch'#10'apply --numstat .git/all.patch'#10 +
        'apply --numstat -z .git/all.patch'#10'apply --summary .git/all.patch'#10 +
        'apply --check -R .git/all.patch'
  );
  Pair.Script(
    '''git'' switch -q main'#10 + '''git'' apply --check .git/all.patch'#10 +
        'git apply .git/all.patch'#10 + 'git apply -R .git/all.patch'#10 +
        'git apply --index .git/all.patch'#10 + 'git apply .git/all.patch'#10 +
        'git reset -q --hard'#10 + 'git apply --cached .git/f.patch'#10 +
        'git reset -q --hard'#10 + 'git apply --include=''d/*'' .git/all.patch'#10 +
        'git reset -q --hard'#10 + 'git apply --exclude=''d/*'' --index .git/all.patch'#10 +
        'git reset -q --hard'#10 + 'git apply -p2 .git/all.patch'#10 +
        'git apply --directory=x .git/f.patch'
  );
end;

[Test]
procedure FindsTheirPlace;
begin
  var Pair := TPair.Create;
  MakeSeries(Pair);
  Save(Pair, 'diff main topic -- f', 'f.patch');
  Pair.Script(
    'git switch -q main'#10 +
        // Moved, and with other lines around it
        'write f a\nb\nc\n' + Numbers(1, 30) + #10 + 'git apply .git/f.patch'#10 +
        'write f ' + Numbers(1, 3) + 'x\n' + Numbers(5, 30) + #10 + 'git apply .git/f.patch'#10 +
        'write f x\ny\n3\n4\n5\n6\n7\nz\n9\n'#10 + 'git apply -C2 .git/f.patch'#10 +
        'write f ' + Numbers(1, 7) + 'x\n' + Numbers(9, 30) + #10 +
        'git apply --reject .git/f.patch'#10 + 'rm f.rej'#10 + 'git reset -q --hard'#10 +
        // Conflicts with the change of the index
        'write f ' + Numbers(1, 4) + 'FIVE\n' + Numbers(6, 30) + #10 + 'git add f'#10 +
        'git apply --3way .git/f.patch'
  );
end;

[Test]
procedure RefusesToLeaveTheTree;
begin
  var Pair := TPair.Create;
  Pair.Write('a', 'a'#10);
  var Names: TArray<string> := ['../x', '.git/x', 'd/../../x'];
  // `ln -s` copies on Windows
  if not IsWindows then
  begin
    Pair.Link('..', 'up');
    Names := Names + ['up/x'];
  end;
  Pair.Ok('add .');
  Pair.CompareOutput := True;
  for var Name in Names do
  begin
    var Patch := 'diff --git a/' + Name + ' b/' + Name +
        #10'new file mode 100644'#10'--- /dev/null'#10'+++ b/' + Name +
        #10'@@ -0,0 +1 @@'#10'+x'#10;
    Assert(Pair.Run(['apply', '-'], Patch).Code <> 0);
  end;
  Assert(not FileExists(Pair.Sandbox.PathOf('x')));
  Pair.Compare;
end;

[Test]
procedure ReadsStrangePatches;
begin
  var Pair := TPair.Create;
  Pair.Write('f', 'a'#10'b'#10);
  Pair.Ok('add .');
  Pair.CompareOutput := True;
  // Without the header of git, without a line break at the end, spaces, wrong counts
  Pair.Run(['apply'], '--- a/f.orig'#10'+++ a/f'#10'@@ -1,2 +1,3 @@'#10' a'#10'+x'#10' b'#10);
  Pair.Run(['apply', '-R'], '--- f'#10'+++ f'#10'@@ -1,3 +1,2 @@'#10' a'#10'-x'#10' b'#10);
  Pair.Run(
    ['apply'],
    '--- a/f'#10'+++ b/f'#10'@@ -1,2 +1,2 @@'#10' a'#10'-b'#10'+b'#10'\ No newline at end of file'#10
  );
  Pair.Run(['apply', '--recount'], '--- a/f'#10'+++ b/f'#10'@@ -1,9 +1,9 @@'#10'+y  '#10' a'#10);
  Pair.Run(
    ['apply', '--whitespace=fix', '--unidiff-zero'],
    '--- a/f'#10'+++ b/f'#10'@@ -1,0 +2 @@'#10'+z  '#10
  );
  Pair.Run(['apply'], 'nothing'#10);
  Pair.Run(['apply', '--allow-empty'], 'nothing'#10);
  Pair.Run(['apply'], '--- a/f'#10'+++ b/f'#10'@@ -1,2 +1 @@'#10'-a'#10'zz'#10);
  Pair.Compare;
end;

const
  FormatOptions: array[0..11] of string = (
    '',
    '-n -s',
    '-N --no-signature',
    '--cover-letter',
    '--subject-prefix=RFC -v3 --start-number=5',
    '--rfc --zero-commit --full-index',
    '--attach=xx',
    '--inline=xx --suffix=.txt',
    '--in-reply-to=<a@b> --to=x@y --cc=z@w',
    '--from=Me<me@x>',
    '-U1 --no-stat',
    '--base=main~0'
  );

[TestCase(0)]
[TestCase(3)]
[TestCase(6)]
[TestCase(9)]
procedure FormatsPatches(First: Integer);
begin
  var Pair := TPair.Create;
  MakeSeries(Pair);
  Pair.CompareOutput := True;
  for var I := First to First + 2 do
  begin
    var Args: TArray<string> := ['format-patch', '--stdout'];
    if FormatOptions[I] <> '' then
      Args := Args + FormatOptions[I].Split([' ']);
    Pair.Run(Args + ['main']);
  end;
  if First > 0 then
    Exit;
  Pair.Script(
    'git format-patch --signature=2.43.0 -o out main'#10 +
        'git format-patch --signature=2.43.0 -q -1 --numbered-files -o out'#10 +
        'git format-patch --signature=2.43.0 --filename-max-length=20 main..HEAD~1'
  );
end;

[TestCase(False)]
[TestCase(True)]
procedure TakesInMails(Sha256: Boolean);
begin
  var Pair := TPair.Create(['--object-format=' + IfThen(Sha256, 'sha256', 'sha1')]);
  MakeSeries(Pair);
  Save(Pair, 'format-patch --stdout main', 'mbox');
  Pair.Script(
    'git switch -q main'#10 + 'git am .git/mbox'#10 + 'git log --format=%H,%an,%ad,%s,%b'#10 +
        'git reset -q --hard HEAD~3'#10 + 'git am -s -k -q .git/mbox'#10 +
        'git reset -q --hard HEAD~3'#10 +
        // The second one is known already, the third one conflicts
        'write f ' + Numbers(1, 4) + 'FIVE\n' + Numbers(6, 30) + #10 +
        'git commit -q -a -m other'#10 + 'git am .git/mbox'#10 + 'git status'#10 +
        'git am --continue'#10 + 'git am --show-current-patch=diff'#10 + 'git am --abort'#10 +
        'git am -3 .git/mbox'#10 + 'git am --continue'#10 + 'write f fixed\n'#10 +
        'git add f'#10 + 'git am --continue'#10 + 'git reset -q --hard HEAD~3'#10 +
        'git am .git/mbox'#10 + 'git am --skip'#10 + 'git am --quit'
  );
end;

[Test]
procedure GoesOnWithAMailOfGit;
begin
  // Each program ends what the other one has started
  var Pair := TPair.Create;
  MakeSeries(Pair);
  Save(Pair, 'format-patch --stdout main', 'mbox');
  Pair.Script(
    'git switch -q main'#10 + 'write f ' + Numbers(1, 4) + 'FIVE\n' + Numbers(6, 30) + #10 +
        'git commit -q -a -m other'
  );
  Pair.Sandbox.Git('p', ['am', '.git/mbox']);
  Pair.Sandbox.Pit('g', ['am', '.git/mbox']);
  Pair.Compare;
  Pair.Script('write f mine\n'#10'git add f'#10'git am --resolved');
end;

[Test]
procedure TakesMailsApart;
const
  Mail = 'From: =?UTF-8?q?=E6=97=A5=E6=9C=AC?= <x@y>'#10 +
      'Subject: Re: [PATCH 1/2] [bar] =?UTF-8?B?5pel5pys?= and'#10' more'#10 +
      'Date: Wed, 15 Nov 2023 07:13:30 +0900'#10'Message-ID: <id@host>'#10 +
      'Content-Type: text/plain; charset=UTF-8'#10 +
      'Content-Transfer-Encoding: quoted-printable'#10#10'b=C3=A9 =3D x='#10'y'#10#10 +
      '-- >8 --'#10'From: Other <o@o>'#10#10'after'#10'---'#10' f | 1 +'#10#10 +
      'diff --git a/f b/f'#10'--- a/f'#10'+++ b/f'#10'@@ -0,0 +1 @@'#10'+x'#10;
begin
  var Pair := TPair.Create;
  for var Options in ['', '-k', '-b', '-m', '--scissors'] do
  begin
    Pair.CompareOutput := True;
    var Args: TArray<string> := ['mailinfo', 'msg', 'patch'];
    if Options <> '' then
      Args := ['mailinfo', Options, 'msg', 'patch'];
    Pair.Run(Args, Mail);
    Pair.Compare;
  end;
  Pair.Script('mkdir out');
  Pair.CompareOutput := True;
  Pair.Run(
    ['mailsplit', '-oout'],
    'From a Mon Sep 17 00:00:00 2001'#10'Subject: 1'#10#10'x'#10'From here'#10 +
        'From b Mon Sep 17 00:00:00 2001'#10'Subject: 2'#10#10'y'#10
  );
  Pair.Compare;
end;

[Test]
procedure ComparesSeries;
begin
  var Pair := TPair.Create;
  MakeSeries(Pair);
  Pair.Script(
    'git switch -q -c other main'#10 + 'write f ' + Numbers(1, 4) + 'cinq\n' + Numbers(6, 30) +
        #10 +
        'git? commit -q -a -m ''change five\n\nAnother body.\n'''#10 +
        'git? cherry-pick topic'#10 + 'write k k\n'#10 + 'git add k'#10 + 'git? commit -q -m k'
  );
  Look(
    Pair,
    'range-diff main topic other'#10'range-diff topic...other'#10'range-diff -s topic...other'#10 +
        'range-diff --creation-factor=5 main..topic main..other'#10'cherry topic other'#10 +
        'cherry -v other topic'#10'cherry --abbrev topic'#10'rev-list --cherry topic...other'#10 +
        'rev-list --left-right --cherry-mark --count topic...other'#10 +
        'request-pull main . other'
  );
  var Log := Pair.Sandbox.Git('g', ['log', '-p', '--full-index']).Output;
  Look(Pair, 'patch-id'#10'patch-id --stable'#10'patch-id --verbatim', Log);
end;

[Test]
procedure DescribesCommits;
begin
  var Pair := TPair.Create;
  MakeSeries(Pair);
  Pair.Script(
    'git tag light main'#10 + 'git tag -a -m one v1.0 main'#10 +
        'git tag -a -m two v1.1 HEAD~1'#10 +
        'git switch -q -c side main'#10 + 'git? commit -q --allow-empty -m side'#10 +
        'git switch -q topic'#10 + 'git? merge -q --no-ff -m joined side'#10 +
        'write f dirty\n'
  );
  Look(
    Pair,
    'describe'#10'describe --tags main'#10'describe --all'#10'describe --long v1.1'#10 +
        'describe --abbrev=0'#10'describe --abbrev=12'#10'describe --match v1.0'#10 +
        'describe --exclude v1.1 HEAD~1'#10'describe --dirty'#10'describe --first-parent'#10 +
        'describe --exact-match'#10'describe --always --candidates=0 HEAD~1'#10 +
        'describe --contains HEAD~3'#10'describe HEAD:k'#10'describe side HEAD~2'#10 +
        'name-rev HEAD HEAD~1 HEAD^2 HEAD~3'#10'name-rev --tags HEAD~3 HEAD'#10 +
        'name-rev --name-only --refs=side* HEAD^2'
  );
end;

[Test]
procedure ShowsWhoDidWhat;
begin
  var Pair := TPair.Create;
  MakeSeries(Pair);
  Pair.Sandbox.SetVariable('GIT_AUTHOR_NAME', 'Other');
  Pair.Script(
    'write k k\n'#10 + 'git add k'#10 +
        'git? commit -q -m ''[PATCH 2/3] a long subject that goes on until it has to be wrapped at some column or other\n\nx\n\nReviewed-by: R <r@r>'''
  );
  var Lines := 'shortlog HEAD'#10'shortlog -s -n -e HEAD'#10'shortlog -w40,2,4 HEAD'#10 +
      'shortlog -c main..'#10'shortlog --group=trailer:reviewed-by HEAD'#10 +
      'shortlog -s --group=author --group=committer HEAD';
  Look(Pair, Lines);
  Look(Pair, 'shortlog'#10'shortlog -s -e', Pair.Sandbox.Git('g', ['log']).Output);
  Pair.Script(
    'write .mailmap ''Real Name <real@x> Other <test@example.com>\n<new@x> <test@example.com>\n'''
  );
  Look(Pair, Lines);
  Pair.Run(['check-mailmap', 'Other <test@example.com>', 'Test User <TEST@example.com>', '<a@b>']);
end;

[Test]
procedure KeepsNotes;
begin
  var Pair := TPair.Create;
  MakeSeries(Pair);
  Pair.Script(
    'git notes'#10 + 'git notes add -m ''first note'' HEAD'#10 + 'git notes add -m no HEAD'#10 +
        'git notes append -m more HEAD'#10 + 'git notes show HEAD'#10 +
        'git notes copy HEAD HEAD~1'#10 + 'git notes add -f -m other HEAD~1'#10 +
        'git notes list'#10 + 'git notes --ref=x add -m ''in x'' main'#10 +
        'git notes --ref=x list'#10 + 'git update-ref refs/notes/y refs/notes/commits'#10 +
        'git notes --ref=y add -f -m theirs HEAD'#10 + 'git notes --ref=y remove HEAD~1'#10 +
        'git notes add -f -m ours HEAD'#10 + 'git notes merge -s union y'#10 + 'git notes list'#10 +
        'git notes remove HEAD'#10 + 'git notes remove HEAD'#10 + 'git notes prune -v'#10 +
        'git format-patch --stdout -1 --notes HEAD~1'
  );
  // The notes in the output of git: both have the same tree
  Pair.Script(
    'git update-ref refs/notes/z refs/notes/commits'#10 +
        'git notes --ref=z add -f -m left main'#10 + 'git notes add -f -m right main'#10 +
        'git notes merge z'#10 + 'git? notes merge --abort'
  );
end;

end.
