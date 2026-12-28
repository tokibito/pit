unit Pit.DiffOptions;

// The options of diff, log, show and so on that say what is shown of changes (git-diff,
// "OPTIONS"), and what is done to a list of changes before it is shown.

interface

uses
  Pit.Base,
  Pit.Changes,
  Pit.Oid,
  Pit.Output,
  Pit.Patch,
  Pit.PathSpec,
  Pit.Regex,
  Pit.Repo;

const
  DiffFlags = ' p|u|patch s|no-patch U|unified= raw patch-with-raw patch-with-stat stat=? ' +
      'stat-width= stat-name-width= stat-graph-width= stat-count= compact-summary numstat ' +
      'shortstat X|dirstat=? cumulative dirstat-by-file=? summary name-only name-status z ' +
      'full-index binary abbrev=? no-abbrev M|find-renames=? C|find-copies=? ' +
      'find-copies-harder B|break-rewrites=? no-renames l= diff-filter= S= G= find-object= output= pickaxe-all pickaxe-regex O= R ' +
      'relative=? no-relative a|text ignore-cr-at-eol ignore-space-at-eol ' +
      'b|ignore-space-change w|ignore-all-space ignore-blank-lines I|ignore-matching-lines= ' +
      'inter-hunk-context= W|function-context exit-code quiet ext-diff ' +
      'no-ext-diff textconv no-textconv src-prefix= dst-prefix= no-prefix default-prefix ' +
      'minimal patience histogram diff-algorithm= indent-heuristic no-indent-heuristic color=? no-color ' +
      'color-moved=? no-color-moved color-moved-ws= no-color-moved-ws ws-error-highlight= ' +
      'word-diff=? word-diff-regex= color-words=? check c cc submodule=? ignore-submodules=? ';

type
  TChangeFilter = class(TRefObject)
  private
    FRepo: TRepo;
    FOptions: TShowOptions;
    FReversed: Boolean;
    FLetters: string;
    FText: string;
    FPattern: TPattern;
    // Zero without --find-object
    FObject: TOid;
    // The pattern is for the lines that changed (`-G`)
    FInLines: Boolean;
    FShowsAll: Boolean;
    // What --ignore-submodules says
    FIgnored: string;
    FOrder: TArray<string>;
    function HasText(const Change: TChange; const ReadNew: TContentReader): Boolean;
    function Search(const Changes: TArray<TChange>; const ReadNew: TContentReader): TArray<
      TChange
    >;
    function PassLetters(const Changes: TArray<TChange>): TArray<TChange>;
    function Sort(const Changes: TArray<TChange>): TArray<TChange>;
  public
    constructor Create(const ARepo: TRepo; const Args: TArgs; const Options: TShowOptions);
    // Takes over options that have changed
    procedure UseOptions(const Options: TShowOptions);
    // Finds renames and copies, and leaves out what is not asked for. OldTree gives the sources
    // for --find-copies-harder
    function Apply(
      const Changes: TArray<TChange>;
      const OldTree: TOid;
      const ReadNew: TContentReader = nil
    ): TArray<TChange>;
    // Whether a commit without a change that is found is left out
    function IsSearch: Boolean;
    property Reversed: Boolean read FReversed;
  end;

// What --ignore-submodules says: none, untracked, dirty or all, or nothing
function IgnoreInSubmodules(const Args: TArgs): string;
// Command is the name in `color.COMMAND`
function ParseShowOptions(
  const Repo: TRepo;
  const Args: TArgs;
  const Command: string = 'diff'
): TShowOptions;
// The value of `--color`, for WantsColor
function ColorChoice(const Args: TArgs): string;
function FilterChanges(const Changes: TArray<TChange>; const Spec: TPathSpec): TArray<TChange>;
// With -R the prefixes change their places too
procedure SwapPrefixes(var Options: TShowOptions; const Args: TArgs);
// Swaps the sides
function ReverseChanges(const Changes: TArray<TChange>): TArray<TChange>;
// `core.abbrev` and the options, or 0
function AbbrevSizeOf(const Repo: TRepo; const Args: TArgs): Integer;

implementation

uses
  Pit.Color,
  Pit.Diff,
  Pit.Files,
  Pit.MovedLines,
  Pit.Objects,
  Pit.Pack,
  Pit.Platform,
  Pit.Revisions,
  Pit.Rewrites,
  Pit.Submodules,
  Pit.Wild,
  Pit.WordDiff,
  System.Classes,
  System.Generics.Collections,
  System.Generics.Defaults,
  System.SysUtils;

function ColorChoice(const Args: TArgs): string;
begin
  Result := '';
  case Args.LastOf('color no-color') of
    'color':
    begin
      Result := Args.Get('color');
      if Result = '' then
        Result := 'always';
      if (Result <> 'always') and (Result <> 'auto') and (Result <> 'never') then
        raise EPit.CreateError(
          'option `color'' expects "always", "auto", or "never"',
          129
        );
    end;
    'no-color': Result := 'never';
  end;
end;

function AbbrevSizeOf(const Repo: TRepo; const Args: TArgs): Integer;
begin
  Result := 0;
  var Setting := Repo.Config.Get('core.abbrev').ToLower;
  if (Setting = 'no') or (Setting = 'off') or (Setting = 'false') then
    Result := HexSize
  else if IsDigits(Setting) then
    Result := StrToInt(Setting);
  case Args.LastOf('abbrev no-abbrev') of
    'abbrev':
      if Args.Get('abbrev') <> '' then
      begin
        if not TryStrToInt(Args.Get('abbrev'), Result) then
          raise EPit.CreateError('option `abbrev'' expects a numerical value', 129);
        if Result < 4 then
          Result := 4
        else if Result > HexSize then
          Result := HexSize;
      end;
    'no-abbrev': Result := HexSize;
  end;
end;

function IgnoreInSubmodules(const Args: TArgs): string;
begin
  Result := Args.Get('ignore-submodules');
  if (Result = '') and Args.Has('ignore-submodules') then
    Result := 'all';
  case Result of
    '', 'none', 'untracked', 'dirty', 'all': ;
  else
    raise EPit.CreateFmt('bad --ignore-submodules argument: %s', [Result]);
  end;
end;

// `50%`, `5` and `05`, which are the digits of a fraction
function ParseScore(const Text: string; DefaultValue: Integer): Integer;
begin
  if Text = '' then
    Exit(DefaultValue);
  if not TryParseScore(Text, Result) then
    raise EPit.CreateError('invalid argument to find-renames', 129);
  if Result = 0 then
    Result := DefaultValue;
end;

// The value of --ws-error-highlight as the marks of the lines
function ParseSpaceMarks(const Text: string): string;
begin
  Result := '';
  for var Item in Text.Split([',']) do
    case Item.ToLower of
      'none': Result := '';
      'default': Result := '+';
      'all': Result := '+- ';
      'new': Result := Result + '+';
      'old': Result := Result + '-';
      'context': Result := Result + ' ';
    else
      raise EPit.CreateError(
        'unknown value after ws-error-highlight=' + Text.Substring(Text.IndexOf(Item)),
        129
      );
    end;
end;

function ParseShowOptions(
  const Repo: TRepo;
  const Args: TArgs;
  const Command: string
): TShowOptions;
begin
  Result := TShowOptions.Default;
  var Config := Repo.Config;
  Result.Patch := Args.Has('patch') or Args.Has('unified') or Args.Has('patch-with-raw') or
      Args.Has('patch-with-stat') or Args.Has('binary') or Args.Has('function-context');
  Result.Stat := Args.Has('stat') or Args.Has('patch-with-stat') or Args.Has('stat-width') or
      Args.Has('stat-name-width') or Args.Has('stat-graph-width') or Args.Has('stat-count') or
      Args.Has('compact-summary');
  Result.ShortStat := Args.Has('shortstat');
  Result.NumStat := Args.Has('numstat');
  Result.Summary := Args.Has('summary');
  Result.NameOnly := Args.Has('name-only');
  Result.NameStatus := Args.Has('name-status');
  Result.Raw := Args.Has('raw') or Args.Has('patch-with-raw');
  Result.FullIndex := Args.Has('full-index');
  Result.Binary := Args.Has('binary');
  Result.AsText := Args.Has('text');
  Result.Check := Args.Has('check');
  Result.Quiet := Args.Has('quiet');
  Result.CompactSummary := Args.Has('compact-summary');
  Result.Zeros := Args.Has('z');
  Result.AbbrevSize := AbbrevSizeOf(Repo, Args);
  Result.Context := Args.GetInt('unified', Config.GetInt('diff.context', 3));
  if Result.Context < 0 then
    raise EPit.CreateError('option `unified'' expects a non-negative integer value', 129);
  Result.Between := Args.GetInt('inter-hunk-context', Config.GetInt('diff.interhunkcontext', 0));
  Result.WholeFunctions := Args.Has('function-context');
  Result.NoTextConv := Args.LastOf('textconv no-textconv') = 'no-textconv';
  Result.Submodule := Config.Get('diff.submodule', 'short');
  if Args.Has('submodule') then
    Result.Submodule := Args.Get('submodule');
  if Result.Submodule = '' then
    Result.Submodule := 'log';
  if (Result.Submodule <> 'short') and (Result.Submodule <> 'log') and
      (Result.Submodule <> 'diff') then
    raise EPit.CreateError(
      'failed to parse --submodule option parameter: ''' + Result.Submodule + '''',
      129
    );
  Result.ExternalDiff := Args.LastOf('ext-diff no-ext-diff') = 'ext-diff';

  Result.StatNameWidth := Config.GetInt('diff.statnamewidth', 0);
  Result.StatGraphWidth := Config.GetInt('diff.statgraphwidth', 0);
  if Args.Get('stat') <> '' then
  begin
    var Parts := Args.Get('stat').Split([',']);
    if not TryStrToInt(Parts[0], Result.StatWidth) or
        (Length(Parts) > 1) and not TryStrToInt(Parts[1], Result.StatNameWidth) or
        (Length(Parts) > 2) and not TryStrToInt(Parts[2], Result.StatCount) then
      raise EPit.CreateError('invalid --stat value: ' + Args.Get('stat'), 129);
  end;
  Result.StatWidth := Args.GetInt('stat-width', Result.StatWidth);
  Result.StatNameWidth := Args.GetInt('stat-name-width', Result.StatNameWidth);
  Result.StatGraphWidth := Args.GetInt('stat-graph-width', Result.StatGraphWidth);
  Result.StatCount := Args.GetInt('stat-count', Result.StatCount);

  Result.DirStat := Args.Has('dirstat') or Args.Has('cumulative') or Args.Has('dirstat-by-file');
  Result.DirStatRules := string.Join(',', Args.GetAll('dirstat'));
  if Args.Has('cumulative') then
    Result.DirStatRules := Result.DirStatRules + ',cumulative';
  if Args.Has('dirstat-by-file') then
    Result.DirStatRules := Result.DirStatRules + ',files,' + Args.Get('dirstat-by-file');

  // Renames and copies
  case Config.Get('diff.renames', 'true').ToLower of
    'false', 'no', 'off', '0': Result.RenameScore := 0;
    'copies', 'copy': Result.CopyScore := DefaultRenameScore;
  end;
  if Args.Has('find-renames') then
    Result.RenameScore := ParseScore(Args.Get('find-renames'), DefaultRenameScore);
  if Args.Has('find-copies') then
  begin
    Result.CopyScore := ParseScore(Args.Get('find-copies'), DefaultRenameScore);
    if not Args.Has('find-renames') then
      Result.RenameScore := Result.CopyScore;
    // Given twice it looks at all files
    Result.AllSources := Length(Args.GetAll('find-copies')) > 1;
  end;
  if Args.Has('find-copies-harder') then
  begin
    Result.AllSources := True;
    if Result.CopyScore = 0 then
      Result.CopyScore := DefaultRenameScore;
  end;
  if Args.LastOf('find-renames find-copies find-copies-harder no-renames') = 'no-renames' then
  begin
    Result.RenameScore := 0;
    Result.CopyScore := 0;
  end;

  if Args.Has('break-rewrites') then
  begin
    var Parts := Args.Get('break-rewrites').Split(['/']);
    Result.BreakScore := 50;
    Result.RewriteScore := 60;
    if Length(Parts) > 0 then
      Result.BreakScore := ParseScore(Parts[0], 50);
    if Length(Parts) > 1 then
      Result.RewriteScore := ParseScore(Parts[1], 60);
  end;

  // How lines are compared
  var Algorithm := Config.Get('diff.algorithm');
  if Algorithm <> '' then
    Result.Settings.Algorithm := ParseAlgorithm(Algorithm);
  var Chosen := Args.LastOf('minimal patience histogram diff-algorithm');
  if Chosen = 'diff-algorithm' then
    Chosen := Args.Get('diff-algorithm');
  if Chosen <> '' then
  begin
    Result.Settings.Algorithm := ParseAlgorithm(Chosen);
    Result.HasAlgorithm := True;
  end;
  Result.Settings.IgnoreIndent :=
      (Args.LastOf('indent-heuristic no-indent-heuristic') = 'no-indent-heuristic') or
      not Config.GetBool('diff.indentheuristic', True) and not Args.Has('indent-heuristic');
  Result.Settings.IgnoreAllSpace := Args.Has('ignore-all-space');
  Result.Settings.IgnoreSpaceChange := Args.Has('ignore-space-change');
  Result.Settings.IgnoreSpaceAtEnd := Args.Has('ignore-space-at-eol');
  Result.Settings.IgnoreCarriageReturn := Args.Has('ignore-cr-at-eol');
  Result.Settings.IgnoreBlankLines := Args.Has('ignore-blank-lines');
  if Args.Has('ignore-matching-lines') then
  begin
    var Patterns: TArray<TPattern> := [];
    for var Text in Args.GetAll('ignore-matching-lines') do
      Patterns := Patterns + [TPattern.Create(Text, TPatternKind.Extended, False, True)];
    Result.Settings.IgnoreLines :=
        function(Line: string): Boolean
        begin
          Result := False;
          for var Pattern in Patterns do
            Result := Result or Pattern.Matches(Line);
        end;
  end;

  // Names
  if Config.GetBool('diff.noprefix', False) then
  begin
    Result.OldPrefix := '';
    Result.NewPrefix := '';
  end;
  case Args.LastOf('no-prefix default-prefix') of
    'no-prefix':
    begin
      Result.OldPrefix := '';
      Result.NewPrefix := '';
    end;
    'default-prefix':
    begin
      Result.OldPrefix := 'a/';
      Result.NewPrefix := 'b/';
    end;
  end;
  if Args.Has('src-prefix') then
    Result.OldPrefix := Args.Get('src-prefix');
  if Args.Has('dst-prefix') then
    Result.NewPrefix := Args.Get('dst-prefix');
  if Config.GetBool('diff.relative', False) then
    Result.Relative := Repo.Prefix;
  case Args.LastOf('relative no-relative') of
    'relative':
    begin
      Result.Relative := Args.Get('relative');
      if Result.Relative = '' then
        Result.Relative := Repo.Prefix;
    end;
    'no-relative': Result.Relative := '';
  end;

  // Colors and words
  var Choice := ColorChoice(Args);
  case Args.LastOf('word-diff color-words') of
    'word-diff':
      case Args.Get('word-diff') of
        '', 'plain': Result.WordDiff := TWordDiff.Plain;
        'color': Result.WordDiff := TWordDiff.Color;
        'porcelain': Result.WordDiff := TWordDiff.Porcelain;
        'none': ;
      else
        raise EPit.CreateError('bad --word-diff argument: ' + Args.Get('word-diff'), 129);
      end;
    'color-words': Result.WordDiff := TWordDiff.Color;
  end;
  Result.WordPattern := Args.Get('word-diff-regex', Args.Get('color-words'));
  if (Result.WordPattern <> '') and (Result.WordDiff = TWordDiff.None) then
    Result.WordDiff := TWordDiff.Plain;
  if (Result.WordDiff = TWordDiff.Color) and (Choice = '') then
    Choice := 'always';
  if Args.Has('output') and (Choice <> 'always') then
    Choice := 'never';
  Result.Colors := TColors.Create(Config, WantsColor(Config, Command, Choice));

  var Marks := Config.Get('diff.wserrorhighlight');
  if Marks <> '' then
    Result.SpaceMarks := ParseSpaceMarks(Marks);
  if Args.Has('ws-error-highlight') then
    Result.SpaceMarks := ParseSpaceMarks(Args.Get('ws-error-highlight'));
  Result.MoveMode := ParseMoveMode(Config.Get('diff.colormoved', 'no'));
  Result.MoveSpaces := ParseMoveSpaces(Config.Get('diff.colormovedws'));
  case Args.LastOf('color-moved no-color-moved') of
    'color-moved': Result.MoveMode := ParseMoveMode(Args.Get('color-moved'));
    'no-color-moved': Result.MoveMode := TMoveMode.None;
  end;
  case Args.LastOf('color-moved-ws no-color-moved-ws') of
    'color-moved-ws': Result.MoveSpaces := ParseMoveSpaces(Args.Get('color-moved-ws'));
    'no-color-moved-ws': Result.MoveSpaces := [];
  end;

  if Args.Has('output') then
  begin
    var Path := Args.Get('output');
    if not IsRooted(Path) and (Repo.WorkTree <> '') then
      Path := JoinPath(Repo.WorkTree, Repo.Prefix + Path);
    RedirectOutput(TFileStream.Create(Path, fmCreate), False);
  end;

  if Args.Has('no-patch') and
      (Args.LastOf(
        'no-patch patch unified stat raw name-only name-status numstat shortstat ' +
            'summary'
      ) =
      'no-patch') then
  begin
    Result.Patch := False;
    Result.Stat := False;
    Result.ShortStat := False;
    Result.NumStat := False;
    Result.Summary := False;
    Result.NameOnly := False;
    Result.NameStatus := False;
    Result.Raw := False;
    Result.DirStat := False;
  end;
end;

function FilterChanges(const Changes: TArray<TChange>; const Spec: TPathSpec): TArray<TChange>;
begin
  if (Spec = nil) or Spec.IsEmpty then
    Exit(Changes);
  var Kept := TVec<TChange>.Create;
  for var Change in Changes do
    if Spec.Matches(Change.Path) then
      Kept.Add(Change);
  Result := Kept.ToArray;
end;

procedure SwapPrefixes(var Options: TShowOptions; const Args: TArgs);
begin
  if not Odd(Length(Args.GetAll('R'))) then
    Exit;
  var Old := Options.OldPrefix;
  Options.OldPrefix := Options.NewPrefix;
  Options.NewPrefix := Old;
end;

function ReverseChanges(const Changes: TArray<TChange>): TArray<TChange>;
begin
  Result := Copy(Changes);
  for var I := 0 to High(Result) do
  begin
    var Change := Changes[I];
    Result[I].OldPath := Change.Path;
    Result[I].Path := Change.OldPath;
    if Change.Status = 'U' then
      Result[I].Path := Change.Path;
    Result[I].OldMode := Change.NewMode;
    Result[I].NewMode := Change.OldMode;
    Result[I].OldId := Change.NewId;
    Result[I].NewId := Change.OldId;
    if Change.Status = 'A' then
      Result[I].Status := 'D'
    else if Change.Status = 'D' then
      Result[I].Status := 'A';
  end;
end;

{ TChangeFilter }

constructor TChangeFilter.Create(
  const ARepo: TRepo;
  const Args: TArgs;
  const Options: TShowOptions
);
begin
  inherited Create;
  FRepo := ARepo;
  FOptions := Options;
  FReversed := Length(Args.GetAll('R')) mod 2 = 1;
  FLetters := string.Join('', Args.GetAll('diff-filter'));
  for var C in FLetters do
    if not CharInSet(C.ToUpper, ['A', 'B', 'C', 'D', 'M', 'R', 'T', 'U', 'X', '*']) then
      raise EPit.CreateError(
        'unknown change class ''' + C + ''' in --diff-filter=' + FLetters,
        129
      );
  if Ord(Args.Has('S')) + Ord(Args.Has('G')) + Ord(Args.Has('find-object')) > 1 then
    raise EPit.Create(
      'options ''-G'', ''-S'', and ''--find-object'' cannot be used together'
    );
  if Args.Has('find-object') and not TryResolve(ARepo, Args.Get('find-object'), FObject) then
    raise EPit.CreateError('unable to resolve ''' + Args.Get('find-object') + '''', 129);
  var IgnoreCase := Args.Has('regexp-ignore-case');
  if Args.Has('G') then
  begin
    if Args.Has('pickaxe-regex') then
      raise EPit.Create('options ''-G'' and ''--pickaxe-regex'' cannot be used together');
    FPattern := TPattern.Create(Args.Get('G'), TPatternKind.Extended, IgnoreCase);
    FInLines := True;
  end
  else if Args.Has('S') then
  begin
    FText := Args.Get('S');
    if Args.Has('pickaxe-regex') then
      FPattern := TPattern.Create(FText, TPatternKind.Extended, IgnoreCase, True)
    else
      FPattern := TPattern.Create(FText, TPatternKind.Fixed, IgnoreCase);
  end;
  FShowsAll := Args.Has('pickaxe-all');
  FIgnored := IgnoreInSubmodules(Args);
  var OrderFile := Args.Get('O', ARepo.Config.Get('diff.orderfile'));
  if OrderFile <> '' then
  begin
    var Path := ExpandHome(OrderFile);
    if not IsRooted(Path) then
      Path := JoinPath(ARepo.WorkTree, ARepo.Prefix + Path);
    if not IsFile(Path) then
      raise EPit.CreateFmt('could not read order file ''%s''', [OrderFile]);
    for var Line in ReadText(Path).Split([NewLine]) do
      if (Line <> '') and not Line.StartsWith('#') then
        FOrder := FOrder + [Line];
  end;
end;

procedure TChangeFilter.UseOptions(const Options: TShowOptions);
begin
  FOptions := Options;
end;

function TChangeFilter.IsSearch: Boolean;
begin
  Result := (FPattern <> nil) or (FLetters <> '') or not FObject.IsZero;
end;

function CountMatches(const Pattern: TPattern; const Text: string): Integer;
begin
  Result := 0;
  var At := 1;
  var Place: Integer;
  var Size: Integer;
  while (At <= Length(Text)) and Pattern.Find(Text, At, Place, Size) do
  begin
    Inc(Result);
    At := Place + Size;
    if Size = 0 then
      Inc(At);
  end;
end;

function TChangeFilter.HasText(const Change: TChange; const ReadNew: TContentReader): Boolean;
begin
  if (Change.Status = 'U') or (Change.OldId = Change.NewId) then
    Exit(False);
  var Contents := LoadContents(FRepo, Change, ReadNew, FOptions.ReadOld);
  if FInLines then
  begin
    if not FOptions.AsText and
        (Contents.Driver.IsBinary(Contents.Old) or Contents.Driver.IsBinary(Contents.New)) then
      Exit(False);
    var Diff := CompareTexts(Contents.Old, Contents.New, FOptions.Settings);
    for var Hunk in Diff.Hunks do
    begin
      for var I := Hunk.OldStart to Hunk.OldStart + Hunk.OldCount - 1 do
        if FPattern.Matches(Chomp(Diff.OldLines.LineText(I))) then
          Exit(True);
      for var I := Hunk.NewStart to Hunk.NewStart + Hunk.NewCount - 1 do
        if FPattern.Matches(Chomp(Diff.NewLines.LineText(I))) then
          Exit(True);
    end;
    Exit(False);
  end;
  Result := CountMatches(FPattern, ToLossless(Contents.Old, IsUtf8(Contents.Old))) <>
      CountMatches(FPattern, ToLossless(Contents.New, IsUtf8(Contents.New)));
end;

function TChangeFilter.Search(
  const Changes: TArray<TChange>;
  const ReadNew: TContentReader
): TArray<TChange>;
begin
  if (FPattern = nil) and FObject.IsZero then
    Exit(Changes);
  if FPattern <> nil then
    PrefetchChanges(FRepo.Objects, Changes, not Assigned(ReadNew));
  Result := [];
  for var Change in Changes do
    if not FObject.IsZero and ((Change.OldId = FObject) or (Change.NewId = FObject)) or
        FObject.IsZero and HasText(Change, ReadNew) then
      if FShowsAll then
        Exit(Changes)
      else
        Result := Result + [Change];
end;

function TChangeFilter.PassLetters(const Changes: TArray<TChange>): TArray<TChange>;
begin
  if FLetters = '' then
    Exit(Changes);
  // Small letters leave out
  var HasWanted := False;
  for var C in FLetters do
    HasWanted := HasWanted or (C <> '*') and (C.ToUpper = C);
  Result := [];
  for var Change in Changes do
    if not FLetters.Contains(Change.Status.ToLower) and
        (not HasWanted or FLetters.Contains(Change.Status) or
        Change.IsRewrite and FLetters.Contains('B')) then
      Result := Result + [Change];
  // All or none
  if FLetters.Contains('*') and (Length(Result) > 0) then
    Result := Changes;
end;

function TChangeFilter.Sort(const Changes: TArray<TChange>): TArray<TChange>;
begin
  if Length(FOrder) = 0 then
    Exit(Changes);
  var Places := TDictionary<string, Integer>.Create;
  try
    for var Change in Changes do
    begin
      var Place := Length(FOrder);
      for var I := High(FOrder) downto 0 do
      begin
        // Also a directory above can match
        var Path := Change.Path;
        while Path <> '' do
        begin
          if WildMatch(FOrder[I], Path, False) then
            Place := I;
          Path := ParentOf(Path);
        end;
      end;
      Places.AddOrSetValue(Change.Path, Place);
    end;
    Result := Copy(Changes);
    TArray.Sort<TChange>(
      Result,
      TComparer<TChange>.Construct(
        function(const X, Y: TChange): Integer
        begin
          Result := Places[X.Path] - Places[Y.Path];
        end
      )
    );
  finally
    Places.Free;
  end;
end;

function TChangeFilter.Apply(
  const Changes: TArray<TChange>;
  const OldTree: TOid;
  const ReadNew: TContentReader
): TArray<TChange>;
begin
  Result := Changes;
  // A submodule can be left out altogether
  for var Change in Changes do
    if (Change.OldMode = ModeSubmodule) or (Change.NewMode = ModeSubmodule) then
      if IgnoreFor(FRepo, Change.Path, FIgnored, 'untracked') = 'all' then
      begin
        var Left: TArray<TChange> := [];
        for var Item in Result do
          if Item.Path <> Change.Path then
            Left := Left + [Item];
        Result := Left;
      end;
  if FOptions.Relative <> '' then
  begin
    Result := [];
    for var Change in Changes do
      if Change.Path.StartsWith(FOptions.Relative) then
        Result := Result + [Change];
  end;
  if FReversed then
    Result := ReverseChanges(Result);
  var Whole := Result;
  if FOptions.BreakScore > 0 then
    Result := BreakRewrites(
      FRepo,
      Result,
      FOptions.BreakScore,
      FOptions.RewriteScore,
      FOptions.CopyScore > 0,
      ReadNew,
      FOptions.ReadOld
    );
  if FOptions.CopyScore > 0 then
  begin
    var More: TArray<TFileEntry> := [];
    if FOptions.AllSources then
      if FReversed then
        More := []
      else if not OldTree.IsZero then
        More := FlattenTree(FRepo.Objects, OldTree);
    Result := DetectCopies(FRepo.Objects, Result, More, FOptions.CopyScore, ReadNew);
  end
  else if FOptions.RenameScore > 0 then
    Result := DetectRenames(FRepo.Objects, Result, FOptions.RenameScore, True, nil, ReadNew);
  if FOptions.BreakScore > 0 then
    Result := JoinRewrites(
      FRepo,
      Whole,
      Result,
      FOptions.RewriteScore,
      ReadNew,
      FOptions.ReadOld
    );
  Result := PassLetters(Sort(Search(Result, ReadNew)));
end;

end.
