unit Pit.Transfer_test;

// Repositories that exchange objects: over a path, over ssh with a program in its place, as
// shallow and partial clones, and with bundles.

interface

implementation

uses
  Pit.Harness,
  Pit.Platform,
  Pit.Twin,
  Puy.Process,
  Puy.Testing,
  System.IOUtils,
  System.SysUtils;

const
  Source = '''
    git init -q src
    commit src 1
    commit src 2
    commit src 3
    commit src 4
    commit src 5
    git -C src tag -am t v1 HEAD~2
    git -C src tag light HEAD~1
    git -C src branch side HEAD~1
    git -C src branch other HEAD~3

    ''';

procedure Play(const Script: string);
begin
  TTwin.Create.Run(Source + Script);
end;

[Test]
procedure ClonesPaths;
begin
  Play(
    '''
    x clone src c1
    state c1
    x clone file://$ROOT/src c2
    state c2
    x clone --bare src
    state src.git
    x clone --mirror src m
    state m
    x clone -s src sh
    state sh
    x clone --no-hardlinks src nh
    state nh
    x clone -b side --single-branch src sb
    state sb
    x clone -b v1 src tg
    state tg
    x clone -b nope src nn
    x clone --no-tags src nt
    state nt
    x clone -o up src ou
    state ou
    x clone -n src nc
    state nc
    x clone -c foo.bar=1 -c remote.origin.fetch=+refs/x/*:refs/x/* src cc
    state cc
    x clone --separate-git-dir sepg src sep
    state sep
    x clone --mirror --single-branch src ms
    state ms
    x clone src 'sp ace/日本'
    state 'sp ace/日本'
    x clone nope
    x clone src c1
    x clone
    '''
  );
end;

[Test]
procedure ClonesHeadsOfOtherKinds;
begin
  Play(
    '''
    git -C src switch -q --detach side
    x clone src de
    state de
    commit src 6
    x clone file://$ROOT/src df
    state df
    git init -q em
    x clone em em2
    state em2
    x clone file://$ROOT/em em3
    state em3
    git -C src symbolic-ref HEAD refs/heads/none
    x clone src no
    state no
    '''
  );
end;

[Test]
procedure BorrowsObjects;
begin
  Play(
    '''
    x clone --reference src file://$ROOT/src rf
    state rf
    x clone --reference nope src rf2
    x clone --reference-if-able nope src rf3
    x clone --reference src --dissociate file://$ROOT/src ds
    state ds
    x clone -s rf chain
    state chain
    x -C chain log --oneline
    commit chain own
    x -C chain gc -q
    x -C chain fsck
    x -C chain count-objects
    state chain
    '''
  );
end;

[Test]
procedure FetchesReferences;
begin
  Play(
    '''
    git clone -q src c1
    git -C c1 config remote.origin.url ../src
    cd c1
    x fetch
    x fetch -v
    cd .
    commit src 6
    git -C src tag new
    git -C src tag -f -am new v1
    git -C src branch new
    git -C src branch a-name-that-is-rather-long
    git -C src update-ref refs/heads/side side~2
    git -C src update-ref refs/other/x HEAD
    cd c1
    x fetch
    state .
    x fetch --tags
    x fetch --tags -f
    x fetch origin main:foo +side:bar refs/other/x:refs/other/y
    x fetch origin new
    state .
    x fetch -a origin side
    x fetch origin main:main
    x fetch -u origin main:main
    x fetch origin side:foo
    x fetch origin nope
    x fetch nope
    x fetch origin 'refs/heads/*:refs/q/*' '^refs/heads/new'
    state .
    x fetch --refmap= origin side
    x fetch --refmap=refs/heads/*:refs/rr/* origin side
    git -C ../src branch -D new side
    git -C ../src branch new/sub
    git -C ../src tag -d light
    x fetch
    x fetch -p
    state .
    x fetch -p --prune-tags
    state .
    x fetch --porcelain -v
    x fetch ../src
    x fetch ../src main new/sub
    state .
    x fetch origin tag v1
    x fetch origin tag nope
    x fetch --set-upstream origin new/sub
    state .
    x? fetch origin a:b:c
    x? fetch --bogus
    '''
  );
end;

[Test]
procedure FetchesFromSeveral;
begin
  Play(
    '''
    git clone -q src c1
    cd c1
    git config remote.origin.url ../src
    git remote add two ../src
    git remote add bad ../bad
    git config remotes.g 'two origin'
    git config remote.two.skipFetchAll true
    commit ../src 6
    x? fetch --all
    x fetch g
    state .
    x fetch --multiple two origin
    x fetch --multiple zz
    x fetch --all x
    x remote update g
    '''
  );
end;

[Test]
procedure Pushes;
begin
  TTwin.Create.Run(
    '''
    git init -q --bare r1
    git clone -q r1 q
    cd q
    git config remote.origin.url ../r1
    commit . 1
    commit . 2
    commit . 3
    git tag -am t v1
    git tag lw
    x push
    x push --porcelain origin main lw
    x push -v
    x push
    git switch -qc topic
    x push
    x -c push.default=nothing push
    x -c push.default=current push -n
    x -c push.default=upstream push
    x -c push.default=matching push
    x -c push.autoSetupRemote=true push
    x push --follow-tags
    state .
    state ../r1
    commit . 4
    git branch -q -u origin/main
    x push
    x -c push.default=upstream push
    git reset -q --hard HEAD~2
    commit . 5
    x push origin topic:main
    x push origin v1:lw
    x push --force-with-lease origin topic:main
    commit . 6
    x push --force-with-lease=main:HEAD~2 origin topic:main
    x push --force-with-lease=main:HEAD~1 --force-if-includes origin topic:main
    x push origin :lw :refs/heads/none
    x push --mirror -n
    x push --all
    x push origin topic:refs/x/y topic:nn HEAD
    x? push --atomic origin v1:refs/tags/z HEAD~2:main
    x push origin HEAD~1:q
    x push -d origin
    x push origin 'refs/heads/*:refs/heads/a/*'
    x push --prune origin 'refs/heads/*:refs/heads/a/*'
    x push --tags --all
    x push origin top
    state .
    state ../r1
    git switch -q --detach
    x push
    x push origin HEAD:refs/heads/dd
    x push origin HEAD
    x push -d origin dd
    git switch -q main
    x push -u origin main:up
    state .
    '''
  );
end;

[Test]
procedure ObeysTheReceiver;
begin
  TTwin.Create.Run(
    '''
    git init -q --bare r1
    git clone -q r1 q
    cd q
    git config remote.origin.url ../r1
    commit . 1
    commit . 2
    x push origin main main:other
    git -C ../r1 config receive.denyDeletes true
    x push -d origin other
    git -C ../r1 config receive.denyNonFastForwards true
    x push -f origin HEAD~1:main
    x push --atomic -f origin HEAD~1:main main:new1
    state ../r1
    x push -o a origin main:opt
    git -C ../r1 config receive.advertisePushOptions true
    x push -o a -o b origin main:opt
    git -C ../r1 config transfer.hideRefs refs/secret
    x push origin main:refs/secret/x
    x push origin main:refs/heads/a/b main:refs/heads/a
    git init -q wt
    x push wt main
    x push wt main:foo
    git -C wt config receive.denyCurrentBranch updateInstead
    x push wt main
    state wt
    commit . 3
    write wt/new x
    x push wt main
    write wt/file changed
    commit . 4
    x push wt main
    state wt
    '''
  );
end;

[Test]
procedure FollowsTheConfiguration;
begin
  TTwin.Create.Run(
    '''
    git init -q --bare r1
    git init -q --bare r2
    git clone -q r1 q
    cd q
    git config remote.origin.url ../r1
    commit . 1
    git config remote.pushDefault zz
    x push
    git config branch.main.pushRemote origin
    x push
    git config remote.origin.push refs/heads/main:refs/heads/mapped
    x push
    x push origin main
    git config --unset remote.origin.push
    git config --add remote.origin.pushurl ../r1
    git config --add remote.origin.pushurl ../r2
    x push origin main
    x remote -v
    state ../r2
    git config --unset-all remote.origin.pushurl
    git config url.../r2.pushInsteadOf ../r1
    x push origin main:two
    git config url.../r2.insteadOf zz:
    x push zz: main:three
    x ls-remote zz:
    x remote -v
    x -c protocol.file.allow=never fetch
    env GIT_ALLOW_PROTOCOL=https:ssh
    x fetch
    '''
  );
end;

[Test]
procedure ManagesRemotes;
begin
  TTwin.Create.Run(
    '''
    git init -q --bare r1
    git clone -q r1 q
    cd q
    git config remote.origin.url ../r1
    commit . 1
    commit . 2
    git push -q origin main HEAD:refs/heads/topic HEAD~1:refs/heads/dd
    git fetch -q
    git branch -q --track topic origin/topic
    git config branch.topic.rebase true
    x remote
    x remote show origin
    x remote show -n origin
    x remote add -f -t main o2 ../r1
    x remote add --mirror=fetch o3 ../r1
    x remote add --mirror=push o4 ../r1
    x remote add --mirror o4 ../r1
    x remote add --tags o5 ../r1
    x remote add --no-tags o6 ../r1
    x remote add 'a b' x
    x remote -v
    x remote set-head origin -a
    x remote set-head origin -d
    x remote set-head origin zz
    x remote set-branches o6 a b
    x remote set-branches --add o6 c
    x remote set-branches zz c
    x remote set-url --add o6 x1
    x remote get-url o6
    x remote get-url --all o6
    x remote set-url o6 new x1
    x remote set-url o6 new zz
    x remote set-url --delete o6 new
    x remote set-url --delete o6 '.*'
    x remote set-url --push o6 pp
    x remote get-url nope
    git config --remove-section remote.o3
    git config --remove-section remote.o6
    git -C ../r1 branch -D dd
    git -C ../r1 branch neu
    x remote show origin
    x remote prune -n origin
    x remote prune origin
    x remote update
    x remote rename a b
    x remote rename o4 origin
    x remote rename o4 o9
    x remote remove o9
    x remote rm nope
    state .
    x remote remove origin
    state .
    x remote bad
    '''
  );
end;

[Test]
procedure ListsOtherRepositories;
begin
  Play(
    '''
    x ls-remote src
    x ls-remote src 'v*'
    x ls-remote --sort=-refname src
    x ls-remote --sort=version:refname src
    x ls-remote --exit-code src nn
    x ls-remote --symref src
    x ls-remote --refs src 'refs/*/v1'
    x ls-remote -t -h src
    x ls-remote --get-url foo
    x ls-remote nope
    x ls-remote
    git clone -q src c
    cd c
    x ls-remote
    x ls-remote -q origin side
    '''
  );
end;

[TestCase('0')]
[TestCase('2')]
procedure ShallowClones(const Version: string);
begin
  var Twin := TTwin.Create;
  Twin.Define('U', 'file://$ROOT/src');
  Twin.Run(
    Source +
        '''
    x clone -q --depth 2 $U a
    state a
    cd a
    x log --oneline --decorate
    x log --format='%h %p %s'
    x log -p --stat
    x rev-parse --is-shallow-repository
    x rev-list --parents HEAD
    x fsck
    x fetch --deepen 1
    state .
    x fetch --depth 1
    state .
    x fetch --depth=3
    state .
    x fetch --shallow-exclude=other
    state .
    x fetch --shallow-since='2023-11-14 22:13:40 +0000'
    state .
    commit ../src 6
    x fetch
    state .
    x pull -q
    commit . local
    x push -q origin HEAD:refs/heads/pushed
    state ../src
    x gc
    x prune --expire now
    state .
    x fetch --unshallow
    state .
    x fetch --unshallow
    x fetch --depth 0
    x fetch --depth 2 --unshallow
    cd .
    x clone -q --depth 1 --no-single-branch $U b
    state b
    x clone -q --depth 1 -b v1 $U t
    state t
    x clone -q --shallow-exclude=main $U none
    x clone -q --shallow-exclude=nope $U none
    x clone -q --depth 1 src lo
    state lo
    '''.Replace('x fetch', 'x -c protocol.version=' + Version + ' fetch')
        .Replace('x clone', 'x -c protocol.version=' + Version + ' clone')
  );
end;

[Test]
procedure SharesShallowHistories;
begin
  Play(
    '''
    x clone -q --depth 1 file://$ROOT/src o
    git init -q --bare full
    x -C o push -q ../full main:z
    state full
    git -C full config receive.shallowUpdate true
    x -C o push ../full main
    state full
    x clone -q o p
    state p
    x clone --reject-shallow file://$ROOT/o rj
    commit src 7
    x -C o fetch -q
    x -C p fetch
    x -C p fetch --unshallow
    state p
    git init -q t
    cd t
    x fetch ../o main
    state .
    x fetch --update-shallow ../o main:n
    state .
    '''
  );
end;

[Test]
procedure PartialClones;
begin
  var Twin := TTwin.Create;
  Twin.Define('U', 'file://$ROOT/src');
  Twin.Run(
    Source +
        '''
    git -C src config uploadpack.allowFilter true
    write src/big 'a file that is a little longer than the others, so that a limit can tell\n'
    commit src 6
    x clone -q --filter=blob:none $U a
    state a
    cd a
    x log --stat --oneline
    x fsck
    x gc
    x fsck
    x checkout -q -b side origin/side
    x diff HEAD~1
    x cat-file -p v1~1:file
    commit ../src 7
    x fetch
    x switch -q main
    x merge -q origin/main
    commit . own
    x gc
    x push -q origin main:new
    x repack -a -d -q
    x prune
    x remote -v
    state .
    cd .
    x clone -q --no-checkout --filter=blob:limit=20 $U f1
    x -C f1 count-objects -v
    x -C f1 checkout -q main
    x clone -q --no-checkout --filter=tree:0 $U f2
    x -C f2 log --oneline
    x -C f2 checkout -q main
    x -C f2 fsck
    x clone -q --no-checkout --filter=combine:blob:none+tree:2 $U f3
    x -C f3 checkout -q main
    x clone --filter=foo $U w
    x clone -q --filter=blob:none src w3
    state w3
    git -C src config --unset uploadpack.allowFilter
    x clone -q --filter=blob:none $U w4
    '''.Replace('size-pack', 'size-pack')
  );
end;

[TestCase('0')]
[TestCase('2')]
procedure WorksOverSsh(const Version: string);
begin
  var Twin := TTwin.Create;
  // In place of ssh: runs the command, which is the last argument
  Twin.Box.WriteFile(
    'ssh',
    '#!/bin/sh'#10'for a; do :; done'#10'echo "ssh $GIT_PROTOCOL $*" | sed "s/''.*//" >&2'#10 +
        'exec sh -c "$a"'#10
  );
  if not IsWindows then
    TFile.SetPermissions(
      Twin.Box.PathOf('ssh'),
      [TFilePermission.fpOwnerRead, TFilePermission.fpOwnerWrite, TFilePermission.fpOwnerExecute]
    );
  Twin.Box.SetVariable('GIT_SSH_COMMAND', Twin.Box.PathOf('ssh'));
  Twin.Run(
    Source +
        '''
    git clone -q --bare src r.git
    x clone h:$ROOT/r.git a
    state a
    commit src 6
    git -C src push -q ../r.git main
    cd a
    x fetch
    x pull -q
    commit . own
    x push
    x push origin :side
    x fetch -p
    x ls-remote
    x fetch --depth 1
    state .
    x fetch --unshallow
    state .
    cd .
    x clone -q ssh://u@h:2222/$ROOT/r.git b
    x ls-remote [h:22]:$ROOT/r.git
    x ls-remote h:nope
    x ls-remote ssh://-oProxyCommand=x/y
    x ls-remote h:-x
    x ls-remote ssh://h
    x -c ssh.variant=simple ls-remote ssh://h:22/x
    x -c ssh.variant=plink ls-remote ssh://h:22/$ROOT/r.git
    x -c protocol.allow=never ls-remote h:x
    x clone -q --depth 1 -u 'false' src up
    '''.Replace('x fetch', 'x -c protocol.version=' + Version + ' fetch')
        .Replace('x clone', 'x -c protocol.version=' + Version + ' clone')
  );
end;

// git talks to upload-pack and receive-pack of pit, whose repositories it reads afterwards
[TestCase('0')]
[TestCase('1')]
[TestCase('2')]
procedure ServesGit(const Version: string);
begin
  var Twin := TTwin.Create;
  Twin.Box.SetVariable('HOME', Twin.Box.PathOf('home'));
  Twin.Run(Source);
  var Box := Twin.Box;
  var Upload := PitProgram + ' upload-pack';
  var Must: TProc<string, TArray<string>> :=
      procedure(Folder: string; Args: TArray<string>)
      begin
        Box.Tick;
        var Start: TArray<string> := ['-c', 'protocol.version=' + Version];
        var Outcome := Box.Git(Folder, Start + Args);
        if Outcome.Code <> 0 then
          raise EMismatch.Create('git ' + string.Join(' ', Args) + ': ' + Outcome.Error);
      end;
  var Url := 'file://' + Box.PathOf('g/src');
  Must('g/src', ['config', 'uploadpack.allowFilter', 'true']);
  Must('g/src', ['config', 'uploadpack.allowAnySHA1InWant', 'true']);
  Must('', ['clone', '-q', '-u', Upload, Url, 'all']);
  Must('', ['clone', '-q', '-u', Upload, '--depth', '1', Url, 'one']);
  Must('one', ['config', 'remote.origin.uploadpack', Upload]);
  Must('one', ['fetch', '-q', '--deepen', '1']);
  Assert(Box.Git('one', ['rev-list', '--count', 'HEAD']).Text = '2');
  Must('one', ['fetch', '-q', '--unshallow']);
  Assert(not FileExists(Box.PathOf('one/.git/shallow')));
  Must('', ['clone', '-q', '-u', Upload, '--filter=blob:none', Url, 'part']);
  for var Name in ['all', 'one', 'part'] do
    Must(Name, ['fsck', '--strict']);
  Must('', ['init', '-q', '--bare', 'target']);
  Must('all', ['config', 'remote.origin.receivepack', PitProgram + ' receive-pack']);
  Must('all', ['config', 'remote.origin.pushurl', Box.PathOf('target')]);
  Must('all', ['push', '-q', 'origin', 'main', 'v1', 'main~2:refs/heads/older']);
  Must('all', ['push', '-q', '--atomic', '-f', 'origin', 'main:older', ':v1']);
  Assert(Box.Git('all', ['push', '-q', 'origin', 'main~1:main']).Code <> 0);
  Must('target', ['fsck', '--strict']);
  Assert(
    Box.Git('target', ['rev-parse', 'main', 'older']).Output =
        Box.Git('all', ['rev-parse', 'main', 'main']).Output
  );
end;

[Test]
procedure ServesOldVersions;
begin
  // git stores old versions as differences to newer ones, which this clone does not want. With
  // these names and sizes a new difference to one of them would go round in a circle.
  var Twin := TTwin.Create;
  Twin.Run('git init -q src');
  var Names: TArray<string> := ['f30', 'f29', 'f17', 'f18', 'f0', 'f5'];
  for var I := 1 to Length(Names) do
  begin
    var Text := '';
    for var K := 1 to 200 do
    begin
      Text := Text + 'line ' + (K * K * 7919 mod 100003).ToString + #10;
      if K mod 30 = I * 3 then
        Text := Text + 'v' + I.ToString + #10;
      if K > 200 - I * 2 mod 11 then
        Text := Text + 'x' + K.ToString + #10;
    end;
    if I > 1 then
      Twin.Run('git -C src rm -q ' + Names[I - 2]);
    for var Side in ['g', 'p'] do
      Twin.Box.WriteFile(Side + '/src/' + Names[I - 1], Text);
    Twin.Run('git -C src add .'#10'git -C src commit -q -m ' + I.ToString);
  end;
  Twin.Run(
    '''
    git -C src branch old main~2
    git -C src repack -a -d -f -q
    x clone -q --bare --single-branch -b old file://$ROOT/src c
    state c
    '''
  );
end;

[Test]
procedure KeepsBundles;
begin
  Play(
    '''
    cd src
    x bundle create -q ../all.bundle --all
    x bundle create -q ../m.bundle main
    x bundle create -q ../inc.bundle main~2..main side
    x bundle create -q ../two.bundle -2 main
    x bundle create -q --version=3 ../v3.bundle main
    x bundle create ../e.bundle main..main
    x bundle create ../e.bundle nope
    x bundle verify ../all.bundle
    x bundle verify ../inc.bundle
    x bundle verify ../two.bundle
    x bundle verify ../v3.bundle
    x bundle verify -q ../m.bundle
    x bundle verify nope
    x bundle verify file
    x bundle list-heads ../all.bundle
    x bundle list-heads ../all.bundle refs/heads/main HEAD
    x bundle list-heads ../inc.bundle
    x bundle foo
    cd .
    x clone all.bundle ca
    state ca
    x clone -q m.bundle cm
    state cm
    x clone inc.bundle ci
    x ls-remote all.bundle
    git init -q e
    cd e
    x bundle verify ../inc.bundle
    x bundle unbundle ../inc.bundle
    x bundle unbundle ../m.bundle
    x fetch ../inc.bundle 'refs/heads/*:refs/x/*'
    state .
    '''
  );
end;

end.
