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
    pit init -q in
    pit -C in commit -q --allow-empty -m in1
    pit init -q lib
    cd lib
    write l 'l1\n'
    pit add l
    pit commit -qm lib1
    pit branch dev
    pit submodule --quiet add ../in deep
    pit commit -qm deep
    append l 'l2\n'
    pit commit -qam lib2
    cd .
    pit init -q w
    cd w
    write f '1\n'
    pit add f
    pit commit -qm one
    pit submodule add ../lib
    pit submodule add -b dev --name second ../lib sub/two
    pit commit -qm subs

    ''';

[Test]
procedure AddsAndUpdates;
begin
  TTwin.Create.Run(
    Start +
        '''
    pit submodule
    pit submodule add ../lib
    pit submodule add ../lib f
    pit submodule add --name ../evil ../lib ev
    pit submodule add foo bar
    pit submodule add ../nope x
    pit submodule status --recursive
    pit submodule status lib sub
    pit submodule status nope
    pit submodule status --cached
    pit submodule foo
    cd .
    pit clone -q w c
    cd c
    pit submodule status
    pit submodule init lib
    pit submodule init
    pit submodule init
    pit submodule update
    pit submodule status
    pit submodule update --init --recursive
    pit submodule status --recursive
    pit submodule foreach 'echo $name $sm_path $displaypath $sha1 $toplevel'
    pit submodule foreach --recursive -q 'echo $name $displaypath'
    pit submodule foreach echo a b
    pit submodule foreach false
    cd c/sub
    pit submodule status
    pit submodule foreach 'echo $displaypath'
    pit submodule update ../lib
    cd c
    pit -C lib checkout -q HEAD~1
    pit submodule status
    pit submodule summary
    pit submodule update
    pit submodule update lib nope
    '''
  );
end;

[Test]
procedure ShowsWhatIsDifferentInside;
begin
  TTwin.Create.Run(
    Start +
        '''
    append lib/l 'x\n'
    pit status
    pit status -s
    pit status --porcelain
    pit diff
    pit diff --raw
    pit diff --stat
    pit diff --submodule
    pit diff --submodule=diff
    write lib/u 'u\n'
    pit status
    pit diff --ignore-submodules=none
    pit diff --ignore-submodules=dirty
    pit diff --ignore-submodules
    pit status --ignore-submodules=untracked
    pit status --ignore-submodules -s
    pit -C lib checkout -q l
    pit status
    pit status -s
    pit diff
    pit -C lib commit -q --allow-empty -m 'new  one'
    pit status
    pit diff
    pit diff --raw
    pit diff --submodule
    pit diff --submodule=diff
    pit diff --submodule=short
    pit diff --stat
    pit submodule summary
    pit submodule summary --files
    pit submodule summary --cached
    pit add lib
    pit status
    pit diff --cached
    pit diff --cached --submodule
    pit commit -qm bump
    pit show --submodule
    pit log --stat -1
    pit -C lib reset -q --hard HEAD~2
    pit diff --submodule
    pit submodule summary
    pit -C lib checkout -q -b side
    pit -C lib commit -q --allow-empty -m side1
    pit diff --submodule
    pit submodule summary
    pit config submodule.lib.ignore all
    pit status -s
    pit diff
    pit config --unset submodule.lib.ignore
    pit config -f .gitmodules submodule.lib.ignore dirty
    pit status -s
    '''
  );
end;

[Test]
procedure RemovesAndRenames;
begin
  TTwin.Create.Run(
    Start +
        '''
    append lib/l 'x\n'
    pit rm lib
    pit -C lib checkout -q l
    pit mv sub/two three
    pit status
    pit submodule status
    pit commit -qm moved
    pit diff HEAD~1
    pit rm lib
    pit status
    pit commit -qm removed
    pit checkout -q HEAD~1
    pit submodule status
    pit submodule update
    pit submodule status
    rm three
    pit status -s
    pit submodule update three
    pit submodule status
    pit submodule deinit
    pit submodule deinit lib
    pit submodule status
    append three/l 'x\n'
    pit submodule deinit three
    pit submodule deinit -f three
    pit submodule deinit --all
    pit submodule update --init
    pit submodule status
    '''
  );
end;

[Test]
procedure ChangesTheUrl;
begin
  TTwin.Create.Run(
    Start +
        '''
    pit clone -q --bare $ROOT/lib ../lib2.git
    pit submodule --quiet update --init --recursive
    pit submodule set-url lib ../lib2.git
    pit -C lib config remote.origin.url
    pit submodule set-url nope x
    pit submodule set-branch -b dev lib
    pit submodule set-branch -d lib
    pit submodule set-branch lib
    pit config -f .gitmodules submodule.second.url ../lib2.git
    pit submodule sync
    pit submodule sync --recursive
    pit submodule sync nope
    '''
  );
end;

[Test]
procedure UpdatesInOtherWays;
begin
  TTwin.Create.Run(
    Start +
        '''
    append ../lib/l 'l3\n'
    pit -C ../lib commit -qam lib3
    pit submodule update --remote lib
    pit submodule status
    pit submodule update --remote --merge sub/two
    pit submodule status
    pit commit -qam bumped
    pit reset -q --hard HEAD~1
    pit submodule update --checkout
    pit submodule update --force
    pit config submodule.lib.update none
    pit submodule update
    pit config submodule.lib.update '!echo ran'
    pit -C lib checkout -q HEAD~1
    pit submodule update
    pit config submodule.lib.update '!false'
    pit -C lib checkout -q HEAD~1
    pit submodule update
    pit config --unset submodule.lib.update
    pit submodule update
    '''
  );
end;

[Test]
procedure GoesOnInSubmodules;
begin
  TTwin.Create.Run(
    Start +
        '''
    pit submodule --quiet update --init --recursive
    pit branch newer
    pit -C lib checkout -q HEAD~1
    pit commit -qam older
    pit checkout --recurse-submodules newer
    pit submodule status --recursive
    pit status -s
    pit switch --recurse-submodules main
    pit submodule status --recursive
    pit checkout -q --recurse-submodules main~2
    pit status
    pit -c submodule.recurse=true checkout main
    pit submodule status --recursive
    pit status -s
    append lib/l 'x\n'
    pit checkout --recurse-submodules newer
    pit status -s
    pit checkout -f --recurse-submodules newer
    pit status -s
    pit reset --hard --recurse-submodules main
    pit status -s
    pit checkout main~2
    pit status -s
    pit checkout main
    pit submodule update
    pit status
    cd .
    pit clone -q --recurse-submodules w c
    pit -C c submodule status --recursive
    pit -C c config submodule.active
    pit clone -q --recurse-submodules=lib w c3
    pit -C c3 submodule status
    append lib/l 'l4\n'
    pit -C lib commit -qam lib4
    pit -C w/lib fetch -q
    pit -C w/lib checkout -q origin/main
    pit -C w commit -qam 'lib4'
    '''
  );
end;

[Test]
procedure MergesSubmodules;
begin
  TTwin.Create.Run(
    '''
    pit init -q lib
    pit -C lib commit -q --allow-empty -m lib1
    pit init -q w
    cd w
    write f '1\n'
    pit add f
    pit commit -qm one
    pit submodule --quiet add ../lib lib
    pit commit -qm subs
    pit checkout -q -b a
    pit -C lib commit -q --allow-empty -m a1
    pit commit -qam a1
    pit checkout -q -b b
    pit -C lib commit -q --allow-empty -m b1
    write g '2\n'
    pit add g
    pit commit -qam b1
    pit checkout -q -b c a
    write h '3\n'
    pit add h
    pit commit -qm c1
    pit merge b -m m1
    pit status -s
    pit ls-files -s
    pit checkout -q -b d a
    pit submodule update -q
    pit -C lib commit -q --allow-empty -m d1
    pit commit -qam d1
    pit merge b -m m2
    pit status
    pit ls-files -s
    pit diff
    pit diff --cached
    pit add lib
    pit status -s
    pit merge --abort
    pit status -s
    pit submodule status
    '''
  );
end;

[Test]
procedure TakesOverRepositories;
begin
  TTwin.Create.Run(
    '''
    pit init -q w
    cd w
    pit init -q s
    pit add s
    pit -C s commit -q --allow-empty -m x
    pit add s
    pit status
    pit submodule status
    pit commit -qm s
    pit config -f .gitmodules submodule.s.path s
    pit config -f .gitmodules submodule.s.url ./s
    pit submodule absorbgitdirs
    pit submodule absorbgitdirs
    pit submodule status
    pit add s/x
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

[Test]
procedure ClonesAsTheSuperproject;
begin
  TTwin.Create.Run(
    Start +
        '''
    cd .
    git clone -q w plain
    x? clone --recurse-submodules --reference w w c1
    x -C c1/lib count-objects -v
    x? clone -q --recurse-submodules --reference plain w c2
    x? clone -q --recurse-submodules --reference-if-able plain w c3
    x -C c3 submodule status
    x? clone -q --recurse-submodules --shallow-submodules file://$ROOT/w c4
    x -C c4/lib log --format=%s
    x -C c4/lib rev-parse --is-shallow-repository
    git -C in config uploadpack.allowFilter true
    git -C lib config uploadpack.allowFilter true
    git -C lib config uploadpack.allowAnySHA1InWant true
    git -C w config uploadpack.allowFilter true
    x? clone -q --recurse-submodules --filter=blob:none --also-filter-submodules file://$ROOT/w c5
    x -C c5/lib config remote.origin.partialCloneFilter
    x clone -q --also-filter-submodules w c6
    x? -c url.$ROOT/.insteadOf=zz: clone -q --recurse-submodules zz:w c7
    x -C c7 config submodule.lib.url

    '''
  );
end;

[Test]
procedure LooksIntoSubmodules;
begin
  TTwin.Create.Run(
    Start +
        '''
    git submodule --quiet update --init --recursive
    x ls-files --recurse-submodules
    x ls-files --recurse-submodules -s lib
    x ls-files --recurse-submodules sub/two/l
    x ls-files --recurse-submodules -m
    x ls-files --recurse-submodules --error-unmatch f
    git -C lib checkout -q --detach HEAD~2
    git commit -qam older
    write lib/l 'mine\n'
    x restore --recurse-submodules lib
    x diff
    x restore --recurse-submodules --source=HEAD~1 sub f
    x status -s
    git config status.submoduleSummary true
    git -C lib commit -q --allow-empty -m new
    x status
    git add lib
    git -C lib commit -q --allow-empty -m newer
    git -C lib commit -q --allow-empty -m newest
    x status
    git config status.submoduleSummary 1
    x status

    '''
  );
end;

[Test]
procedure ChecksTheSettingsOfOthers;
const
  Texts: array[0..10] of string = (
    '[submodule "../evil"]\n\tpath = a\n\turl = x\n',
    '[submodule "a"]\n\tpath = -a\n\turl = -u\n\tupdate = !cmd\n',
    '[submodule "a"\n',
    '[submodule "a"]\n\turl = http://a%0ab/x\n',
    '[submodule "a"]\n\turl = ./%0a\n',
    '[submodule "a"]\n\turl = https://\n',
    '[submodule "a"]\n\turl = https:///x\n',
    '[submodule "a"]\n\turl = ../:x\n',
    '[submodule "a"]\n\turl = ../../../..:x\n',
    '[submodule "a"]\n\turl = ../x\n\tupdate = rebase\n\tpath = a\n',
    '[submodule ""]\n\turl = x\n'
  );
begin
  for var Text in Texts do
    TTwin.Create.Run(
      string.Join(
        #10,
        [
          'git init -q .',
          'write .gitmodules ' + QuotedStr(Text),
          'git add .',
          'git commit -qm one',
          'x fsck',
          'x fsck --strict'
        ]
      )
    );
end;

end.
