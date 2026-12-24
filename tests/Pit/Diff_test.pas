unit Pit.Diff_test;

interface

implementation

uses
  Pit.Harness,
  Puy.Testing,
  System.SysUtils;

[Test]
procedure ShowsDifferences;
begin
  TPair.Create.Script(
    '''
    write a 'one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\n'
    write 'with space' 'x\n'
    write 'q"uote' 'x\n'
    write empty ''
    write bin 'a\0b'
    write noeol 'one\ntwo'
    git add .
    git commit -m one
    write a 'zero\none\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nTEN\n'
    write 'with space' 'y\n'
    write 'q"uote' 'y\n'
    write empty 'full\n'
    write bin 'a\0c'
    write noeol 'one\ntwo\n'
    write new 'new\n'
    git diff
    git diff --stat
    git diff --numstat
    git diff --shortstat
    git diff --name-only
    git diff --name-status
    git diff -U0
    git diff -U1 a
    git diff --raw
    git diff --exit-code
    git diff --quiet -- missing
    git add .
    git diff
    git diff --cached
    git diff --cached --stat
    git diff HEAD
    git commit -m two
    git diff HEAD~1 HEAD
    git diff HEAD~1..HEAD --stat
    git diff HEAD~1
    git diff HEAD HEAD~1 -- a noeol
    git diff HEAD~1:a HEAD:a
    write noeol 'one\nthree'
    git diff
    rm a
    git diff
    git diff --stat --summary
    git diff nothing
    '''.Replace('git diff HEAD~1:a HEAD:a', '')
  );
end;

[Test]
procedure FindsRenames;
begin
  TPair.Create.Script(
    '''
    write a 'one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\n'
    write b 'red\ngreen\nblue\nyellow\n'
    write deep/er/c 'x\ny\nz\n'
    git add .
    git commit -m one
    rm a
    write aa 'one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nTEN\n'
    rm b
    write bb 'red\ngreen\nblue\nyellow\n'
    rm deep/er/c
    write deep/est/c 'x\ny\nz\n'
    git add -A
    git status
    git diff --cached
    git diff --cached --stat
    git diff --cached --name-status
    git diff --cached --no-renames --stat
    git diff --cached -M95% --name-status
    git commit -m moved
    git show --stat --summary
    git log --stat --oneline
    '''
  );
end;

[Test]
procedure ScalesStatistics;
begin
  var Pair := TPair.Create;
  var Long := '';
  for var I := 1 to 300 do
    Long := Long + 'line ' + I.ToString + #10;
  Pair.Write('long', Long);
  Pair.Write(
    'a/rather/long/path/that/does/not/quite/fit/in/the/line/of/the/statistics/file.txt',
    'x'#10
  );
  Pair.Write('small', 'x'#10);
  Pair.Script(
    '''
    git add .
    git commit -m one
    git show --stat
    append small 'y\n'
    append long 'more\n'
    git diff --stat
    write long 'nothing\n'
    git commit -am two
    git show --stat
    git diff HEAD~1 HEAD --stat
    '''
  );
end;

[Test]
procedure ShowsTheFunction;
begin
  TPair.Create.Script(
    '''
    write f.c 'int main()\n{\n  a;\n  b;\n  c;\n  d;\n  e;\n  f;\n}\n\nvoid other(void)\n{\n  a;\n  b;\n  c;\n  d;\n  e;\n}\n'
    git add .
    git commit -m one
    write f.c 'int main()\n{\n  a;\n  b;\n  c;\n  d;\n  E;\n  f;\n}\n\nvoid other(void)\n{\n  a;\n  b;\n  c;\n  d;\n  E;\n}\n'
    git diff
    write f.c 'int main()\n{\n  a;\n  b;\n  c;\n  d;\n  e;\n  f;\n}\n\nvoid added(void)\n{\n  a;\n  b;\n}\n\nvoid other(void)\n{\n  a;\n  b;\n  c;\n  d;\n  e;\n}\n'
    git diff
    '''
  );
end;

end.
