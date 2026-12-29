unit Pit.Storage_test;

// The storage of objects together with work trees, submodules, replacements and reftables.

interface

implementation

uses
  Pit.Harness,
  Pit.Twin,
  Puy.Testing,
  System.SysUtils;

function Succeeds(const Outcome: TRunResult): string;
begin
  if Outcome.Code <> 0 then
    raise EMismatch.Create(Outcome.Output + Outcome.Error);
  Result := Outcome.Text;
end;

function Pit(const Box: TSandbox; const Folder, Line: string; const Input: string = ''): string;
begin
  var Outcome := Box.Pit(Folder, Line.Split([' ']), Input);
  if Outcome.Code <> 0 then
    raise EMismatch.Create(Line + #10 + Outcome.Output + Outcome.Error);
  Result := Outcome.Text;
end;

function MakeRepo(const Format: string): TSandbox;
begin
  Result := TSandbox.Create;
  Pit(Result, '', 'init -q --ref-format=' + Format + ' r');
  for var I := 1 to 4 do
  begin
    Result.Tick;
    Result.WriteFile('r/a/f', 'version ' + I.ToString);
    Pit(Result, 'r', 'add .');
    Pit(Result, 'r', 'commit -q -m c' + I.ToString);
  end;
end;

[TestCase('files')]
[TestCase('reftable')]
procedure RespectsReplacements(Format: string);
begin
  var Box := MakeRepo(Format);
  Pit(Box, 'r', 'commit-graph write --reachable --changed-paths');
  var Before := Pit(Box, 'r', 'log --format=%H/%s');
  Assert(Pit(Box, 'r', 'rev-list --count HEAD') = '4');
  // The second commit gets no parent and another message
  var Old := Pit(Box, 'r', 'rev-parse HEAD~2');
  var New := Pit(Box, 'r', 'commit-tree -m other HEAD~2^{tree}');
  var Lost := Pit(Box, 'r', 'rev-parse HEAD~3');
  Pit(Box, 'r', 'replace ' + Old + ' ' + New);
  for var Round := 1 to 3 do
  begin
    // The graph that is there says something else
    Assert(Pit(Box, 'r', 'rev-list --count HEAD') = '3');
    Assert(Pit(Box, 'r', 'log --format=%s') = 'c4'#10'c3'#10'other');
    Assert(Pit(Box, 'r', 'merge-base HEAD HEAD~2') = Old);
    Assert(Box.Pit('r', ['merge-base', '--is-ancestor', Lost, 'HEAD']).Code = 1);
    Assert(Pit(Box, 'r', '--no-replace-objects log --format=%H/%s') = Before);
    if Round = 1 then
      Pit(Box, 'r', 'gc -q --prune=now')
    else
    begin
      Pit(Box, 'r', 'pack-refs --all');
      Pit(Box, 'r', 'repack -a -d -f -q');
    end;
    // Both are kept, with all that they need
    Pit(Box, 'r', 'fsck --strict');
    for var Id in [Old, New, Lost] do
      Pit(Box, 'r', '--no-replace-objects cat-file -e ' + Id);
  end;
  // No graph is written that would hide them
  Pit(Box, 'r', 'commit-graph write --reachable');
  Assert(Pit(Box, 'r', 'rev-list --count HEAD') = '3');
  Pit(Box, 'r', 'replace -d ' + Old);
  Assert(Pit(Box, 'r', 'log --format=%H/%s') = Before);
  if Format = 'files' then
    Succeeds(Box.Git('r', ['fsck', '--strict']));
end;

[TestCase('files')]
[TestCase('reftable')]
procedure KeepsWhatOtherWorkTreesNeed(Format: string);
begin
  var Box := MakeRepo(Format);
  Pit(Box, 'r', 'worktree add -q --detach ../wt');
  // A commit that only HEAD of the other work tree has
  Box.WriteFile('wt/only-head', 'head');
  Pit(Box, 'wt', 'add .');
  Pit(Box, 'wt', 'commit -q -m head');
  var Head := Pit(Box, 'wt', 'rev-parse HEAD');
  // One that only its log has
  Box.WriteFile('wt/only-log', 'log');
  Pit(Box, 'wt', 'add .');
  Pit(Box, 'wt', 'commit -q -m log');
  var Logged := Pit(Box, 'wt', 'rev-parse HEAD');
  Pit(Box, 'wt', 'reset -q --hard HEAD^');
  // One of a reference that belongs to it
  var Bisected := Pit(Box, 'wt', 'commit-tree -m bisected HEAD^{tree}');
  Pit(Box, 'wt', 'update-ref refs/bisect/good ' + Bisected);
  // A file that only its index has
  Box.WriteFile('wt/only-index', 'index');
  Pit(Box, 'wt', 'add only-index');
  var Staged := Pit(Box, 'wt', 'rev-parse :only-index');
  // And one that nobody has
  var Garbage := Pit(Box, 'r', 'hash-object -w --stdin', 'garbage');
  var Folders: TArray<string> := ['r', 'wt', 'r'];
  for var Folder in Folders do
  begin
    Pit(Box, Folder, 'gc -q --prune=now');
    Pit(Box, Folder, 'repack -a -d -q');
    Pit(Box, Folder, 'prune');
    for var Id in [Head, Logged, Bisected, Staged] do
      Pit(Box, 'r', 'cat-file -e ' + Id);
    Assert(Box.Pit('r', ['cat-file', '-e', Garbage]).Code <> 0);
    Pit(Box, Folder, 'fsck --strict');
    Assert(Pit(Box, 'wt', 'status --short') = 'A  only-index');
  end;
  if Format = 'files' then
    Succeeds(Box.Git('wt', ['fsck', '--strict']));
end;

[Test]
procedure SparseInEachWorkTree;
begin
  TTwin.Create.Run(
    '''
    pit init -q w
    cd w
    write top '1\n'
    write a/f 'a\n'
    write b/f 'b\n'
    write c/d/f 'd\n'
    pit add .
    pit commit -qm one
    pit worktree add -q ../full
    pit sparse-checkout set a
    pit -C ../full status
    pit -C ../full sparse-checkout list
    pit -C ../full ls-files -t
    pit worktree add -q ../copy
    pit -C ../copy sparse-checkout list
    pit -C ../copy ls-files -t
    pit -C ../copy sparse-checkout set b
    pit sparse-checkout list
    pit ls-files -t
    pit -C ../full sparse-checkout set --no-cone 'c/*'
    pit -C ../full ls-files -t
    pit status
    pit -C ../copy status
    pit -C ../full status
    write ../copy/b/f 'more\n'
    pit -C ../copy commit -qam two
    pit merge -q copy
    pit ls-files -t
    pit -C ../full switch -q --detach copy
    pit -C ../full ls-files -t
    pit -C ../copy sparse-checkout disable
    pit sparse-checkout reapply
    pit ls-files -t
    pit -C ../copy ls-files -t

    '''
  );
end;

[Test]
procedure SparseInAWorkTreeOfABareRepository;
begin
  TTwin.Create.Run(
    '''
    git init -q s
    commit s one
    git clone -q --bare s b.git
    cd b.git
    pit worktree add -q ../wt
    cd wt
    pit sparse-checkout set nothing
    pit status
    pit ls-files -t
    pit sparse-checkout disable
    pit status
    pit -C ../b.git worktree list
    pit -C ../b.git log --oneline

    '''
  );
end;

[Test]
procedure SparseWithSubmodules;
begin
  TTwin.Create.Run(
    '''
    git init -q sub
    commit sub inner
    git init -q w
    cd w
    write a/f 'a\n'
    write b/f 'b\n'
    git submodule --quiet add ../sub b/lib
    git add .
    git commit -qm one
    pit status
    pit sparse-checkout set a
    x ls-files -t
    x status
    x diff
    append a/f 'more\n'
    pit commit -qam two
    x ls-files -s
    x status --short
    pit reset -q --hard HEAD^
    x status --short
    x submodule status
    pit sparse-checkout set b
    x ls-files -t
    x status --short
    x submodule status
    pit sparse-checkout disable
    x status

    '''
  );
end;

[Test]
procedure KeepsTreesWithSubmodules;
begin
  // The trees that the index remembers have to be the ones git makes
  var Twin := TTwin.Create;
  Twin.Run(
    '''
    git init -q sub
    commit sub inner
    git init -q w
    cd w
    write d/f 'a\n'
    git submodule --quiet add ../sub d/lib
    pit commit -qm one
    x write-tree
    commit d/lib more
    x status --short
    pit add d/lib
    x write-tree
    pit commit -qm two
    x rev-parse HEAD^{tree} HEAD^^{tree}
    pit checkout -q HEAD^
    x write-tree
    x status --short
    pit gc -q
    x diff HEAD
    pit fsck --strict

    '''
  );
end;

[Test]
procedure KeepsTreesOfTheIndex;
begin
  // No commit has them yet
  var Box := TSandbox.Create;
  Pit(Box, '', 'init -q r');
  Box.WriteFile('r/a', 'a');
  Box.WriteFile('r/d/b', 'b');
  Pit(Box, 'r', 'add .');
  var Tree := Pit(Box, 'r', 'write-tree');
  Pit(Box, 'r', 'gc -q --prune=now');
  Assert(Pit(Box, 'r', 'cat-file -t ' + Tree) = 'tree');
  Assert(Pit(Box, 'r', 'fsck --strict').IndexOf('dangling') < 0);
  Pit(Box, 'r', 'commit -q -m one');
  Assert(Pit(Box, 'r', 'rev-parse HEAD^{tree}') = Tree);
  // The empty tree too
  Pit(Box, 'r', 'rm -q -r .');
  Pit(Box, 'r', 'write-tree');
  Pit(Box, 'r', 'update-ref -d HEAD');
  Pit(Box, 'r', 'gc -q --prune=now');
  Succeeds(Box.Git('r', ['fsck', '--strict']));
end;

end.
