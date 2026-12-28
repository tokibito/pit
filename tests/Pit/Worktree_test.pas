unit Pit.Worktree_test;

interface

implementation

uses
  Pit.Harness,
  Pit.Twin,
  Puy.Testing,
  System.IOUtils,
  System.SysUtils;

const
  Start = '''
    pit init -q w
    cd w
    write f '1\n'
    write s/g '2\n'
    pit add .
    pit commit -qm one
    append f '2\n'
    pit commit -qam two

    ''';

[Test]
procedure AddsListsAndRemoves;
begin
  TTwin.Create.Run(
    Start +
        '''
    pit branch b1
    pit branch b2
    pit branch wx
    pit worktree list
    pit worktree add ../w-1 b1
    pit worktree add ../w-1
    pit worktree add ../w-1 b2
    pit worktree add ../wx
    pit worktree add ../w-1/wx
    pit worktree add ../w-3 main
    pit worktree add -f ../w-3 main
    pit worktree add -b main ../w-4
    pit worktree add -B b1 ../w-4
    pit worktree add -B b2 ../w-4 HEAD~1
    pit worktree add -b x -B y ../w-5
    pit worktree add -b x --detach ../w-5
    pit worktree add --orphan ../w-5
    pit worktree add --orphan -b oo ../w-6
    pit worktree add --orphan ../w-7 HEAD
    pit worktree add --no-checkout ../w-7
    pit -C ../w-7 status -s
    pit worktree add --lock ../w-8
    pit worktree add --reason foo ../w-9
    pit worktree add --lock --reason 'a reason' ../w-9
    pit worktree list
    rm ../w-9
    pit worktree add ../w-9
    pit worktree add -f ../w-9
    pit worktree add -f -f ../w-9
    rm ../w-7
    pit worktree add ../w-7
    pit worktree add -f ../w-7
    pit worktree add -q sub/w1
    pit status -s
    pit worktree add ../w-10 HEAD~4
    pit worktree add --detach '../a dir/日本語'
    pit worktree list
    pit worktree list -v
    pit worktree list --porcelain
    pit worktree list --porcelain -z
    pit worktree list -z
    pit worktree lock w-1
    pit worktree lock w-1 --reason x
    pit worktree unlock w-1
    pit worktree unlock w-1
    pit worktree unlock .
    pit worktree move w-1 ../w-11
    pit worktree move w-11 ../w-3
    pit worktree list
    write ../w-3/w-11/f 'x\n'
    pit worktree remove w-11
    pit worktree remove -f w-11
    pit worktree remove nope
    pit worktree remove .
    pit worktree remove -f w-8
    pit worktree remove -f -f w-8
    pit worktree foo
    cd w/s
    pit worktree add t1
    pit worktree list
    '''
  );
end;

[Test]
procedure FindsWorktreesThatHaveMoved;
begin
  TTwin.Create.Run(
    Start +
        '''
    pit worktree add ../w-1
    pit worktree add ../w-2
    pit worktree add ../w-3
    pit worktree prune
    mv ../w-1 ../w-1m
    pit worktree repair
    pit worktree list
    pit -C ../w-1m status
    pit worktree repair ../w-1m
    pit worktree repair ../w-1m
    pit worktree list
    write ../w-3/.git 'junk\n'
    pit worktree repair
    rm ../w-3/.git
    pit worktree repair
    rm .git/worktrees/w-3/gitdir
    pit worktree repair
    pit worktree prune -v
    cd .
    mv w ww
    pit -C w-2 status
    cd ww
    pit worktree repair
    pit worktree repair nope
    pit worktree list
    rm ../w-2
    pit worktree prune -n
    pit worktree prune --expire 1.day.ago -v
    pit worktree prune
    pit worktree list
    '''
  );
end;

[Test]
procedure ProtectsBranchesOfOtherWorktrees;
begin
  TTwin.Create.Run(
    Start +
        '''
    pit branch b1
    pit branch b2
    pit branch b3 HEAD~1
    pit worktree add ../w-1 b1
    pit worktree add ../w-3 b3
    pit branch
    pit branch -v
    pit branch -vv
    pit branch -d b1
    pit branch -D b1 b2
    pit branch -d main
    pit branch -f b1 HEAD~1
    pit branch -f main HEAD~1
    pit branch -m b1 b1x
    pit -C ../w-1 status
    pit -C ../w-1 branch
    pit branch -M b1x main
    pit branch -m b1x b1
    pit checkout b1
    pit switch b1
    pit switch --ignore-other-worktrees b1
    pit switch main
    pit fetch . main:b3
    pit fetch . main:new
    pit -C ../w-3 rebase main
    pit branch
    pit worktree list
    '''
  );
end;

[Test]
procedure KeepsSomeReferencesToEachWorktree;
begin
  TTwin.Create.Run(
    Start +
        '''
    pit worktree add ../w-3 HEAD~1
    pit -C ../w-3 commit --allow-empty -m in3
    pit -C ../w-3 reset --hard HEAD~1
    pit -C ../w-3 rev-parse HEAD ORIG_HEAD main-worktree/HEAD worktrees/w-3/ORIG_HEAD
    pit rev-parse worktrees/w-3/HEAD main-worktree/HEAD
    pit -C ../w-3 tag t3
    pit -C ../w-3 update-ref refs/worktree/foo HEAD
    pit -C ../w-3 update-ref refs/bisect/bad HEAD
    pit update-ref refs/worktree/bar HEAD
    pit for-each-ref
    pit -C ../w-3 for-each-ref
    pit rev-parse worktrees/w-3/refs/worktree/foo
    pit pack-refs --all
    pit for-each-ref
    pit -C ../w-3 for-each-ref
    pit -C ../w-3 merge main
    pit -C ../w-3 checkout -b b4 HEAD~1
    append ../w-3/f '5\n'
    pit -C ../w-3 commit -qam conf
    pit? -C ../w-3 merge main
    pit status
    pit -C ../w-3 merge --abort
    '''
  );
end;

[Test]
procedure TellsWhereThingsAre;
begin
  TTwin.Create.Run(
    Start +
        '''
    pit worktree add ../w-3
    pit rev-parse --git-dir --git-common-dir --is-inside-git-dir --absolute-git-dir
    pit rev-parse --git-path hooks --git-path objects/pack
    cd w/s
    pit rev-parse --git-dir --git-common-dir --git-path hooks --is-inside-git-dir --show-cdup
    pit rev-parse --path-format=absolute --git-dir --git-path hooks
    cd w-3
    pit rev-parse --git-dir --git-common-dir --is-inside-git-dir --is-inside-work-tree
    pit rev-parse --git-path index --git-path refs/bisect/x --git-path logs/HEAD
    pit rev-parse --git-path logs/refs/heads/a --git-path info/exclude
    pit rev-parse --git-path info/sparse-checkout --git-path refs --git-path shallow
    cd w/.git
    pit rev-parse --git-dir --git-common-dir --is-inside-git-dir --is-inside-work-tree
    pit status
    cd w
    pit config extensions.worktreeConfig true
    pit config --worktree foo.bar 1
    pit -C ../w-3 config foo.bar
    pit -C ../w-3 config --worktree foo.bar 3
    pit -C ../w-3 config foo.bar
    pit config foo.bar
    pit worktree add ../w-12
    pit -C ../w-12 config foo.bar
    pit config extensions.worktreeConfig false
    pit config --worktree foo.bar 2
    '''
  );
end;

[Test]
procedure WorksWithABareRepository;
begin
  TTwin.Create.Run(
    Start +
        '''
    pit init -q --bare ../bb.git
    cd bb.git
    pit? fetch -q ../w main:main
    pit worktree add ../bw main
    pit worktree list
    cd bw
    pit status
    pit worktree list --porcelain
    pit fetch ../w main:main
    append f '1\n'
    pit commit -qam x
    pit branch -a
    cd bb.git
    pit log --oneline
    pit rev-parse --is-bare-repository
    pit worktree remove bw
    '''
  );
end;

// The index and the detached HEAD of another work tree are the only ones to need these objects
[Test]
procedure CollectsNothingOthersNeed;
begin
  var Box := TSandbox.Create;
  Box.Git('', ['init', '-q', 'r']);
  Box.WriteFile('r/a', '1');
  Box.Git('r', ['add', 'a']);
  Box.Git('r', ['commit', '-q', '-m', 'one']);
  Box.Pit('r', ['worktree', 'add', '-q', '--detach', '../o']);
  Box.WriteFile('o/a', 'only in a commit');
  Box.Pit('o', ['commit', '-q', '-a', '-m', 'detached']);
  Box.WriteFile('o/b', 'only in the index');
  Box.Pit('o', ['add', 'b']);
  Box.Pit('o', ['update-ref', 'refs/worktree/kept', 'HEAD']);
  Assert(Box.Pit('r', ['gc', '-q', '--prune=now']).Code = 0);
  Assert(Box.Pit('r', ['prune', '--expire=now']).Code = 0);
  Assert(Box.Git('o', ['fsck', '--no-reflogs']).Code = 0);
  Assert(Box.Pit('r', ['fsck']).Code = 0);
  Assert(Box.Git('o', ['show', ':b']).Text = 'only in the index');
  Assert(Box.Git('o', ['show', 'HEAD:a']).Text = 'only in a commit');
end;

[Test]
procedure RespectsTheVariablesOfGit;
begin
  var Box := TSandbox.Create;
  Box.Git('', ['init', '-q', 'r']);
  Box.WriteFile('r/s/a', '1');
  Box.Git('r', ['add', '.']);
  Box.Git('r', ['commit', '-q', '-m', 'one']);
  var Check: TProc<string, string, TArray<string>> :=
      procedure(Setting, Directory: string; Args: TArray<string>)
      begin
        var Name := Setting.Substring(0, Setting.IndexOf('='));
        Box.SetVariable(Name, Setting.Substring(Setting.IndexOf('=') + 1));
        var Left := Box.Git(Directory, Args);
        var Right := Box.Pit(Directory, Args);
        Box.SetVariable(Name, '');
        Assert(Left.Code = Right.Code, Setting + ': ' + Right.Error);
        Assert(Left.Output = Right.Output, Setting + ': ' + Right.Output);
        Assert((Left.Code = 0) or (Left.Error = Right.Error), Setting + ': ' + Right.Error);
      end;
  Check('GIT_CEILING_DIRECTORIES=' + Box.PathOf('r'), 'r/s', ['rev-parse', '--git-dir']);
  Check('GIT_CEILING_DIRECTORIES=' + Box.Root, 'r/s', ['rev-parse', '--git-dir']);
  Check('GIT_DIR=' + Box.PathOf('r/.git'), 'r/s', ['rev-parse', '--show-toplevel']);
  Check('GIT_DIR=' + Box.PathOf('none'), 'r/s', ['status']);
  Check('GIT_WORK_TREE=' + Box.PathOf('r/s'), 'r', ['status', '-s']);
  Check('GIT_COMMON_DIR=' + Box.PathOf('none'), 'r', ['status']);
  // Another place for the objects
  Box.Git('', ['clone', '-q', '--bare', 'r', 'b.git']);
  Box.SetVariable('GIT_OBJECT_DIRECTORY', Box.PathOf('b.git/objects'));
  var Id := Box.Pit('r', ['hash-object', '-w', '--stdin'], 'elsewhere').Text;
  Box.SetVariable('GIT_OBJECT_DIRECTORY', '');
  Assert(Box.Git('b.git', ['cat-file', '-p', Id]).Text = 'elsewhere');
  Assert(Box.Git('r', ['cat-file', '-e', Id]).Code <> 0);
  // Bare repositories only when they are named
  Check('GIT_CONFIG_NOSYSTEM=1', 'b.git', ['-c', 'safe.bareRepository=explicit', 'log']);
  Check('GIT_DIR=.', 'b.git', ['-c', 'safe.bareRepository=explicit', 'log', '--oneline']);
  // A repository in a format of the future
  Box.Git('r', ['config', 'core.repositoryformatversion', '1']);
  Box.Git('r', ['config', 'extensions.fromthefuture', '1']);
  Check('GIT_CONFIG_NOSYSTEM=1', 'r', ['status']);
end;

[Test]
procedure ProtectsBranchesFromFetchAndPush;
begin
  TTwin.Create.Run(
    Start +
        '''
    git branch w1 HEAD~1
    git branch w2 HEAD~1
    git worktree add -q ../w-1 w1
    cd .
    git clone -q w c
    git -C c commit -q --allow-empty -m three
    x -C c push origin HEAD:w1
    x -C c push origin :w1
    x -C c push ../w-1 HEAD:w1
    x -C c push ../w-1 HEAD:w2
    git -C w config receive.denyCurrentBranch updateInstead
    x -C c push origin HEAD:w1
    x -C w-1 status -sb
    x -C w-1 fetch ../c main:main
    x -C w-1 fetch ../c main:w1
    x -C w-1 fetch ../c main:new
    x -C w-1 fetch -u ../c main:w2
    x clone w-1 c2
    x -C c2 branch -avv
    x ls-remote w-1
    git init -q --bare b.git
    git -C b.git fetch -q ../w w1:w1
    git -C b.git worktree add -q ../bw w1
    x -C b.git fetch ../w main:w1
    x -C c push ../b.git HEAD:w1
    x -C c push ../b.git HEAD:other
    state w
    state b.git

    '''
  );
end;

[Test]
procedure SharesTheShallowBoundary;
begin
  TTwin.Create.Run(
    Start +
        '''
    git commit -q --allow-empty -m three
    git commit -q --allow-empty -m four
    cd .
    x clone -q --depth 2 file://$ROOT/w s
    x -C s worktree add -q ../s-1 HEAD~1
    cd s-1
    x log --format=%s
    x fetch --depth 3
    x log --format=%s
    x fetch --unshallow
    x log --format=%s
    x rev-parse --is-shallow-repository
    cd .
    git -C w config uploadpack.allowFilter true
    git -C w config uploadpack.allowAnySHA1InWant true
    x clone -q --filter=blob:none file://$ROOT/w p
    x -C p worktree add -q ../p-1 HEAD~3
    x -C p-1 status -sb
    x -C p-1 show --stat --format=%s HEAD
    state p

    '''
  );
end;

end.
