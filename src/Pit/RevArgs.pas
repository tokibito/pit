unit Pit.RevArgs;

// The options of log, rev-list and show that say which commits are meant (git-rev-list).

interface

uses
  Pit.Base,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.PathSpec,
  Pit.Refs,
  Pit.Repo,
  Pit.RevWalk;

const
  RevFlags = ' n|max-count= skip= # after|since= since-as-filter= before|until= max-age= ' +
      'min-age= author= committer= grep= grep-reflog= all-match invert-grep ' +
      'i|regexp-ignore-case basic-regexp E|extended-regexp F|fixed-strings P|perl-regexp ' +
      'merges no-merges min-parents= max-parents= no-min-parents no-max-parents first-parent ' +
      'all branches=? tags=? remotes=? glob= exclude= not boundary left-right left-only ' +
      'right-only cherry-pick cherry-mark cherry topo-order date-order author-date-order ' +
      'reverse no-walk=? do-walk full-history dense sparse simplify-merges ' +
      'simplify-by-decoration show-pulls ancestry-path=? parents children ignore-missing ';

// Splits the free arguments into revisions and paths
procedure SplitArguments(
  const Repo: TRepo;
  const Args: TArgs;
  out Names, Paths: TArray<string>
);

// Whether options name references to start from
function HasGroups(const Args: TArgs): Boolean;
// The references of these options. Before is empty, or `not:` for those after `--not`
function GroupRefs(
  const Repo: TRepo;
  const Args: TArgs;
  const Before: string = ''
): TArray<TRef>;
function ParseRevOptions(
  const Repo: TRepo;
  const Args: TArgs;
  const Names: TArray<string>;
  const Spec: TPathSpec
): TRevOptions;
// The condition of `--author`, `--grep` and so on, or nil
function MessageFilter(const Repo: TRepo; const Args: TArgs): TFunc<TCommit, Boolean>;

implementation

uses
  Pit.DateFormat,
  Pit.Files,
  Pit.Pack,
  Pit.Regex,
  Pit.Revisions,
  Pit.Wild;

procedure SplitArguments(
  const Repo: TRepo;
  const Args: TArgs;
  out Names, Paths: TArray<string>
);
begin
  Names := [];
  Paths := Args.AfterDashes;
  for var I := 0 to High(Args.Free) do
  begin
    var Text := Args.Free[I];
    var Probe := Default(TRevisionSet);
    var Id: TOid;
    if TryAddRevision(Repo, Text, Probe) or TryResolve(Repo, Text, Id) then
    begin
      Names := Names + [Text];
      Continue;
    end;
    if Args.HasDashes then
      raise EPit.CreateFmt('bad revision ''%s''', [Text]);
    // From the first path on there are only paths
    for var Path in Copy(Args.Free, I, Length(Args.Free)) do
    begin
      if not Path.StartsWith(':') and not HasWildcards(Path) and
          not StateOf(Repo.FullPath(RepoPath(Repo, Path))).Exists then
        raise UnknownRevision(Path);
      Paths := Paths + [Path];
    end;
    Exit;
  end;
end;

function HasGroups(const Args: TArgs): Boolean;
begin
  Result := False;
  var Options: TArray<string> := ['all', 'branches', 'tags', 'remotes', 'glob'];
  for var Name in Options do
    Result := Result or Args.Has(Name) or Args.Has('not:' + Name);
end;

function GroupRefs(const Repo: TRepo; const Args: TArgs; const Before: string): TArray<TRef>;
begin
  Result := [];
  var Patterns: TArray<string> := [];
  if Args.Has(Before + 'all') then
    Patterns := ['refs/*'];
  var Options: TArray<string> := ['branches', 'tags', 'remotes'];
  var Folders: TArray<string> := ['refs/heads/', 'refs/tags/', 'refs/remotes/'];
  for var I := 0 to 2 do
    for var Value in Args.GetAll(Before + Options[I]) do
      if Value = '' then
        Patterns := Patterns + [Folders[I] + '*']
      else if HasWildcards(Value) then
        Patterns := Patterns + [Folders[I] + Value]
      else
        Patterns := Patterns + [Folders[I] + Value + '/*'];
  for var Value in Args.GetAll(Before + 'glob') do
  begin
    var Full := Value;
    if not Full.StartsWith('refs/') then
      Full := 'refs/' + Full;
    if HasWildcards(Full) then
      Patterns := Patterns + [Full]
    else
      Patterns := Patterns + [Full.TrimRight(['/']) + '/*'];
  end;
  if Length(Patterns) = 0 then
    Exit;
  for var Pattern in Patterns do
    for var Item in Repo.Refs.List do
    begin
      if not WildMatch(Pattern, Item.Name, False) then
        Continue;
      var IsLeftOut := False;
      for var Value in Args.GetAll('exclude') do
        IsLeftOut := IsLeftOut or WildMatch(Value, Item.Name, False) or
            WildMatch('refs/heads/' + Value, Item.Name, False) and Args.Has(Before + 'branches') or
            WildMatch('refs/tags/' + Value, Item.Name, False) and Args.Has(Before + 'tags') or
            WildMatch('refs/remotes/' + Value, Item.Name, False) and Args.Has(Before + 'remotes');
      if not IsLeftOut then
        Result := Result + [Item];
    end;
  if Args.Has(Before + 'all') and not Repo.HeadCommit.IsZero then
  begin
    var Head := Default(TRef);
    Head.Name := 'HEAD';
    Head.Id := Repo.HeadCommit;
    Result := Result + [Head];
  end;
end;

function MakePatterns(const Repo: TRepo; const Args: TArgs; const Name: string): TArray<TPattern>;
begin
  Result := [];
  if not Args.Has(Name) then
    Exit;
  var Kind := DefaultPatternKind(Repo.Config);
  case Args.LastOf('basic-regexp extended-regexp fixed-strings perl-regexp') of
    'basic-regexp': Kind := TPatternKind.Basic;
    'extended-regexp': Kind := TPatternKind.Extended;
    'fixed-strings': Kind := TPatternKind.Fixed;
    'perl-regexp': Kind := TPatternKind.Perl;
  end;
  for var Value in Args.GetAll(Name) do
    for var Line in Value.Split([NewLine]) do
      Result := Result + [TPattern.Create(Line, Kind, Args.Has('regexp-ignore-case'))];
end;

function MessageFilter(const Repo: TRepo; const Args: TArgs): TFunc<TCommit, Boolean>;
begin
  Result := nil;
  if not Args.Has('author') and not Args.Has('committer') and not Args.Has('grep') then
    Exit;
  var Authors := MakePatterns(Repo, Args, 'author');
  var Committers := MakePatterns(Repo, Args, 'committer');
  var Texts := MakePatterns(Repo, Args, 'grep');
  var NeedsAll := Args.Has('all-match');
  var IsInverted := Args.Has('invert-grep');
  var AnyIn: TFunc<TArray<TPattern>, string, Boolean> :=
      function(Patterns: TArray<TPattern>; Line: string): Boolean
      begin
        Result := Length(Patterns) = 0;
        for var Pattern in Patterns do
          if Pattern.Matches(Line) then
            Exit(True);
      end;
  Result :=
      function(Commit: TCommit): Boolean
      begin
        var Author := Commit.Author.Substring(0, Commit.Author.LastIndexOf('>') + 1);
        var Committer := Commit.Committer.Substring(0, Commit.Committer.LastIndexOf('>') + 1);
        Result := AnyIn(Authors, Author) and AnyIn(Committers, Committer);
        if not Result or (Length(Texts) = 0) then
          Exit;
        var Lines := Chomp(Commit.Message).Split([NewLine]);
        var Found := 0;
        for var Pattern in Texts do
          for var Line in Lines do
            if Pattern.Matches(Line) then
            begin
              Inc(Found);
              Break;
            end;
        if NeedsAll then
          Result := Found = Length(Texts)
        else
          Result := Found > 0;
        Result := Result <> IsInverted;
      end;
end;

function ParseRevOptions(
  const Repo: TRepo;
  const Args: TArgs;
  const Names: TArray<string>;
  const Spec: TPathSpec
): TRevOptions;
begin
  Result := TRevOptions.Default;
  for var Name in Names do
  begin
    var Revisions := Default(TRevisionSet);
    if not TryAddRevision(Repo, Name, Revisions) then
    begin
      if Args.Has('ignore-missing') then
        Continue;
      raise UnknownRevision(Name);
    end;
    for var I := 0 to High(Revisions.Shown) do
      Result.AddTip(Revisions.Shown[I], Revisions.Symmetric and (I = 0), Name);
    Result.Hidden := Result.Hidden + Revisions.Hidden;
  end;
  var Id: TOid;
  for var Item in GroupRefs(Repo, Args, '') do
    if Repo.Objects.TryPeel(Item.Id, TObjectKind.Commit, Id) then
      Result.AddTip(Id, False, Item.Name);
  for var Item in GroupRefs(Repo, Args, 'not:') do
    if Repo.Objects.TryPeel(Item.Id, TObjectKind.Commit, Id) then
      Result.Hidden := Result.Hidden + [Id];

  case Args.LastOf('topo-order date-order author-date-order') of
    'topo-order': Result.Order := TRevOrder.Topological;
    'date-order': Result.Order := TRevOrder.TopologicalByDate;
    'author-date-order': Result.Order := TRevOrder.TopologicalByAuthorDate;
  end;
  if Args.LastOf('no-walk do-walk') = 'no-walk' then
  begin
    Result.NoWalk := True;
    case Args.Get('no-walk') of
      '', 'sorted': ;
      'unsorted': Result.Order := TRevOrder.AsGiven;
    else
      raise EPit.CreateError('invalid argument to --no-walk', 128);
    end;
  end;
  Result.Reversed := Length(Args.GetAll('reverse')) mod 2 = 1;
  Result.FirstParent := Args.Has('first-parent');
  if Args.LastOf('max-count #') = '#' then
    Result.MaxCount := Args.GetInt('#', -1)
  else
    Result.MaxCount := Args.GetInt('max-count', -1);
  Result.Skip := Args.GetInt('skip', 0);
  case Args.LastOf('merges min-parents no-min-parents') of
    'merges': Result.MinParents := 2;
    'min-parents': Result.MinParents := Args.GetInt('min-parents', 0);
  end;
  case Args.LastOf('no-merges max-parents no-max-parents') of
    'no-merges': Result.MaxParents := 1;
    'max-parents': Result.MaxParents := Args.GetInt('max-parents', MaxInt);
  end;
  if Result.MaxParents < 0 then
    Result.MaxParents := MaxInt;
  if Args.Has('since') then
    Result.Since := ParseLooseDate(Args.Get('since'));
  if Args.Has('since-as-filter') then
  begin
    Result.Since := ParseLooseDate(Args.Get('since-as-filter'));
    Result.SinceFilters := True;
  end;
  if Args.Has('max-age') then
    Result.Since := Int64.Parse(Args.Get('max-age'));
  if Args.Has('until') then
    Result.Until_ := ParseLooseDate(Args.Get('until'));
  if Args.Has('min-age') then
    Result.Until_ := Int64.Parse(Args.Get('min-age'));
  Result.Boundary := Args.Has('boundary');
  Result.LeftOnly := Args.Has('left-only');
  Result.RightOnly := Args.Has('right-only') or Args.Has('cherry');
  if Result.LeftOnly and Result.RightOnly then
    raise EPit.Create('--left-only is incompatible with --right-only or --cherry');
  Result.CherryPick := Args.Has('cherry-pick');
  Result.CherryMark := Args.Has('cherry-mark') or Args.Has('cherry');
  if Args.Has('cherry') then
    Result.MaxParents := 1;
  Result.AncestryPath := Args.Has('ancestry-path');
  for var Name in Args.GetAll('ancestry-path') do
    if Name <> '' then
      Result.PathThrough := Result.PathThrough + [ResolveCommit(Repo, Name)];
  if Result.AncestryPath and (Length(Result.PathThrough) = 0) and (Length(Result.Hidden) = 0) then
    raise EPit.Create('--ancestry-path given but there are no bottom commits');
  Result.Spec := Spec;
  Result.FullHistory := Args.Has('full-history');
  Result.SimplifyMerges := Args.Has('simplify-merges');
  Result.ByDecoration := Args.Has('simplify-by-decoration');
  Result.Sparse := Args.Has('sparse');
  Result.ShowPulls := Args.Has('show-pulls');
  Result.Rewrite := Args.Has('parents') or Args.Has('children');
  Result.Children := Args.Has('children');
  Result.Filter := MessageFilter(Repo, Args);
end;

end.
