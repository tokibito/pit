unit Pit.Changes_test;

// The options of diff, the plumbing commands around it, and grep.

interface

implementation

uses
  Pit.Harness,
  Pit.Histories,
  Puy.Testing,
  System.SysUtils;

const
  DiffOptions: array[0..52] of string = (
    '-w',
    '-b',
    '--ignore-space-at-eol',
    '--ignore-cr-at-eol',
    '--ignore-blank-lines',
    '-w --ignore-blank-lines',
    '--color',
    '--color -b',
    '--word-diff',
    '--color-words',
    '--word-diff=porcelain',
    '--word-diff-regex=[a-z]+',
    '--stat',
    '--stat -w',
    '--check',
    '-R',
    '-R --stat',
    '-M -C',
    '-C -C --stat',
    '--histogram -w',
    '-W',
    '-U0',
    '-U1 --ignore-blank-lines',
    '--inter-hunk-context=3',
    '--raw -z -C',
    '--summary --numstat',
    '--binary --stat',
    '--dirstat=0',
    '--no-prefix',
    '--relative=sub',
    '-a',
    '--exit-code -w',
    '--quiet -w',
    '-I^$ --stat',
    '-Ialpha',
    '--compact-summary',
    '--full-index',
    '--diff-filter=AM --name-status',
    '-Salpha --name-only',
    '-Gbeta --stat',
    '--color --check',
    '--name-status -z -M20%',
    '--stat=50,20',
    '--stat-graph-width=5 --stat-count=2',
    '--src-prefix=x/ --dst-prefix=y/',
    '--shortstat',
    '--color --color-moved',
    '--color --color-moved=plain --color-moved-ws=ignore-all-space',
    '--color --color-moved=dimmed-zebra --color-moved-ws=allow-indentation-change',
    '--color --color-moved=blocks --ws-error-highlight=all',
    '--color --ws-error-highlight=old,context',
    '-B --stat --summary',
    '-B1%/1% --raw'
  );

[TestCase(1)]
[TestCase(2)]
[TestCase(3)]
procedure ShowsChanges(Seed: Integer);
begin
  var Reader := TReader.Create(Seed);
  Reader.MakeChanges;
  var Sides: TArray<string> := ['', '--cached', 'HEAD~1', 'HEAD~1 HEAD'];
  for var I := 0 to High(DiffOptions) do
    Reader.Check('diff ' + Sides[(I + Seed) mod 4] + ' ' + DiffOptions[I]);
  Reader.Sandbox.WriteFile('order', '*.c'#10'sub/deep'#10'sub'#10);
  Reader.Check(
    '''
    diff HEAD~1 --name-only -O../order
    -c diff.orderFile=../order diff HEAD~1 --stat
    diff --no-indent-heuristic
    diff --unknown
    diff HEAD~1:f1 HEAD:f1
    diff HEAD:f1 f1
    -c diff.mnemonicPrefix=true diff
    -c diff.noprefix=true diff
    -c diff.context=1 diff
    -c core.whitespace=tab-in-indent diff --check
    -c color.ui=always diff --stat
    -c color.diff.old=blue -c color.diff.meta='yellow bold' diff --color
    diff-tree HEAD~1 HEAD
    diff-tree -r HEAD
    diff-tree -t HEAD~1 HEAD
    diff-tree -p --stat HEAD
    diff-tree --root --pretty HEAD~1
    diff-tree -r --name-only --no-commit-id HEAD
    diff-index HEAD
    diff-index --cached HEAD
    diff-index -p HEAD~1
    diff-index -R HEAD~1
    diff-files
    diff-files -p
    diff-files --exit-code --quiet
    # Lines without a commit have the current time
    blame --date=format:%Y f1
    blame --date=format:%Y -c f2.c
    blame --date=format:%Y --contents f2.c f1
    annotate --date=short HEAD~1 -- f1
    blame --date=relative HEAD~1 -- f1
    blame --date=human HEAD~1 -- f1
    '''
  );
end;

// Large files that are written anew, moved and exchanged
[Test]
procedure BreaksRewrites;
begin
  var Reader := TReader.Create(1);
  var Numbers: TFunc<Integer, Integer, string> :=
      function(First, Last: Integer): string
      begin
        Result := '';
        for var I := First to Last do
          Result := Result + 'line ' + I.ToString + #10;
      end;
  Reader.Write('rewritten', Numbers(1, 200));
  Reader.Write('half', Numbers(1000, 1200));
  Reader.Write('small', Numbers(1, 20));
  Reader.Write('x', Numbers(2000, 2100));
  Reader.Write('y', Numbers(3000, 3100));
  Reader.Git(['add', '.']);
  Reader.Git(['commit', '-q', '-m', 'one']);
  Reader.Write('rewritten', Numbers(500, 700));
  Reader.Write('half', Numbers(1000, 1090) + Numbers(4000, 4120));
  Reader.Write('small', Numbers(30, 50));
  Reader.Write('copy', Numbers(1, 200));
  Reader.Write('x', Numbers(3000, 3099));
  Reader.Write('y', Numbers(2001, 2100));
  Reader.Git(['add', '.']);
  Reader.Check(
    '''
    diff --cached -B
    diff --cached -B --raw
    diff --cached -B -M --stat --summary
    diff --cached -B1/1 --raw
    diff --cached -B80%/90% --name-status
    diff --cached -B -C --numstat
    diff --cached -B --no-renames --diff-filter=B --raw
    diff --cached -B -R --raw
    '''
  );
end;

[TestCase(4)]
[TestCase(5)]
procedure FindsLines(Seed: Integer);
begin
  var Reader := TReader.Create(Seed);
  Reader.MakeChanges;
  var Folders: TArray<string> := ['r', 'r/sub'];
  Reader.Write('new', 'alpha new'#10);
  for var Folder in Folders do
  begin
    Reader.Folder := Folder;
    Reader.Check(
      '''
      grep -n alpha
      grep -c alpha
      grep -l alpha
      grep -L alpha
      grep -n -C1 --color alpha
      grep --heading --break -n beta
      grep --column -n -o eps
      grep -p -n gamma
      grep -p -C1 -n gamma
      grep -W gamma
      grep -n -e alpha --and -e beta
      grep -e alpha --and --not -e beta -e gamma
      grep --all-match -e alpha -e eps
      grep ( -e alpha --or -e beta ) --and -e delta
      grep -z -l alpha
      grep nope
      grep -q alpha
      grep -n --untracked alpha
      grep -h -w -i ALPHA
      grep -v -n .
      grep -m1 alpha
      grep --max-depth 0 alpha
      grep --color --column -c alpha
      grep -E -o "(a|al|alph)a?"
      grep -o "\(p\)\1*h"
      grep -F "if(a>b)"
      grep -P -o -n "a(?=lpha)"
      grep -E -c "a{2}|t{2,}"
      grep --cached -n alpha
      grep -n alpha HEAD~1 HEAD
      grep --full-name alpha
      grep -w été
      grep alpha -n
      grep
      '''.Replace('"', '''')
    );
  end;
end;

[Test]
procedure ShowsConflicts;
begin
  var Reader := TReader.Create(1);
  Reader.Write('m', 'l1'#10'l2'#10'l3'#10'l4'#10'l5'#10'l6'#10'l7'#10'l8'#10);
  Reader.Write('dm', 'k'#10);
  Reader.Write('md', 'z'#10);
  Reader.Git(['add', '.']);
  Reader.Git(['commit', '-q', '-m', 'base']);
  Reader.Git(['checkout', '-q', '-b', 'side']);
  Reader.Write('m', 'l1'#10'l2'#10'L3'#10'l4'#10'l5'#10'l6'#10'ours7'#10'l8'#10);
  Reader.Write('add', 'A'#10);
  Reader.Git(['rm', '-q', 'dm']);
  Reader.Write('md', 'zz'#10);
  Reader.Git(['add', '.']);
  Reader.Git(['commit', '-q', '-m', 'side']);
  Reader.Git(['checkout', '-q', 'main']);
  Reader.Write('m', 'l1x'#10'l2'#10'X3'#10'l4'#10'l5'#10'l6'#10'theirs7'#10'l8'#10);
  Reader.Write('add', 'B'#10);
  Reader.Write('dm', 'kk'#10);
  Reader.Git(['rm', '-q', 'md']);
  Reader.Git(['add', '.']);
  Reader.Git(['commit', '-q', '-m', 'main']);
  Reader.Sandbox.Git('r', ['merge', 'side']);
  Reader.Check(
    '''
    diff
    diff -c
    diff --ours
    diff --theirs
    diff --base
    diff --name-status
    diff --raw
    diff --stat
    diff --cached
    diff HEAD
    diff -w
    diff --color
    diff --exit-code
    diff --check
    diff-files
    diff-files -p
    diff-files --cc
    diff-files -1
    diff-files -2
    diff-index HEAD
    diff-index --cached HEAD
    grep -n l
    -c color.ui=always status
    -c color.ui=always status -s
    '''
  );
end;

[Test]
procedure ComparesFilesOutsideOfRepositories;
begin
  var Reader := TReader.Create(1);
  Reader.Sandbox.WriteFile('o/a/x', 'one'#10'two'#10);
  Reader.Sandbox.WriteFile('o/a/y', 'same'#10);
  Reader.Sandbox.WriteFile('o/b/x', 'one'#10'2'#10);
  Reader.Sandbox.WriteFile('o/b/y', 'same'#10);
  Reader.Sandbox.WriteFile('o/b/z', 'new'#10);
  Reader.Folder := 'o';
  Reader.Check(
    '''
    diff --no-index a/x b/x
    diff --no-index a b
    diff a b
    diff --no-index --stat a b
    diff --no-index --name-status a b
    diff --no-index --raw a/x b/x
    diff --no-index a/y b/y
    diff --no-index a/x b
    diff --no-index --quiet a b
    diff --no-index -w --color a/x b/x
    diff --no-index a/x /dev/null
    diff --no-index a/x missing
    grep --no-index -n one
    grep --no-index -n one a
    grep one
    '''
  );
end;

[Test]
procedure ColorsLists;
begin
  var Reader := TReader.Create(3);
  Reader.MakeHistory(12);
  Reader.Git(['branch', '-u', 'b0', 'main']);
  Reader.Git(['branch', '-u', 'main', 'b1']);
  Reader.Write('new', 'x');
  Reader.Check(
    '''
    -c color.ui=always status
    -c color.ui=always status -sb
    -c color.status=always -c color.status.untracked=blue status
    -c color.ui=always branch
    -c color.ui=always branch -a
    -c color.ui=always branch -vv
    -c color.ui=never branch --color
    -c color.ui=always log -2 --stat
    -c color.ui=always show --color=never
    -c color.ui=always grep -n a
    '''
  );
end;

end.
