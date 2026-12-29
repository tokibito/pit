unit Pit.Archive_test;

interface

implementation

uses
  Pit.Harness,
  Pit.Platform,
  Puy.Testing,
  System.SysUtils;

[Test]
procedure MakesArchives;
begin
  var Long := StringOfChar('x', 120);
  var Pair := TPair.Create;
  // git has no paths that long on Windows
  if not IsWindows then
    Pair.Write(Long + '/' + Long + '/f', 'x'#10);
  Pair.Write(StringOfChar('y', 60) + '/' + StringOfChar('z', 90), 'x'#10);
  if not IsWindows then
    Pair.Link(Long, 'link');
  Pair.Script(
    '''
    write .gitattributes 'd/ign export-ignore\nd/e export-ignore\nsub/v export-subst\n*.txt text eol=crlf\n'
    write a 'a\n'
    write c.txt 'c\n'
    write d/ign 'i\n'
    write d/e/f 'f\n'
    write empty ''
    write exe 'x\n'
    write bin 'a\0b'
    chmod 755 exe
    write sub/v 'x $Format:%H|%an|%s$ $Format:%h$ $Format\n'
    write sub/日本 'n\n'
    git add .
    git commit -m first
    git tag v1
    git tag -a -m t v2
    git archive HEAD
    git archive --prefix=p/q/ v2
    git archive v1 d sub
    git archive v1 '*.txt' ':!a'
    git archive v1 nothing
    git archive --mtime='2001-01-01 00:00:00 +0000' v1^{tree}
    git archive --add-virtual-file=x/y:text --prefix=r/ --add-file=a v1 a
    git archive --mtime='2001-01-01 00:00:00 +0000' HEAD:sub
    git -c tar.umask=077 archive HEAD
    git archive --format=zip -0 HEAD
    git archive -l
    git archive --format=other HEAD
    git -C sub archive HEAD
    write .gitattributes 'a export-ignore\n'
    git archive --worktree-attributes HEAD
    git archive HEAD
    '''
  );
  // Compressed bytes depend on the library, their contents do not
  Pair.CompareOutput := False;
  Pair.Ok('archive -o ../out.tar.gz HEAD');
  Pair.Sandbox.Tool('gzip', '', ['-dkf', 'out.tar.gz']);
  Assert(Pair.Sandbox.Git('g', ['archive', 'HEAD']).Output = Pair.Sandbox.ReadFile('out.tar'));
end;

end.
