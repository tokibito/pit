unit Pit.Crossed_test;

// Commands that change commits and files, in repositories of a special kind: with a sparse
// checkout, other work trees, submodules, a history that is cut off, or references in a reftable.

interface

implementation

uses
  Pit.Harness,
  Pit.Twin,
  Puy.Testing,
  System.SysUtils;

const
  // Two branches that change the same lines
  History = '''
    write in/a '1\n2\n3\n4\n5\n6\n7\n8\n9\n'
    write out/a '1\n2\n3\n4\n5\n6\n7\n8\n9\n'
    write top 't\n'
    git add .
    git commit -m one
    git branch side
    write in/a '1\ntwo\n3\n4\n5\n6\n7\n8\n9\n'
    write out/a '1\ntwo\n3\n4\n5\n6\n7\n8\n9\n'
    git commit -a -m two
    write in/n 'n\n'
    git add .
    git commit -m three
    git checkout side
    write out/a '1\nzwei\n3\n4\n5\n6\n7\n8\n9\n'
    git commit -a -m s1
    write in/a '1\n2\n3\n4\n5\n6\n7\n8\nneun\n'
    git commit -a -m s2
    git checkout main

    ''';

// For a TTwin
function MadeBy(const Lines: string): string;
begin
  Result := '''
    git init -q -b main w
    cd w

    ''' + Lines;
end;

[Test]
procedure ChangesASparseCheckout;
begin
  // git 2.43 cannot stash with SHA-256
  if UsesSha256 then
    Exit;
  TPair.Create.Script(
    History +
        '''
    git sparse-checkout set in
    append in/a x\n
    git stash
    git status
    git stash pop
    git stash
    git checkout side
    git stash pop
    git ls-files -t
    git reset --hard
    git rebase main
    git status
    git ls-files -t
    write out/a '1\nT\n'
    git add --sparse out/a
    git rebase --continue
    git ls-files -t
    git bisect start HEAD HEAD~3
    git bisect good
    git ls-files -t
    git bisect reset
    git checkout main
    git cherry-pick side~1
    git ls-files -t
    git cherry-pick --abort
    git merge side
    git ls-files -t
    git reset --hard
    '''
  );
end;

[Test]
procedure ChangesASecondWorkTree;
begin
  if UsesSha256 then
    Exit;
  TTwin.Create.Run(
    MadeBy(History) +
        '''
    append top x\n
    x stash
    x worktree add second side
    x -C second stash list
    x -C second stash pop
    x -C second stash
    x -C second rebase main
    x status -s -uno
    write second/out/a 'solved\n'
    x -C second add .
    x -C second rebase --continue
    x -C second bisect start HEAD HEAD~3
    x -C second bisect bad
    x for-each-ref
    x bisect start main main~2
    x bisect reset
    x -C second bisect reset
    x -C second log --oneline
    x stash list
    x? rebase main side
    '''
  );
end;

[Test]
procedure LeavesSubmodulesAlone;
begin
  if UsesSha256 then
    Exit;
  TTwin.Create.Run(
    MadeBy(History) +
        '''
    git init -q sub
    write sub/f 1\n
    git -C sub add f
    git -C sub commit -m s1
    write sub/f 2\n
    git -C sub commit -a -m s2
    x -c advice.addEmbeddedRepo=false add sub
    x commit -m sub
    append sub/f m\n
    x stash
    append top x\n
    x stash
    x status -s
    x stash pop
    x reset -q --hard
    x rebase -f HEAD~2
    x status -s
    append top x\n
    x rebase --autostash -f HEAD~2
    x status -s
    '''
  );
end;

[Test]
procedure WorksWithAHistoryThatIsCutOff;
begin
  var Twin := TTwin.Create;
  Twin.Run(
    '''
    git init -q -b main a
    commit a 1
    commit a 2
    commit a 3
    commit a 4
    commit a 5
    commit a 6
    git clone -q --depth 4 file://$ROOT/a b
    cd b
    x bisect start HEAD HEAD~3
    x bisect good
    x bisect reset
    x rebase -f HEAD~2
    x log --format=%s
    x rebase --root
    x log --format=%s
    x status
    '''
  );
end;

[Test]
procedure KeepsStashesInAReftable;
begin
  // git 2.43 does not know the format, so pit is compared with itself
  var Box := TSandbox.Create;
  var Formats: TArray<string> := ['files', 'reftable'];
  var Seen: TArray<string> := [];
  for var Format in Formats do
  begin
    var Text := '';
    var Run: TProc<string> :=
        procedure(Line: string)
        begin
          var Outcome := Box.Pit(Format, Line.Split([' ']));
          Text := Text + Line + ' ' + Outcome.Code.ToString + #10 + Outcome.Output;
        end;
    Box.Pit('', ['init', '-q', '--ref-format=' + Format, Format]);
    Box.WriteFile(Format + '/a', '1'#10);
    Run('add a');
    Run('commit -qm one');
    Run('branch side');
    Box.WriteFile(Format + '/a', '2'#10);
    Run('commit -qam two');
    Box.WriteFile(Format + '/a', '3'#10);
    Run('stash');
    Box.WriteFile(Format + '/a', '4'#10);
    Run('stash');
    Run('stash list');
    Run('stash drop stash@{1}');
    Run('stash list');
    Run('checkout -q side');
    Box.WriteFile(Format + '/b', '1'#10);
    Run('add b');
    Run('commit -qm three');
    Box.WriteFile(Format + '/b', '2'#10);
    Run('rebase --autostash main');
    Run('status -s');
    Run('checkout -q -f main');
    Run('cherry-pick side');
    Run('stash pop');
    Run('reflog');
    Run('bisect start HEAD HEAD~2');
    Run('bisect reset');
    Run('for-each-ref');
    Run('fsck');
    Seen := Seen + [Text];
  end;
  for var I := 0 to 1 do
    Seen[I] := Seen[I].Replace(Formats[I], 'FORMAT');
  Assert(Length(Seen[0].Split([#10])) = Length(Seen[1].Split([#10])));
  Assert(Seen[1].Contains('stash@{0}: WIP on main'));
  Assert(Seen[1].Contains('stash drop stash@{1} 0'));
  Assert(Seen[1].Contains('stash pop 0'));
end;

[Test]
procedure SendsArchives;
begin
  // The hook of the other side of a push is in Hooks_test. Here only the reader is on one side
  var Box := TSandbox.Create;
  Box.Pit('', ['init', '-q', 'r']);
  Box.WriteFile('r/a', 'a'#10);
  Box.Pit('r', ['add', 'a']);
  Box.Pit('r', ['commit', '-qm', 'one']);
  var Service := '--exec=''' + PitProgram.Replace('\', '/') + ''' upload-archive';
  var Local := Box.Pit('r', ['archive', 'main']);
  var Sent := Box.Pit('r', ['archive', '--remote=.', Service, 'main']);
  Assert(Sent.Code = 0, Sent.Error);
  Assert(Sent.Output = Local.Output);
  Assert(Box.Pit('r', ['archive', '--remote=.', Service, 'HEAD~0']).Code = 1);
  Assert(Box.Pit('r', ['archive', '--remote=.', Service, '--add-file=a', 'main']).Code = 1);
  // git can ask pit too
  var Taken := Box.Git('r', ['archive', '--remote=.', Service, 'main']);
  Assert(Taken.Output = Local.Output, Taken.Error);
end;

end.
