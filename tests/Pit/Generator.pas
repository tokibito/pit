unit Pit.Generator;

// Makes random operations from a seed and runs them with git and pit.

interface

uses
  Pit.Harness;

type
  TFuzzOptions = record
    Seed: Int64;
    Steps: Integer;
    // Groups of operations, see TGenerator
    Merges: Boolean;
    Packs: Boolean;
    // Rarer forms of the commands
    More: Boolean;
    // Further options and commands that only print
    Wider: Boolean;
    // Texts with many equal lines, where several differences are equally good
    Ambiguous: Boolean;
  end;

// Raises EMismatch with the history when the programs do not agree
procedure RunFuzz(const Options: TFuzzOptions);

implementation

uses
  Pit.Platform,
  Puy.Random,
  System.Generics.Collections,
  System.SysUtils;

type
  TGenerator = class(TRefObject)
  private
    FRandom: TRandom;
    FPair: TPair;
    FOptions: TFuzzOptions;
    FBranches: Integer;
    FTags: Integer;
    FWords: Integer;
    function Pick(const Items: TArray<string>): string;
    function Chance(Percent: Integer): Boolean;
    function RandomLine: string;
    function RandomText: string;
    function Edited(const Text: string): string;
    function NewPath: string;
    // A file of the work tree, or a new name when there is none
    function SomeFile: string;
    function SomeTracked: string;
    function SomeBranch: string;
    function SomeCommit: string;
    procedure ChangeFiles;
    procedure CommitAll;
    procedure Step;
    procedure ExtraStep;
    procedure WiderStep;
    function SomeFolder: string;
    procedure MergeStep;
    procedure PackStep;
    procedure Finish;
  end;

const
  Folders: array[0..6] of string = ('', '', '', 'src/', 'src/deep/', 'doc/', 'a b/');
  Names: array[0..11] of string = (
    'a',
    'b',
    'c',
    'main.c',
    'README',
    'a.txt',
    'a-b',
    'x.o',
    'é.txt',
    // Without the quote on Windows, see NewPath
    'q"',
    'src',
    'doc'
  );

function TGenerator.Pick(const Items: TArray<string>): string;
begin
  Result := Items[FRandom.Next(Length(Items))];
end;

function TGenerator.Chance(Percent: Integer): Boolean;
begin
  Result := FRandom.Next(100) < Percent;
end;

function TGenerator.RandomLine: string;
begin
  if FOptions.Ambiguous then
    Exit(Pick(['', '{', '}', '  x;', '  y;', '    if (x) {', '    }', 'end', 'int f()']));
  Inc(FWords);
  Result := Pick(['red', 'green', 'blue', 'black', 'white']) + ' ' + FWords.ToString;
  if Chance(10) then
    Result := '';
  if Chance(10) then
    Result := '  ' + Result;
end;

function TGenerator.RandomText: string;
begin
  Result := '';
  var Count := FRandom.Next(1, 12);
  if Chance(15) then
    Count := FRandom.Next(20, 60);
  for var I := 1 to Count do
    Result := Result + RandomLine + #10;
  if Chance(8) then
    Result := Result + 'no line break';
end;

// Replaces Count items at the index
function Splice(
  const Items: TArray<string>;
  At, Count: Integer;
  const New: TArray<string>
): TArray<string>;
begin
  Result := Copy(Items, 0, At) + New + Copy(Items, At + Count, Length(Items));
end;

function TGenerator.Edited(const Text: string): string;
begin
  var Lines := Text.Split([#10]);
  for var I := 1 to FRandom.Next(1, 4) do
  begin
    var At := FRandom.Next(Length(Lines) + 1);
    case FRandom.Next(4) of
      0: Lines := Splice(Lines, At, 0, [RandomLine]);
      1:
        if At < Length(Lines) then
          Lines := Splice(Lines, At, FRandom.Next(1, 3), []);
      2:
        if At < Length(Lines) then
          Lines[At] := RandomLine;
    else
      // The same lines once more
      Lines := Copy(Lines, 0, At) + Copy(Lines, FRandom.Next(Length(Lines) + 1), 2) +
          Copy(Lines, At, Length(Lines));
    end;
  end;
  Result := string.Join(#10, Lines);
end;

function TGenerator.NewPath: string;
begin
  Result := Folders[FRandom.Next(Length(Folders))] + Names[FRandom.Next(Length(Names))];
  if IsWindows then
    Result := Result.Replace('"', '~');
end;

function Lines(const Text: string): TArray<string>;
begin
  Result := [];
  for var Line in Text.Split([#0]) do
    if Line <> '' then
      Result := Result + [Line];
end;

function TGenerator.SomeFile: string;
begin
  var Found := Lines(
    FPair.Sandbox.Git('g', ['ls-files', '-z', '--cached', '--others']).Output
  );
  if Length(Found) = 0 then
    Exit(NewPath);
  Result := Pick(Found);
end;

function TGenerator.SomeTracked: string;
begin
  var Found := Lines(FPair.Sandbox.Git('g', ['ls-files', '-z']).Output);
  if Length(Found) = 0 then
    Exit(NewPath);
  Result := Pick(Found);
end;

function TGenerator.SomeBranch: string;
begin
  var Found := FPair.Sandbox.Git(
    'g',
    ['for-each-ref', '--format=%(refname:short)', 'refs/heads']
  ).Output.Trim.Split([#10]);
  Result := Pick(Found);
  if Result = '' then
    Result := 'main';
end;

function TGenerator.SomeCommit: string;
begin
  case FRandom.Next(5) of
    0: Result := 'HEAD';
    1: Result := 'HEAD~' + FRandom.Next(1, 4).ToString;
    2: Result := SomeBranch;
    3: Result := SomeBranch + '~1';
  else
    Result := 'HEAD^{commit}';
  end;
end;

procedure TGenerator.ChangeFiles;
begin
  for var I := 1 to FRandom.Next(1, 5) do
    case FRandom.Next(12) of
      0..2:
      begin
        var Path := NewPath;
        // A name can be in the way as a file or as a directory
        var Slash := Path.IndexOf('/');
        if DirectoryExists(FPair.Sandbox.PathOf('g/' + Path)) or
            (Slash > 0) and
            FileExists(FPair.Sandbox.PathOf('g/' + Path.Substring(0, Slash)), False) then
          Continue;
        if Path.StartsWith('src/deep/') and
            FileExists(FPair.Sandbox.PathOf('g/src/deep'), False) then
          Continue;
        FPair.Remove(Path);
        FPair.Write(Path, RandomText);
      end;
      3..7:
      begin
        var Path := SomeFile;
        if FileExists(FPair.Sandbox.PathOf('g/' + Path)) and
            (FPair.Sandbox.Tool('test', 'g', ['-L', Path]).Code <> 0) then
          FPair.Write(Path, Edited(FPair.Sandbox.ReadFile('g/' + Path)));
      end;
      8: FPair.Remove(SomeFile);
      9:
      begin
        var Path := SomeFile;
        if FileExists(FPair.Sandbox.PathOf('g/' + Path)) then
          FPair.SetMode(Path, Pick(['755', '644']));
      end;
      10:
        if Chance(30) then
        begin
          var Path := SomeFile;
          if FPair.Has(Path) then
          begin
            FPair.Remove(Path);
            FPair.Link(Pick(['a', 'nowhere', '../x y']), Path);
          end;
        end;
    else
      if Chance(20) then
      begin
        var Text := Pick(['*.o'#10, 'doc/'#10'!doc/a'#10, '/a'#10'*.txt'#10]);
        if not DirectoryExists(FPair.Sandbox.PathOf('g/.gitignore')) then
          FPair.Write('.gitignore', Text);
      end;
    end;
end;

procedure TGenerator.CommitAll;
begin
  FPair.Do_('add -A');
  FPair.Run(['commit', '-q', '-m', 'commit ' + FRandom.Next(1000).ToString]);
end;

procedure TGenerator.Step;
begin
  if FOptions.Wider and Chance(40) then
  begin
    WiderStep;
    Exit;
  end;
  if FOptions.More and Chance(30) then
  begin
    ExtraStep;
    Exit;
  end;
  if FOptions.Merges and Chance(35) then
  begin
    MergeStep;
    Exit;
  end;
  if FOptions.Packs and Chance(20) then
  begin
    PackStep;
    Exit;
  end;
  case FRandom.Next(26) of
    0..3: CommitAll;
    4: FPair.Do_('add -A');
    5: FPair.Run(['add', '--', SomeFile]);
    6: FPair.Run(['commit', '-a', '-m', 'all of it']);
    7: FPair.Run(['commit', '-m', 'what is staged']);
    8: FPair.Run(['commit', '--amend', '-m', 'amended ' + FRandom.Next(100).ToString]);
    9: FPair.Run(['rm', '-q', '--', SomeTracked]);
    10: FPair.Run(['rm', '-f', '--cached', '--', SomeTracked]);
    11: FPair.Run(['mv', SomeTracked, NewPath]);
    12: FPair.Run(['restore', '--', SomeTracked]);
    13: FPair.Run(['restore', '--staged', '--', SomeTracked]);
    14: FPair.Run(['restore', '--source', SomeCommit, '--staged', '--worktree', '.']);
    15:
    begin
      Inc(FBranches);
      FPair.Run(['switch', '-c', 'b' + FBranches.ToString]);
    end;
    16, 17: FPair.Run(['switch', SomeBranch]);
    18: FPair.Run(['switch', '--detach', SomeCommit]);
    19: FPair.Run(['switch', '-f', SomeBranch]);
    20:
      if Chance(50) then
        FPair.Run(['branch', '-d', SomeBranch])
      else
      begin
        Inc(FBranches);
        FPair.Run(['branch', 'b' + FBranches.ToString, SomeCommit]);
      end;
    21: FPair.Run(['reset', '-q', Pick(['--soft', '--mixed', '--hard']), SomeCommit]);
    22:
    begin
      Inc(FTags);
      if Chance(50) then
        FPair.Run(['tag', 't' + FTags.ToString])
      else
        FPair.Run(['tag', '-m', 'message', 't' + FTags.ToString, SomeCommit]);
    end;
    23: FPair.Run(['checkout', SomeCommit, '--', SomeTracked]);
    24: FPair.Run(['branch', '-m', SomeBranch, 'n' + FRandom.Next(5).ToString]);
  else
    FPair.Run(['checkout', SomeBranch]);
  end;
end;

procedure TGenerator.PackStep;
begin
  case FRandom.Next(6) of
    0: FPair.Do_('gc -q');
    1: FPair.Do_('gc -q --prune=now');
    2: FPair.Do_('repack -d -q');
    3: FPair.Do_('repack -a -d -q');
    4: FPair.Do_('pack-refs --all');
  else
    // Each one continues with what the other one has packed
    // `git repack -a -d` leaves commits that it has dropped in the commit graph, and `git fsck`
    // complains about them then
    FPair.Sandbox.Pit('g', ['-c', 'gc.writeCommitGraph=false', 'gc', '-q']);
    FPair.Sandbox.Git('p', ['gc', '-q']);
  end;
  FPair.Fsck;
  FPair.Do_('fsck --strict --no-dangling');
end;

function TGenerator.SomeFolder: string;
begin
  Result := SomeTracked;
  var Slash := Result.LastIndexOf('/');
  if Slash > 0 then
    Result := Result.Substring(0, Slash);
end;

procedure TGenerator.ExtraStep;
begin
  var Choice := FRandom.Next(28);
  // What is said about a failed commit of paths during a conflict differs
  FPair.CompareOutput := Choice <> 3;
  try
    case Choice of
      0: FPair.Run(['rm', '-r', '-f', '--', SomeFolder]);
      1: FPair.Run(['mv', SomeFolder, NewPath]);
      2: FPair.Run(['mv', SomeFolder, SomeFolder]);
      3: FPair.Run(['commit', '-m', 'some paths', '--', SomeTracked, SomeFolder]);
      4: FPair.Run(['commit', '-i', '-m', 'with paths', '--', SomeTracked]);
      5: FPair.Run(['reset', '--', SomeFolder]);
      6: FPair.Run(['reset', SomeCommit, '--', SomeTracked]);
      7: FPair.Run(['checkout', '-B', SomeBranch, SomeCommit]);
      8: FPair.Run(['switch', '-C', SomeBranch, SomeCommit]);
      9: FPair.Run(['switch', '-']);
      10: FPair.Run(['branch', '-f', SomeBranch, SomeCommit]);
      11: FPair.Run(['branch', '-D', SomeBranch]);
      12: FPair.Run(['branch', '-vv']);
      13: FPair.Run(['restore', '--source', SomeCommit, '--', SomeFolder]);
      14: FPair.Run(['restore', '--source', SomeCommit, '--staged', '--', SomeFolder]);
      15: FPair.Run(['add', '-u']);
      16: FPair.Run(['add', '-N', '--', SomeFile]);
      17: FPair.Run(['tag', '-d', 't' + FRandom.Next(5).ToString]);
      18: FPair.Run(['reset', '--hard', '-q', 'HEAD@{' + FRandom.Next(4).ToString + '}']);
      19: FPair.Run(['log', '--oneline', '--', SomeFolder]);
      20: FPair.Run(['log', '--format=%h %p %s %D', '--all', '--topo-order']);
      21: FPair.Run(['log', '--oneline', SomeBranch + '..' + SomeBranch]);
      22: FPair.Run(['log', '--oneline', SomeBranch + '...' + SomeBranch]);
      23: FPair.Run(['merge-base', '--all', SomeCommit, SomeCommit]);
      24: FPair.Run(['ls-tree', '-r', '-t', SomeCommit, SomeFolder]);
      25: FPair.Run(['status', '--porcelain', '-uall', '--ignored']);
      26: FPair.Run(['reflog', '-n', '5']);
    else
      FPair.Run(['diff', '--name-status', SomeCommit, SomeCommit]);
    end;
  finally
    FPair.CompareOutput := False;
  end;
  if FOptions.Merges and Chance(40) then
  begin
    CommitAll;
    case FRandom.Next(7) of
      0: FPair.Run(['merge', '--squash', SomeBranch]);
      1: FPair.Run(['merge', '--no-commit', '--no-ff', SomeBranch]);
      2: FPair.Run(['merge', '--ff-only', SomeBranch]);
      3: FPair.Run(['cherry-pick', '-n', SomeCommit]);
      4: FPair.Run(['cherry-pick', SomeBranch + '~2..' + SomeBranch]);
      5: FPair.Run(['rebase', '--onto', SomeCommit, SomeCommit]);
    else
      FPair.Run(['rebase', SomeBranch, SomeBranch]);
    end;
    FPair.Compare;
    Finish;
  end;
end;

procedure TGenerator.WiderStep;
begin
  FPair.CompareOutput := True;
  try
    case FRandom.Next(40) of
      0: FPair.Run(['mv', '-k', '-v', SomeTracked, SomeFile, SomeFolder]);
      1: FPair.Run(['mv', '-f', '-v', SomeTracked, SomeFile]);
      2: FPair.Run(['mv', '-n', SomeFolder, SomeFolder]);
      3: FPair.Run(['mv', '-k', SomeTracked, NewPath]);
      4: FPair.Run(['rm', '-n', '-r', '--', SomeFolder]);
      5: FPair.Run(['rm', '-r', '--cached', '--', SomeFolder]);
      6: FPair.Run(['rm', '--ignore-unmatch', '--', SomeFile, SomeTracked]);
      7: FPair.Run(['add', '-n', '--', SomeFolder]);
      8: FPair.Run(['add', '-v', '--', SomeFolder]);
      9: FPair.Run(['add', '-f', '--', SomeFile]);
      10: FPair.Run(['add', '-A', '-n']);
      11:
      begin
        // Where only the time of a file has changed git refuses until the index is refreshed
        FPair.Do_('status');
        FPair.Run(['reset', '--keep', SomeCommit]);
      end;
      12: FPair.Run(['restore', '-S', '-W', '--', SomeFolder]);
      13: FPair.Run(['checkout', SomeCommit, '--', SomeFolder]);
      14: FPair.Run(['checkout', '--no-overlay', SomeCommit, '--', SomeFolder]);
      15: FPair.Run(['checkout', '--detach']);
      16: FPair.Run(['diff', '--stat']);
      17: FPair.Run(['diff', '--cached', '--stat', '--summary']);
      18: FPair.Run(['diff', '--numstat', SomeCommit]);
      19: FPair.Run(['diff', '--raw', SomeCommit, SomeCommit]);
      20: FPair.Run(['diff', '--name-status', '-M', '--cached', SomeCommit]);
      21: FPair.Run(['diff', '--name-only', SomeCommit + '...' + SomeCommit]);
      22: FPair.Run(['show', '--stat', '--format=%H %an %s', SomeCommit]);
      23: FPair.Run(['log', '--name-status', '--format=%h', '-n', '6', SomeCommit]);
      24: FPair.Run(['log', '--first-parent', '--format=%h %s', SomeCommit]);
      25: FPair.Run(['log', '--reverse', '--format=%h', '--no-merges', SomeCommit]);
      26: FPair.Run(['log', '--merges', '--format=%h %P', '--all']);
      27: FPair.Run(['rev-list', '--count', SomeCommit, '--not', SomeBranch]);
      28: FPair.Run(['rev-list', '--objects', SomeCommit]);
      29: FPair.Run(['rev-parse', SomeCommit + '^{tree}', SomeBranch + '~1']);
      30: FPair.Run(['branch', '--contains', SomeCommit]);
      31: FPair.Run(['branch', '--merged', SomeCommit]);
      32: FPair.Run(['branch', '--no-merged', SomeCommit]);
      33: FPair.Run(['tag', '-n', '--contains', SomeCommit]);
      34: FPair.Run(['ls-files', '-s', '-u', '--', SomeFolder]);
      35: FPair.Run(['ls-files', '-o', '-m', '-d', '--exclude-standard']);
      36: FPair.Run(['show-ref']);
      37: FPair.Run(['reflog', 'show', SomeBranch]);
      38: FPair.Run(['status', '-sb', '--', SomeFolder]);
    else
      FPair.Run(['for-each-ref', '--format=%(refname) %(objecttype) %(objectname:short)']);
    end;
  finally
    FPair.CompareOutput := False;
  end;
end;

procedure TGenerator.MergeStep;
begin
  // Mostly from a clean state; else both have to refuse
  if Chance(85) then
    CommitAll;
  case FRandom.Next(10) of
    0..3:
      if Chance(25) then
        FPair.Run(['merge', '--no-ff', '--no-edit', SomeBranch])
      else
        FPair.Run(['merge', '--no-edit', SomeBranch]);
    4: FPair.Run(['merge', '--no-edit', '-X', Pick(['ours', 'theirs']), SomeBranch]);
    5, 6: FPair.Run(['cherry-pick', SomeCommit]);
    7: FPair.Run(['revert', '--no-edit', SomeCommit]);
  else
    FPair.Run(['rebase', SomeBranch]);
  end;
  FPair.Compare;
  Finish;
end;

// Resolves or aborts what the last command has left
procedure TGenerator.Finish;
begin
  for var Round := 1 to 20 do
  begin
    var Operation := '';
    var Folder := FPair.Sandbox.PathOf('g/.git/');
    if DirectoryExists(Folder + 'rebase-merge') then
      Operation := 'rebase'
    else if FileExists(Folder + 'MERGE_HEAD') then
      Operation := 'merge'
    else if FileExists(Folder + 'CHERRY_PICK_HEAD') then
      Operation := 'cherry-pick'
    else if FileExists(Folder + 'REVERT_HEAD') then
      Operation := 'revert'
    else
      Exit;
    if Chance(30) then
      FPair.Do_('status');
    case FRandom.Next(5) of
      0: FPair.Run([Operation, '--abort']);
      1:
        if Operation <> 'merge' then
          FPair.Run([Operation, '--skip'])
        else
          FPair.Do_('reset -q --hard');
    else
      if Chance(30) then
        ChangeFiles;
      FPair.Do_('add -A');
      if (Operation = 'merge') and Chance(50) then
        FPair.Do_('commit -q --no-edit')
      else
        FPair.Run([Operation, '--continue']);
      FPair.Compare;
      // It may have become empty
      if (Operation = 'cherry-pick') and FileExists(Folder + 'CHERRY_PICK_HEAD') or
          (Operation = 'revert') and FileExists(Folder + 'REVERT_HEAD') then
        FPair.Run([Operation, '--skip']);
    end;
    FPair.Compare;
  end;
end;

procedure RunFuzz(const Options: TFuzzOptions);
begin
  var Generator := TGenerator.Create;
  Generator.FOptions := Options;
  Generator.FRandom := TRandom.Create(Options.Seed);
  Generator.FPair := TPair.Create;
  var Pair := Generator.FPair;
  try
    for var I := 1 to Options.Steps do
    begin
      if Generator.Chance(70) then
        Generator.ChangeFiles;
      Generator.Step;
      Pair.Compare;
      // What the commands print
      if I mod 5 = 0 then
      begin
        Pair.CompareOutput := True;
        Pair.Do_('status');
        // The numbers of changed lines can differ (DECISIONS.md D-11), see CheckPatch
        Pair.Do_('log --oneline --name-status --summary -n 3');
        Pair.Do_('diff --cached -M --name-status');
        Pair.CompareOutput := False;
        Pair.CheckPatch;
      end;
    end;
    Pair.Fsck;
  except
    on E: EMismatch do
      raise EMismatch.Create('seed ' + Options.Seed.ToString + ': ' + E.Message);
  end;
end;

end.
