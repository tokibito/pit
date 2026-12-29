unit Pit.Scripting_test;

// What scripts ask: names, settings, references, the index, and streams of commands.

interface

implementation

uses
  Pit.Harness,
  Puy.Testing,
  System.SysUtils;

procedure Look(const Pair: TPair; const Lines: string; const Input: string = '');
begin
  Pair.CompareOutput := True;
  for var Item in Lines.Split([#10]) do
    if Item.Trim <> '' then
      Pair.Run(Item.Trim.Split([' ']), Input);
end;

procedure MakeHistory(const Pair: TPair);
begin
  Pair.Script(
    'write a/b/y 2\n'#10 + 'write a/x 1\n'#10 + 'write top 3\n'#10 + 'write ''s p/日'' 4\n'#10 +
        'write .gitignore ''*.o\nig/\n'''#10 + 'write run x\n'#10 + 'chmod 755 run'#10 +
        'link top lnk'#10 + 'git add .'#10 +
        'git? commit -q -m ''first: fix things\n\nbody\n'''#10 +
        'git tag light'#10 + 'git switch -q -c side'#10 + 'write a/x 11\n'#10 +
        'git? commit -q -a -m ''on side'''#10 + 'git switch -q main'#10 + 'write top 33\n'#10 +
        'git? commit -q -a -m ''second: more'''#10 +
        'git tag -a -m ''tag text\n\nmore\n'' v1.10'#10 +
        'git tag -a -m x v1.9 light'#10 + 'git? merge -q -m ''merge side'' side'
  );
end;

[Test]
procedure ParsesRevisions;
begin
  var Pair := TPair.Create;
  MakeHistory(Pair);
  Look(
    Pair,
    'rev-parse HEAD main side'#10'rev-parse --verify -q nope'#10'rev-parse side..main'#10 +
        'rev-parse side...main'#10'rev-parse HEAD^@'#10'rev-parse HEAD^!'#10'rev-parse HEAD^-'#10 +
        'rev-parse :/second'#10'rev-parse HEAD^{/first}'#10'rev-parse :/!-first'#10 +
        'rev-parse v1.10 v1.10^{} v1.10^{tree}'#10'rev-parse HEAD:a/x :a/x'#10 +
        'rev-parse --short=10 HEAD'#10'rev-parse --symbolic-full-name HEAD v1.10'#10 +
        'rev-parse --abbrev-ref HEAD side'#10'rev-parse --all'#10'rev-parse --branches=s*'#10 +
        'rev-parse --symbolic --tags'#10'rev-parse --git-dir --show-toplevel --show-cdup'#10 +
        'rev-parse --is-inside-work-tree --is-bare-repository --show-prefix'#10 +
        'rev-parse --git-path objects/x'#10'rev-parse --flags -a HEAD x'#10 +
        'rev-parse --sq-quote a!b c'#10'rev-parse --default main'#10'rev-parse a/x'#10 +
        '-C a/b rev-parse --show-prefix --show-cdup --git-dir --git-path x'#10 +
        '-C .git rev-parse --is-inside-git-dir --git-dir'#10 +
        '--git-dir=.git --work-tree=a rev-parse --show-toplevel --git-dir'
  );
  var Spec := 'some command [options]'#10#10'does things'#10'--'#10'h,help show it'#10 +
      'f,force! be bold'#10'n,number=N how many'#10'o,opt?mode a mode'#10' Group'#10'hidden* no'#10;
  Pair.CompareOutput := True;
  Pair.Run(['rev-parse', '--parseopt', '--', '-f', '--number=3', '-ox', 'a b', '--', '-x'], Spec);
  Pair.Run(['rev-parse', '--parseopt', '--stuck-long', '--', '-n', '3', '--no-opt', 'x'], Spec);
  Pair.Run(['rev-parse', '--parseopt', '--', '--bad'], Spec);
end;

[Test]
procedure WorksWithSettings;
begin
  var Pair := TPair.Create;
  Pair.Script(
    'git config a.b 1'#10 + 'git config --add a.b ''two words'''#10 + 'git config a.b 3'#10 +
        'git config --get-all a.b'#10 + 'git config --replace-all a.b ''x#y'' ^two'#10 +
        'git config --get a.b ^x'#10 + 'git config --unset a.b ^x'#10 +
        'git config Sec.Sub.Key v'#10 +
        'git config --get-regexp ''^sec'''#10 + 'git config --int n.k 5k'#10 +
        'git config --type=bool n.b yes'#10 + 'git config --bool n.k'#10 + 'git config 1a.b x'#10 +
        'git config --default 7k --int --get no.key'#10 + 'git config --list --show-scope'#10 +
        'git config --local --list --show-origin'#10 + 'git config -z --get-regexp n'#10 +
        'git config --rename-section n m'#10 + 'git config --remove-section m'#10 +
        'write inc ''[i]\n\tv = included\n'''#10 + 'git config include.path ../inc'#10 +
        'git config i.v'#10 + 'git config --show-origin i.v'#10 +
        'git config --no-includes i.v'#10 +
        'git config includeIf.onbranch:x*.path ../inc2'#10 +
        'write inc2 ''[i]\n\tv = branch\n'''#10 +
        'git config i.v'#10 + 'git symbolic-ref HEAD refs/heads/xy'#10 + 'git config i.v'#10 +
        'git -c i.v=line config i.v'#10 + 'git config alias.v ''config i.v'''#10 + 'git v'#10 +
        'git config alias.s ''!echo $1; cat .git/HEAD #'''#10 + 'git s one'#10 +
        'git config alias.l l'#10 +
        'git l'#10 + 'git nosuchcommand'
  );
end;

const
  Fields: array[0..2] of string = (
    '%(refname:short)|%(objecttype)|%(objectsize)|%(objectname:short=9)|%(HEAD)|%(upstream)',
    '%(subject)|%(body)|%(contents:lines=1)|%(authorname)|%(taggerdate:iso)|%(creatordate:unix)',
    '%(if)%(HEAD)%(then)*%(else)-%(end)%(align:12,right)%(refname:lstrip=2)%(end)|%(*objectname)'
  );

[Test]
procedure FormatsReferences;
begin
  var Pair := TPair.Create;
  MakeHistory(Pair);
  Pair.CompareOutput := True;
  for var Format in Fields do
    for var Quote in ['--omit-empty', '--shell', '--tcl'] do
      Pair.Run(['for-each-ref', Quote, '--format=' + Format]);
  Look(
    Pair,
    'for-each-ref --sort=-version:refname refs/tags'#10'for-each-ref --sort=objectsize'#10 +
        'for-each-ref --count=2 --exclude=refs/tags'#10'for-each-ref refs/t*/v*'#10 +
        'branch --format=%(refname)%(ahead-behind:side)'#10'tag --sort=v:refname'#10 +
        'tag --format=%(refname:strip=2):%(subject)'#10'for-each-ref --format=%(bogus)'
  );
end;

[Test]
procedure ListsCommitsAndObjects;
begin
  var Pair := TPair.Create;
  MakeHistory(Pair);
  Look(
    Pair,
    'rev-list HEAD'#10'rev-list --count --all'#10'rev-list --left-right HEAD~1...side'#10 +
        'rev-list --parents HEAD'#10'rev-list --children HEAD'#10'rev-list --timestamp -2 HEAD'#10 +
        'rev-list --boundary light..HEAD'#10'rev-list --objects HEAD'#10 +
        'rev-list --objects --no-object-names light..HEAD'#10'rev-list --objects --in-commit-order HEAD'#10 +
        'rev-list --bisect HEAD'#10'rev-list --bisect-vars HEAD'#10'rev-list --bisect-all HEAD'#10 +
        'rev-list --format=%s -2 HEAD'#10'rev-list --oneline HEAD'#10'rev-list HEAD -- top'#10 +
        'rev-list --full-history HEAD -- top'#10'rev-list --merges HEAD'#10 +
        'rev-list --grep=^second HEAD'#10'rev-list --no-walk HEAD side'#10 +
        'rev-list --ancestry-path light..HEAD'#10'rev-list --max-count=1 --skip=1 HEAD'#10 +
        'show-branch'#10'show-branch --more=1 main side'#10'show-branch --merge-base main side'#10 +
        'whatchanged --oneline'
  );
  Look(Pair, 'rev-list --stdin', 'HEAD'#10'^side'#10'--'#10'top'#10);
end;

[Test]
procedure ListsTheIndexAndTrees;
begin
  var Pair := TPair.Create;
  MakeHistory(Pair);
  Pair.Script(
    'write z.o o\n'#10 + 'write ig/f i\n'#10 + 'write ud/f u\n'#10 + 'mkdir empty'#10 +
        'write top changed\n'#10 + 'rm run'
  );
  Look(
    Pair,
    'ls-files -s'#10'ls-files -d -m -t'#10'ls-files -o'#10'ls-files -o --exclude-standard'#10 +
        'ls-files -i -o --exclude-standard'#10'ls-files -o --directory'#10 +
        'ls-files -o --directory --no-empty-directory --exclude-standard'#10 +
        'ls-files -o -x *.o'#10'ls-files --deduplicate -d -m'#10'ls-files --eol'#10 +
        'ls-files --format=%(objectname)%x41%(path)'#10'ls-files --error-unmatch nope'#10 +
        '-C a ls-files'#10'-C a ls-files -o ..'#10'ls-files :(glob)*'#10'ls-files :(icase)A/X'#10 +
        'ls-files :(top)a :!a/b'#10'ls-files :(bogus)a'#10'--literal-pathspecs ls-files *'#10 +
        'ls-tree HEAD'#10'ls-tree -r -t HEAD'#10'ls-tree -d HEAD'#10'ls-tree -r -l HEAD a'#10 +
        'ls-tree --name-only -z HEAD'#10'ls-tree HEAD a/'#10'-C a ls-tree HEAD'#10 +
        '-C a ls-tree --full-tree HEAD'#10'ls-tree --format=%(path):%(objectsize:padded) HEAD'
  );
  // A directory in the place of a file, and the other way round
  Pair.Script('rm top'#10'mkdir top'#10'write top/new n\n'#10'rm a'#10'write a file\n');
  Look(Pair, 'ls-files -o -m -d -t'#10'ls-files -k'#10'ls-files -o --directory');
end;

[Test]
procedure ChangesTheIndex;
begin
  var Pair := TPair.Create;
  MakeHistory(Pair);
  Pair.Script(
    'write new n\n'#10 + 'git update-index new'#10 + 'git update-index --add new'#10 +
        'git update-index --chmod=+x new'#10 + 'rm new'#10 + 'git update-index --remove new'#10 +
        'git update-index --force-remove top'#10 + 'git update-index --refresh'#10 +
        'git update-index --add top'#10 + 'write a/x changed\n'#10 +
        'git update-index --refresh'#10 +
        'git update-index --assume-unchanged a/x'#10 +
        'git update-index --no-assume-unchanged a/x'#10 +
        'git write-tree'#10 + 'git write-tree --prefix=a/'#10 + 'git reset -q --hard'#10 +
        'git read-tree --prefix=copy/ light'#10 + 'git read-tree --reset -u HEAD'#10 +
        'git read-tree -m -u HEAD light'#10 + 'git read-tree --reset -u HEAD'#10 +
        'git read-tree -m light HEAD~1 side'#10 + 'git read-tree --reset -u HEAD'#10 +
        'git read-tree --empty'#10 + 'git read-tree HEAD'#10 + 'git update-index -q --refresh'#10 +
        'rm top'#10 + 'git checkout-index top'#10 + 'write top mine\n'#10 +
        'git checkout-index top'#10 +
        'git checkout-index -f -a'#10 + 'git checkout-index -a --prefix=out/'
  );
  var Id := Pair.Do_('rev-parse HEAD:top').Text;
  Pair.Run(
    ['update-index', '--index-info'],
    '100644 ' + Id + #9'i1'#10'100644 blob ' + Id + #9'i/2'#10'100644 ' + Id +
        ' 1'#9'c'#10'100644 ' +
        Id + ' 2'#9'c'#10
  );
  Pair.Compare;
end;

[Test]
procedure AnswersInBatches;
begin
  var Pair := TPair.Create;
  MakeHistory(Pair);
  Look(
    Pair,
    'cat-file --batch'#10'cat-file --batch-check'#10 +
        'cat-file --batch-check=%(objecttype),%(objectsize),%(rest)',
    'HEAD'#10'HEAD:top and more'#10'nope'#10'HEAD:s p/日'#10'v1.10'#10
  );
  Look(Pair, 'cat-file --batch-command', 'info HEAD'#10'contents HEAD:top'#10'info nope'#10);
  Look(Pair, 'cat-file --batch-all-objects --batch-check');
  var Head := Pair.Do_('rev-parse HEAD').Text;
  var Old := Pair.Do_('rev-parse HEAD~1').Text;
  var Update: TProc<string> :=
      procedure(Input: string)
      begin
        Pair.Run(['update-ref', '--stdin', '-m', 'why'], Input);
        Pair.Compare;
      end;
  Update('create refs/heads/n1 ' + Head + #10'update refs/heads/n2 ' + Old + #10);
  // All of them or none
  Update('create refs/heads/n3 ' + Head + #10'create refs/heads/n1 ' + Head + #10);
  Update('start'#10'update refs/heads/n1 ' + Old + ' ' + Head + #10'prepare'#10'commit'#10);
  Update('verify refs/heads/n1 ' + Head + #10'delete refs/heads/n2'#10);
  Update('start'#10'delete refs/heads/n1'#10'abort'#10);
  Update('delete refs/heads/n1 ' + Old + #10'delete refs/heads/n2'#10);
end;

[Test]
procedure ExpiresLogs;
begin
  var Pair := TPair.Create;
  MakeHistory(Pair);
  Pair.Script(
    'git reflog exists HEAD'#10 + 'git reflog exists refs/heads/none'#10 +
        'git reflog delete HEAD@{1}'#10 + 'git reflog delete --rewrite main@{0}'#10 +
        'git reflog delete nope@{0}'#10 + 'git reflog expire --expire=never --all'#10 +
        'git reflog expire --expire=now --verbose side'#10 + 'git reflog expire --all'
  );
end;

[Test]
procedure ExportsAndImports;
begin
  var Pair := TPair.Create;
  MakeHistory(Pair);
  Look(
    Pair,
    'fast-export HEAD'#10'fast-export --all'#10'fast-export light..main'#10 +
        'fast-export --no-data HEAD~1..HEAD'#10'fast-export --full-tree --show-original-ids main'#10 +
        'fast-export --mark-tags v1.10'#10'fast-export main -- top'
  );
  var Stream := Pair.Sandbox.Git('g', ['fast-export', '--all']).Output;
  var Other := TPair.Create;
  Other.Run(['fast-import', '--quiet'], Stream);
  Other.Compare;
  Look(Other, 'log --all --format=%H,%s'#10'fsck');
  Other.Run(
    ['fast-import', '--quiet'],
    'commit refs/heads/new'#10'committer C <c@c> 1700000000 +0100'#10'data <<X'#10'text'#10'X'#10 +
        'from refs/heads/main^0'#10'R a/x moved'#10'C top "q\"q"'#10'D lnk'#10 +
        'M 100755 inline a/run'#10'data 3'#10'abc'#10'reset refs/heads/side2'#10 +
        'from refs/heads/new'#10
  );
  Other.Compare;
  Other.Fsck;
end;

[Test]
procedure MergesTreesAndMakesObjects;
begin
  var Pair := TPair.Create;
  MakeHistory(Pair);
  Pair.Script(
    'git switch -q -c left light'#10 + 'write a/x left\n'#10 + 'git? commit -q -a -m left'
  );
  Look(
    Pair,
    'merge-tree left side'#10'merge-tree --name-only left side'#10'merge-tree -z left side'#10 +
        'merge-tree left main~1'#10'merge-tree --messages left main~1'#10 +
        'merge-tree --merge-base=light left side'#10'check-ref-format refs/heads/a..b'#10 +
        'check-ref-format --normalize //refs//heads/x'#10'check-ref-format --branch x'#10 +
        'var GIT_COMMITTER_IDENT'#10'column --mode=column'
  );
  Look(Pair, 'mktree', Pair.Sandbox.Git('g', ['ls-tree', 'HEAD']).Output);
  Look(
    Pair,
    'mktag',
    'object ' + Pair.Do_('rev-parse HEAD').Text + #10'type commit'#10'tag t'#10 +
        'tagger T <t@t> 1700000000 +0000'#10#10'text'#10
  );
  Look(Pair, 'mktag', 'object bad'#10);
  Look(
    Pair,
    'column --mode=column --width=30'#10'column --mode=row,dense --width=30 --padding=2',
    'one'#10'two'#10'three'#10'日本語'#10'five'#10'sixteen'#10'x'#10
  );
end;

end.
