unit Pit.CommitGraph_test;

interface

implementation

uses
  Pit.CommitGraph,
  Pit.Harness,
  Puy.Testing,
  System.IOUtils,
  System.SysUtils;

const
  GraphPath = '.git/objects/info/commit-graph';

// A history with merges of two and three parents, and clocks that were wrong
procedure MakeHistory(const Pair: TPair);
begin
  var Number := 0;
  var Commit: TProc<string> :=
      procedure(Date: string)
      begin
        Inc(Number);
        Pair.Write('f' + (Number mod 5).ToString, 'version ' + Number.ToString);
        Pair.Write('d/e' + (Number mod 3).ToString + '/日本', 'version ' + Number.ToString);
        Pair.Ok('add .');
        if Date <> '' then
          Pair.Sandbox.SetVariable('GIT_COMMITTER_DATE', Date);
        // Run sets the time again for both
        for var Side in ['g', 'p'] do
          Assert(Pair.Sandbox.Git(Side, ['commit', '-q', '-m', 'c' + Number.ToString]).Code = 0);
      end;
  Commit('');
  Commit('');
  Pair.Ok('switch -q -c one');
  Commit('@4000000000 +0000');
  Commit('');
  Pair.Ok('switch -q -c two main');
  Pair.Ok('commit -q --allow-empty -m two');
  Pair.Ok('switch -q -c three main');
  Pair.Ok('commit -q --allow-empty -m three');
  Pair.Ok('switch -q main');
  Commit('');
  for var Side in ['g', 'p'] do
    Assert(Pair.Sandbox.Git(Side, ['merge', '-q', '-m', 'octopus', 'two', 'three']).Code = 0);
  Commit('@1000 +0000');
  Commit('');
  Pair.CompareReflogs := False;
end;

const
  Walks = '''
    git log --oneline
    git log --format=%H%n%an%n%cd%n%B
    git rev-list --count HEAD
    git rev-list HEAD ^one
    git rev-list one ^HEAD
    git rev-list --topo-order --parents HEAD
    git rev-list one...HEAD
    git? rev-list --objects one ^HEAD
    git merge-base one HEAD
    git merge-base two three
    git merge-base HEAD~3 one~1
    git merge-base --is-ancestor two HEAD
    git merge-base --is-ancestor one HEAD
    git merge-base --is-ancestor HEAD one
    git log --oneline -- f1
    git log --oneline -- d/e1
    git log --oneline -- 'd/e2/日本'
    git log --oneline one -- d f3
    git log --oneline -3 -- 'f*'
    git log --oneline -- missing
    git branch --contains two
    git branch --merged
    git branch --no-merged
    ''';

// Compares only what they print: the walks change nothing
procedure Walk(const Pair: TPair);
begin
  for var Line in Walks.Split([#10]) do
  begin
    Pair.CompareOutput := not Line.Trim.StartsWith('git?');
    Pair.Do_(
      Line.Trim.Substring(Line.Trim.IndexOf(' ') + 1).Replace('''', '').Replace('%n', '%x20')
    );
  end;
end;

[TestCase('')]
[TestCase('sha256')]
procedure WritesTheSameFileAsGit(Format: string);
begin
  var Pair: TPair;
  if Format = '' then
    Pair := TPair.Create
  else
    Pair := TPair.Create(['--object-format=' + Format]);
  MakeHistory(Pair);
  Walk(Pair);
  var Kinds: TArray<string> := ['', ' --changed-paths', ' --append', ' --no-changed-paths'];
  for var Options in Kinds do
  begin
    Pair.Ok('commit-graph write --reachable' + Options);
    if Pair.Sandbox.ReadFile('g/' + GraphPath) <> Pair.Sandbox.ReadFile('p/' + GraphPath) then
      raise EMismatch.Create('the graphs differ' + Options);
    Walk(Pair);
    Pair.Ok('commit-graph verify');
  end;
  // Commits that are not in it yet
  Pair.Script(
    '''
    write f1 newer
    git commit -q -a -m newer
    git switch -q one
    write f2 newer
    git commit -q -a -m newer
    git switch -q main
    '''
  );
  Walk(Pair);
  Pair.Script(
    '''
    git branch -q --set-upstream-to=one
    git status -sb
    git branch -vv
    '''
  );
end;

function Chain(const Pair: TPair; const Side: string): string;
begin
  Result := Pair.Sandbox.ReadFile(Side + '/.git/objects/info/commit-graphs/commit-graph-chain');
end;

[Test]
procedure WritesChains;
begin
  var Pair := TPair.Create;
  MakeHistory(Pair);
  Pair.Ok('commit-graph write --reachable --changed-paths');
  var Splits: TArray<string> := ['', '', '=no-merge', '', '=no-merge', '=no-merge', '=replace', ''];
  for var Split in Splits do
  begin
    Pair.Script(
      '''
      append f1 more
      git commit -q -a -m more
      '''
    );
    Pair.Ok('commit-graph write --reachable --split' + Split);
    if Chain(Pair, 'g') <> Chain(Pair, 'p') then
      raise EMismatch.Create('the chains differ after ' + Split);
    Assert(not Pair.Has(GraphPath));
    Pair.Ok('commit-graph verify');
    Walk(Pair);
  end;
  Pair.Ok('commit-graph write --reachable');
  Assert(FileExists(Pair.Sandbox.PathOf('p/' + GraphPath)));
  Assert(not DirectoryExists(Pair.Sandbox.PathOf('p/.git/objects/info/commit-graphs')));
  Walk(Pair);
end;

[Test]
procedure TakesCommitsFromInput;
begin
  var Pair := TPair.Create;
  MakeHistory(Pair);
  Pair.CompareOutput := True;
  Pair.Run(['commit-graph', 'write', '--reachable', '--stdin-commits']);
  Pair.Run(['commit-graph', 'write', '--split=x']);
  Pair.Run(['commit-graph', 'write', '--stdin-commits'], 'nonsense'#10);
  Pair.Run(['commit-graph', 'unknown']);
  var Id := Pair.Ok('rev-parse one').Text;
  Pair.Run(['commit-graph', 'write', '--stdin-commits'], Id + #10);
  Assert(Pair.Sandbox.ReadFile('g/' + GraphPath) = Pair.Sandbox.ReadFile('p/' + GraphPath));
  // Without an option: the commits of the packs
  Pair.Ok('repack -a -d -q');
  Pair.Ok('commit-graph write');
  Assert(Pair.Sandbox.ReadFile('g/' + GraphPath) = Pair.Sandbox.ReadFile('p/' + GraphPath));
  Walk(Pair);
end;

[Test]
procedure DoesNotUseADamagedGraph;
begin
  var Pair := TPair.Create;
  MakeHistory(Pair);
  Pair.Ok('commit-graph write --reachable');
  var Path := Pair.Sandbox.PathOf('p/' + GraphPath);
  var Data := TFile.ReadAllBytes(Path);
  var Damage: TProc<TBytes> :=
      procedure(Bad: TBytes)
      begin
        TFile.SetAttributes(Path, []);
        TFile.WriteAllBytes(Path, Bad);
        var Expected := Pair.Sandbox.Git('g', ['rev-list', '--all']).Output;
        Assert(Pair.Sandbox.Pit('p', ['rev-list', '--all']).Output = Expected);
      end;
  Damage([]);
  Damage(Copy(Data, 0, 100));
  Damage(Copy(Data, 0, Length(Data) - 40));
  var Other := Data;
  Other[0] := 0;
  Damage(Other);
  Other := Data;
  Other[5] := 2;
  Damage(Other);
  // What verify finds
  Other := Data;
  Other[Length(Other) div 2] := Other[Length(Other) div 2] xor 1;
  TFile.WriteAllBytes(Path, Other);
  Assert(Pair.Sandbox.Pit('p', ['commit-graph', 'verify']).Code = 1);
  Assert(Pair.Sandbox.Git('p', ['commit-graph', 'verify']).Code = 1);
  // It is not used either when it would hide a replacement
  TFile.WriteAllBytes(Path, Data);
  Assert(Pair.Sandbox.Pit('p', ['-c', 'core.commitGraph=false', 'log', '--oneline']).Code = 0);
end;

[Test]
procedure FiltersHaveTheirPaths;
begin
  var Paths: TArray<string> := ['a', 'a/b', 'a/b/c', '日本', '日本/é', 'long name with spaces'];
  var Filter := BuildFilter(Paths);
  for var Path in Paths do
    Assert(FilterMayHave(Filter, TPathHash.Create(Path)));
  var Wrong := 0;
  for var I := 1 to 1000 do
    if FilterMayHave(Filter, TPathHash.Create('other' + I.ToString)) then
      Inc(Wrong);
  Assert(Wrong < 50);
  Assert(not FilterMayHave(BuildFilter([]), TPathHash.Create('a')));
end;

end.
