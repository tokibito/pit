unit Pit.RevArgs;

// The options of log, rev-list and show that say which commits are meant (git-rev-list).

interface

uses
  Pit.Base,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.PathSpec,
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
      'simplify-by-decoration show-pulls ancestry-path=? parents children ignore-missing ' +
      'stdin bisect ';

type
  // The revisions and paths of a command, in the order in which they are given
  TRevInput = class(TRefObject)
  private
    FRepo: TRepo;
    FKeepsObjects: Boolean;
    FIgnoresMissing: Boolean;
    procedure AddObject(const Id: TOid; const Path: string);
    procedure ReadItems(const Args: TArgs);
  public
    Tips: TArray<TWalkTip>;
    Hidden: TArray<TOid>;
    Paths: TArray<string>;
    // As they were given, those after `--not` with `^`. References of groups are among them
    Names: TArray<string>;
    // Tags, trees and files that were named, with what `--objects` shows after them
    Objects: TArray<TWalkTip>;
    // Options have named references, even if there are none
    HasGroups: Boolean;
    // `A...B`
    IsSymmetric: Boolean;
    constructor Create(const ARepo: TRepo; const Args: TArgs; KeepsObjects: Boolean = False);
    procedure AddName(const Name: string; Negated: Boolean = False);
    // Whether nothing says where to start
    function IsEmpty: Boolean;
  end;

// Splits the free arguments into revisions and paths
procedure SplitArguments(
  const Repo: TRepo;
  const Args: TArgs;
  out Names, Paths: TArray<string>
);

function ParseRevOptions(
  const Repo: TRepo;
  const Args: TArgs;
  const Input: TRevInput;
  const Spec: TPathSpec
): TRevOptions;
// The condition of `--author`, `--grep` and so on, or nil
function MessageFilter(const Repo: TRepo; const Args: TArgs): TFunc<TCommit, Boolean>;
// Whether the names of `.mailmap` take the place of others
function UsesMailmap(const Repo: TRepo; const Args: TArgs): Boolean;

implementation

uses
  Pit.DateFormat,
  Pit.Files,
  Pit.Input,
  Pit.MailMap,
  Pit.Pack,
  Pit.Regex,
  Pit.Revisions,
  Pit.Wild,
  Pit.Worktrees;

const
  // What the standard input may have
  GroupFlags = 'all branches=? tags=? remotes=? glob= exclude= not';

procedure CheckPath(const Repo: TRepo; const Path: string);
begin
  if not Path.StartsWith(':') and not HasWildcards(Path) and
      ((Repo.WorkTree = '') or not StateOf(Repo.FullPath(RepoPath(Repo, Path))).Exists) then
    raise UnknownRevision(Path);
end;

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
      CheckPath(Repo, Path);
      Paths := Paths + [Path];
    end;
    Exit;
  end;
end;

{ TRevInput }

constructor TRevInput.Create(const ARepo: TRepo; const Args: TArgs; KeepsObjects: Boolean);
begin
  inherited Create;
  FRepo := ARepo;
  FKeepsObjects := KeepsObjects;
  FIgnoresMissing := Args.Has('ignore-missing');
  HasGroups := Args.Has('bisect');
  if HasGroups then
    for var Item in FRepo.Refs.List('refs/bisect/') do
      AddName(Item.Name, not Item.Name.StartsWith('refs/bisect/bad'));
  ReadItems(Args);
  if not Args.Has('stdin') then
    Exit;
  HasGroups := True;
  var Lines: TArray<string> := [];
  for var Line in InputLines do
  begin
    if Line = '' then
      Break;
    Lines := Lines + [Line];
  end;
  try
    ReadItems(TArgs.Create(Lines, GroupFlags));
  except
    on E: EPit do
      if E.ExitCode = 129 then
        raise EPit.Create(
          E.Message.Replace('unknown option `', 'invalid option ''--') + ' in --stdin mode'
        )
      else
        raise;
  end;
end;

procedure TRevInput.AddObject(const Id: TOid; const Path: string);
begin
  if not FKeepsObjects then
    Exit;
  var Item := Default(TWalkTip);
  Item.Id := Id;
  Item.Source := Path;
  Objects := Objects + [Item];
end;

procedure TRevInput.AddName(const Name: string; Negated: Boolean);
begin
  var Found := Default(TRevisionSet);
  var Id: TOid;
  if Negated then
    Names := Names + ['^' + Name]
  else
    Names := Names + [Name];
  if not TryAddRevision(FRepo, Name, Found) then
  begin
    var IsHidden := Name.StartsWith('^');
    if TryResolve(FRepo, Name.TrimLeft(['^']), Id) then
    begin
      // Only of interest for the list of objects
      if IsHidden = Negated then
        AddObject(Id, Name.Substring(Name.IndexOf(':') + 1).Replace(Name, ''));
      Exit;
    end;
    if FIgnoresMissing then
      Exit;
    raise UnknownRevision(Name);
  end;
  if Negated then
  begin
    Hidden := Hidden + Found.Shown;
    Found.Shown := Found.Hidden;
    Found.Hidden := [];
    Found.Symmetric := False;
  end
    // A tag that was named is an object of its own
  else if FKeepsObjects and (Length(Found.Shown) = 1) and TryResolve(FRepo, Name, Id) then
    while FRepo.Objects.Read(Id).Kind = TObjectKind.Tag do
    begin
      var Tag := FRepo.Objects.ReadTag(Id);
      AddObject(Id, Tag.Name);
      Id := Tag.Target;
    end;
  IsSymmetric := IsSymmetric or Found.Symmetric;
  Hidden := Hidden + Found.Hidden;
  for var I := 0 to High(Found.Shown) do
  begin
    var Tip := Default(TWalkTip);
    Tip.Id := Found.Shown[I];
    Tip.IsLeft := Found.Symmetric and (I = 0);
    Tip.Source := Name;
    Tips := Tips + [Tip];
  end;
end;

procedure TRevInput.ReadItems(const Args: TArgs);
begin
  var Excluded: TArray<string> := [];
  var InPaths := False;
  for var Item in Args.Items do
  begin
    var Prefix := '';
    var Pattern := Item.Value;
    case Item.Name of
      '':
      begin
        if not InPaths then
        begin
          var Probe := Default(TRevisionSet);
          var Id: TOid;
          if TryAddRevision(FRepo, Item.Value, Probe) or
              TryResolve(FRepo, Item.Value.TrimLeft(['^']), Id) or FIgnoresMissing then
          begin
            AddName(Item.Value, Item.IsNegated);
            Continue;
          end;
          if Args.HasDashes then
            raise EPit.CreateFmt('bad revision ''%s''', [Item.Value]);
          // From the first path on there are only paths
          InPaths := True;
        end;
        CheckPath(FRepo, Item.Value);
        Paths := Paths + [Item.Value];
        Continue;
      end;
      'exclude':
      begin
        Excluded := Excluded + [Item.Value];
        Continue;
      end;
      'all': Pattern := '*';
      'glob': ;
      'branches': Prefix := 'refs/heads/';
      'tags': Prefix := 'refs/tags/';
      'remotes': Prefix := 'refs/remotes/';
    else
      Continue;
    end;
    HasGroups := True;
    if Prefix = '' then
      Prefix := 'refs/'
    else if Pattern = '' then
      Pattern := '*';
    if not Pattern.StartsWith(Prefix) then
      Pattern := Prefix + Pattern;
    if not HasWildcards(Pattern) then
      Pattern := Pattern.TrimRight(['/']) + '/*';
    for var Ref in FRepo.Refs.List(Prefix) do
    begin
      if not WildMatch(Pattern, Ref.Name, False) then
        Continue;
      var IsLeftOut := False;
      for var Text in Excluded do
        // Patterns for branches and the like do not begin with the directory
        if Prefix = 'refs/' then
          IsLeftOut := IsLeftOut or WildMatch(Text, Ref.Name, False)
        else
          IsLeftOut := IsLeftOut or WildMatch(Prefix + Text, Ref.Name, False);
      if not IsLeftOut then
        AddName(Ref.Name, Item.IsNegated);
    end;
    if (Item.Name = 'all') and not FRepo.HeadCommit.IsZero then
      AddName('HEAD', Item.IsNegated);
    if Item.Name = 'all' then
      for var Info in ListWorktrees(FRepo) do
        if not Info.IsCurrent and not Info.Head.IsZero then
          AddName(Info.RefName('HEAD'), Item.IsNegated);
    Excluded := [];
  end;
  Paths := Paths + Args.AfterDashes;
end;

function TRevInput.IsEmpty: Boolean;
begin
  Result := not HasGroups and (Length(Names) = 0);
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
  var Map: TMailMap := nil;
  if UsesMailmap(Repo, Args) then
    Map := TMailMap.Create(Repo);
  Result :=
      function(Commit: TCommit): Boolean
      begin
        var Author := Commit.Author;
        var Committer := Commit.Committer;
        if Map <> nil then
        begin
          Author := Map.MapIdent(Author);
          Committer := Map.MapIdent(Committer);
        end;
        Author := Author.Substring(0, Author.LastIndexOf('>') + 1);
        Committer := Committer.Substring(0, Committer.LastIndexOf('>') + 1);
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

function UsesMailmap(const Repo: TRepo; const Args: TArgs): Boolean;
begin
  if (TArgs.Command = 'rev-list') or (TArgs.Command = 'shortlog') then
    Exit(False);
  case Args.LastOf('mailmap no-mailmap') of
    'mailmap': Result := True;
    'no-mailmap': Result := False;
  else
    Result := Repo.Config.GetBool('log.mailmap', True);
  end;
end;

function ParseRevOptions(
  const Repo: TRepo;
  const Args: TArgs;
  const Input: TRevInput;
  const Spec: TPathSpec
): TRevOptions;
begin
  Result := TRevOptions.Default;
  Result.Tips := Input.Tips;
  Result.Hidden := Input.Hidden;
  Result.IsSymmetric := Input.IsSymmetric;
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
