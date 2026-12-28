unit Pit.Attributes_test;

// Attributes, and the conversions between the work tree and the repository.

interface

implementation

uses
  Pit.Harness,
  Puy.Testing,
  System.SysUtils;

[Test]
procedure FindsAttributes;
begin
  TPair.Create.Script(
    '''
    write .gitattributes '# comment\n*.a x -y z=1 !w\n[attr]mac m1 -m2 m3=v\n*.b mac\n*.c -mac\n*.d mac=foo\n"q r" quoted\n"q\"s" q2\n  lead l1\ndir d1\ndir/ d2\ndir/** d3\n/top t1\nsub/x s1\n[attr]mac2 mac extra\n*.e mac2 -m1\n*.f -m1 mac2\n*.g binary\n*.h !binary binary=5\n*.a x=second\nd/**/k g\n[a-c].p r1\n\!esc e1\n'
    write sub/.gitattributes '*.a subset\nx s2\n*.a -x\nmac nested\n'
    write .git/info/attributes '*.a inf y=i\n'
    write ../home/attributes '*.a glob z=g w\n'
    git config core.attributesFile ../home/attributes
    git check-attr -a x.a sub/x.a x.b x.c x.d 'q r' 'q"s' lead dir dir/ dir/k top sub/top
    git check-attr -a sub/x sub/sub/x x.e x.f x.g x.h sub/mac d/k d/1/2/k b.p '!esc'
    git check-attr x y nope -- x.a sub/x.a
    git check-attr -z x -- x.a
    git check-attr x
    git check-attr 'a b' x.a
    git add .
    git commit -m one
    write .gitattributes '*.a changed\n'
    git check-attr -a x.a
    git check-attr --cached -a x.a
    git check-attr --source=HEAD -a x.a
    git --attr-source=HEAD check-attr -a x.a
    rm .gitattributes
    git check-attr -a x.a
    '''
  );
end;

const
  // How the line breaks of files can be described
  Rules =
      'write .gitattributes ''*.t text\n*.m -text\n*.a text=auto\n*.el eol=lf\n*.ec eol=crlf\n' +
      '*.tec text eol=crlf\n*.aec text=auto eol=crlf\n*.c crlf\n*.ci crlf=input\n*.mec -text eol=crlf\n' +
      '*.iec ident text eol=crlf\n*.b binary\n''' + #10;

[Test]
[TestCase('', '')]
[TestCase('true', '')]
[TestCase('input', '')]
[TestCase('false', 'crlf')]
procedure ConvertsLineBreaks(const AutoCrlf, Eol: string);
begin
  var Text := Rules;
  if AutoCrlf <> '' then
    Text := Text + 'git config core.autocrlf ' + AutoCrlf + #10;
  if Eol <> '' then
    Text := Text + 'git config core.eol ' + Eol + #10;
  var Endings: TArray<string> := ['n', 't', 'm', 'a', 'el', 'ec', 'aec', 'ci', 'iec'];
  var Contents: TArray<string> := [
    'lf a\nb\n',
    'crlf a\r\nb\r\n',
    'mix a\r\nb\n',
    'bin a\0\r\nb\n'
  ];
  for var Item in Contents do
    for var Ending in Endings do
      Text := Text + 'write ' + Item.Split([' '])[0] + '.' + Ending + ' ''' +
          Item.Substring(Item.IndexOf(' ') + 1) + '''' + #10;
  Text := Text + 'git add .'#10'git ls-files --eol'#10'git status -s'#10'git commit -m one'#10;
  for var Item in Contents do
    for var Ending in Endings do
      Text := Text + 'rm ' + Item.Split([' '])[0] + '.' + Ending + #10;
  Text := Text + 'git checkout -- .'#10'git ls-files --eol'#10'git status -s'#10;
  for var Ending in Endings do
    Text := Text + 'append lf.' + Ending + ' ''c\n'''#10'append crlf.' + Ending + ' ''c\r\n'''#10;
  Text := Text +
      '''
        git diff
        git diff --stat
        git add .
        git ls-files --eol
        git commit -m two
        git reset --hard HEAD~1
        write .gitattributes '* text\n'
        git add --renormalize .
        git status -s
        ''';
  TPair.Create.Script(Text);
end;

[Test]
procedure RefusesUnsafeLineBreaks;
begin
  TPair.Create.Script(
    '''
    git config core.autocrlf input
    git config core.safecrlf true
    write a 'x\r\n'
    git add a
    write a 'x\n'
    git add a
    git config core.autocrlf true
    write a 'y\n'
    git add a
    '''
  );
end;

[Test]
procedure ConvertsEncodingsAndIdents;
begin
  var Pair := TPair.Create;
  Pair.Write(
    '.gitattributes',
    '*.u16 working-tree-encoding=UTF-16'#10'*.le working-tree-encoding=UTF-16LE'#10 +
        '*.sj working-tree-encoding=SHIFT-JIS'#10'*.euc working-tree-encoding=EUC-JP'#10 +
        '*.l1 working-tree-encoding=latin1'#10'*.i ident'#10'*.bad working-tree-encoding=none'#10
  );
  // `日本` and `é`
  Pair.WriteBytes('a.u16', [$FF, $FE, $E5, $65, $2C, $67, $E9, 0, 10, 0]);
  Pair.WriteBytes('a.le', [$E5, $65, $2C, $67, 10, 0]);
  Pair.WriteBytes('a.sj', [$93, $FA, $96, $7B, $B1, 10]);
  Pair.WriteBytes('a.euc', [$C6, $FC, $CB, $DC, 10]);
  Pair.WriteBytes('a.l1', [$E9, 10]);
  Pair.Write('a.i', '$Id$ $Id: old $ $Id: a b $'#10);
  Pair.Script(
    '''
    git add .
    git show :a.u16
    git show :a.le
    git show :a.sj
    git show :a.euc
    git show :a.l1
    git show :a.i
    git commit -m one
    git cat-file --filters HEAD:a.sj
    git cat-file --filters HEAD:a.i
    git cat-file --filters --path=x.i HEAD:a.l1
    git hash-object a.sj
    git hash-object --path=x a.sj
    git hash-object --no-filters a.sj
    rm a.u16
    rm a.le
    rm a.sj
    rm a.euc
    rm a.l1
    rm a.i
    git checkout -- .
    git status -s
    write a.bad 'x\n'
    git add a.bad
    write a.u16 'no mark\n'
    git add a.u16
    '''
  );
end;

[Test]
procedure RunsFilters;
begin
  TPair.Create.Script(
    '''
    git config filter.rot.clean 'tr a-m n-z'
    git config filter.rot.smudge 'tr n-z a-m'
    git config filter.name.clean 'echo %f; cat'
    git config filter.bad.clean false
    git config filter.must.clean false
    git config filter.must.required true
    write .gitattributes '*.r filter=rot\n*.n filter=name\n*.b filter=bad\n*.m filter=must\n*.x filter=unknown\n'
    write 'd d/it''s a.r' 'abc\n'
    write a.r 'abc\n'
    write a.n 'x\n'
    write a.x 'x\n'
    git add .
    git show :a.r
    git show :a.n
    # Not in the index: git would run it again in `status` when the times are of the same second
    git hash-object --path=x.b a.x
    git hash-object --path=x.m a.x
    git commit -m one
    write a.r 'abcd\n'
    git diff
    git diff --stat
    git checkout -- a.r
    git status -s
    write a.m 'x\n'
    git add a.m
    rm a.r
    git checkout -b other
    git commit -am gone
    git checkout main
    git merge other
    '''
  );
end;

// A filter that runs for many files. git-lfs is one; without it there is nothing to try
[Test]
procedure RunsGitLfs;
begin
  var Pair := TPair.Create;
  var Box := Pair.Sandbox;
  if Box.Git('g', ['lfs', 'version']).Code <> 0 then
    Exit;
  Box.Git('g', ['lfs', 'install', '--local']);
  Box.Git('p', ['lfs', 'install', '--local']);
  Pair.Script(
    '''
    write .gitattributes '*.bin filter=lfs diff=lfs merge=lfs -text\n'
    write a.bin 'some contents\n'
    write 'd d/b.bin' 'other contents\n'
    git add .
    git show :a.bin
    git commit -m one
    git status -s
    rm a.bin
    rm 'd d/b.bin'
    git checkout -- .
    append a.bin 'more\n'
    git diff
    git commit -am two
    git checkout -b old HEAD~1
    git status -s
    '''
  );
  Assert(Box.ReadFile('p/a.bin') = 'some contents'#10);
end;

end.
