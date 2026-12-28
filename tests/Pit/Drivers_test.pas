unit Pit.Drivers_test;

// What the attributes `diff` and `merge` do.

interface

implementation

uses
  Pit.Harness,
  Puy.Testing,
  System.SysUtils;

[Test]
procedure ShowsWithDrivers;
begin
  TPair.Create.Script(
    '''
    git config diff.up.textconv 'tr a-z A-Z <'
    git config diff.ex.command 'echo external'
    git config diff.bi.binary true
    git config diff.fn.xfuncname '^k(.*)$'
    git config diff.fb.funcname '^k\(.\).*$'
    write .gitattributes '*.up diff=up\n*.ex diff=ex\n*.bi diff=bi\n*.no -diff\n*.tx diff\n*.fn diff=fn\n*.fb diff=fb\n'
    write a.up 'kxyz\n\n\n\n\nabc\nq\n'
    write a.ex 'kxyz\n\n\n\n\nabc\nq\n'
    write a.bi 'kxyz\n\n\n\n\nabc\nq\n'
    write a.no 'kxyz\n\n\n\n\nabc\nq\n'
    write a.fn 'kxyz\n\n\n\n\nabc\nq\n'
    write a.fb 'kxyz\n\n\n\n\nabc\nq\n'
    write a.tx 'a\0b\n'
    git add .
    git commit -m one
    write a.up 'kxyz\n\n\n\n\nabd\nq\n'
    write a.bi 'kxyz\n\n\n\n\nabd\nq\n'
    write a.no 'kxyz\n\n\n\n\nabd\nq\n'
    write a.fn 'kxyz\n\n\n\n\nabd\nq\n'
    write a.fb 'kxyz\n\n\n\n\nabd\nq\n'
    write a.tx 'a\0c\n'
    git diff
    git diff --stat
    git diff --numstat
    git diff --no-textconv
    git commit -am two
    git show
    git show --no-textconv
    git log -p
    git cat-file --textconv HEAD:a.up
    write a.ex 'other\n'
    git diff --no-ext-diff
    git commit -am three
    git show
    '''
  );
end;

type
  // A language and a line that does or does not start something
  THeading = record
    Language: string;
    Line: string;
  end;

[Test]
procedure FindsHeadingsOfLanguages;
const
  Lines =
      '''
      ada|procedure Foo is
      ada|package R is new S (T);
      ada|with Ada.Text_IO;
      bash|foo() {
      bash|function bar {
      bash|if true; then
      bibtex|@article{knuth84,
      cpp|void Foo::bar() {
      cpp|label:
      cpp|  int x;
      csharp|  private static int Bar(int x)
      csharp|  if (x) {
      css|a:hover {
      css|  color: red;
      dts|  cpu@0 {
      dts|  status;
      elixir|defmodule A.B do
      fortran|integer function f(x)
      fortran|module procedure x
      fountain|INT. HOUSE - DAY
      golang|func (t *T) Foo(x int) error {
      golang|type C int
      html|<h2 class="x">T</h2>
      html|<p>
      java|  public static void main(String[] a) {
      java|  return foo(x);
      kotlin|  private fun foo(x: Int): Int {
      kotlin|val x = 1
      markdown|## Two
      markdown|#nospace
      matlab|function y = f(x)
      matlab|% comment
      objc|- (void)foo:(int)x {
      objc|  foo(x);
      pascal|procedure Foo;
      pascal|  TBar = class(TObject)
      pascal|type
      perl|sub foo {
      perl|my $x;
      php|  public function bar($x)
      php|if ($a) {
      python|async def baz():
      python|if x:
      ruby|class A < B
      ruby|end
      rust|pub fn foo(x: i32) -> i32 {
      rust|use std::io;
      scheme|(define (foo x)
      scheme|(let ((x 1))
      tex|\subsection*{Bar}
      tex|\begin{x}
      ''';
begin
  var Pair := TPair.Create;
  var Attributes := '';
  var Names: TArray<string> := [];
  var Contents: TArray<string> := [];
  for var Item in Lines.Split([#10]) do
  begin
    if Item.Trim = '' then
      Continue;
    var Bar := Item.IndexOf('|');
    var Language := Item.Substring(0, Bar);
    var Name := Language + '-' + Length(Names).ToString;
    Attributes := Attributes + Name + ' diff=' + Language + #10;
    Names := Names + [Name];
    Contents := Contents + [Item.Substring(Bar + 1) + #10#10#10#10#10'a'#10'b'#10];
  end;
  Pair.Write('.gitattributes', Attributes);
  for var I := 0 to High(Names) do
    Pair.Write(Names[I], Contents[I]);
  Pair.Ok('add .');
  Pair.Ok('commit -q -m one');
  for var I := 0 to High(Names) do
    Pair.Write(Names[I], Contents[I].Replace(#10'b'#10, #10'B'#10));
  Pair.CompareOutput := True;
  Pair.Ok('diff -U1');
end;

[Test]
[TestCase('merge side')]
[TestCase('-c merge.default=union merge side')]
[TestCase('merge -X ours side')]
[TestCase('cherry-pick side')]
procedure MergesWithDrivers(const Command: string);
const
  Names: array[0..7] of string = ('a.un', 'a.bi', 'a.ms', 'a.no', 'a.my', 'a.bad', 'a.sz', 'a.tx');
begin
  var Files: TFunc<string, string> :=
      function(Line: string): string
      begin
        Result := '';
        for var Name in Names do
          Result := Result + 'write ' + Name + ' ''1\n' + Line + '\n3\n4\n'''#10;
      end;
  TPair.Create.Script(
    '''
    git config merge.my.driver 'cat %O %B >> %A; echo %L %P >> %A'
    git config merge.bad.driver 'echo bad > %A; exit 1'
    write .gitattributes '*.un merge=union\n*.bi merge=binary\n*.ms merge\n*.no -merge\n*.my merge=my conflict-marker-size=12\n*.bad merge=bad\n*.sz conflict-marker-size=10\n'
    ''' + #10 + Files('2') +
        'git add .'#10'git commit -m base'#10'git checkout -b side'#10 + Files('2s') +
        'git commit -am side'#10'git checkout main'#10 + Files('2m') + 'git commit -am main'#10 +
        'git ' + Command + #10'git ls-files -s'#10'git diff'#10'git status'
  );
end;

end.
