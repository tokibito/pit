unit Pit.Pack_test;

interface

implementation

uses
  Pit.Base,
  Pit.Harness,
  Pit.Pack,
  Pit.PackWriter,
  Puy.Random,
  Puy.Testing,
  System.SysUtils;

function RandomBytes(const Random: TRandom; Count, Kinds: Integer): TBytes;
begin
  SetLength(Result, Count);
  for var I := 0 to Count - 1 do
    Result[I] := Random.Next(Kinds);
end;

[TestCase(1)]
[TestCase(2)]
[TestCase(3)]
procedure DeltasGiveTheTarget(Seed: Integer);
begin
  var Random := TRandom.Create(Seed);
  for var I := 1 to 150 do
  begin
    var Kinds := 2 + Random.Next(250);
    var Base := RandomBytes(Random, Random.Next(3000), Kinds);
    var Target: TBytes := [];
    // Pieces of the base with new bytes between them
    for var J := 1 to Random.Next(6) do
    begin
      var Start := Random.Next(Length(Base) + 1);
      Target := Target + Copy(Base, Start, Random.Next(1000)) +
          RandomBytes(Random, Random.Next(40), Kinds);
    end;
    var Delta := MakeDelta(Base, Target, MaxInt);
    Assert(Length(Delta) > 0);
    Assert(SameBytes(ApplyDelta(Base, Delta), Target));
  end;
end;

[Test]
procedure CopiesLargeRuns;
begin
  // More than one copy operation can hold, and offsets of more than two bytes
  var Base := RandomBytes(TRandom.Create(1), 300000, 256);
  var Target := Copy(Base, 200000, 90000) + Copy(Base, 0, 200000);
  var Delta := MakeDelta(Base, Target, MaxInt);
  Assert(Length(Delta) < 100);
  Assert(SameBytes(ApplyDelta(Base, Delta), Target));
end;

[Test]
procedure RejectsDamagedDeltas;
begin
  AssertRaises<EPit>(
    procedure
    begin
      ApplyDelta([1, 2, 3], [3, 3, $80 or 16 or 1, 200, 3])
    end
  );
  AssertRaises<EPit>(
    procedure
    begin
      ApplyDelta([1, 2, 3], [2, 3, 1, 1])
    end
  );
  AssertRaises<EPit>(
    procedure
    begin
      ApplyDelta([1, 2, 3], [3, 1, 0])
    end
  );
end;

[Test]
procedure ComputesCrc32;
begin
  Assert(Crc32(BytesOf('123456789'), 0, 9) = $CBF43926);
  // Both ways, for small and for large data
  var Large := RandomBytes(TRandom.Create(1), 1000, 256);
  var Expected := Crc32(Large, 0, 1000);
  Large[999] := Large[999] xor 1;
  Assert(Crc32(Large, 0, 1000) <> Expected);
  Assert(Crc32(BytesOf(StringOfChar('a', 1000)), 0, 1000) = $9A38DA03);
end;

// A repository with some history, made by git
function MakeHistory(const Box: TSandbox; const Name: string): Integer;
begin
  Box.Git('', ['init', '-q', Name]);
  var Text := '';
  for var I := 1 to 200 do
    Text := Text + 'line ' + I.ToString + #10;
  Result := 12;
  for var I := 1 to Result do
  begin
    Text := Text.Replace('line ' + (I * 7).ToString + #10, 'changed ' + I.ToString + #10);
    Box.WriteFile(Name + '/large.txt', Text);
    Box.WriteFile(Name + '/dir/' + (I mod 5).ToString, I.ToString + #10);
    Box.Tick;
    Box.Git(Name, ['add', '.']);
    Box.Git(Name, ['commit', '-q', '-m', 'commit ' + I.ToString]);
  end;
  Box.Git(Name, ['tag', '-m', 'annotated', 'v1', 'HEAD~3']);
end;

function Succeeds(const Result_: TRunResult): string;
begin
  if Result_.Code <> 0 then
    raise EMismatch.Create(Result_.Output + Result_.Error);
  Result := Result_.Output;
end;

[Test]
procedure ReadsPacksOfGit;
begin
  var Box := TSandbox.Create;
  MakeHistory(Box, 'r');
  var Before := Succeeds(Box.Git('r', ['log', '-p', '--minimal']));
  Succeeds(Box.Git('r', ['gc', '-q', '--aggressive']));
  Assert(Succeeds(Box.Pit('r', ['count-objects', '-v'])).Contains('count: 0'));
  Assert(Succeeds(Box.Pit('r', ['log', '-p'])) = Before);
  Assert(
    Succeeds(Box.Pit('r', ['cat-file', 'tag', 'v1'])) =
        Succeeds(Box.Git('r', ['cat-file', 'tag', 'v1']))
  );
  Assert(Succeeds(Box.Pit('r', ['for-each-ref'])) = Succeeds(Box.Git('r', ['for-each-ref'])));
  Succeeds(Box.Pit('r', ['fsck', '--strict']));
  Assert(
    Succeeds(Box.Pit('r', ['cat-file', '--batch-check', '--batch-all-objects'])) =
        Succeeds(Box.Git('r', ['cat-file', '--batch-check', '--batch-all-objects']))
  );
  // Names can be short
  var Short := Box.Git('r', ['rev-parse', '--short=5', 'HEAD~2^{tree}']).Text;
  Assert(Box.Pit('r', ['rev-parse', Short]).Text = Box.Git('r', ['rev-parse', Short]).Text);
end;

[Test]
procedure WritesPacksForGit;
begin
  var Box := TSandbox.Create;
  MakeHistory(Box, 'r');
  var Objects := Succeeds(Box.Git('r', ['cat-file', '--batch-check', '--batch-all-objects']));
  Succeeds(Box.Pit('r', ['gc', '-q']));
  Assert(Succeeds(Box.Git('r', ['cat-file', '--batch-check', '--batch-all-objects'])) = Objects);
  Succeeds(Box.Git('r', ['fsck', '--strict', '--full']));
  var Count := Succeeds(Box.Git('r', ['count-objects', '-v']));
  Assert(Count.StartsWith('count: 0'#10));
  Assert(Count.Contains('packs: 1'#10));
  var Files := Box.Tool('sh', 'r', ['-c', 'ls .git/objects/pack/*.idx']).Text;
  var Listing := Succeeds(Box.Git('r', ['verify-pack', '-v', Files]));
  // The versions of large.txt are deltas
  Assert(Listing.Contains('chain length = 1'));
  Assert(Succeeds(Box.Pit('r', ['verify-pack', '-v', Files])).Contains('chain length = 1'));
  Assert(FileExists(Box.PathOf('r/.git/packed-refs')));
  Assert(not FileExists(Box.PathOf('r/.git/refs/heads/main')));

  // More commits, then once more with what is there
  for var I := 1 to 3 do
  begin
    Box.WriteFile('r/new', I.ToString);
    Box.Tick;
    Succeeds(Box.Pit('r', ['add', 'new']));
    Succeeds(Box.Pit('r', ['commit', '-q', '-m', 'more']));
  end;
  Succeeds(Box.Pit('r', ['repack', '-a', '-d', '-q']));
  Succeeds(Box.Git('r', ['fsck', '--strict', '--full']));
  Assert(Box.Git('r', ['rev-list', '--count', 'HEAD']).Text = '15');
  Succeeds(Box.Git('r', ['gc', '-q']));
  Succeeds(Box.Pit('r', ['fsck', '--strict']));
end;

[Test]
procedure MakesTheSameIndexAsGit;
begin
  var Box := TSandbox.Create;
  MakeHistory(Box, 'r');
  Succeeds(Box.Git('r', ['gc', '-q']));
  Box.Tool(
    'sh',
    'r',
    [
      '-c',
      'cp .git/objects/pack/*.pack ../x.pack; cp .git/objects/pack/*.idx ../git.idx; chmod u+w ../x.pack'
    ]
  );
  Succeeds(Box.Pit('', ['index-pack', 'x.pack']));
  Assert(Box.Tool('cmp', '', ['x.idx', 'git.idx']).Code = 0);
  // A damaged pack
  Box.Tool('sh', '', ['-c', 'printf x | dd of=x.pack bs=1 seek=200 conv=notrunc 2>/dev/null']);
  Assert(Box.Pit('', ['index-pack', 'x.pack']).Code <> 0);
end;

[Test]
procedure CompletesThinPacks;
begin
  var Box := TSandbox.Create;
  MakeHistory(Box, 'r');
  Succeeds(Box.Git('', ['clone', '-q', '--bare', 'r', 'old']));
  Box.Git('old', ['update-ref', 'refs/heads/main', 'HEAD~4']);
  Box.Git('old', ['tag', '-d', 'v1']);
  Box.Git('old', ['reflog', 'expire', '--expire=now', '--all']);
  Box.Git('old', ['repack', '-a', '-d', '-q']);
  Box.Git('old', ['prune']);
  Box.Tool(
    'sh',
    'r',
    [
      '-c',
      '(git rev-parse HEAD; echo --not; git rev-parse HEAD~4) | git pack-objects --revs --thin --stdout -q > ../thin.pack'
    ]
  );
  Box.Tool(
    'sh',
    '',
    ['-c', PitProgram + ' -C old index-pack --stdin --fix-thin < thin.pack > out.txt']
  );
  Assert(Box.ReadFile('out.txt').StartsWith('pack'#9));
  Box.Git('old', ['update-ref', 'refs/heads/main', Box.Git('r', ['rev-parse', 'HEAD']).Text]);
  Succeeds(Box.Git('old', ['fsck', '--strict', '--full']));
  Assert(Box.Git('old', ['rev-list', '--count', 'main']).Text = '12');
end;

[Test]
procedure FindsDamage;
begin
  var Box := TSandbox.Create;
  MakeHistory(Box, 'r');
  Assert(Box.Pit('r', ['fsck']).Code = 0);
  // Dangling and unreachable objects
  Box.Git('r', ['reset', '-q', '--hard', 'HEAD~2']);
  Box.Git('r', ['reflog', 'expire', '--expire=now', '--all']);
  Box.Tool('rm', 'r', ['.git/ORIG_HEAD']);
  var Dangling := Box.Pit('r', ['fsck']);
  Assert(Dangling.Code = 0);
  Assert(Dangling.Output = Box.Git('r', ['fsck']).Output);
  Assert(Succeeds(Box.Pit('r', ['prune', '-n'])) = Succeeds(Box.Git('r', ['prune', '-n'])));
  Succeeds(Box.Pit('r', ['prune']));
  Assert(Box.Git('r', ['fsck']).Output = '');
  // A missing blob
  var Id := Box.Git('r', ['rev-parse', 'HEAD:large.txt']).Text;
  Box.Tool('rm', 'r', ['-f', '.git/objects/' + Copy(Id, 1, 2) + '/' + Copy(Id, 3, 38)]);
  var Missing := Box.Pit('r', ['fsck']);
  Assert(Missing.Code = 2);
  Assert(Missing.Output.Contains(Id));
  Assert(Box.Git('r', ['fsck']).Code = Missing.Code);
end;

[Test]
procedure FindsBadObjects;
begin
  var Box := TSandbox.Create;
  Box.Git('', ['init', '-q', 'r']);
  Box.WriteFile('empty', '');
  var Tree := Box.Git('r', ['hash-object', '-t', 'tree', '-w', '../empty']).Text;
  var Bad: TArray<string> := [
    'tree %s'#10'author A <a@b> 1 +0000'#10'committer A <a@b> x +0000'#10#10'm',
    'tree %s'#10'author A 1 +0000'#10'committer A <a@b> 1 +0000'#10#10'm',
    'tree %s'#10'committer A <a@b> 1 +0000'#10#10'm',
    'tree %s'#10'author A <a@b> 1 0000'#10'committer A <a@b> 1 +0000'#10#10'm'
  ];
  for var Text in Bad do
  begin
    var Id := Box.Git(
      'r',
      ['hash-object', '-t', 'commit', '-w', '--stdin', '--literally'],
      Format(Text, [Tree])
    ).Text;
    Assert(Box.Git('r', ['fsck']).Code <> 0);
    var Outcome := Box.Pit('r', ['fsck']);
    Assert(Outcome.Code <> 0);
    Assert(Outcome.Error.Contains('error in commit ' + Id));
    Box.Tool('rm', 'r', ['-f', '.git/objects/' + Copy(Id, 1, 2) + '/' + Copy(Id, 3, 38)]);
  end;
  Assert(Box.Pit('r', ['fsck']).Code = 0);
end;

end.
