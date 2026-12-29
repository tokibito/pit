unit Pit.Reftable_test;

// The format is checked against a table that git 2.56 has written, and what pit writes against
// the rules of the documentation (TReftable.Verify). The git of the tests can be too old to read
// one: run them with PIT_TEST_REFS=reftable and a newer git in PATH to compare the two.

interface

implementation

uses
  Pit.Base,
  Pit.Harness,
  Pit.Oid,
  Pit.Refs,
  Pit.Reftable,
  Puy.Random,
  Puy.Testing,
  System.Generics.Collections,
  System.IOUtils,
  System.SysUtils;

const
  // HEAD and refs/heads/alias stand for refs/heads/main, refs/tags/v1 is annotated, and there are
  // five log entries at 1700000000 -0730
  TableOfGit =
      '524546540100100000000000000000010000000000000007720000ac002348454144000f72656673' +
      '2f68656164732f6d61696e008003726566732f68656164732f616c696173030f726566732f686561' +
      '64732f6d61696e0b216d61696e047d09f97e24b4c011c012d51d1a36313d54fca2b0053a74616773' +
      '2f7631027cb6b3080070fb04e424aa6505164c201f11dfa0d1ba04293dc4dc9c2430dccc4b186332' +
      '4588249c00001c00003300026700019f78da63c8f470757461f80f01bf2eee62d1b43d72678e8ac1' +
      '9d33de12c946ae1d2a736a397fd6a96c39207840e8aaac9499a16dc89f451b1843984b1c525b579e' +
      '7bc8f0578d27393f3737b3c44aa1a43c9f8b87f32f031680cd601443c42086286864e665966426e6' +
      '685a29e4e7a57231347816a5a615eb67a426a614eb27e6642616c31cfb9b2c7b18b9b833731333f3' +
      'a8e865712a7b998185816109031300c1d09562524546540100100000000000000000010000000000' +
      '00000700000000000000000000000000000000000000000000000000000000000000ac0000000000' +
      '000000a9cdef77';
  One = 'd1ba04293dc4dc9c2430dccc4b1863324588249c';
  Two = '7d09f97e24b4c011c012d51d1a36313d54fca2b0';

function BytesOfHex(const Hex: string): TBytes;
begin
  SetLength(Result, Length(Hex) div 2);
  for var I := 0 to High(Result) do
    Result[I] := HexDigit(Hex[2 * I + 1]) * 16 + HexDigit(Hex[2 * I + 2]);
end;

function OpenTable(const Box: TSandbox; const Bytes: TBytes): TReftable;
begin
  Box.WriteBytes('table', Bytes);
  Result := TReftable.Create(Box.PathOf('table'));
end;

[Test]
procedure ReadsATableOfGit;
begin
  var Table := OpenTable(TSandbox.Create, BytesOfHex(TableOfGit));
  Table.Verify;
  Assert(Table.MinIndex = 1);
  Assert(Table.MaxIndex = 7);
  var Item: TTableRef;
  Assert(Table.TryFind('HEAD', Item));
  Assert(Item.Value.Target = 'refs/heads/main');
  Assert(Table.TryFind('refs/heads/main', Item));
  Assert(Item.Value.Id.ToHex = Two);
  Assert(Item.UpdateIndex = 5);
  Assert(Table.TryFind('refs/tags/v1', Item));
  Assert(Item.Peeled.ToHex = One);
  Assert(not Table.TryFind('refs/heads', Item));
  Assert(not Table.TryFind('refs/heads/main2', Item));
  Assert(not Table.TryFind('zzz', Item));
  Assert(Length(Table.Refs) = 4);
  Assert(Length(Table.Refs('refs/heads/')) = 2);
  Assert(Length(Table.Logs) = 5);
  var Log := Table.Log('HEAD');
  Assert(Length(Log) = 2);
  Assert(Log[0].Entry.NewId.ToHex = Two);
  Assert(Log[0].Entry.OldId.ToHex = One);
  Assert(Log[0].Entry.Who = 'T <t@e> 1700000000 -0730');
  Assert(Log[1].Entry.Message = 'commit (initial): one');
  Assert(Length(Table.Log('refs/heads/mai')) = 0);
end;

function SomeId(Number: Integer): TOid;
begin
  Result := TOid.Zero;
  Result.A := UInt64(Number) * 2654435761;
  Result.B := UInt64(Number + 1);
end;

// Tables of every size: without any index up to several levels of them
[Test]
[TestCase(0, 0, 4096)]
[TestCase(1, 0, 4096)]
[TestCase(0, 3, 4096)]
[TestCase(16, 1, 256)]
[TestCase(17, 40, 256)]
[TestCase(300, 200, 512)]
[TestCase(3000, 700, 300)]
[TestCase(5000, 10, 4096)]
procedure ReadsWhatItWrites(RefCount, LogCount, BlockSize: Integer);
begin
  var Refs: TArray<TTableRef> := [];
  for var I := 0 to RefCount - 1 do
  begin
    var Item := Default(TTableRef);
    Item.Name := 'refs/heads/' + PadNumber(I div 100, 3) + '/b-' + PadNumber(I, 6);
    if I mod 7 = 6 then
      Item.Name := Item.Name + '-日本語';
    Item.UpdateIndex := 5 + I mod 3;
    case I mod 5 of
      0: Item.Value.Target := 'refs/heads/other';
      1: Item.IsDeleted := True;
      // Many references to one object
      2: Item.Value.Id := SomeId(1);
    else
      Item.Value.Id := SomeId(I);
      if I mod 5 = 4 then
        Item.Peeled := SomeId(I + 100000);
    end;
    Refs := Refs + [Item];
  end;
  var Logs: TArray<TTableLog> := [];
  for var I := 0 to LogCount - 1 do
  begin
    var Item := Default(TTableLog);
    Item.Name := 'refs/heads/l' + PadNumber(I div 10, 4);
    Item.UpdateIndex := 5 + 9 - I mod 10;
    Item.IsDeleted := I mod 6 = 5;
    if not Item.IsDeleted then
    begin
      Item.Entry.OldId := SomeId(I);
      Item.Entry.NewId := SomeId(I + 1);
      Item.Entry.Who := 'Name ' + I.ToString + ' <a@b> ' + (1700000000 + I).ToString + ' +0930';
      if I mod 4 > 0 then
        Item.Entry.Message := 'commit: ' + StringOfChar('x', I mod 90);
    end;
    Logs := Logs + [Item];
  end;
  var Options := TTableOptions.Default;
  Options.BlockSize := BlockSize;
  var Table := OpenTable(TSandbox.Create, BuildTable(5, 20, Refs, Logs, Options));
  Table.Verify;
  var AllRefs := Table.Refs;
  Assert(Length(AllRefs) = RefCount);
  for var I := 0 to RefCount - 1 do
  begin
    var Found: TTableRef;
    Assert(Table.TryFind(Refs[I].Name, Found), Refs[I].Name);
    for var Other in [Found, AllRefs[I]] do
    begin
      Assert(Other.Name = Refs[I].Name);
      Assert(Other.UpdateIndex = Refs[I].UpdateIndex);
      Assert(Other.IsDeleted = Refs[I].IsDeleted);
      Assert(Other.Value.Id = Refs[I].Value.Id);
      Assert(Other.Value.Target = Refs[I].Value.Target);
      Assert(Other.Peeled = Refs[I].Peeled);
    end;
    Assert(not Table.TryFind(Refs[I].Name + '!', Found));
  end;
  var AllLogs := Table.Logs;
  Assert(Length(AllLogs) = LogCount);
  for var I := 0 to LogCount - 1 do
  begin
    Assert(CompareLogs(AllLogs[I], Logs[I]) = 0);
    Assert(AllLogs[I].IsDeleted = Logs[I].IsDeleted);
    Assert(AllLogs[I].Entry.NewId = Logs[I].Entry.NewId);
    Assert(AllLogs[I].Entry.Who = Logs[I].Entry.Who);
    Assert(AllLogs[I].Entry.Message = Logs[I].Entry.Message);
    if I mod 10 = 0 then
      Assert(
        Length(Table.Log(Logs[I].Name)) =
            LogCount - I - Ord(LogCount - I > 10) * (LogCount - I - 10)
      );
  end;
end;

[Test]
procedure MakesRoomForLongNames;
begin
  var Item := Default(TTableRef);
  Item.Name := 'refs/heads/' + StringOfChar('n', 9000);
  Item.Value.Id := SomeId(1);
  Item.UpdateIndex := 1;
  var Table := OpenTable(TSandbox.Create, BuildTable(1, 1, [Item], [], TTableOptions.Default));
  Table.Verify;
  Assert(Table.TryFind(Item.Name, Item));
end;

// One changed byte is an error or makes no difference, but never another kind of failure
[Test]
procedure SurvivesDamage;
begin
  var Box := TSandbox.Create;
  var Found := 0;
  var Whole := BytesOfHex(TableOfGit);
  for var I := 0 to High(Whole) do
  begin
    var Bytes := Copy(Whole, 0, Length(Whole));
    Bytes[I] := Bytes[I] xor 255;
    try
      OpenTable(Box, Bytes).Verify;
    except
      on EPit do
        Inc(Found);
    end;
  end;
  // An object name can become another one
  Assert(Found > Length(Whole) div 2);
  for var Size in [0, 10, 68, 200, 339, 406] do
    try
      OpenTable(Box, Copy(Whole, 0, Size)).Verify;
      Assert(False);
    except
      on EPit do;
    end;
end;

// Whether all tests run with this format
function IsSha256: Boolean;
begin
  Result := GetEnvironmentVariable('PIT_TEST_FORMAT') = 'sha256';
end;

// The same commands in a repository of each format. Only their output can be compared
procedure RunInBoth(const Text: string);
begin
  var Box := TSandbox.Create;
  Box.Git('', ['init', '-q', 'g']);
  Assert(Box.Pit('', ['init', '-q', '--ref-format=reftable', 'p']).Code = 0);
  for var Item in Text.Split([#10]) do
  begin
    var Line := Item.Trim;
    if Line = '' then
      Continue;
    Box.Tick;
    var Left := Box.Git('g', Line.Split([' ']));
    var Right := Box.Pit('p', Line.Split([' ']));
    Assert(Left.Code = Right.Code, Line + #10 + Left.Error + #10 + Right.Error);
    var Output := Left.Output.Replace(Box.PathOf('g'), Box.PathOf('p'));
    Assert(Output = Right.Output, Line + #10 + Output + #10 + Right.Output);
    var Check := Box.Pit('p', ['refs', 'verify']);
    Assert(Check.Code = 0, Line + #10 + Check.Error);
  end;
  Assert(FileExists(Box.PathOf('p/.git/reftable/tables.list')));
  Assert(not DirectoryExists(Box.PathOf('p/.git/logs')));
end;

const
  Work = '''
    commit -q --allow-empty -m one
    commit -q --allow-empty -m two
    branch b1
    branch b2 HEAD~1
    tag v1
    tag -a -m message v2 HEAD~1
    for-each-ref
    show-ref -d
    branch -m b1 b3
    reflog show b3
    branch b3/x
    branch b2/x
    branch -d b2
    branch b2/x
    branch -D b2/x
    checkout -q -b side HEAD~1
    commit -q --allow-empty -m three
    reflog
    log --oneline --all
    symbolic-ref refs/heads/alias refs/heads/main
    symbolic-ref refs/heads/alias
    rev-parse alias
    update-ref -m reason refs/heads/alias side
    reflog main
    update-ref refs/heads/new side 0000000000000000000000000000000000000000
    update-ref refs/heads/new main 1111111111111111111111111111111111111111
    update-ref -d refs/heads/new
    reflog exists refs/heads/new
    reflog exists HEAD
    reflog delete HEAD@{1}
    reflog
    reflog expire --expire=now main
    reflog exists refs/heads/main
    reflog main
    pack-refs --all
    for-each-ref
    reflog
    checkout -q main
    merge -q side
    reset -q --hard HEAD@{1}
    rev-parse ORIG_HEAD HEAD
    cherry-pick side
    status
    cherry-pick --abort
    status
    gc -q
    for-each-ref
    fsck
    worktree add -q wt
    worktree list --porcelain
    branch
    worktree remove wt
    for-each-ref
    ''';

[Test]
procedure ActsAsTheFiles;
begin
  var Text := Work;
  if IsSha256 then
    Text := Text.Replace(StringOfChar('0', 40), StringOfChar('0', 64));
  RunInBoth(Text);
end;

[Test]
procedure WorksWithLongObjectNames;
begin
  var Box := TSandbox.Create;
  Box.UseSha256;
  Assert(Box.Pit('', ['init', '-q', '--ref-format=reftable', 'p']).Code = 0);
  Assert(Box.Pit('p', ['commit', '-q', '--allow-empty', '-m', 'one']).Code = 0);
  Assert(Box.Pit('p', ['tag', '-a', '-m', 't', 'v1']).Code = 0);
  Assert(Box.Pit('p', ['branch', 'b']).Code = 0);
  Assert(Box.Pit('p', ['refs', 'verify']).Code = 0);
  Assert(Length(Box.Pit('p', ['rev-parse', 'b']).Text) = 64);
  // The version and the name of the hash
  var Name := Box.ReadFile('p/.git/reftable/tables.list').Split([#10])[0];
  var Bytes := TFile.ReadAllBytes(Box.PathOf('p/.git/reftable/' + Name));
  Assert(Bytes[4] = 2);
  Assert(TextOf(Bytes, 24, 4) = 's256');
end;

[Test]
procedure MovesFromOneFormatToTheOther;
begin
  var Box := TSandbox.Create;
  Box.Git('', ['init', '-q', 'r']);
  for var I := 1 to 3 do
  begin
    Box.Tick;
    Box.Git('r', ['commit', '-q', '--allow-empty', '-m', 'c' + I.ToString]);
    Box.Git('r', ['branch', 'b' + I.ToString]);
  end;
  Box.Git('r', ['tag', '-a', '-m', 't', 'v1']);
  Box.Git('r', ['pack-refs', '--all']);
  Box.Git('r', ['checkout', '-q', '-b', 'loose']);
  Box.Git('r', ['symbolic-ref', 'refs/heads/alias', 'refs/heads/main']);
  var References := Box.Git('r', ['for-each-ref']).Output;
  var Log := Box.Git('r', ['reflog', '--format=%H %gd %gs %gn %ge']).Output;
  var MainLog := Box.Git('r', ['reflog', 'main']).Output;
  Assert(Box.Pit('r', ['refs', 'migrate', '--ref-format=files']).Code <> 0);
  Assert(Box.Pit('r', ['refs', 'migrate', '--ref-format=reftable']).Code = 0);
  Assert(not FileExists(Box.PathOf('r/.git/packed-refs')));
  // A program that does not know the format must not go on
  Assert(Box.ReadFile('r/.git/HEAD') = 'ref: refs/heads/.invalid'#10);
  Assert(Box.Pit('r', ['config', 'extensions.refstorage']).Text = 'reftable');
  Assert(Box.Pit('r', ['for-each-ref']).Output = References);
  Assert(Box.Pit('r', ['reflog', 'main']).Output = MainLog);
  Assert(Box.Pit('r', ['refs', 'migrate', '--ref-format=files']).Code = 0);
  Assert(not DirectoryExists(Box.PathOf('r/.git/reftable')));
  Assert(Box.Git('r', ['for-each-ref']).Output = References);
  Assert(Box.Git('r', ['reflog', '--format=%H %gd %gs %gn %ge']).Output = Log);
  Assert(Box.Git('r', ['reflog', 'main']).Output = MainLog);
  Assert(Box.Git('r', ['symbolic-ref', 'refs/heads/alias']).Text = 'refs/heads/main');
  Assert(
    Box.Git('r', ['config', 'core.repositoryformatversion']).Text = IfThen(IsSha256, '1', '0')
  );
  Assert(Box.Git('r', ['fsck']).Code = 0);
end;

[Test]
procedure LosesNoneOfManyChanges;
const
  Count = 24;
begin
  var Box := TSandbox.Create;
  Box.Pit('', ['init', '-q', '--ref-format=reftable', 'r']);
  Box.Pit('r', ['commit', '-q', '--allow-empty', '-m', 'one']);
  var Lists: TArray<TArray<string>> := [];
  for var I := 1 to Count do
    Lists := Lists + [['branch', 'b' + I.ToString]];
  var Wanted := 1;
  for var Outcome in Box.PitTogether('r', Lists) do
    if Outcome.Code = 0 then
      Inc(Wanted)
    else
      Assert(Outcome.Error.Contains('cannot lock references'), Outcome.Error);
  Assert(Wanted > 1);
  Assert(Length(Box.Pit('r', ['for-each-ref']).Text.Split([#10])) = Wanted);
  Assert(Box.Pit('r', ['refs', 'verify']).Code = 0);
  // Few tables, and none that nobody uses
  var Names := Box.ReadFile('r/.git/reftable/tables.list').Trim.Split([#10]);
  Assert(Length(Names) < 6);
  Assert(
    Length(TDirectory.GetFiles(Box.PathOf('r/.git/reftable'), '*')) = Length(Names) + 1
  );
end;

[Test]
procedure ChoosesTheFormat;
begin
  var Box := TSandbox.Create;
  Box.SetVariable('GIT_DEFAULT_REF_FORMAT', 'reftable');
  Assert(Box.Pit('', ['init', '-q', 'a']).Code = 0);
  Assert(Box.Pit('a', ['rev-parse', '--show-ref-format']).Text = 'reftable');
  Assert(Box.Pit('', ['init', '-q', '--ref-format=files', 'b']).Code = 0);
  Assert(Box.Pit('b', ['rev-parse', '--show-ref-format']).Text = 'files');
  // The one that is there stays
  Assert(Box.Pit('', ['init', '-q', 'b']).Code = 0);
  Assert(Box.Pit('b', ['rev-parse', '--show-ref-format']).Text = 'files');
  Assert(Box.Pit('', ['init', '-q', '--ref-format=reftable', 'b']).Code <> 0);
  Assert(Box.Pit('', ['init', '-q', '--ref-format=other', 'c']).Code <> 0);
  Box.Pit('a', ['commit', '-q', '--allow-empty', '-m', 'one']);
  Assert(Box.Pit('', ['clone', '-q', 'a', 'd']).Code = 0);
  Assert(Box.Pit('d', ['rev-parse', '--show-ref-format']).Text = 'reftable');
  Assert(Box.Pit('d', ['reflog']).Text.Contains('clone: from '));
  Assert(Box.Pit('', ['clone', '-q', '--ref-format=files', 'a', 'e']).Code = 0);
  Assert(Box.Git('e', ['log', '--format=%s']).Text = 'one');
end;

[Test]
procedure ExchangesWithOtherFormats;
begin
  var Box := TSandbox.Create;
  Box.SetVariable('GIT_DEFAULT_REF_FORMAT', 'reftable');
  var Run: TFunc<string, string, string> :=
      function(Directory, Line: string): string
      begin
        var Outcome := Box.Pit(Directory, Line.Split([' ']));
        Assert(Outcome.Code = 0, Line + ': ' + Outcome.Error);
        Result := Outcome.Output;
      end;
  Run('', 'init -q r');
  for var I := 1 to 3 do
    Run('r', 'commit -q --allow-empty -m c' + I.ToString);
  Run('r', 'tag v1');
  Run('', 'clone -q --ref-format=files r f');
  Run('', 'clone -q r t');
  Assert(Run('f', 'rev-parse --show-ref-format').Trim = 'files');
  Assert(Run('t', 'rev-parse --show-ref-format').Trim = 'reftable');
  Assert(Run('f', 'for-each-ref') = Run('t', 'for-each-ref'));
  Run('f', 'commit -q --allow-empty -m c4');
  Run('f', 'push -q origin HEAD:refs/heads/a HEAD~1:refs/heads/b');
  Run('f', 'push -q --atomic origin :refs/heads/b HEAD:refs/heads/c');
  Run('t', 'fetch -q --prune');
  Assert(
    Run('t', 'for-each-ref refs/remotes/origin/a refs/remotes/origin/c') =
        Run('f', 'for-each-ref refs/remotes/origin/a refs/remotes/origin/c')
  );
  Assert(Box.Pit('t', ['rev-parse', '--verify', '-q', 'origin/b']).Code <> 0);
  Assert(Run('r', 'reflog show a').Trim.EndsWith(': push'));
  Run('t', 'pull -q origin a');
  Assert(Run('t', 'log -1 --format=%s').Trim = 'c4');
  for var Name in ['r', 't'] do
    Run(Name, 'refs verify');
end;

end.
