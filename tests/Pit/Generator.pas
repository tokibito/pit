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
    // Stashes, lists for a rebase, patches, sparse work trees and so on, also with files in the
    // way of the commands that must not get lost
    Newer: Boolean;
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

    // An untracked file, or a change, where a commit has something else
    procedure PutInTheWay(const Commit: string; WithFolders: Boolean = True);
    procedure SetUpNewer;
    procedure NewerStep;
    procedure StashStep;
    procedure ListStep;
    procedure PatchStep;
    procedure HunkStep;
    procedure RestoreStep;
    procedure SetupStep;
    procedure WorktreeStep;
    procedure PrintStep;
    // As Finish, with changes and files in the way, and more ways to end
    procedure FinishRoughly;
    function RandomAnswers: string;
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
  if FOptions.Newer and Chance(60) then
  begin
    NewerStep;
    Exit;
  end;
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

{ The newer commands }

procedure TGenerator.PutInTheWay(const Commit: string; WithFolders: Boolean);
begin
  var Found := Lines(
    FPair.Sandbox.Git('g', ['ls-tree', '-r', '-z', '--name-only', Commit]).Output
  );
  if Length(Found) = 0 then
    Exit;
  for var I := 1 to FRandom.Next(1, 4) do
  begin
    var Path := Pick(Found);
    if WithFolders and Chance(20) then
      // A file where the commit has a directory, or the other way round
      if Path.Contains('/') and Chance(50) then
        Path := Path.Substring(0, Path.LastIndexOf('/'))
      else
        Path := Path + '/' + Pick(['kept', 'x.o']);
    var Full := FPair.Sandbox.PathOf('g/' + Path);
    if DirectoryExists(Full) then
      Continue;
    var Parent := Path;
    var IsBlocked := False;
    while Parent.Contains('/') do
    begin
      Parent := Parent.Substring(0, Parent.LastIndexOf('/'));
      IsBlocked := IsBlocked or FileExists(FPair.Sandbox.PathOf('g/' + Parent), False);
    end;
    if IsBlocked then
      Continue;
    // Not through a link
    FPair.Remove(Path);
    FPair.Write(Path, 'precious ' + RandomText);
  end;
end;

function TGenerator.RandomAnswers: string;
begin
  Result := '';
  for var I := 1 to FRandom.Next(1, 14) do
    Result := Result +
        Pick([
          'y',
          'y',
          'y',
          'n',
          'n',
          'n',
          'a',
          'd',
          's',
          's',
          'j',
          'k',
          'J',
          'K',
          'g 1',
          '/e',
          'q',
          '?'
        ]) + #10;
end;

procedure TGenerator.SetUpNewer;
begin
  FPair.Sandbox.SetVariable('GIT_SEQUENCE_EDITOR', 'true');
  FPair.IgnoreEmptyFolders := True;
  if Chance(12) then
    FPair.Run(['config', 'core.autocrlf', Pick(['true', 'input'])]);
  if Chance(15) then
  begin
    // Outside of the work tree. git reads a file again after a change of the attributes only when
    // it is as new as the index, which depends on the time
    var Text := Pick([
      '* text=auto'#10,
      '* text eol=crlf'#10,
      '*.txt eol=crlf'#10'*.c -text'#10,
      '*.c ident'#10,
      '* -text'#10
    ]);
    FPair.Remember('mkdir -p .git/info; printf ' + QuoteForShell(Text) + ' > .git/info/attributes');
    for var Side in ['g', 'p'] do
      FPair.Sandbox.WriteFile(Side + '/.git/info/attributes', Text);
  end;
end;

procedure TGenerator.StashStep;
begin
  if Chance(40) then
    PutInTheWay(SomeCommit);
  if Chance(30) then
    FPair.Do_('add -A');
  case FRandom.Next(16) of
    0..2: FPair.Do_('stash');
    3: FPair.Do_('stash push -u');
    4: FPair.Do_('stash push -k');
    5: FPair.Do_('stash push -k -u');
    6: FPair.Do_('stash push -S');
    7: FPair.Run(['stash', 'push', '-m', 'some', '--', SomeTracked]);
    8: FPair.Run(['stash', 'push', '-u', '--', SomeFile]);
    9: FPair.Do_('stash push -a');
    10: FPair.Run(['stash', 'push', '-p'], RandomAnswers);
    11: FPair.Do_('stash drop');
    12:
    begin
      Inc(FBranches);
      FPair.Run(['stash', 'branch', 's' + FBranches.ToString]);
    end;
    13: FPair.Do_('stash apply');
    14: FPair.Do_('stash apply --index');
  else
    FPair.Run(['stash', 'push', '-k', '--', SomeTracked]);
  end;
  FPair.Compare;
  if Chance(40) then
    ChangeFiles;
  if Chance(30) then
    PutInTheWay('stash');
  if Chance(20) then
    FPair.Run(['switch', SomeBranch]);
  if Chance(70) then
    FPair.Run(
      Pick(['stash pop', 'stash pop', 'stash pop --index', 'stash apply', 'stash pop stash@{1}'])
          .Split([' '])
    );
  FPair.Compare;
end;

procedure TGenerator.ListStep;
begin
  if Chance(80) then
    CommitAll;
  if Chance(25) then
  begin
    var Kind := Pick(['--fixup=', '--fixup=', '--squash=', '--fixup=amend:', '--fixup=reword:']);
    ChangeFiles;
    FPair.Run(['commit', '-a', '--allow-empty', '--no-edit', Kind + SomeCommit]);
  end;
  var Base := Pick(['HEAD~2', 'HEAD~3', 'HEAD~4', SomeBranch, SomeBranch]);
  if FPair.Sandbox.Git('g', ['rev-parse', '-q', '--verify', Base + '^{commit}']).Code <> 0 then
    Exit;
  var Options: TArray<string> := [];
  if Chance(25) then
    Options := Options + ['--autosquash'];
  if Chance(30) then
    Options := Options + ['--autostash'];
  if Chance(15) then
    Options := Options + ['--exec', Pick(['true', 'false', 'test -f a'])];
  if Chance(10) then
    Options := Options + ['--update-refs'];
  if Chance(15) then
    Options := Options + ['--rebase-merges']
  else if Chance(70) then
  begin
    // A list of the commits in some order
    var Commits := FPair.Sandbox.Git(
      'g',
      ['rev-list', '--no-merges', '--reverse', '-n', '8', Base + '..HEAD']
    ).Output.Trim.Split([#10]);
    var List := '';
    for var I := 0 to High(Commits) do
    begin
      if Commits[I] = '' then
        Continue;
      if Chance(20) then
        FRandom.Shuffle<string>(Commits);
      var Verb := Pick([
        'pick',
        'pick',
        'pick',
        'edit',
        'reword',
        'squash',
        'fixup',
        'fixup',
        'fixup -C',
        'drop'
      ]);
      List := List + Verb + ' ' + Commits[I] + #10;
      if Chance(8) then
        List := List + Pick(['break', 'exec true', 'exec false', 'label x', 'reset x']) + #10;
    end;
    FPair.Sandbox.WriteFile('todo', List);
    FPair.Remember('printf %s ' + QuoteForShell(List) + ' > ../todo');
    FPair.Sandbox.SetVariable(
      'GIT_SEQUENCE_EDITOR',
      'cp ' + QuoteForShell(FPair.Sandbox.PathOf('todo'))
    );
  end;
  if Chance(25) then
    ChangeFiles;
  if Chance(25) then
    // git writes over directories here
    PutInTheWay(Base, False);
  FPair.Run(['rebase', '-i'] + Options + [Base]);
  FPair.Sandbox.SetVariable('GIT_SEQUENCE_EDITOR', 'true');
  FPair.Compare;
  FinishRoughly;
end;

procedure TGenerator.PatchStep;
begin
  if Chance(70) then
    CommitAll;
  var From := SomeCommit;
  var Input := '';
  if Chance(45) then
  begin
    Input := FPair.Sandbox.Git(
      'g',
      ['format-patch', '--stdout', '-' + FRandom.Next(1, 4).ToString, From]
    ).Output;
    if Chance(50) then
      FPair.Run(['reset', '-q', '--hard', SomeCommit]);
    if Chance(15) then
    begin
      // git 2.43 merges here with its old strategy, which refuses more than it has to
      FPair.Run(['am', '-3'], Input);
      FPair.Compare;
      FinishRoughly;
      Exit;
    end;
    if Chance(40) then
      ChangeFiles;
    if Chance(40) then
      PutInTheWay(From);
    FPair.Run(Pick(['am', 'am', 'am -k', 'am --signoff']).Split([' ']), Input);
    FPair.Compare;
    FinishRoughly;
    Exit;
  end;
  Input := FPair.Sandbox.Git(
    'g',
    ['diff', '--binary', '--full-index', SomeCommit, From]
  ).Output;
  if Input = '' then
    Exit;
  if Chance(40) then
    ChangeFiles;
  if Chance(40) then
    PutInTheWay(From);
  FPair.Run(
    ['apply'] +
        Pick(['--', '--index', '--cached', '-R', '--3way', '--index -R', '--reject', '--check'])
            .Split([' ']),
    Input
  );
  FPair.Compare;
end;

procedure TGenerator.HunkStep;
begin
  if Chance(60) then
    ChangeFiles;
  // The questions about the files of a conflict are not the same
  if FPair.Sandbox.Git('g', ['ls-files', '-u']).Output <> '' then
    Exit;
  case FRandom.Next(8) of
    0..1: FPair.Run(['add', '-p'], RandomAnswers);
    2: FPair.Run(['reset', '-p'], RandomAnswers);
    3: FPair.Run(['checkout', '-p'], RandomAnswers);
    4: FPair.Run(['checkout', '-p', 'HEAD'], RandomAnswers);
    5: FPair.Run(['restore', '-p', '-s', SomeCommit], RandomAnswers);
    6: FPair.Run(['commit', '-p', '-m', 'in part'], RandomAnswers);
  else
    FPair.Run(['add', '-i'], 'u'#10'1'#10#10'a'#10'1-2'#10#10'r'#10'1'#10#10'q'#10);
  end;
  FPair.Compare;
end;

// Commands that write over files. Often something is in the way
procedure TGenerator.RestoreStep;
begin
  var Target := SomeCommit;
  var Branch := SomeBranch;
  if Chance(60) then
    PutInTheWay(Pick([Target, Branch]));
  if Chance(20) then
    FPair.Do_('add -A');
  case FRandom.Next(22) of
    0: FPair.Do_('clean -f -d');
    1: FPair.Do_('clean -f -d -x');
    2: FPair.Do_('clean -f');
    3: FPair.Run(['clean', '-f', '-d', '--', SomeFile]);
    4: FPair.Do_('clean -f -d -X');
    5: FPair.Run(['checkout', '-q', '--detach', Target]);
    6: FPair.Run(['switch', '--discard-changes', Branch]);
    7: FPair.Run(['checkout', Branch]);
    8: FPair.Run(['checkout', '-f', Branch]);
    9: FPair.Run(['checkout', Target, '--', '.']);
    10: FPair.Run(['restore', '-s', Target, '--', SomeFolder]);
    11: FPair.Run(['restore', '-s', Target, '-S', '-W', '--no-overlay', '--', '.']);
    12:
    begin
      FPair.Do_('status');
      FPair.Run(['reset', '--merge', Target]);
    end;
    13:
    begin
      FPair.Do_('status');
      FPair.Run(['reset', '--keep', Target]);
    end;
    14: FPair.Run(['reset', '--hard', '-q', Target]);
    15:
    begin
      FPair.Do_('status');
      FPair.Run(['read-tree', '-m', '-u', 'HEAD', Target]);
    end;
    16: FPair.Run(['read-tree', '--reset', '-u', Target]);
    17: FPair.Run(['checkout', '-B', 'fresh', Target]);
    18: FPair.Run(['merge', '--no-edit', Branch]);
    19: FPair.Run(['cherry-pick', '--no-commit', Target]);
    20: FPair.Run(['checkout-index', '-a']);
  else
    FPair.Run(['checkout', '--orphan', 'o' + FRandom.Next(1000).ToString]);
    FPair.Do_('commit -q -m orphan');
  end;
  FPair.Compare;
  FinishRoughly;
end;

// Settings and files that change how the others work
procedure TGenerator.SetupStep;
begin
  var Kind := FRandom.Next(12);
  if Kind <= 6 then
    // git leaves files that are as new as the index
    Sleep(1100);
  case Kind of
    0..6:
    begin
      if Chance(70) then
        CommitAll;
      if Chance(70) then
        FPair.Run(
          ['sparse-checkout', 'set', '--skip-checks'] +
              Pick(['src doc', 'src/deep', 'doc', 'nope']).Split([' '])
        )
      else
        FPair.Run(['sparse-checkout', 'set', '--no-cone', '/*', '!/' + SomeFolder]);
      FPair.Compare;
      for var I := 1 to FRandom.Next(4) do
        case FRandom.Next(6) of
          0: CommitAll;
          1: FPair.Do_('sparse-checkout add doc');
          2: FPair.Do_('sparse-checkout reapply');
          3: ChangeFiles;
        else
          RestoreStep;
        end;
      FPair.Do_('sparse-checkout disable');
    end;
    7, 8: FPair.Do_('config rerere.enabled true');
  else
    FPair.Run(
      ['notes'] + Pick(['add -f -m note', 'append -m more', 'remove', 'show', 'list']).Split([' '])
    );
  end;
  FPair.Compare;
end;

// Each side has its own directories, which are compared here
procedure TGenerator.WorktreeStep;
begin
  var Name := Pick(['w1', 'w2']);
  var Branch := SomeBranch;
  var Args: TArray<string> := [];
  case FRandom.Next(8) of
    0..2: Args := ['worktree', 'add', '@', Branch];
    3: Args := ['worktree', 'add', '--detach', '@', SomeCommit];
    4:
    begin
      Inc(FBranches);
      Args := ['worktree', 'add', '-b', 'b' + FBranches.ToString, '@'];
    end;
    5: Args := ['worktree', 'remove', '@'];
    6: Args := ['worktree', 'remove', '--force', '@'];
  else
    Args := ['worktree', 'prune'];
  end;
  var Codes: array[0..1] of Integer := (0, 0);
  for var Side := 0 to 1 do
  begin
    var Letter := Copy('gp', Side + 1, 1);
    var Mine := Copy(Args, 0, Length(Args));
    for var I := 0 to High(Mine) do
      if Mine[I] = '@' then
        Mine[I] := FPair.Sandbox.PathOf(Name + Letter);
    if Side = 0 then
      Codes[0] := FPair.Sandbox.Git('g', Mine).Code
    else
      Codes[1] := FPair.Sandbox.Pit('p', Mine).Code;
  end;
  if (Codes[0] = 0) <> (Codes[1] = 0) then
    raise EMismatch.Create(
      'exit code of ' + string.Join(' ', Args) + ': git ' + Codes[0].ToString + ', pit ' +
          Codes[1].ToString
    );
  if DirectoryExists(FPair.Sandbox.PathOf(Name + 'g')) <>
      DirectoryExists(FPair.Sandbox.PathOf(Name + 'p')) then
    raise EMismatch.Create('directories after ' + string.Join(' ', Args));
  if DirectoryExists(FPair.Sandbox.PathOf(Name + 'g')) then
  begin
    var Left := FPair.Sandbox.Git(Name + 'g', ['status', '--porcelain', '-b']).Text;
    var Right := FPair.Sandbox.Git(Name + 'p', ['status', '--porcelain', '-b']).Text;
    if Left <> Right then
      raise EMismatch.Create(
        'status of the other work tree after ' + string.Join(' ', Args) + #10 + Left +
            #10'--- pit'#10 + Right
      );
    // A change there, which must keep `remove` from it
    if Chance(30) then
      for var Letter in ['g', 'p'] do
        FPair.Sandbox.WriteFile(Name + Letter + '/precious', 'x');
  end;
  FPair.Compare;
end;

procedure TGenerator.PrintStep;
begin
  FPair.CompareOutput := True;
  try
    case FRandom.Next(26) of
      0: FPair.Do_('log --graph --oneline --all');
      1: FPair.Run(['log', '--graph', '--format=%h %s%n%b', '--topo-order', SomeCommit]);
      2: FPair.Run(['describe', '--always', '--tags', SomeCommit]);
      3: FPair.Run(['describe', '--all', '--long', SomeCommit]);
      4: FPair.Run(['log', '--oneline', '--follow', '--', SomeTracked]);
      5: FPair.Run(['log', '--name-status', '--format=%h', '-m', '-n', '6']);
      6: FPair.Run(['diff', '--dirstat=files', SomeCommit, SomeCommit]);
      7: FPair.Run(['diff', '--name-status', '-C', SomeCommit, SomeCommit]);
      8: FPair.Run(['diff', '--shortstat', '-w', SomeCommit]);
      9: FPair.Run(['diff', '--check', SomeCommit]);
      10: FPair.Run(['log', '-n', '5', '--stat=60', '--format=%h']);
      11: FPair.Do_('stash list');
      12: FPair.Do_('stash show --name-status');
      13: FPair.Do_('shortlog -sn HEAD');
      14: FPair.Run(['ls-files', '-v']);
      15: FPair.Run(['ls-files', '--eol']);
      16: FPair.Run(['check-ignore', SomeFile]);
      17: FPair.Run(['grep', '-n', 'red', SomeCommit]);
      18: FPair.Run(['grep', '-c', 'blue']);
      19: FPair.Run(['show-branch', SomeBranch, SomeBranch]);
      20: FPair.Run(['log', '-n', '4', '--format=%h %an %N']);
      21: FPair.Run(['log', '--oneline', '-S', 'red 1', '--all']);
      22: FPair.Run(['rev-list', '--left-right', '--count', SomeBranch + '...' + SomeBranch]);
      23: FPair.Run(['name-rev', SomeCommit]);
      24: FPair.Run(['cherry', SomeBranch, SomeBranch]);
    else
      FPair.Run(['status', '--porcelain', '-b', '--ignored']);
    end;
  finally
    FPair.CompareOutput := False;
  end;
end;

procedure TGenerator.NewerStep;
begin
  case FRandom.Next(20) of
    0..3:
      // git 2.43 cannot stash with SHA-256
      if not UsesSha256 then
        StashStep;
    4..7: ListStep;
    8, 9: PatchStep;
    10, 11: HunkStep;
    12..14: RestoreStep;
    15: SetupStep;
    16: WorktreeStep;
    17, 18: PrintStep;
  else
    if Chance(80) then
      CommitAll;
    if Chance(40) then
      PutInTheWay(SomeBranch);
    case FRandom.Next(6) of
      0, 1:
      begin
        FPair.Run(['merge', '--no-edit', SomeBranch, SomeBranch, SomeBranch]);
        // The marks of a conflict have random names there
        if FPair.Sandbox.Git('g', ['ls-files', '-u']).Output <> '' then
          FPair.Do_('merge --abort');
      end;
      2: FPair.Run(['merge', '--no-edit', '-s', 'ours', SomeBranch]);
      3: FPair.Run(['merge', '--no-edit', '--autostash', SomeBranch]);
      4: FPair.Run(['revert', '--no-edit', SomeBranch, 'HEAD~1']);
    else
      FPair.Run(['cherry-pick', '-x', SomeBranch + '~2', SomeBranch]);
    end;
    FPair.Compare;
    FinishRoughly;
  end;
end;

procedure TGenerator.FinishRoughly;
begin
  for var Round := 1 to 14 do
  begin
    var Operation := '';
    var Folder := FPair.Sandbox.PathOf('g/.git/');
    if DirectoryExists(Folder + 'rebase-merge') then
      Operation := 'rebase'
    else if DirectoryExists(Folder + 'rebase-apply') then
      Operation := 'am'
    else if FileExists(Folder + 'MERGE_HEAD') then
      Operation := 'merge'
    else if FileExists(Folder + 'CHERRY_PICK_HEAD') then
      Operation := 'cherry-pick'
    else if FileExists(Folder + 'REVERT_HEAD') then
      Operation := 'revert'
    else if DirectoryExists(Folder + 'sequencer') then
      Operation := 'cherry-pick'
    else
      Exit;
    if Chance(25) then
      ChangeFiles;
    if Chance(25) then
      PutInTheWay(Pick(['ORIG_HEAD', SomeCommit]), Operation <> 'rebase');
    // git does not look into files with another time than in the index at some places
    FPair.Do_('status');
    case FRandom.Next(12) of
      0, 1: FPair.Run([Operation, '--abort']);
      2, 3:
        if Operation <> 'merge' then
          FPair.Run([Operation, '--skip'])
        else
          FPair.Do_('reset -q --merge');
      4: FPair.Run([Operation, '--quit']);
      5: FPair.Run([Operation, '--continue']);
      6: FPair.Do_('reset -q --hard');
      7:
      begin
        ChangeFiles;
        FPair.Run(['commit', '-a', '--amend', '-m', 'amended on the way']);
      end;
      8:
      begin
        FPair.Do_('add -A');
        FPair.Run(['commit', '-q', '-m', 'on the way']);
      end;
    else
      FPair.Do_('add -A');
      FPair.Run([Operation, '--continue']);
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
  if Options.Newer then
    Generator.SetUpNewer;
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
        // The numbers of changed lines can differ (docs/reports/DECISIONS.md D-11), see CheckPatch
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
