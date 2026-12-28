unit Pit.CommitMessage_test;

// Messages: templates, cleaning them up, trailers and the text in the editor.

interface

implementation

uses
  Pit.Harness,
  Puy.Testing,
  System.SysUtils;

[Test]
procedure EditsMessages;
begin
  // The editor keeps what it is shown
  TPair.Create.Script(
    '''
    git config core.editor true
    write ../tpl 'subject\n# comment\n'
    write a '1\n'
    git add a
    git commit
    git commit --cleanup=verbatim --allow-empty-message --edit -m x
    git log -1 --format=%B
    append a '2\n'
    git commit -a -v --cleanup=whitespace --template=../tpl
    git log -1 --format=%B
    git commit --amend --cleanup=scissors
    git log -1 --format=%B
    append a '3\n'
    git -c core.commentChar=; commit -a --cleanup=whitespace
    git log -1 --format=%B
    write new 'n\n'
    git commit --allow-empty --cleanup=whitespace --date='2001-02-03 04:05:06 +0100' --author='N <n@n>'
    git log -1 --format=%B
    git commit --allow-empty -t ../tpl
    git -c commit.template=../tpl commit --allow-empty
    git commit --allow-empty -t ../none
    '''
  );
end;

[Test]
procedure TakesMessagesFromOptions;
begin
  TPair.Create.Script(
    '''
    write a '1\n'
    git add a
    write ../msg '\n\n  first  \n\n\n#kept\nbody\n\n'
    git commit -F ../msg
    git log -1 --format=%B
    git commit --allow-empty -m one -m two --signoff
    git log -1 --format=%B
    git commit --allow-empty --amend --no-edit -s
    git log -1 --format=%B
    git commit --allow-empty -m x --trailer 'A: 1' --trailer 'B=2' -s
    git log -1 --format=%B
    git commit --allow-empty --cleanup=strip -m x -m '#gone'
    git log -1 --format=%B
    git commit --allow-empty --cleanup=other -m x
    git commit --allow-empty -m '   '
    git commit --allow-empty --allow-empty-message -m ''
    git commit --allow-empty --author='O <o@o>' -m o
    git commit --allow-empty --author=o@ -m o2
    git commit --allow-empty --author=nobody -m o2
    git commit --allow-empty -C HEAD~2
    git commit --allow-empty -C HEAD~2 --reset-author
    git log -1 --format='%an %ad'
    git commit --allow-empty --reset-author -m x
    git commit --allow-empty -C HEAD -m x
    git commit --allow-empty --fixup=HEAD~1
    git commit --allow-empty --squash=HEAD~1 -m more
    git log -3 --format=%B
    '''
  );
end;

[Test]
procedure CommitsPathsFromFiles;
begin
  TPair.Create.Script(
    '''
    write a '1\n'
    write 'b c' '1\n'
    write d '1\n'
    git add .
    git commit -m one
    append a '2\n'
    append 'b c' '2\n'
    append d '2\n'
    write ../list 'a\n"b c"\n'
    git commit --dry-run --short a
    git commit --dry-run
    git commit --pathspec-from-file=../list -m two
    git status -s
    append a '3\n'
    write ../list 'a\0d'
    git commit --pathspec-from-file=../list --pathspec-file-nul -m three
    git status -s
    git commit --pathspec-from-file=../list -m x a
    git commit --only -m x
    '''
  );
end;

[Test]
procedure ChangesTrailers;
begin
  var Pair := TPair.Create;
  Pair.CompareOutput := True;
  Pair.Script(
    '''
    git config trailer.sign.key 'Signed-off-by: '
    git config trailer.fix.key 'Fixes'
    git config trailer.see.cmd 'echo see-$1'
    git config trailer.see.ifexists replace
    '''
  );
  var Messages: TArray<string> := [
    '',
    'subject',
    'subject'#10,
    'subject'#10#10'body'#10,
    's'#10#10'X: 1'#10'Y: 2'#10'X: 3'#10,
    's'#10#10'text'#10'X: 1'#10,
    's'#10#10'a'#10'b'#10'c'#10'Signed-off-by: q'#10,
    's'#10#10'X: 1'#10'  more'#10'empty:'#10,
    's'#10#10'X: 1'#10'---'#10'patch'#10,
    's'#10#10'X: 1'#10'# comment'#10#10,
    'X: 1'#10
  ];
  var Options: TArray<string> := [
    '',
    '--trailer|X: 1',
    '--trailer|X: 3|--trailer|Z=9|--trailer|sig: me',
    '--where|start|--trailer|X: 9',
    '--where|after|--if-exists|add|--trailer|X: 9',
    '--if-exists|replace|--trailer|X: 9',
    '--if-exists|doNothing|--if-missing|doNothing|--trailer|X: 9|--trailer|Q: 1',
    '--trailer|see: 5|--trailer|fix: 7',
    '--parse',
    '--only-trailers|--trim-empty|--trailer|new:',
    '--unfold|--no-divider|--trailer|X: 9'
  ];
  for var Message in Messages do
    for var Line in Options do
    begin
      var Args: TArray<string> := ['interpret-trailers'];
      if Line <> '' then
        Args := Args + Line.Split(['|']);
      Pair.Run(Args, Message);
    end;
end;

[Test]
procedure StripsSpace;
begin
  var Pair := TPair.Create;
  Pair.CompareOutput := True;
  var Texts: TArray<string> := ['', #10#10, #10'a  '#10#10#10'# c'#10'b'#9'c'#10#9'd'#10#10, 'a'];
  for var Text in Texts do
  begin
    Pair.Run(['stripspace'], Text);
    Pair.Run(['stripspace', '-s'], Text);
    Pair.Run(['stripspace', '-c'], Text);
    Pair.Run(['-c', 'core.commentChar=a', 'stripspace', '--strip-comments'], Text);
  end;
end;

end.
