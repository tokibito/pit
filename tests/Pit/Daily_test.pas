unit Pit.Daily_test;

// Stashing, cleaning, choosing hunks, interactive rebases, merges of several branches, bisecting
// and repeated resolutions.

interface

implementation

uses
  Pit.Harness,
  Puy.Testing,
  System.SysUtils;

// Runs a command with answers on the standard input, and compares the output and the state
procedure Answer(const Pair: TPair; const Args: TArray<string>; const Input: string);
begin
  Pair.CompareOutput := True;
  Pair.Run(Args, Input);
  Pair.Compare;
end;

function Numbers(First, Last: Integer; const Changes: TArray<string>): string; overload;
begin
  Result := '';
  for var I := First to Last do
  begin
    var Line := I.ToString;
    // `N=text`
    for var Change in Changes do
      if Change.StartsWith(I.ToString + '=') then
        Line := Change.Substring(Length(I.ToString) + 1);
    Result := Result + Line + #10;
  end;
end;

function Numbers(First, Last: Integer): string; overload;
begin
  Result := Numbers(First, Last, []);
end;

{ stash }

[Test]
procedure StashesAndBringsBack;
begin
  // git 2.43 cannot stash there
  if UsesSha256 then
    Exit;
  TPair.Create.Script(
    '''
    git stash
    write a '1\n2\n3\n4\n5\n6\n7\n8\n9\n'
    write b 'b\n'
    write s/c 'c\n'
    write .gitignore '*.o\n'
    git add .
    git commit -m one
    git stash
    git stash pop
    write a 'one\n2\n3\n4\n5\n6\n7\n8\n9\n'
    git add a
    append a 'ten\n'
    write 'new file' 'n\n'
    rm s/c
    git stash
    git stash list
    git stash show
    git stash show -p
    git show stash^2
    git status
    git stash pop --index
    git stash -u -m 'with 日本'
    git stash list
    git stash show -u
    git stash show --only-untracked -p
    git log --format='%p %s|%b' -n 5 stash^3
    write 'new file' 'in the way\n'
    git stash pop
    rm 'new file'
    git reset -q --hard
    git stash apply
    git stash drop
    git stash drop
    git stash push -k -- a
    git status
    git stash pop
    git stash push -- s
    git stash push nope
    git stash branch other
    git status -s
    write x.o o
    git stash -a -q
    git stash pop
    git stash foo
    git stash clear
    git stash list
    '''
  );
end;

[Test]
procedure StashesOnlySomeThings;
begin
  // git 2.43 cannot stash there
  if UsesSha256 then
    Exit;
  var Pair := TPair.Create;
  Pair.Script(
    '''
    write a '1\n2\n3\n4\n5\n6\n7\n8\n9\n'
    write b 'b\n'
    git add .
    git commit -m one
    write a 'one\n2\n3\n4\n5\n6\n7\n8\n9\n'
    git add a
    write a 'one\n2\n3\n4\n5\n6\n7\n8\nnine\n'
    git stash -S
    git stash show -p
    git status -s
    git stash drop
    git stash create
    git stash store -m noted HEAD
    write b 'b2\n'
    git stash save some words
    write b 'b3\n'
    git stash save -k more
    git stash list
    git stash drop stash@{1}
    git stash drop stash@{4}
    git stash pop 0
    git reset -q --hard
    '''
  );
  Pair.Write('a', Numbers(1, 30, ['3=three', '25=x']));
  Pair.Write('b', 'c'#10);
  Answer(Pair, ['stash', 'push', '-p', '-m', 'some'], 'y'#10'n'#10);
  Answer(Pair, ['stash', 'show', '-p'], '');
  Answer(Pair, ['stash', 'pop'], '');
  Answer(Pair, ['stash', '-p', '--no-keep-index'], 'n'#10'n'#10);
end;

[Test]
procedure KeepsAStashThatDoesNotFit;
begin
  // git 2.43 cannot stash there
  if UsesSha256 then
    Exit;
  TPair.Create.Script(
    '''
    write a '1\n2\n3\n'
    write b 'b\n'
    git add .
    git commit -m one
    write a '1\nmine\n3\n'
    write n 'n\n'
    git add n
    git stash
    write a '1\ntheirs\n3\n'
    git commit -am two
    git stash pop
    git status
    git diff
    git stash
    git add a
    git stash list
    git reset -q --hard
    git stash apply --index
    git reset -q --hard
    write a 'dirty\n'
    git stash pop
    git checkout a
    git rm -q a
    git commit -m gone
    git stash pop
    git status -s
    '''
  );
end;

{ clean }

[Test]
procedure Cleans;
begin
  var Pair := TPair.Create;
  Pair.Script(
    '''
    write a a
    write s/t t
    write .gitignore '*.o\nign/\n'
    git add .
    git commit -m one
    '''
  );
  var Options: TArray<string> := [
    'clean',
    'clean -n',
    'clean -n -d',
    'clean -f',
    'clean -f -d',
    'clean -f -d -x',
    'clean -f -d -X',
    'clean -f -X',
    'clean -f -x',
    'clean -f -d -e u -e *.o',
    'clean -n -d -x -e d',
    'clean -f u s',
    'clean -f d',
    'clean -f d/e/f',
    'clean -f -q -d',
    'clean -f -x -X',
    'clean -f -x s/*.o',
    '-c clean.requireForce=false clean'
  ];
  for var Line in Options do
  begin
    var Names: TArray<string> := [
      'u',
      'x.o',
      's/v',
      's/y.o',
      'd/e/f',
      'd/g.o',
      'ign/z',
      'o/only.o',
      'sp ace',
      '日'
    ];
    for var Name in Names do
      Pair.Write(Name, 'x');
    Pair.Script('mkdir empty/deep'#10'mkdir s/empty'#10'git ' + Line);
  end;
end;

[Test]
procedure AsksWhatToClean;
begin
  var Inputs: TArray<string> := [
    'c'#10,
    'z'#10#10'h'#10'q'#10,
    '4'#10'y'#10'n'#10#10'yes'#10,
    '2'#10'u long*'#10#10'1'#10,
    '3'#10'?'#10'1-3 -2'#10#10'c'#10,
    'f'#10'*'#10
  ];
  for var Input in Inputs do
  begin
    var Pair := TPair.Create;
    Pair.Script('write a a'#10'git add a'#10'git commit -m one');
    var Names: TArray<string> := ['u', 'v', 'd/x', 'a long name'];
    for var Name in Names do
      Pair.Write(Name, 'x');
    Answer(Pair, ['clean', '-d', '-i'], Input);
  end;
end;

{ Hunks }

[Test]
procedure ChoosesHunks;
begin
  var Pair := TPair.Create;
  Pair.Write('a', Numbers(1, 40));
  Pair.Write('gone', 'gone'#10);
  Pair.Write('run', 'x'#10);
  Pair.Write('last', 'no line break');
  Pair.Write('日 本', 'x'#10'y'#10);
  Pair.Script('git add .'#10'git commit -m one');
  Pair.Write('a', Numbers(1, 40, ['2=two', '4=four', '6=six'#10'6.5', '25=x', '38=y']));
  Pair.Remove('gone');
  Pair.SetMode('run', '755');
  Pair.Write('last', 'no line break'#10);
  Pair.Write('日 本', 'x'#10'Y'#10);
  Pair.Write('new', 'new'#10);
  var Inputs: TArray<string> := [
    '',
    'q'#10,
    '?'#10'n'#10'y'#10'n'#10'y'#10'n'#10'y'#10'n'#10,
    's'#10'y'#10'n'#10'y'#10'n'#10'y'#10,
    'j'#10'k'#10'J'#10'K'#10'g 3'#10'/two'#10'y'#10'q'#10,
    'a'#10'd'#10'a'#10,
    'g'#10'2'#10's'#10'z'#10#10'g 9'#10'/nope'#10'n'#10'd'#10'q'#10
  ];
  for var Input in Inputs do
  begin
    Answer(Pair, ['add', '-p'], Input);
    Answer(Pair, ['diff', '--cached'], '');
    Answer(Pair, ['reset', '-q'], '');
  end;
  Answer(Pair, ['commit', '-p', '-m', 'some', 'a'], 'n'#10'y'#10'n'#10);
  Answer(Pair, ['show'], '');
  Answer(Pair, ['commit', '-p', '-m', 'none'], 'q'#10);
end;

[Test]
procedure TakesHunksBack;
begin
  var Commands: TArray<string> := [
    'checkout -p',
    'checkout -p HEAD',
    'checkout -p HEAD~',
    'checkout -p HEAD~ -- a',
    'restore -p',
    'restore -p -S',
    'restore -p -S -W',
    'restore -p -s HEAD~',
    'restore -p -S -s HEAD~',
    'reset -p',
    'reset -p HEAD~',
    'stash -p'
  ];
  for var Line in Commands do
  begin
    // git 2.43 cannot stash there
    if UsesSha256 and Line.StartsWith('stash') then
      Continue;
    var Pair := TPair.Create;
    Pair.Write('a', Numbers(1, 40));
    Pair.Write('gone', 'gone'#10);
    Pair.Script('git add .'#10'git commit -m one');
    Pair.Write('a', Numbers(1, 40, ['3=three', '35=x']));
    Pair.Script('git commit -am two');
    Pair.Write('a', Numbers(1, 40, ['3=three', '4=four', '35=x', '36=y']));
    Pair.Script('git add a');
    Pair.Write('a', Numbers(1, 40, ['3=three', '4=four', '5=five', '35=x', '36=y', '37=z']));
    Pair.Remove('gone');
    Answer(Pair, Line.Split([' ']), '?'#10'n'#10'y'#10'y'#10);
    Answer(Pair, ['diff'], '');
  end;
end;

[Test]
procedure EditsHunks;
begin
  var Edits: TArray<string> := [
    SedInPlace('s/three/TRE/'),
    SedInPlace('/^+three/d'),
    SedInPlace('d'),
    SedInPlace('s/^-3/-other/')
  ];
  for var Edit in Edits do
  begin
    var Pair := TPair.Create;
    Pair.Write('a', Numbers(1, 40));
    Pair.Script('git add .'#10'git commit -m one');
    Pair.Write('a', Numbers(1, 40, ['3=three', '35=x']));
    Pair.Sandbox.SetVariable('GIT_EDITOR', Edit);
    Answer(Pair, ['add', '-p'], 'e'#10'n'#10'y'#10);
    Answer(Pair, ['diff', '--cached'], '');
    Answer(Pair, ['checkout', '-p'], 'e'#10'n'#10'n'#10);
  end;
end;

[Test]
procedure HasAMenu;
begin
  var Pair := TPair.Create;
  Pair.Write('a', Numbers(1, 30));
  Pair.Write('b', 'b'#10);
  Pair.Write('d/c', 'c'#10);
  Pair.Script('git add .'#10'git commit -m one');
  Pair.Write('a', Numbers(1, 30, ['2=two', '20=x']));
  Pair.Write('b', 'b2'#10);
  Pair.Remove('d/c');
  Pair.Write('new', 'n'#10);
  Pair.Script('git add b');
  Answer(Pair, ['add', '-i'], 's'#10'u'#10'1-3 -2'#10#10'h'#10'?'#10'x'#10'q'#10);
  Answer(Pair, ['add', '-i'], 'r'#10'*'#10#10'a'#10'n'#10#10'd'#10'1'#10);
  Answer(Pair, ['add', '-i'], 'p'#10'1'#10#10'y'#10'n'#10'7'#10);
end;

{ rebase -i }

function MakeHistory: TPair; forward;
procedure RebaseWith(const Pair: TPair; const Lines: string; const Options: string = ''); forward;

[Test]
procedure SurvivesAnEditorThatFails;
begin
  var Pair := MakeHistory;
  Pair.Sandbox.SetVariable('GIT_EDITOR', 'false');
  RebaseWith(Pair, 'pick @3'#10'squash @0'#10'squash @1'#10);
  for var I := 1 to 4 do
  begin
    Answer(Pair, ['rebase', '--continue'], '');
    Answer(Pair, ['rebase', '--skip'], '');
    Answer(Pair, ['status'], '');
  end;
end;

[Test]
procedure KeepsUntrackedFilesWhenItGoesBack;
begin
  var Pair := MakeHistory;
  // d comes only with the last commit
  RebaseWith(Pair, 'pick @3'#10'edit @2'#10'pick @0'#10);
  Pair.Script(
    '''
    write d 'mine'
    git rebase --abort
    git status
    '''
  );
  Assert('mine' = Pair.Sandbox.ReadFile('p/d'));
  Pair.Remove('d');
  Pair.Ok('rebase --abort');
end;

// The history that the lists below are about: up is where they start, and 4 is the first commit
function MakeHistory: TPair;
begin
  Result := TPair.Create;
  Result.Script(
    '''
    write base 'b\n'
    git add .
    git commit -m base
    git branch up
    write a '1\n2\n3\n'
    git add .
    git commit -m 'A one'
    write a '1\nX\n3\n'
    git commit -am 'to X\n\nwith a body'
    write a '1\nY\n3\n'
    git commit -am 'to Y'
    write d 'd\n'
    git add .
    git commit -m D
    git tag old
    '''
  );
  Result.Sandbox.SetVariable('GIT_EDITOR', SedInPlace('1s/^/+/'));
end;

// Runs a rebase with the list. `@4` stands for the commit old~4 with its subject
procedure RebaseWith(const Pair: TPair; const Lines: string; const Options: string = '');
begin
  var Text := Lines;
  for var I := 0 to 3 do
    Text := Text.Replace(
      '@' + I.ToString,
      Pair.Sandbox.Git('g', ['log', '-1', '--format=%h %s', 'old~' + I.ToString]).Text
    );
  Pair.Sandbox.WriteFile('todo', Text);
  Pair.Sandbox.SetVariable(
    'GIT_SEQUENCE_EDITOR',
    'cp ''' + Pair.Sandbox.PathOf('todo') + ''''
  );
  Answer(Pair, ('rebase -i' + Options + ' up').Split([' ']), '');
  Answer(Pair, ['status'], '');
end;

[TestCase('pick @3\nsquash @2\nreword @1\nedit @0\n')]
[TestCase('pick @3\nfixup @2\nfixup @1\npick @0\n')]
[TestCase('pick @3\nfixup -C @2\nsquash @1\ndrop @0\n')]
[TestCase('p @3\nf -c @2\nx echo hello\nb\nr @1\n')]
[TestCase('r @0\np @3\ne @2\nf @1\n')]
[TestCase('label here\npick @3\nlabel a\nreset here\npick @0\nmerge a # two at once\n')]
[TestCase('exec false\npick @3\nexec touch new && git add new\npick @2\n')]
[TestCase('pick @3\n')]
[TestCase('noop\n')]
[TestCase('# nothing\n')]
[TestCase('bogus\npick\npick nope\n')]
[TestCase('fixup @3\n')]
procedure RebasesByAList(const List: string);
begin
  var Pair := MakeHistory;
  RebaseWith(Pair, List.Replace('\n', #10));
  for var I := 1 to 3 do
  begin
    Answer(Pair, ['rebase', '--continue'], '');
    Answer(Pair, ['status'], '');
  end;
  Answer(Pair, ['log', '--format=%h %at %B'], '');
  Pair.Fsck;
end;

[TestCase('pick @3\npick @1\npick @2\npick @0\n', '--continue')]
[TestCase('pick @3\npick @1\npick @2\npick @0\n', '--skip')]
[TestCase('pick @3\npick @1\npick @2\npick @0\n', '--abort')]
[TestCase('pick @3\nsquash @1\nsquash @0\nsquash @2\n', '--continue')]
[TestCase('pick @3\nsquash @1\nsquash @0\nsquash @2\n', '--skip')]
[TestCase('pick @3\nsquash @1\nsquash @0\nsquash @2\n', '--abort')]
[TestCase('pick @3\nsquash @0\nsquash @1\n', '--continue')]
[TestCase('pick @3\nsquash @0\nsquash @1\n', '--skip')]
[TestCase('pick @3\nsquash @0\nsquash @1\n', '--abort')]
[TestCase('pick @3\nfixup @0\nfixup @1\npick @2\n', '--continue')]
[TestCase('pick @3\nfixup @0\nfixup @1\npick @2\n', '--skip')]
[TestCase('pick @3\nfixup @0\nfixup @1\npick @2\n', '--abort')]
[TestCase('reword @2\npick @3\n', '--continue')]
[TestCase('reword @2\npick @3\n', '--skip')]
[TestCase('reword @2\npick @3\n', '--abort')]
procedure StopsForConflicts(const List, Verb: string);
begin
  var Pair := MakeHistory;
  RebaseWith(Pair, List.Replace('\n', #10));
  for var I := 1 to 4 do
  begin
    Answer(Pair, ['rebase', '--continue'], '');
    if Verb = '--continue' then
    begin
      Pair.Write('a', '1'#10'solved ' + I.ToString + #10'3'#10);
      Answer(Pair, ['add', 'a'], '');
    end;
    Answer(Pair, ['rebase', Verb], '');
    Answer(Pair, ['status'], '');
  end;
  Answer(Pair, ['log', '--format=%h %at %B'], '');
  Pair.Fsck;
end;

[Test]
procedure ChangesACommitInTheMiddle;
begin
  var Pair := MakeHistory;
  RebaseWith(Pair, 'pick @3'#10'edit @2'#10'pick @1'#10'edit @0'#10);
  Pair.Script(
    '''
    write more m
    git add more
    git rebase --continue
    git status
    write a 'other\n'
    git add a
    git commit --amend -m amended
    write d 'in the way'
    git status
    git rebase --continue
    git status
    git rebase --abort
    git status
    '''
  );
  RebaseWith(Pair, 'edit @2'#10'pick @1'#10);
  Pair.Script(
    '''
    git rebase --abort
    '''
  );
  RebaseWith(Pair, 'pick @3'#10'edit @2'#10'pick @1'#10);
  Pair.Script(
    '''
    git reset HEAD~
    git status
    git add a
    git commit -m half
    git status
    git rebase --continue
    git log --format=%s
    '''
  );
end;

[Test]
procedure SquashesByTheSubjects;
begin
  var Pair := MakeHistory;
  Pair.Sandbox.SetVariable('GIT_EDITOR', 'true');
  Pair.Sandbox.SetVariable('GIT_SEQUENCE_EDITOR', 'sed -n ''1,/^$/p''');
  Pair.Script(
    '''
    write e 1
    git add e
    git commit --fixup HEAD
    write d 'd2\n'
    git commit -a --squash old -m 'more words'
    git commit --allow-empty --fixup=amend:old~2
    git commit --fixup=reword:old
    git commit --fixup nope
    git commit --fixup old --squash old
    git commit --fixup=reword:old -m x
    git log --format=%B
    git tag fixes
    git rebase -i --autosquash up
    git log --format=%B
    git reset -q --hard fixes
    git rebase --autosquash up
    git log --format='%h %B'
    git reset -q --hard old
    git rebase -i -x 'echo one' --exec 'echo two' up
    git rebase --exec false up
    git status
    git rebase --edit-todo
    git rebase --quit
    git checkout -q main
    git rebase --reschedule-failed-exec -x false up
    git rebase --abort
    git rebase -i --root
    git rebase -f --root
    git log --format=%h
    git rebase -i --onto up old~1
    git log --format='%h %s'
    git rebase --signoff -f up
    git log -1 --format=%B
    '''
  );
  Pair.Sandbox.SetVariable('GIT_SEQUENCE_EDITOR', SedInPlace('1d'));
  Pair.Script(
    '''
    git -c rebase.missingCommitsCheck=warn rebase -i up
    git reset -q --hard old
    git -c rebase.missingCommitsCheck=error rebase -i up
    git status
    git rebase --abort
    '''
  );
end;

[Test]
procedure RebasesMerges;
begin
  var Pair := TPair.Create;
  Pair.Sandbox.SetVariable('GIT_SEQUENCE_EDITOR', 'sed -n ''/^#/!p''');
  Pair.Script(
    '''
    write base b
    git add .
    git commit -m base
    git checkout -q -b side
    write s 's\n'
    git add .
    git commit -m 'S one'
    write s2 s
    git add .
    git commit -m 'S two'
    git checkout -q -b third main
    write t t
    git add .
    git commit -m T
    git checkout -q main
    write a a
    git add .
    git commit -m A
    git merge --no-ff -m 'Merge some, side: stuff' side
    write a2 a
    git add .
    git commit -m A2
    git merge --no-ff third
    git branch mid
    write z z
    git add .
    git commit -m Z
    git checkout -q -b up main~4
    write u u
    git add .
    git commit -m U
    git checkout -q main
    git tag old
    git rebase -i --rebase-merges up
    git log --format='%h %p %s'
    git reset -q --hard old
    git rebase -r --update-refs up
    git log --format='%h %p %s'
    git reset -q --hard old
    git rebase -i --update-refs up
    git reset -q --hard old
    git rebase -i -r --root
    git rebase -i -r side
    git reset -q --hard old
    git checkout -q third
    write s 'other\n'
    git add s
    git commit -m conflict
    git checkout -q main
    git merge third
    write s 'both\n'
    git add s
    git commit -m resolved
    git rebase -r up
    git status -s
    write s 'again\n'
    git add s
    git rebase --continue
    git log --format='%h %p %s'
    '''
  );
end;

// What one program has started the other one can finish
[Test]
procedure SharesARebaseWithGit;
begin
  var List := 'pick @3'#10'squash @0'#10'squash @1'#10'exec true'#10'break'#10'reword @2'#10;
  for var PitStarts := False to True do
  begin
    var Pair := MakeHistory;
    // Both directories by the same program
    var Text := List;
    for var I := 0 to 3 do
      Text := Text.Replace(
        '@' + I.ToString,
        Pair.Sandbox.Git('g', ['rev-parse', 'old~' + I.ToString]).Text
      );
    Pair.Sandbox.WriteFile('todo', Text);
    Pair.Sandbox.SetVariable(
      'GIT_SEQUENCE_EDITOR',
      'cp ''' + Pair.Sandbox.PathOf('todo') + ''''
    );
    var Steps: TArray<string> := [
      'rebase -i up',
      'add a',
      'rebase --continue',
      'rebase --continue',
      'add a',
      'rebase --continue'
    ];
    var IsPit := PitStarts;
    for var Step in Steps do
    begin
      if Step = 'add a' then
        Pair.Write('a', '1'#10'solved'#10'3'#10);
      Pair.Sandbox.Tick;
      var Args := Step.Split([' ']);
      Pair.Sandbox.Git('g', Args);
      if IsPit then
        Pair.Sandbox.Pit('p', Args)
      else
        Pair.Sandbox.Git('p', Args);
      IsPit := not IsPit;
      Pair.Compare;
    end;
    Assert(not Pair.Has('.git/rebase-merge/done'), 'the rebase is not finished');
  end;
end;

{ Autostash }

[Test]
procedure PutsChangesAside;
begin
  TPair.Create.Script(
    '''
    write a '1\n2\n3\n'
    write b 'b\n'
    git add .
    git commit -m one
    git checkout -q -b other
    write c c
    git add c
    git commit -m c
    git checkout -q main
    write e e
    git add e
    git commit -m e
    write b 'dirty\n'
    write n n
    git add n
    git rebase --autostash other
    git status -s
    git rebase --autostash other
    git stash list
    git -c rebase.autostash=true rebase --no-autostash other
    git merge --autostash other
    git checkout -q -b more HEAD~
    write c conflict
    git add c
    git commit -m clash -- c
    git merge --autostash main
    git merge --abort
    git status -s
    git checkout -q main~2
    write c again
    git add c
    git commit -m clash2 -- c
    git -c merge.autostash=true merge main
    git status
    git add c
    git commit -m merged
    git status -s
    git stash list
    write a 'x\n'
    git merge --autostash main
    git reset -q --hard
    write b 'dirty\n'
    git rebase --autostash HEAD~ main
    git status -s
    '''
  );
end;

[Test]
procedure GivesChangesBackAfterAFailure;
begin
  var Pair := TPair.Create;
  Pair.Script(
    '''
    write a a
    write b b
    git add .
    git commit -m one
    git checkout -q -b s
    write n n
    git add n
    git commit -m n
    git checkout -q main
    write n untracked
    write b dirty
    git? merge --autostash s
    git status -s
    write c c
    git add c
    git commit -m c -- c
    git merge --autostash s
    git merge --autostash --ff-only s
    git rebase --autostash s
    git rebase --autostash nope
    git stash list
    rm n
    git merge --autostash --squash s
    git status -s
    git reset -q --hard
    git stash list
    git stash pop
    '''
  );
  Pair.Sandbox.SetVariable('GIT_SEQUENCE_EDITOR', 'false');
  Pair.Script(
    '''
    git rebase -i --autostash s
    git status -s
    git stash list
    '''
  );
end;

{ Several at once }

[Test]
procedure MergesSeveralBranches;
begin
  TPair.Create.Script(
    '''
    write f '1\n2\n3\n4\n5\n6\n7\n8\n9\n'
    write g g
    git add .
    git commit -m base
    git checkout -q -b a
    write f 'A\n2\n3\n4\n5\n6\n7\n8\n9\n'
    git commit -am a
    git checkout -q -b b main
    write f '1\n2\n3\n4\nB\n6\n7\n8\n9\n'
    git commit -am b
    git checkout -q -b c main
    write new n
    git add new
    git commit -m c
    git checkout -q -b clash main
    write f 'other\n2\n3\n4\n5\n6\n7\n8\n9\n'
    git commit -am clash
    git checkout -q main
    git merge a b c
    git log --format='%h %p %s'
    git reset -q --hard HEAD^1~1
    write m m
    git add m
    git commit -m m
    git tag -a -m 'about b' tagged b
    git merge a tagged c^0 main
    git log -1 --format='%p %B'
    git reset -q --hard HEAD^1
    git merge a clash b
    git status -s
    write g dirty
    git merge --no-commit a b
    git status
    git merge --abort
    git status -s
    write f dirty
    git merge a b
    git checkout f
    git merge --squash a c
    git status -s
    git reset -q --hard
    git merge -s ours a clash
    git log -1 --format='%p %B'
    git show --stat
    git merge -s octopus c
    git merge -s bogus b
    git merge nope a
    git merge a c
    '''
  );
end;

{ bisect }

[Test]
procedure FindsTheFirstBadCommit;
begin
  var Pair := TPair.Create;
  var Script := '';
  for var I := 1 to 12 do
  begin
    Script := Script + 'write n ' + I.ToString + #10;
    if I = 7 then
      Script := Script + 'write bug x'#10;
    if I mod 4 = 0 then
      Script := Script + 'write d/third ' + I.ToString + #10;
    Script := Script + 'git add .'#10'git commit -q -m c' + I.ToString + #10;
  end;
  Pair.Script(Script);
  Pair.Script(
    '''
    git tag first HEAD~11
    git bisect start
    git bisect bad
    git bisect good first
    git status
    git bisect good
    git bisect bad
    git bisect log
    git bisect view --oneline
    git bisect good
    git bisect bad
    git bisect reset
    git status
    git bisect start main first
    git bisect run test ! -f bug
    git bisect log
    git bisect reset
    git bisect start --term-old fast --term-new slow main first
    git bisect terms
    git bisect slow
    git bisect bad
    git bisect fast
    git bisect reset
    git bisect start main first -- d
    git bisect good
    git bisect bad
    git bisect reset
    git bisect start first main
    git bisect good
    git bisect start main first
    git bisect skip first..main
    git bisect reset HEAD
    git checkout -q main
    git bisect start main first
    git bisect run false
    git bisect reset
    git checkout -q -b side first
    write s s
    git add s
    git commit -m side
    git bisect start main side
    git bisect good
    git bisect reset
    git bisect start main side
    git bisect bad
    git bisect reset
    git bisect start --no-checkout main first
    git bisect bad
    git bisect reset
    git bisect reset
    git bisect log
    '''
  );
end;

{ rerere }

[Test]
procedure RepeatsResolutions;
begin
  TPair.Create.Script(
    '''
    git config rerere.enabled true
    write 'f 1' '1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n'
    git add .
    git commit -m base
    git checkout -q -b x
    write 'f 1' '1\n2\nx\n4\n5\n6\n7\n8\n9\n10\nxx\n12\n'
    git commit -am x
    git checkout -q -b y main
    write 'f 1' '1\n2\ny\n4\n5\n6\n7\n8\n9\n10\nyy\n12\n'
    git commit -am y
    git merge x
    git rerere status
    git rerere diff
    git rerere remaining
    write 'f 1' '1\n2\nxy\n4\n5\n6\n7\n8\n9\n10\nxxyy\n12\n'
    git rerere
    git rerere status
    git add .
    git commit -m merged
    git reset -q --hard HEAD~
    git merge x
    git status -s
    git merge --abort
    git checkout -q x
    git merge --rerere-autoupdate y
    git status -s
    git merge --abort
    git rebase y
    git rebase --abort
    git cherry-pick y
    git rerere forget .
    git rerere status
    git cherry-pick --abort
    git merge y
    git rerere clear
    git rerere gc
    git rerere bogus
    '''
  );
end;

[Test]
procedure WorksWithSha256;
begin
  var Pair := TPair.Create(['--object-format=sha256']);
  Pair.Script(
    '''
    git config rerere.enabled true
    write a '1\n2\n3\n'
    git add .
    git commit -m base
    git branch up
    write a '1\nx\n3\n'
    write u u
    git commit -qam x
    write a '1\ny\n3\n'
    git commit -qam y
    write b b
    git add b
    git commit -qm b
    git tag old
    git rebase -i -r -x true up
    git rebase --onto up HEAD~2
    git rerere status
    write a '1\nz\n3\n'
    git add a
    git rebase --continue
    git checkout -q -b c up
    write c c
    git add c
    git commit -qm c
    git merge up main c
    git merge old c
    git bisect start HEAD up
    git bisect good
    git bisect reset
    '''
  );
end;

end.
