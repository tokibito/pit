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
    git init -q w
    cd w
    write f '1\n'
    write s/g '2\n'
    git add .
    git commit -qm one
    append f '2\n'
    git commit -qam two

    ''';

[Test]
procedure AddsListsAndRemoves;
begin
  TTwin.Create.Script(
    Start +
        '''
    git branch b1
    git branch b2
    git branch wx
    git worktree list
    git worktree add ../w-1 b1
    git worktree add ../w-1
    git worktree add ../w-1 b2
    git worktree add ../wx
    git worktree add ../w-1/wx
    git worktree add ../w-3 main
    git worktree add -f ../w-3 main
    git worktree add -b main ../w-4
    git worktree add -B b1 ../w-4
    git worktree add -B b2 ../w-4 HEAD~1
    git worktree add -b x -B y ../w-5
    git worktree add -b x --detach ../w-5
    git worktree add --orphan ../w-5
    git worktree add --orphan -b oo ../w-6
    git worktree add --orphan ../w-7 HEAD
    git worktree add --no-checkout ../w-7
    git -C ../w-7 status -s
    git worktree add --lock ../w-8
    git worktree add --reason foo ../w-9
    git worktree add --lock --reason 'a reason' ../w-9
    git worktree list
    rm ../w-9
    git worktree add ../w-9
    git worktree add -f ../w-9
    git worktree add -f -f ../w-9
    rm ../w-7
    git worktree add ../w-7
    git worktree add -f ../w-7
    git worktree add -q sub/w1
    git status -s
    git worktree add ../w-10 HEAD~4
    git worktree add --detach '../a dir/日本語'
    git worktree list
    git worktree list -v
    git worktree list --porcelain
    git worktree list --porcelain -z
    git worktree list -z
    git worktree lock w-1
    git worktree lock w-1 --reason x
    git worktree unlock w-1
    git worktree unlock w-1
    git worktree unlock .
    git worktree move w-1 ../w-11
    git worktree move w-11 ../w-3
    git worktree list
    write ../w-3/w-11/f 'x\n'
    git worktree remove w-11
    git worktree remove -f w-11
    git worktree remove nope
    git worktree remove .
    git worktree remove -f w-8
    git worktree remove -f -f w-8
    git worktree foo
    cd w/s
    git worktree add t1
    git worktree list
    '''
  );
end;

[Test]
procedure FindsWorktreesThatHaveMoved;
begin
  TTwin.Create.Script(
    Start +
        '''
    git worktree add ../w-1
    git worktree add ../w-2
    git worktree add ../w-3
    git worktree prune
    mv ../w-1 ../w-1m
    git worktree repair
    git worktree list
    git -C ../w-1m status
    git worktree repair ../w-1m
    git worktree repair ../w-1m
    git worktree list
    write ../w-3/.git 'junk\n'
    git worktree repair
    rm ../w-3/.git
    git worktree repair
    rm .git/worktrees/w-3/gitdir
    git worktree repair
    git worktree prune -v
    cd
    mv w ww
    git -C w-2 status
    cd ww
    git worktree repair
    git worktree repair nope
    git worktree list
    rm ../w-2
    git worktree prune -n
    git worktree prune --expire 1.day.ago -v
    git worktree prune
    git worktree list
    '''
  );
end;

[Test]
procedure ProtectsBranchesOfOtherWorktrees;
begin
  TTwin.Create.Script(
    Start +
        '''
    git branch b1
    git branch b2
    git branch b3 HEAD~1
    git worktree add ../w-1 b1
    git worktree add ../w-3 b3
    git branch
    git branch -v
    git branch -vv
    git branch -d b1
    git branch -D b1 b2
    git branch -d main
    git branch -f b1 HEAD~1
    git branch -f main HEAD~1
    git branch -m b1 b1x
    git -C ../w-1 status
    git -C ../w-1 branch
    git branch -M b1x main
    git branch -m b1x b1
    git checkout b1
    git switch b1
    git switch --ignore-other-worktrees b1
    git switch main
    git fetch . main:b3
    git fetch . main:new
    git -C ../w-3 rebase main
    git branch
    git worktree list
    '''
  );
end;

[Test]
procedure KeepsSomeReferencesToEachWorktree;
begin
  TTwin.Create.Script(
    Start +
        '''
    git worktree add ../w-3 HEAD~1
    git -C ../w-3 commit --allow-empty -m in3
    git -C ../w-3 reset --hard HEAD~1
    git -C ../w-3 rev-parse HEAD ORIG_HEAD main-worktree/HEAD worktrees/w-3/ORIG_HEAD
    git rev-parse worktrees/w-3/HEAD main-worktree/HEAD
    git -C ../w-3 tag t3
    git -C ../w-3 update-ref refs/worktree/foo HEAD
    git -C ../w-3 update-ref refs/bisect/bad HEAD
    git update-ref refs/worktree/bar HEAD
    git for-each-ref
    git -C ../w-3 for-each-ref
    git rev-parse worktrees/w-3/refs/worktree/foo
    git pack-refs --all
    git for-each-ref
    git -C ../w-3 for-each-ref
    git -C ../w-3 merge main
    git -C ../w-3 checkout -b b4 HEAD~1
    append ../w-3/f '5\n'
    git -C ../w-3 commit -qam conf
    git? -C ../w-3 merge main
    git status
    git -C ../w-3 merge --abort
    '''
  );
end;

[Test]
procedure TellsWhereThingsAre;
begin
  TTwin.Create.Script(
    Start +
        '''
    git worktree add ../w-3
    git rev-parse --git-dir --git-common-dir --is-inside-git-dir --absolute-git-dir
    git rev-parse --git-path hooks --git-path objects/pack
    cd w/s
    git rev-parse --git-dir --git-common-dir --git-path hooks --is-inside-git-dir --show-cdup
    git rev-parse --path-format=absolute --git-dir --git-path hooks
    cd w-3
    git rev-parse --git-dir --git-common-dir --is-inside-git-dir --is-inside-work-tree
    git rev-parse --git-path index --git-path refs/bisect/x --git-path logs/HEAD
    git rev-parse --git-path logs/refs/heads/a --git-path info/exclude
    git rev-parse --git-path info/sparse-checkout --git-path refs --git-path shallow
    cd w/.git
    git rev-parse --git-dir --git-common-dir --is-inside-git-dir --is-inside-work-tree
    git status
    cd w
    git config extensions.worktreeConfig true
    git config --worktree foo.bar 1
    git -C ../w-3 config foo.bar
    git -C ../w-3 config --worktree foo.bar 3
    git -C ../w-3 config foo.bar
    git config foo.bar
    git worktree add ../w-12
    git -C ../w-12 config foo.bar
    git config extensions.worktreeConfig false
    git config --worktree foo.bar 2
    '''
  );
end;

[Test]
procedure WorksWithABareRepository;
begin
  TTwin.Create.Script(
    Start +
        '''
    git init -q --bare ../bb.git
    cd bb.git
    git? fetch -q ../w main:main
    git worktree add ../bw main
    git worktree list
    cd bw
    git status
    git worktree list --porcelain
    git fetch ../w main:main
    append f '1\n'
    git commit -qam x
    git branch -a
    cd bb.git
    git log --oneline
    git rev-parse --is-bare-repository
    git worktree remove bw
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

end.
