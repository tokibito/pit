unit Pit.Index_test;

interface

implementation

uses
  Pit.Harness,
  Puy.Testing,
  System.IOUtils,
  System.SysUtils;

procedure SameText(const Expected, Actual, What: string);
begin
  if Expected <> Actual then
    raise EMismatch.Create(What + #10'--- git'#10 + Expected + #10'--- pit'#10 + Actual);
end;

// The contents of an extension of the index of one side, or nothing
function Extension(const Pair: TPair; const Side, Name: string): string;
begin
  Result := '';
  var Data := TFile.ReadAllBytes(Pair.Sandbox.PathOf(Side + '/.git/index'));
  for var I := 12 to High(Data) - 28 do
    if (Data[I] = Ord(Name[1])) and (Data[I + 1] = Ord(Name[2])) and
        (Data[I + 2] = Ord(Name[3])) and (Data[I + 3] = Ord(Name[4])) then
    begin
      var Size := Integer(Data[I + 5]) shl 16 or Integer(Data[I + 6]) shl 8 or Data[I + 7];
      for var J := I + 8 to I + 7 + Size do
        Result := Result + IntToHex(Data[J], 2);
      Exit;
    end;
end;

procedure SameExtension(const Pair: TPair; const Name: string);
begin
  SameText(Extension(Pair, 'g', Name), Extension(Pair, 'p', Name), Name);
end;

const
  Files = '''
    write top.txt one\n
    write a/x.txt one\n
    write a/y.txt two\n
    write a/b/c/deep.txt three\n
    write long-name/z.txt four\n
    write zz/q.txt five\n
    write 'zz/日本 語.txt' six\n
    git add .
    git commit -q -m first
    ''';

[Test]
procedure KeepsTheNamesOfTrees;
begin
  var Pair := TPair.Create;
  Pair.Script(Files);
  // All directories are known after a commit
  Assert(Extension(Pair, 'p', 'TREE').StartsWith('0037')); // the top with 7 entries
  SameExtension(Pair, 'TREE');
  Pair.Script(
    '''
    append a/b/c/deep.txt more\n
    git add a
    '''
  );
  Assert(Extension(Pair, 'p', 'TREE').StartsWith('002D31')); // -1
  Pair.Script(
    '''
    git diff --cached --name-status
    git status --short
    git write-tree
    '''
  );
  SameExtension(Pair, 'TREE');
  Pair.Script(
    '''
    git commit -q -m second
    git switch -q -c side HEAD^
    write new/file n\n
    git rm -q -r long-name
    git add .
    git commit -q -m third
    git merge -q -m merged main
    git write-tree
    git reset -q --hard HEAD^
    git write-tree
    git mv a b
    write b/x.txt other\n
    git add -N b/x.txt
    git add .
    write intent i\n
    git add -N intent
    git status --short
    git write-tree
    git commit -q -m fourth
    git status --short
    git read-tree HEAD^
    git write-tree
    git reset -q
    git rm -q -r -f b
    git write-tree
    git diff --cached --name-status
    '''
  );
end;

[Test]
procedure ReadsTheTreesOfGit;
begin
  var Pair := TPair.Create;
  Pair.Script(Files);
  // git takes over what pit wrote, and the other way round
  for var Round := 1 to 3 do
  begin
    Pair.Write('a/x.txt', 'round ' + Round.ToString);
    Pair.Write('zz/new' + Round.ToString, 'x');
    var Commands: TArray<string> := ['add .', 'commit -q -m x', 'status --short', 'write-tree'];
    for var Line in Commands do
    begin
      var Left := Pair.Sandbox.Pit('g', Line.Split([' ']));
      var Right := Pair.Sandbox.Git('p', Line.Split([' ']));
      SameText(Right.Output, Left.Output, Line);
    end;
    Pair.CompareReflogs := False;
    Pair.Compare;
    SameText('', Pair.Sandbox.Git('g', ['fsck']).Error, 'fsck');
  end;
end;

[Test]
procedure UsesOtherVersions;
begin
  for var Version := 2 to 4 do
  begin
    var Pair := TPair.Create;
    Pair.Script(Files);
    Pair.Do_('update-index --index-version ' + Version.ToString);
    Pair.Script(
      '''
      git update-index --show-index-version
      git ls-files -s
      append zz/q.txt more\n
      git add .
      git update-index --show-index-version
      git status --short
      git commit -q -m second
      '''
    );
    // Each reads what the other has written
    var Theirs := Pair.Sandbox.Pit('g', ['ls-files', '-s']).Output;
    SameText(Pair.Sandbox.Git('g', ['ls-files', '-s']).Output, Theirs, 'ls-files');
    Pair.Script(
      '''
      git? update-index --index-version 5
      git? update-index --index-version 1
      '''
    );
  end;
  var Pair := TPair.Create;
  Pair.Script(
    '''
    git config index.version 4
    write a/one 1
    write a/two 2
    git add .
    git update-index --show-index-version
    git config index.skipHash true
    write a/three 3
    git add .
    git commit -q -m x
    git status --short
    '''
  );
  var Data := TFile.ReadAllBytes(Pair.Sandbox.PathOf('p/.git/index'));
  for var I := Length(Data) - 20 to High(Data) do
    Assert(Data[I] = 0);
  Assert(Pair.Sandbox.Pit('g', ['status', '--short']).Code = 0);
end;

[Test]
procedure LeavesTheIndexWhenAsked;
begin
  var Pair := TPair.Create;
  Pair.Script(Files);
  // Only the time is different, so `status` would write the index
  Assert(Pair.Sandbox.Tool('touch', 'p', ['-t', '202001010000', 'top.txt']).Code = 0);
  var Name := Pair.Sandbox.PathOf('p/.git/index');
  var Before := TFile.ReadAllBytes(Name);
  var Commands: TArray<string> := ['status --short', 'diff', 'status --short'];
  for var I := 0 to High(Commands) do
  begin
    var Line := Commands[I];
    if I < 2 then
      Line := '--no-optional-locks ' + Line;
    Assert(Pair.Sandbox.Pit('p', Line.Split([' '])).Output = '');
    var IsSame := TEncoding.Latin1.GetString(TFile.ReadAllBytes(Name)) =
        TEncoding.Latin1.GetString(Before);
    Assert(IsSame = (I < 2));
  end;
end;

[Test]
procedure ReadsSplitIndexes;
begin
  var Pair := TPair.Create;
  Pair.Script(Files);
  var Git: TProc<string> :=
      procedure(Line: string)
      begin
        Assert(Pair.Sandbox.Git('g', Line.Split([' '])).Code = 0);
      end;
  var Same: TProc :=
      procedure
      begin
        // `status` of pit would write the index as a whole one when it refreshes it
        var Commands: TArray<string> := [
          'ls-files -s',
          '--no-optional-locks status --short',
          'diff --cached'
        ];
        for var Line in Commands do
          SameText(
            Pair.Sandbox.Git('g', Line.Split([' '])).Output,
            Pair.Sandbox.Pit('g', Line.Split([' '])).Output,
            Line
          );
      end;
  // The shared part is only replaced when enough has changed
  Git('config splitIndex.maxPercentChange 100');
  Git('update-index --split-index');
  Same();
  Pair.Sandbox.WriteFile('g/a/x.txt', 'changed');
  Pair.Sandbox.WriteFile('g/a/new.txt', 'new');
  Pair.Sandbox.WriteFile('g/0', 'new');
  Git('add .');
  Git('rm -q zz/q.txt top.txt');
  Assert(Extension(Pair, 'g', 'link') <> '');
  Same();
  // pit writes it as a whole one
  Pair.Sandbox.WriteFile('g/a/y.txt', 'changed');
  Assert(Pair.Sandbox.Pit('g', ['add', '.']).Code = 0);
  Assert(Extension(Pair, 'g', 'link') = '');
  Same();
end;

[Test]
procedure MarksEntries;
begin
  var Pair := TPair.Create;
  Pair.Script(Files);
  Pair.Script(
    '''
    git update-index --skip-worktree a/x.txt zz/q.txt
    git update-index --assume-unchanged a/y.txt zz/q.txt
    git update-index --show-index-version
    git ls-files -v
    git ls-files -t -s
    append a/x.txt more\n
    append a/y.txt more\n
    append top.txt more\n
    write untracked u
    git ls-files -t -c -m
    git ls-files -v -m
    git status --short
    git diff
    git diff --name-only HEAD
    git commit -q -a -m second
    git ls-files -v
    rm a/y.txt
    git ls-files -t -d
    git update-index --no-assume-unchanged a/y.txt zz/q.txt
    git ls-files -v
    git ls-files -t -c -d -m
    git update-index --no-skip-worktree a/x.txt zz/q.txt
    git ls-files -v
    git status --short
    git? update-index --skip-worktree missing.txt
    git? update-index --assume-unchanged missing.txt
    git update-index --assume-unchanged a/x.txt
    git? update-index --refresh
    git? update-index --really-refresh
    '''
  );
end;

[Test]
procedure RemembersResolvedConflicts;
begin
  var Pair := TPair.Create;
  Pair.Script(
    '''
    write f 1\n
    write g 1\n
    write d/h 1\n
    git add .
    git commit -q -m first
    git switch -q -c side
    write f 2\n
    write d/h 2\n
    git rm -q g
    git commit -q -a -m side
    git switch -q main
    write f 3\n
    write g 3\n
    write d/h 3\n
    git commit -q -a -m main
    git? merge side
    git ls-files --resolve-undo
    write f solved\n
    git add f
    git ls-files --resolve-undo
    git rm -q g
    git ls-files --resolve-undo
    git update-index --unresolve f
    git ls-files -s
    git ls-files --resolve-undo
    git add f
    git reset -q
    git ls-files --resolve-undo
    '''
  );
  SameExtension(Pair, 'REUC');
  Pair.Script(
    '''
    git reset -q --hard
    git ls-files --resolve-undo
    git? merge side
    git add .
    git ls-files --resolve-undo
    git commit -q -m merged
    git ls-files --resolve-undo
    git? rm -q f
    git ls-files --resolve-undo
    git update-index --clear-resolve-undo
    git ls-files --resolve-undo
    git reset -q --hard HEAD^
    '''
  );
end;

end.
