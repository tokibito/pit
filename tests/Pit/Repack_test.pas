unit Pit.Repack_test;

interface

implementation

uses
  Pit.Harness,
  Puy.Testing,
  System.Generics.Collections,
  System.IOUtils,
  System.SysUtils;

function Succeeds(const Outcome: TRunResult): string;
begin
  if Outcome.Code <> 0 then
    raise EMismatch.Create(Outcome.Output + Outcome.Error);
  Result := Outcome.Output;
end;

function SortedLines(const Text: string): string;
begin
  var Lines := Text.Split([#10]);
  TArray.Sort<string>(Lines);
  Result := string.Join(#10, Lines);
end;

// What there is: the loose objects, the packs with their sizes in objects, and other files
function Inventory(const Box: TSandbox; const Side: string): string;
begin
  var Lines: TArray<string> := [];
  var Folder := Box.PathOf(Side + '/.git/objects/pack');
  for var Path in TDirectory.GetFiles(Folder) do
  begin
    var Name := TPath.GetFileName(Path);
    if Name.EndsWith('.idx') then
    begin
      var Count := 0;
      for var Line in Succeeds(Box.Git(Side, ['verify-pack', '-v', Path])).Split([#10]) do
        if Line.Contains(' commit ') or Line.Contains(' tree ') or Line.Contains(' blob ') or
            Line.Contains(' tag ') then
          Inc(Count);
      var Kind := 'pack';
      if FileExists(Path.Replace('.idx', '.mtimes')) then
        Kind := 'cruft';
      if FileExists(Path.Replace('.idx', '.keep')) then
        Kind := Kind + ' kept';
      Assert(FileExists(Path.Replace('.idx', '.rev')));
      Lines := Lines + [Kind + ' ' + Count.ToString];
    end
    else if not Name.StartsWith('pack-') then
      Lines := Lines + [Name];
  end;
  TArray.Sort<string>(Lines);
  Result := string.Join(#10, Lines) + #10 +
      Succeeds(Box.Git(Side, ['count-objects', '-v'])).Split([#10])[0] + #10 +
      Succeeds(
        Box.Git(
          Side,
          ['cat-file', '--batch-all-objects', '--batch-check=%(objectname) %(objecttype)']
        )
      );
end;

procedure SameInventory(const Pair: TPair; const After: string);
begin
  var Left := Inventory(Pair.Sandbox, 'g');
  var Right := Inventory(Pair.Sandbox, 'p');
  if Left <> Right then
    raise EMismatch.Create('after ' + After + #10'--- git'#10 + Left + #10'--- pit'#10 + Right);
  var Check := Pair.Sandbox.Git('p', ['fsck', '--full', '--strict']);
  if Check.Code <> 0 then
    raise EMismatch.Create('after ' + After + #10 + Check.Output + Check.Error);
end;

procedure Commit(const Pair: TPair; const Name: string; Count: Integer = 1);
begin
  for var I := 1 to Count do
  begin
    var Text := '';
    for var Line := 1 to 60 do
      Text := Text + Name + ' line ' + (Line * (1 + Ord((Line mod 17 = 3)) * I)).ToString + #10;
    Pair.Write(Name, Text);
    Pair.Ok('add .');
    Pair.Ok('commit -q -m ' + Name);
  end;
end;

// An unreachable commit with its tree and file
procedure Orphan(const Pair: TPair; const Name: string);
begin
  Commit(Pair, Name);
  Pair.Ok('reset -q --hard HEAD^');
  Pair.Ok('update-ref -d ORIG_HEAD');
  for var Side in ['g', 'p'] do
    Succeeds(Pair.Sandbox.Git(Side, ['reflog', 'expire', '--expire=now', '--all']));
  Pair.CompareReflogs := False;
end;

procedure RunBoth(const Pair: TPair; const Line: string);
begin
  Pair.CompareOutput := True;
  Pair.Do_(Line);
  SameInventory(Pair, Line);
end;

[Test]
procedure Repacks;
begin
  var Pair := TPair.Create;
  RunBoth(Pair, 'repack');
  Commit(Pair, 'a', 3);
  RunBoth(Pair, 'repack');
  RunBoth(Pair, 'repack -d');
  Commit(Pair, 'b', 2);
  RunBoth(Pair, 'repack -d');
  RunBoth(Pair, 'repack -d');
  Commit(Pair, 'c');
  RunBoth(Pair, 'repack -a');
  RunBoth(Pair, 'repack -a -d');
  Orphan(Pair, 'gone');
  RunBoth(Pair, 'repack -a -d');
  RunBoth(Pair, 'repack -a -d -f --window=5 --depth=3');
  RunBoth(Pair, 'repack -a -d -F -q');
  RunBoth(Pair, 'repack -a -d -k');
  // The orphan gets into a pack, and out of it
  RunBoth(Pair, 'repack -a -d');
  Orphan(Pair, 'gone2');
  RunBoth(Pair, 'repack -a -d -k');
  RunBoth(Pair, 'repack -A -d');
  RunBoth(Pair, 'prune');
  Pair.Do_('repack -a --cruft -k');
  Pair.Do_('repack -a -d --geometric=2');
  Pair.Do_('repack -A -k');
end;

[Test]
procedure KeepsPacksWithAKeepFile;
begin
  var Pair := TPair.Create;
  Commit(Pair, 'a', 3);
  RunBoth(Pair, 'repack -a -d');
  for var Side in ['g', 'p'] do
    for var Path in TDirectory.GetFiles(Pair.Sandbox.PathOf(Side + '/.git/objects/pack')) do
      if Path.EndsWith('.pack') then
        TFile.WriteAllText(Path.Replace('.pack', '.keep'), 'x');
  Commit(Pair, 'b', 2);
  RunBoth(Pair, 'repack -a -d');
  Commit(Pair, 'c', 2);
  RunBoth(Pair, 'gc');
  RunBoth(Pair, 'repack -a -d --pack-kept-objects');
end;

[Test]
procedure MakesCruftPacks;
begin
  var Pair := TPair.Create;
  Commit(Pair, 'a', 3);
  Orphan(Pair, 'gone');
  RunBoth(Pair, 'repack -d --cruft');
  Orphan(Pair, 'gone2');
  RunBoth(Pair, 'gc');
  RunBoth(Pair, 'gc');
  RunBoth(Pair, 'gc --no-cruft');
  RunBoth(Pair, 'gc --cruft');
  RunBoth(Pair, 'repack -a -d');
  RunBoth(Pair, 'gc --prune=2.days.ago');
  // Everything is new, so that this drops it all
  RunBoth(Pair, 'gc --prune=now');
  Orphan(Pair, 'gone3');
  RunBoth(Pair, 'gc');
  RunBoth(Pair, 'repack -d --cruft --cruft-expiration=now');
  Pair.Do_('gc --prune=nonsense');
  Orphan(Pair, 'gone4');
  RunBoth(Pair, 'gc --no-prune');
  RunBoth(Pair, 'prune --expire=1.day.ago');
end;

[Test]
procedure RemovesWhatIsOld;
begin
  var Pair := TPair.Create;
  Commit(Pair, 'a', 2);
  Orphan(Pair, 'gone');
  // One file of an old object is new: what it refers to stays with it
  var Age: TProc<string> :=
      procedure(Side: string)
      begin
        for var Path in TDirectory.GetFiles(
          Pair.Sandbox.PathOf(Side + '/.git/objects'),
          TSearchOption.soAllDirectories
        ) do
          Pair.Sandbox.Tool('touch', '', ['-d', '2001-01-01', Path]);
      end;
  Age('g');
  Age('p');
  Orphan(Pair, 'gone2');
  // git lists them in the order in which the file system has the files
  Assert(
    SortedLines(Pair.Sandbox.Git('g', ['prune', '-n', '--expire=1.week.ago']).Output) =
        SortedLines(Pair.Sandbox.Pit('p', ['prune', '-n', '--expire=1.week.ago']).Output)
  );
  RunBoth(Pair, 'gc');
  RunBoth(Pair, 'count-objects');
end;

[Test]
procedure KeepsAProgression;
begin
  var Pair := TPair.Create;
  Commit(Pair, 'a', 12);
  RunBoth(Pair, 'repack --geometric=2 -d');
  Commit(Pair, 'b');
  RunBoth(Pair, 'repack --geometric=2 -d');
  Commit(Pair, 'c');
  RunBoth(Pair, 'repack --geometric=2 -d');
  RunBoth(Pair, 'repack --geometric=2 -d');
  Commit(Pair, 'd', 2);
  RunBoth(Pair, 'repack -d -q');
  Commit(Pair, 'e', 3);
  RunBoth(Pair, 'repack -d -q');
  RunBoth(Pair, 'repack --geometric=3 -d');
  Commit(Pair, 'f', 1);
  RunBoth(Pair, 'repack --geometric=2 -d --write-midx');
  Pair.Script(
    '''
    git log --oneline
    git status
    git rev-list --objects --all
    '''
  );
end;

[Test]
procedure MakesTheSameMultiPackIndex;
begin
  // One repository, in which git and pit write the file by turns
  var Box := TSandbox.Create;
  Succeeds(Box.Git('', ['init', '-q', 'r']));
  for var I := 1 to 4 do
  begin
    for var J := 1 to I do
      Box.WriteFile('r/f' + J.ToString, 'version ' + I.ToString);
    Succeeds(Box.Git('r', ['add', '.']));
    Succeeds(Box.Git('r', ['commit', '-q', '-m', 'c' + I.ToString]));
    Succeeds(Box.Git('r', ['repack', '-d', '-q']));
    // The newest pack wins, by the second
    if I in [2, 3] then
      Sleep(1100);
    if I = 3 then
      // Objects that are in two packs
      Succeeds(Box.Git('r', ['repack', '-a', '-q']));
    Sleep(20);
  end;
  var Read: TFunc<string> :=
      function: string
      begin
        Result := '';
        for var B in TFile.ReadAllBytes(Box.PathOf('r/.git/objects/pack/multi-pack-index')) do
          Result := Result + IntToHex(B, 2);
      end;
  Succeeds(Box.Git('r', ['multi-pack-index', 'write']));
  var Expected := Read();
  Succeeds(Box.Pit('r', ['multi-pack-index', 'write']));
  Assert(Read() = Expected);
  Succeeds(Box.Git('r', ['multi-pack-index', 'verify']));
  Succeeds(Box.Pit('r', ['multi-pack-index', 'verify']));
  var Log := Succeeds(Box.Git('r', ['log', '-p']));
  Assert(Succeeds(Box.Pit('r', ['log', '-p'])) = Log);
  // Objects are found through it alone, and without it
  Assert(Succeeds(Box.Pit('r', ['-c', 'core.multiPackIndex=false', 'log', '-p'])) = Log);
  Succeeds(Box.Pit('r', ['multi-pack-index', 'repack', '--batch-size=0']));
  Succeeds(Box.Git('r', ['multi-pack-index', 'verify']));
  Succeeds(Box.Pit('r', ['multi-pack-index', 'expire']));
  Succeeds(Box.Git('r', ['multi-pack-index', 'verify']));
  Assert(Succeeds(Box.Git('r', ['count-objects', '-v'])).Contains(#10'packs: 1'#10));
  Succeeds(Box.Git('r', ['fsck', '--strict']));
  Assert(Succeeds(Box.Pit('r', ['log', '-p'])) = Log);
  // A pack that is not in it yet
  Box.WriteFile('r/f1', 'new');
  Succeeds(Box.Pit('r', ['commit', '-q', '-a', '-m', 'new']));
  Succeeds(Box.Pit('r', ['repack', '-d', '-q']));
  Assert(Succeeds(Box.Pit('r', ['log', '-p'])) = Succeeds(Box.Git('r', ['log', '-p'])));
  // A damaged one is not used
  Box.WriteFile('r/.git/objects/pack/multi-pack-index', 'nonsense');
  Assert(
    Succeeds(Box.Pit('r', ['log', '--oneline'])) = Succeeds(Box.Git('r', ['log', '--oneline']))
  );
  Assert(Box.Pit('r', ['multi-pack-index', 'verify']).Code <> 0);
end;

[Test]
procedure ReadsLargeEntries;
begin
  // Larger than the pieces in which packs are read, and at the border of two
  var Box := TSandbox.Create;
  Succeeds(Box.Git('', ['init', '-q', 'r']));
  var Seed: Int64 := 1;
  for var I := 1 to 12 do
  begin
    var Data: TBytes;
    SetLength(Data, 9000 * I + I * I * I * 100);
    for var J := 0 to High(Data) do
    begin
      Seed := (Seed * 1103515245 + 12345) and $7FFFFFFF;
      Data[J] := Seed shr 16 and 255;
    end;
    Box.WriteBytes('r/f' + I.ToString, Data);
  end;
  Succeeds(Box.Pit('r', ['add', '.']));
  Succeeds(Box.Pit('r', ['commit', '-q', '-m', 'x']));
  Succeeds(Box.Pit('r', ['gc', '-q']));
  Succeeds(Box.Git('r', ['fsck', '--strict']));
  Succeeds(Box.Pit('r', ['fsck', '--strict']));
  for var I := 1 to 12 do
    TFile.Delete(Box.PathOf('r/f' + I.ToString));
  Succeeds(Box.Pit('r', ['reset', '-q', '--hard']));
  Assert(Succeeds(Box.Git('r', ['status', '--short'])) = '');
end;

end.
