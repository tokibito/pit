unit Pit.History_test;

interface

implementation

uses
  Pit.Harness,
  Pit.Histories,
  Puy.Testing,
  System.SysUtils;

const
  Graphs = '''
      log --graph --oneline --all
      log --graph --all
      log --graph --all --color --oneline --decorate
      log --graph --all --date-order --oneline
      log --graph --all --author-date-order --oneline --boundary
      log --graph --all --stat
      log --graph --all -p --cc
      log --graph --boundary main..b1 --oneline
      log --graph --left-right --boundary main...b2
      log --graph --all --format=%s%n%b
      log --graph --all --format=format:%h%n%an
      log --graph --all --oneline --first-parent
      log --graph --all --oneline -- a
      log --graph --all --oneline --full-history -- d
      log --graph --all --oneline --simplify-merges -- a d/a
      log --graph --all --oneline --simplify-by-decoration
      log --graph --all --oneline -7 --skip=3
      log --graph --all --oneline --no-merges
      log --graph --all --oneline -S'zeta'
      log --graph --all --oneline --stat -m
      rev-list --graph --all
      ''';
  Walks = '''
      rev-list --boundary main..b1
      rev-list --boundary main...b1
      rev-list --boundary --topo-order main...b2
      rev-list --boundary --date-order main...b2
      rev-list --boundary --reverse -4 --all
      rev-list --boundary main...b1 -- a d/a --parents
      rev-list --parents main -- a
      rev-list --children --all -- a
      rev-list --all --full-history -- a
      rev-list --all --simplify-merges --parents -- d
      rev-list --all --sparse -- d
      rev-list --all --show-pulls -- d
      rev-list --ancestry-path main..b1
      rev-list --ancestry-path=b2 main..b1
      rev-list --left-right --cherry-pick main...b1
      rev-list --cherry-mark main...b1
      rev-list --cherry main...b1
      rev-list --left-only main...b1
      rev-list --count --left-right main...b1
      rev-list --first-parent main -- a d
      rev-list --no-walk main b1 b2
      rev-list --no-walk=unsorted main b1 b2
      rev-list --merges --all --min-parents=3
      rev-list --all --since=@1700000200 --until=@1700000300
      rev-list --all --since-as-filter=@1700000200
      rev-list --branches=b* --not --tags
      rev-list --exclude=refs/heads/b* --all
      rev-list --format=%s main -3
      ''';
  Logs = '''
      log
      log --stat -p
      log --oneline --raw --numstat --shortstat --summary
      log --format=%H -p
      log --cc
      log -c -p
      log -m -p
      log --first-parent -p main
      log --diff-merges=combined --name-status --all
      log --all --stat -p -c
      log -p -R -5
      log -S'eps' -p
      log -G'^def' --name-status
      log -S'e.s$' --pickaxe-regex --pickaxe-all --oneline
      log --diff-filter=Ad --name-status
      log --follow -p a
      log --follow --name-status e/f/g
      log --grep=alpha -i --oneline
      log --grep=alpha --grep=body --all-match --oneline
      log --author=Ann --invert-grep --grep=eta --oneline
      log -E --grep='c[0-9]+ (al|be)' --oneline
      log --source --all --decorate=full
      log --left-right --cherry-mark main...b1
      log --parents --oneline -3
      log -z --oneline --name-status -3
      log --pretty=raw --all -5
      log --pretty=fuller --date=iso -2
      log --reverse -p
      log -g --oneline
      log -3 -p --color
      log -5 --color-words -p
      log --all --dirstat=lines,cumulative,0
      log --all --check
      log -C --find-copies-harder --name-status --all
      log -L2,5:a
      show main b1 --stat
      show main:
      whatchanged -3
      ''';

[TestCase(1)]
[TestCase(2)]
[TestCase(3)]
[TestCase(4)]
[TestCase(5)]
[TestCase(6)]
procedure DrawsGraphs(Seed: Integer);
begin
  var Reader := TReader.Create(Seed);
  Reader.MakeHistory(15 + 6 * Seed);
  Reader.Check(Graphs);
end;

[TestCase(11)]
[TestCase(12)]
[TestCase(13)]
[TestCase(14)]
procedure WalksHistories(Seed: Integer);
begin
  var Reader := TReader.Create(Seed);
  Reader.MakeHistory(30);
  Reader.Check(Walks);
end;

[TestCase(21)]
[TestCase(22)]
[TestCase(23)]
procedure ShowsHistories(Seed: Integer);
begin
  var Reader := TReader.Create(Seed);
  Reader.MakeHistory(25);
  Reader.Check(Logs);
end;

[TestCase(31)]
procedure WorksWithSha256(Seed: Integer);
begin
  var Reader := TReader.Create(Seed, True);
  Reader.MakeHistory(20);
  Reader.Check(
    '''
    log --graph --all --stat
    log -p --cc --all --full-index
    diff-tree --cc main~1
    diff main b1
    blame main -- a
    blame -l main -- b
    grep -n alpha main
    '''
  );
end;

[TestCase(41)]
[TestCase(42)]
procedure BlamesHistories(Seed: Integer);
begin
  var Reader := TReader.Create(Seed);
  Reader.MakeHistory(25);
  var Files: TArray<string> := ['a', 'd/b', '''with space'''];
  for var Name in Files do
    Reader.Check(
      '''
      blame main -- FILE
      blame -w main -- FILE
      blame -M main -- FILE
      blame -C -C main -- FILE
      blame -s -n -f main -- FILE
      blame -p main -- FILE
      blame --line-porcelain main -- FILE
      blame -L2,4 main -- FILE
      blame -t -e --root main -- FILE
      blame --date=short -b main -- FILE
      blame main~3..main -- FILE
      blame --reverse main~4..main -- FILE
      blame --ignore-rev main~1 main -- FILE
      annotate main -- FILE
      '''.Replace('FILE', Name)
    );
end;

[Test]
procedure FormatsCommits;
begin
  var Reader := TReader.Create(1);
  Reader.Write('.mailmap', 'Proper Name <proper@x> <test@example.com>'#10);
  var Messages: TArray<string> := [
    'subj one'#10'still subj'#10#10'body'#9'tab'#10#10'Signed-off-by: X <x@y>'#10 +
        'Key: v1'#10'  cont'#10'Key: v2'#10'foo'#10,
    'title'#10#10'Signed-off-by: X <x@y>'#10'bad line'#10'other'#10'third'#10'fourth'#10,
    'title3: x'#10#10'Key : spaced'#10'K2:'#10'k3=val'#10,
    '日本語の件名 with a rather long line of text that will be wrapped'#10#10 +
        'body paragraph with many words in it that go on'#10'and on'#10#10'second para'#10
  ];
  for var Text in Messages do
  begin
    Reader.Write('m', Text);
    Reader.Git(['add', '.']);
    Reader.Git(['commit', '-q', '-F', 'm']);
    Reader.Sandbox.Tick(86400);
  end;
  Reader.Git(['tag', '-a', 'v1', '-m', 'tagged']);
  Reader.Check(
    '''
    log
    log --pretty=full --no-mailmap
    log --format='%an %aN %ae %aE %al %aL|%cn|%s|%f'
    log --format='%ad|%aD|%at|%ai|%aI|%as'
    log --format='%(trailers)|'
    log --format='%(trailers:only,unfold)|'
    log --format='%(trailers:key=key,valueonly,separator=%x2C )|'
    log --format='%(trailers:keyonly)|%(trailers:bogus)'
    log --format='%<(12)%s|%<(12,trunc)%s|%<(12,ltrunc)%s|%<(12,mtrunc)%s|%>(12,trunc)%s|%><(20)%h|'
    log --format='%w(30,2,4)%s%n%n%b%w(0)|%s' -1
    log --format='%+s%-s% s|%+N|%-b|%zz%(foo)%q %'
    log --format='%C(red)a%C(reset)%C(bold blue)b%Creset%C(always,green)c%C(auto)%h%d' --color
    log --format='%C(red)a%Creset%C(always,green)c'
    log --format='%d|%D|%(decorate:prefix=[,suffix=],separator=;,pointer= => ,tag=T)|%m%S'
    log --format=reference
    log --pretty=bogus
    log --date=format:'%Y-%m-%d %H:%M:%S %a %A %b %B %j %U %W %V %G %u %w %e %I %p %y %C %%'
    log --date=iso-strict --format=%ad
    log --date=raw --format=%ad
    log --date=unix --format=%ad
    log --date=rfc --format=%ad
    log --date=short-local --format=%ad
    log --date=bogus
    show v1
    show --oneline v1
    show --pretty=fuller v1
    show --pretty=short v1
    show --format=%h -s v1 HEAD~1
    show --format=format:%h -s v1 HEAD~1
    show -s v1^{tree} v1
    '''
  );
end;

[Test]
procedure ShowsReflogs;
begin
  var Reader := TReader.Create(1);
  for var I := 1 to 4 do
  begin
    Reader.Write('a', I.ToString);
    Reader.Git(['add', '.']);
    Reader.Git(['commit', '-q', '-m', 'c' + I.ToString]);
    Reader.Sandbox.Tick(10);
  end;
  Reader.Git(['checkout', '-q', '-b', 'side', 'HEAD~2']);
  Reader.Check(
    '''
    log -g
    log -g --oneline main side
    log -g --format='%gd|%gD|%gs|%gn|%ge|%h' HEAD
    log -g --date=iso --oneline
    log -g --oneline main@{1}
    log -g --grep-reflog=commit --oneline
    log -g -p -1
    log -g --graph
    '''
  );
end;

end.
