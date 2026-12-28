unit Pit.Concurrent_test;

// Several processes that change the same repository. One that cannot do its work may fail, but
// nothing that has succeeded may be lost.

interface

implementation

uses
  Pit.Harness,
  System.IOUtils,
  System.SysUtils;

const
  Count = 24;

function NewRepository: TSandbox;
begin
  Result := TSandbox.Create;
  Result.Git('', ['init', '-q', 'r']);
  Result.WriteFile('r/a', '1');
  Result.Git('r', ['add', 'a']);
  Result.Git('r', ['commit', '-q', '-m', 'one']);
end;

function LinesOf(const Outcome: TRunResult): TArray<string>;
begin
  Result := Outcome.Text.Split([#10]);
end;

function Has(const Lines: TArray<string>; const Line: string): Boolean;
begin
  Result := False;
  for var Item in Lines do
    Result := Result or (Item = Line);
end;

// Fails also when no process has succeeded, or for another reason than the other ones
function Succeeded(const Outcome: TRunResult): Boolean;
begin
  Result := Outcome.Code = 0;
  if not Result then
    Assert(
      Outcome.Error.Contains('.lock'': File exists.') or Outcome.Error.Contains('cannot lock ref'),
      Outcome.Error
    );
end;

procedure CheckNoLocks(const Box: TSandbox);
begin
  var Left := TDirectory.GetFiles(
    Box.PathOf('r/.git'),
    '*.lock',
    TSearchOption.soAllDirectories
  );
  Assert(Length(Left) = 0, string.Join(' ', Left));
end;

[Test]
procedure KeepsEveryAdd;
begin
  var Box := NewRepository;
  var Lists: TArray<TArray<string>> := [];
  for var I := 1 to Count do
  begin
    Box.WriteFile('r/f' + I.ToString, I.ToString);
    Lists := Lists + [['add', 'f' + I.ToString]];
  end;
  var Outcomes := Box.PitTogether('r', Lists);
  var Known := LinesOf(Box.Git('r', ['ls-files']));
  var Done := 0;
  for var I := 0 to High(Outcomes) do
    if Succeeded(Outcomes[I]) then
    begin
      Inc(Done);
      Assert(Has(Known, Lists[I][1]), Lists[I][1] + ' was lost');
    end;
  Assert(Done > 0);
  CheckNoLocks(Box);
end;

[Test]
procedure KeepsEveryCommit;
begin
  var Box := NewRepository;
  var Lists: TArray<TArray<string>> := [];
  for var I := 1 to Count do
    Lists := Lists + [['commit', '-q', '--allow-empty', '-m', 'm' + I.ToString]];
  var Outcomes := Box.PitTogether('r', Lists);
  var Subjects := LinesOf(Box.Git('r', ['log', '--format=%s']));
  var Done := 0;
  for var I := 0 to High(Outcomes) do
    if Succeeded(Outcomes[I]) then
    begin
      Inc(Done);
      Assert(Has(Subjects, Lists[I][4]), Lists[I][4] + ' was lost');
    end;
  Assert(Done > 0);
  Assert(Length(Subjects) = Done + 1);
  // The log of HEAD has them in the same order
  Assert(Length(LinesOf(Box.Git('r', ['reflog']))) = Done + 1);
  CheckNoLocks(Box);
end;

[Test]
procedure KeepsReferencesWhilePacking;
begin
  var Box := NewRepository;
  var Lists: TArray<TArray<string>> := [];
  for var I := 1 to Count do
    Box.Git('r', ['tag', 'old' + I.ToString]);
  Box.Git('r', ['pack-refs', '--all']);
  for var I := 1 to Count do
  begin
    Lists := Lists + [['tag', '-d', 'old' + I.ToString], ['tag', 'new' + I.ToString]];
    if I mod 6 = 0 then
      Lists := Lists + [['pack-refs', '--all']];
  end;
  var Outcomes := Box.PitTogether('r', Lists);
  var Tags := LinesOf(Box.Git('r', ['tag']));
  for var I := 0 to High(Outcomes) do
    if Succeeded(Outcomes[I]) then
      if Lists[I][1] = '-d' then
        Assert(not Has(Tags, Lists[I][2]), Lists[I][2] + ' came back')
      else if Lists[I][0] = 'tag' then
        Assert(Has(Tags, Lists[I][1]), Lists[I][1] + ' was lost');
  Assert('' = Box.Git('r', ['fsck']).Output);
  CheckNoLocks(Box);
end;

[Test]
procedure KeepsEverySetting;
begin
  var Box := NewRepository;
  var Lists: TArray<TArray<string>> := [];
  for var I := 1 to Count do
    Lists := Lists + [['config', 'test.key' + I.ToString, I.ToString]];
  var Outcomes := Box.PitTogether('r', Lists);
  for var I := 0 to High(Outcomes) do
    if Succeeded(Outcomes[I]) then
      Assert(Lists[I][2] = Box.Git('r', ['config', Lists[I][1]]).Text, Lists[I][1] + ' was lost');
  CheckNoLocks(Box);
end;

// The user can do other things while the editor is open

[Test]
procedure KeepsAnAddDuringACommit;
begin
  var Box := NewRepository;
  Box.WriteFile('r/a', '2');
  Box.WriteFile('r/b', '1');
  Box.Git('r', ['add', 'a']);
  Box.SetVariable('GIT_EDITOR', 'git add b; echo two >');
  var Outcome := Box.Pit('r', ['commit']);
  Assert(Outcome.Code = 0, Outcome.Error);
  // Not a part of the commit, but still in the index
  Assert('A  b' = Box.Git('r', ['status', '--porcelain']).Text);
  CheckNoLocks(Box);
end;

[Test]
procedure RefusesToReplaceANewerCommit;
begin
  var Box := NewRepository;
  Box.WriteFile('r/a', '2');
  Box.Git('r', ['add', 'a']);
  Box.SetVariable('GIT_EDITOR', 'git commit -q --allow-empty -m other; echo mine >');
  var Outcome := Box.Pit('r', ['commit']);
  Assert(Outcome.Code = 128);
  Assert(Outcome.Error.Contains('cannot lock ref ''HEAD'': is at '), Outcome.Error);
  Assert('other' = Box.Git('r', ['log', '-1', '--format=%s']).Text);
  CheckNoLocks(Box);
end;

[Test]
procedure HoldsTheLockWhileFilesAreCommitted;
begin
  var Box := NewRepository;
  Box.WriteFile('r/a', '2');
  Box.WriteFile('r/b', '1');
  // With -a the index is only written at the end
  Box.SetVariable('GIT_EDITOR', 'git add b 2>/dev/null && exit 1; echo two >');
  var Outcome := Box.Pit('r', ['commit', '-a']);
  Assert(Outcome.Code = 0, Outcome.Error);
  Assert('?? b' = Box.Git('r', ['status', '--porcelain']).Text);
  CheckNoLocks(Box);
end;

[Test]
procedure GivesTheLockBackAfterAnError;
begin
  var Box := NewRepository;
  Assert(Box.Pit('r', ['add', 'missing']).Code = 128);
  CheckNoLocks(Box);
  Assert(Box.Pit('r', ['commit', '-m', 'nothing']).Code = 1);
  CheckNoLocks(Box);
end;

end.
