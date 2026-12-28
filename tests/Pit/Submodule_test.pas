unit Pit.Submodule_test;

interface

implementation

uses
  Pit.Harness,
  Pit.Twin,
  Puy.Testing,
  System.IOUtils,
  System.SysUtils;

const
  // lib has a submodule of its own, w has lib and two
  Start = '''
    git init -q in
    git -C in commit -q --allow-empty -m in1
    git init -q lib
    cd lib
    write l 'l1\n'
    git add l
    git commit -qm lib1
    git branch dev
    git submodule --quiet add ../in deep
    git commit -qm deep
    append l 'l2\n'
    git commit -qam lib2
    cd
    git init -q w
    cd w
    write f '1\n'
    git add f
    git commit -qm one
    git submodule add ../lib
    git submodule add -b dev --name second ../lib sub/two
    git commit -qm subs

    ''';

[Test]
procedure AddsAndUpdates;
begin
  TTwin.Create.Script(
    Start +
        '''
    git submodule
    git submodule add ../lib
    git submodule add ../lib f
    git submodule add --name ../evil ../lib ev
    git submodule add foo bar
    git submodule add ../nope x
    git submodule status --recursive
    git submodule status lib sub
    git submodule status nope
    git submodule status --cached
    git submodule foo
    cd
    git clone -q w c
    cd c
    git submodule status
    git submodule init lib
    git submodule init
    git submodule init
    git submodule update
    git submodule status
    git submodule update --init --recursive
    git submodule status --recursive
    git submodule foreach 'echo $name $sm_path $displaypath $sha1 $toplevel'
    git submodule foreach --recursive -q 'echo $name $displaypath'
    git submodule foreach echo a b
    git submodule foreach false
    cd c/sub
    git submodule status
    git submodule foreach 'echo $displaypath'
    git submodule update ../lib
    cd c
    git -C lib checkout -q HEAD~1
    git submodule status
    git submodule summary
    git submodule update
    git submodule update lib nope
    '''
  );
end;

[Test]
procedure ShowsWhatIsDifferentInside;
begin
  TTwin.Create.Script(
    Start +
        '''
    append lib/l 'x\n'
    git status
    git status -s
    git status --porcelain
    git diff
    git diff --raw
    git diff --stat
    git diff --submodule
    git diff --submodule=diff
    write lib/u 'u\n'
    git status
    git diff --ignore-submodules=none
    git diff --ignore-submodules=dirty
    git diff --ignore-submodules
    git status --ignore-submodules=untracked
    git status --ignore-submodules -s
    git -C lib checkout -q l
    git status
    git status -s
    git diff
    git -C lib commit -q --allow-empty -m 'new  one'
    git status
    git diff
    git diff --raw
    git diff --submodule
    git diff --submodule=diff
    git diff --submodule=short
    git diff --stat
    git submodule summary
    git submodule summary --files
    git submodule summary --cached
    git add lib
    git status
    git diff --cached
    git diff --cached --submodule
    git commit -qm bump
    git show --submodule
    git log --stat -1
    git -C lib reset -q --hard HEAD~2
    git diff --submodule
    git submodule summary
    git -C lib checkout -q -b side
    git -C lib commit -q --allow-empty -m side1
    git diff --submodule
    git submodule summary
    git config submodule.lib.ignore all
    git status -s
    git diff
    git config --unset submodule.lib.ignore
    git config -f .gitmodules submodule.lib.ignore dirty
    git status -s
    '''
  );
end;

[Test]
procedure RemovesAndRenames;
begin
  TTwin.Create.Script(
    Start +
        '''
    append lib/l 'x\n'
    git rm lib
    git -C lib checkout -q l
    git mv sub/two three
    git status
    git submodule status
    git commit -qm moved
    git diff HEAD~1
    git rm lib
    git status
    git commit -qm removed
    git checkout -q HEAD~1
    git submodule status
    git submodule update
    git submodule status
    rm three
    git status -s
    git submodule update three
    git submodule status
    git submodule deinit
    git submodule deinit lib
    git submodule status
    append three/l 'x\n'
    git submodule deinit three
    git submodule deinit -f three
    git submodule deinit --all
    git submodule update --init
    git submodule status
    '''
  );
end;

[Test]
procedure ChangesTheUrl;
begin
  TTwin.Create.Script(
    Start +
        '''
    git clone -q --bare @/lib ../lib2.git
    git submodule --quiet update --init --recursive
    git submodule set-url lib ../lib2.git
    git -C lib config remote.origin.url
    git submodule set-url nope x
    git submodule set-branch -b dev lib
    git submodule set-branch -d lib
    git submodule set-branch lib
    git config -f .gitmodules submodule.second.url ../lib2.git
    git submodule sync
    git submodule sync --recursive
    git submodule sync nope
    '''
  );
end;

[Test]
procedure UpdatesInOtherWays;
begin
  TTwin.Create.Script(
    Start +
        '''
    append ../lib/l 'l3\n'
    git -C ../lib commit -qam lib3
    git submodule update --remote lib
    git submodule status
    git submodule update --remote --merge sub/two
    git submodule status
    git commit -qam bumped
    git reset -q --hard HEAD~1
    git submodule update --checkout
    git submodule update --force
    git config submodule.lib.update none
    git submodule update
    git config submodule.lib.update '!echo ran'
    git -C lib checkout -q HEAD~1
    git submodule update
    git config submodule.lib.update '!false'
    git -C lib checkout -q HEAD~1
    git submodule update
    git config --unset submodule.lib.update
    git submodule update
    '''
  );
end;

[Test]
procedure GoesOnInSubmodules;
begin
  TTwin.Create.Script(
    Start +
        '''
    git submodule --quiet update --init --recursive
    git branch newer
    git -C lib checkout -q HEAD~1
    git commit -qam older
    git checkout --recurse-submodules newer
    git submodule status --recursive
    git status -s
    git switch --recurse-submodules main
    git submodule status --recursive
    git checkout -q --recurse-submodules main~2
    git status
    git -c submodule.recurse=true checkout main
    git submodule status --recursive
    git status -s
    append lib/l 'x\n'
    git checkout --recurse-submodules newer
    git status -s
    git checkout -f --recurse-submodules newer
    git status -s
    git reset --hard --recurse-submodules main
    git status -s
    git checkout main~2
    git status -s
    git checkout main
    git submodule update
    git status
    cd
    git clone -q --recurse-submodules w c
    git -C c submodule status --recursive
    git -C c config submodule.active
    git clone -q --recurse-submodules=lib w c3
    git -C c3 submodule status
    append lib/l 'l4\n'
    git -C lib commit -qam lib4
    git -C w/lib fetch -q
    git -C w/lib checkout -q origin/main
    git -C w commit -qam 'lib4'
    '''
  );
end;

[Test]
procedure MergesSubmodules;
begin
  TTwin.Create.Script(
    '''
    git init -q lib
    git -C lib commit -q --allow-empty -m lib1
    git init -q w
    cd w
    write f '1\n'
    git add f
    git commit -qm one
    git submodule --quiet add ../lib lib
    git commit -qm subs
    git checkout -q -b a
    git -C lib commit -q --allow-empty -m a1
    git commit -qam a1
    git checkout -q -b b
    git -C lib commit -q --allow-empty -m b1
    write g '2\n'
    git add g
    git commit -qam b1
    git checkout -q -b c a
    write h '3\n'
    git add h
    git commit -qm c1
    git merge b -m m1
    git status -s
    git ls-files -s
    git checkout -q -b d a
    git submodule update -q
    git -C lib commit -q --allow-empty -m d1
    git commit -qam d1
    git merge b -m m2
    git status
    git ls-files -s
    git diff
    git diff --cached
    git add lib
    git status -s
    git merge --abort
    git status -s
    git submodule status
    '''
  );
end;

[Test]
procedure TakesOverRepositories;
begin
  TTwin.Create.Script(
    '''
    git init -q w
    cd w
    git init -q s
    git add s
    git -C s commit -q --allow-empty -m x
    git add s
    git status
    git submodule status
    git commit -qm s
    git config -f .gitmodules submodule.s.path s
    git config -f .gitmodules submodule.s.url ./s
    git submodule absorbgitdirs
    git submodule absorbgitdirs
    git submodule status
    git add s/x
    '''
  );
end;

[Test]
procedure DistrustsWhatModulesFilesSay;
begin
  var Box := TSandbox.Create;
  Box.Git('', ['init', '-q', 'lib']);
  Box.Git('lib', ['commit', '-q', '--allow-empty', '-m', 'one']);
  Box.Git('', ['init', '-q', 'r']);
  Box.Git('r', ['commit', '-q', '--allow-empty', '-m', 'one']);
  // Another repository of the disk is only taken when the settings allow it
  var Outcome := Box.Pit('r', ['submodule', 'add', '../lib', 'sub']);
  Assert(Outcome.Code <> 0);
  Assert(Outcome.Error.Contains('transport ''file'' not allowed'), Outcome.Error);
  Assert(not DirectoryExists(Box.PathOf('r/.git/modules')));
  Outcome := Box.Pit(
    'r',
    ['-c', 'protocol.file.allow=always', 'submodule', 'add', '../lib', 'sub']
  );
  Assert(Outcome.Code = 0, Outcome.Error);
  Box.Pit('r', ['commit', '-q', '-m', 'sub']);
  var Good := Box.ReadFile('r/.gitmodules');

  // A command to run comes only from the settings of the user
  Box.WriteFile('r/.gitmodules', Good + #9'update = !touch evil'#10);
  Outcome := Box.Pit('r', ['submodule', 'update']);
  Assert(Outcome.Code = 128);
  Assert(Outcome.Error.Contains('invalid value for ''submodule.sub.update'''), Outcome.Error);
  Assert(not FileExists(Box.PathOf('r/sub/evil')));

  // Names that lead out of modules/, and what a program would take for an option
  Box.WriteFile('r/.gitmodules', Good.Replace('"sub"', '"../../evil"'));
  Outcome := Box.Pit('r', ['submodule', 'init']);
  Assert(Outcome.Error.Contains('ignoring suspicious submodule name: ../../evil'), Outcome.Error);
  Assert(Outcome.Code <> 0);
  Box.WriteFile('r/.gitmodules', Good.Replace('url = ../lib', 'url = -u../lib'));
  Outcome := Box.Pit('r', ['submodule', 'status']);
  Assert(Outcome.Error.Contains('may be interpreted as a command-line option'), Outcome.Error);

  // The files of a submodule survive when another file takes its place
  Box.WriteFile('r/.gitmodules', Good);
  Box.WriteFile('r/sub/precious', 'mine');
  Box.Pit('r', ['rm', '-q', '--cached', 'sub']);
  Box.Pit('r', ['commit', '-q', '-m', 'gone']);
  Assert(Box.Pit('r', ['reset', '-q', '--hard', 'HEAD~1']).Code = 0);
  Assert(Box.Pit('r', ['reset', '-q', '--hard', 'HEAD~1']).Code = 0);
  Assert(Box.ReadFile('r/sub/precious') = 'mine');
end;

[Test]
procedure PushesSubmodulesFirst;
begin
  var Box := TSandbox.Create;
  Box.Git('', ['init', '-q', '--bare', 'lib.git']);
  Box.Git('', ['init', '-q', '--bare', 'w.git']);
  Box.Git('', ['init', '-q', 'seed']);
  Box.Git('seed', ['commit', '-q', '--allow-empty', '-m', 'one']);
  Box.Git('seed', ['push', '-q', '../lib.git', 'main']);
  Box.Git('', ['clone', '-q', 'w.git', 'w']);
  var Allow: TArray<string> := ['-c', 'protocol.file.allow=always'];
  Assert(Box.Pit('w', Allow + ['submodule', '--quiet', 'add', '../lib.git', 'lib']).Code = 0);
  Box.Pit('w', ['commit', '-q', '-m', 'sub']);
  Assert(Box.Pit('w', ['push', '-q', 'origin', 'main']).Code = 0);
  Box.Pit('w/lib', ['commit', '-q', '--allow-empty', '-m', 'only here']);
  Box.Pit('w', ['commit', '-q', '-a', '-m', 'bump']);
  var Outcome := Box.Pit('w', ['push', '--recurse-submodules=check', 'origin', 'main']);
  Assert(Outcome.Code = 128);
  Assert(Outcome.Error.Contains('not be found on any remote:'#10'  lib'), Outcome.Error);
  Outcome := Box.Pit('w', ['push', '--recurse-submodules=on-demand', 'origin', 'main']);
  Assert(Outcome.Code = 0, Outcome.Error);
  Assert(Box.Git('lib.git', ['log', '-1', '--format=%s', 'main']).Text = 'only here');
  Assert(Box.Git('w.git', ['log', '-1', '--format=%s', 'main']).Text = 'bump');

  // A pull brings it into another clone
  Assert(Box.Pit('', Allow + ['clone', '-q', '--recurse-submodules', 'w.git', 'c']).Code = 0);
  Box.Pit('w/lib', ['commit', '-q', '--allow-empty', '-m', 'later']);
  Box.Pit('w', ['commit', '-q', '-a', '-m', 'again']);
  Assert(Box.Pit('w', ['push', '-q', '--recurse-submodules=on-demand']).Code = 0);
  Outcome := Box.Pit('c', ['fetch']);
  Assert(Outcome.Error.Contains('Fetching submodule lib'), Outcome.Error);
  Outcome := Box.Pit('c', ['pull', '-q', '--recurse-submodules']);
  Assert(Outcome.Code = 0, Outcome.Error);
  Assert(Box.Git('c/lib', ['log', '-1', '--format=%s']).Text = 'later');
  Assert(Box.Git('c', ['status', '--porcelain']).Text = '');
end;

end.
