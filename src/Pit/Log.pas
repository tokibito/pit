unit Pit.Log;

// The commands log and show.

interface

uses
  Pit.Base,
  Pit.Command,
  Pit.DiffOptions,
  Pit.Format,
  Pit.Graph,
  Pit.LineLog,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Patch,
  Pit.PathSpec,
  Pit.Repo,
  Pit.RevWalk,
  System.SysUtils;

function RunLog(const Context: TContext): Integer;

procedure RegisterLog;

type
  // How the changes of a merge are shown
  TMergeStyle = (
    // Only for show and log: nothing for log
    None,
    FirstParent,
    // Against each parent
    Separate,
    // `-c` and `--cc`
    Combined,
    Dense,
    // Against what merging the parents once more gives
    Remerge
  );

  // Shows commits with their changes
  TCommitWriter = class(TRefObject)
  private
    FRepo: TRepo;
    FShown: Boolean;
    // The last line has no end yet
    FInLine: Boolean;
    FHasChanges: Boolean;
    // The patch is one of a merge against all parents
    FIsMerged: Boolean;
    // The changes of a merge against the result of merging again
    procedure ShowRemerge(const Commit: TCommit);
    function DiffOf(
      const Commit: TCommit;
      const Parent: TOid;
      const Style: TMergeStyle
    ): TBytes;
    procedure EmitText(const Text: TBytes);
    procedure FinishGraph;
    // The header, and the changes when there are any
    procedure ShowOne(const Commit: TCommit; const Context: TCommitContext; const Diff: TBytes);
  public
    Options: TShowOptions;
    Filter: TChangeFilter;
    Spec: TPathSpec;
    Format: TCommitFormat;
    Merges: TMergeStyle;
    // nil without --graph
    Graph: TGraph;
    // Moves the graph on to the commit that is shown next; nil when it was called
    MoveGraph: TProc;
    // The path of `--follow`, which changes with renames
    Follow: string;
    // nil without `-L`
    Lines: TLineLog;
    // A commit without a parent has all its files as changes
    ShowsRoot: Boolean;
    // `--check` has found some
    HasErrors: Boolean;
    // Commits without changes are left out
    SkipsEmpty: Boolean;
    constructor Create(const ARepo: TRepo);
    // Moves the graph on to the commit
    procedure DrawNext;
    // The next commit has nothing before it
    procedure Restart;
    // Returns whether the commit was shown
    function Show(const Commit: TCommit; const Context: TCommitContext): Boolean;
  end;

// `<`, `>`, `=`, `+` or `-` as the options ask for, or #0
function MarkOf(const Item: TRevItem; const Args: TArgs): Char;
// What `%m` shows
function SideOf(const Item: TRevItem; const Args: TArgs): Char;
function MergeStyleOf(const Repo: TRepo; const Args: TArgs; DefaultStyle: TMergeStyle): TMergeStyle;

const
  FormatFlags = ' oneline pretty=? format= abbrev-commit no-abbrev-commit date= relative-date ' +
      'decorate=? no-decorate decorate-refs= decorate-refs-exclude= clear-decorations ' +
      'expand-tabs=? no-expand-tabs use-mailmap|mailmap no-use-mailmap|no-mailmap ' +
      'show-signature no-show-signature show-notes|notes=? no-notes ';

function FormatFrom(
  const Repo: TRepo;
  const Args: TArgs;
  const Options: TShowOptions;
  const DefaultName: string = ''
): TCommitFormat;

// The files of a merge that are not as in one of its parents
procedure ShowMergeCombined(
  const Repo: TRepo;
  const Commit: TCommit;
  const Spec: TPathSpec;
  const Options: TShowOptions
);

implementation

uses
  Pit.Changes,
  Pit.Color,
  Pit.Combined,
  Pit.DateFormat,
  Pit.Files,
  Pit.History,
  Pit.Merge,
  Pit.NotesStore,
  Pit.Pack,
  Pit.Pager,
  Pit.Refs,
  Pit.Regex,
  Pit.RevArgs,
  Pit.Revisions,
  System.Generics.Collections;

const
  MergeFlags = ' m diff-merges= no-diff-merges remerge-diff ';
  LogFlags = DiffFlags + RevFlags + FormatFlags + MergeFlags +
      ' graph no-graph source follow no-follow L= g|walk-reflogs root r ' +
      'full-diff ';

{ Formats }

function FormatFrom(
  const Repo: TRepo;
  const Args: TArgs;
  const Options: TShowOptions;
  const DefaultName: string
): TCommitFormat;
begin
  var Settings := TFormatOptions.Default;
  var Config := Repo.Config;
  Settings.Name := DefaultName;
  if Settings.Name = '' then
    Settings.Name := Config.Get('format.pretty', 'medium');
  Settings.Abbreviate := Config.GetBool('log.abbrevcommit', False);
  case Args.LastOf('oneline pretty format') of
    'oneline':
    begin
      Settings.Name := 'oneline';
      Settings.Abbreviate := True;
    end;
    'pretty': Settings.Name := Args.Get('pretty');
    'format':
    begin
      Settings.Name := Args.Get('format');
      if Settings.Name = '' then
        Settings.Name := 'tformat:';
    end;
  end;
  if (Settings.Name = '') and (Args.LastOf('oneline pretty format') = 'pretty') then
    Settings.Name := 'medium';
  case Args.LastOf('abbrev-commit no-abbrev-commit') of
    'abbrev-commit': Settings.Abbreviate := True;
    'no-abbrev-commit': Settings.Abbreviate := False;
  end;
  Settings.AbbrevSize := Options.AbbrevSize;

  var Dates := Config.Get('log.date');
  case Args.LastOf('date relative-date') of
    'date':
    begin
      Dates := Args.Get('date');
      Settings.HasDates := True;
    end;
    'relative-date':
    begin
      Dates := 'relative';
      Settings.HasDates := True;
    end;
  end;
  if Dates <> '' then
    Settings.Dates := TDateMode.Parse(Dates);

  Settings.Colors := Options.Colors;
  Settings.Decorate := Config.Get('log.decorate', 'auto').ToLower;
  case Args.LastOf('decorate no-decorate') of
    'decorate':
    begin
      Settings.Decorate := Args.Get('decorate');
      if Settings.Decorate = '' then
        Settings.Decorate := 'short';
    end;
    'no-decorate': Settings.Decorate := 'no';
  end;
  case Settings.Decorate of
    'auto':
      if WantsColor(Config, 'none', 'auto') then
        Settings.Decorate := 'short'
      else
        Settings.Decorate := 'no';
    'true', 'yes', 'on', '1': Settings.Decorate := 'short';
    'false', 'off', '0': Settings.Decorate := 'no';
    'short', 'full', 'no': ;
  else
    raise EPit.CreateFmt('invalid --decorate option: %s', [Settings.Decorate]);
  end;
  if not Args.Has('clear-decorations') then
  begin
    Settings.DecorateRefs := Args.GetAll('decorate-refs');
    Settings.DecorateExclude := Args.GetAll('decorate-refs-exclude') +
        Config.GetAll('log.excludedecoration');
  end
  else
    Settings.DecorateRefs := ['refs/', 'HEAD'];

  Settings.UseMailmap := UsesMailmap(Repo, Args);
  case Args.LastOf('expand-tabs no-expand-tabs') of
    'expand-tabs':
      if not TryStrToInt(Args.Get('expand-tabs', '8') + '', Settings.TabSize) then
        if Args.Get('expand-tabs') = '' then
          Settings.TabSize := 8
        else
          raise EPit.CreateFmt('''%s'': not a non-negative integer', [Args.Get('expand-tabs')]);
    'no-expand-tabs': Settings.TabSize := 0;
  end;
  // Without options a format that was asked for has no notes
  var Notes := NotesFrom(Repo, Args, Args.LastOf('oneline pretty format') = '');
  if Notes <> nil then
    Settings.NotesRefs := Notes.Refs;
  Settings.KnowsNotes := (Notes <> nil) or not Args.Has('no-notes');
  Settings.ShowSignature := Config.GetBool('log.showsignature', False);
  case Args.LastOf('show-signature no-show-signature') of
    'show-signature': Settings.ShowSignature := True;
    'no-show-signature': Settings.ShowSignature := False;
  end;
  Result := TCommitFormat.Create(Repo, Settings);
end;

function MergeStyleOf(
  const Repo: TRepo;
  const Args: TArgs;
  DefaultStyle: TMergeStyle
): TMergeStyle;
begin
  Result := DefaultStyle;
  if Args.Has('first-parent') then
    Result := TMergeStyle.FirstParent;
  var Last := Args.LastOf('m c cc diff-merges no-diff-merges remerge-diff');
  var Name := '';
  case Last of
    'c': Result := TMergeStyle.Combined;
    'cc': Result := TMergeStyle.Dense;
    'remerge-diff': Result := TMergeStyle.Remerge;
    'no-diff-merges': Result := TMergeStyle.None;
    'diff-merges': Name := Args.Get('diff-merges');
    'm': Name := 'on';
  end;
  if (Name = 'on') or (Name = 'm') then
    Name := Repo.Config.Get('log.diffmerges', 'separate');
  if (Name = 'separate') and Args.Has('first-parent') then
    Name := 'first-parent';
  case Name of
    '': ;
    'off', 'none': Result := TMergeStyle.None;
    '1', 'first-parent': Result := TMergeStyle.FirstParent;
    'separate', 'on', 'm': Result := TMergeStyle.Separate;
    'c', 'combined': Result := TMergeStyle.Combined;
    'cc', 'dense-combined': Result := TMergeStyle.Dense;
    'r', 'remerge': Result := TMergeStyle.Remerge;
  else
    raise EPit.CreateFmt('invalid value for ''%s'': ''%s''', ['--diff-merges', Name]);
  end;
end;

{ TCommitWriter }

constructor TCommitWriter.Create(const ARepo: TRepo);
begin
  inherited Create;
  FRepo := ARepo;
  ShowsRoot := True;
end;

// Changes of the followed file. When it is new it may come from another one, whose name is the one
// to look for from then on.
function FollowPath(
  const Repo: TRepo;
  const Changes: TArray<TChange>;
  const OldTree: TOid;
  const Options: TShowOptions;
  var Path: string
): TArray<TChange>;
begin
  Result := [];
  for var Change in Changes do
    if Change.Path = Path then
    begin
      Result := [Change];
      if Change.Status <> 'A' then
        Exit;
      var Score := Options.RenameScore;
      if Score = 0 then
        Score := DefaultRenameScore;
      // The file alone against everything that was there
      var Others: TArray<TChange> := [];
      for var Other in Changes do
        if Other.OldMode <> 0 then
          Others := Others + [Other];
      var More: TArray<TFileEntry> := [];
      if not OldTree.IsZero then
        More := FlattenTree(Repo.Objects, OldTree);
      for var Other in DetectCopies(Repo.Objects, Others + [Change], More, Score) do
        if (Other.Path = Path) and (Other.Status <> 'A') then
        begin
          Path := Other.OldPath;
          Exit([Other]);
        end;
      Exit;
    end;
end;

function TreeOf(const Repo: TRepo; const Commit: TOid): TOid;
begin
  if Commit.IsZero then
    Exit(TOid.Zero);
  Result := Repo.Objects.ReadCommit(Commit).Tree;
end;

procedure ShowMergeCombined(
  const Repo: TRepo;
  const Commit: TCommit;
  const Spec: TPathSpec;
  const Options: TShowOptions
);
begin
  // The changes against each parent by path
  var Changes := TDictionary<string, TArray<TChange>>.Create;
  try
    for var Parent in Commit.Parents do
      for var Change in FilterChanges(
        DiffTrees(Repo.Objects, TreeOf(Repo, Parent), Commit.Tree),
        Spec
      ) do
      begin
        var Old: TArray<TChange>;
        if not Changes.TryGetValue(Change.Path, Old) then
          Old := [];
        Changes.AddOrSetValue(Change.Path, Old + [Change]);
      end;
    var Paths := Changes.Keys.ToArray;
    TArray.Sort<string>(Paths);
    for var Path in Paths do
    begin
      var Items := Changes[Path];
      if Length(Items) < Length(Commit.Parents) then
        Continue;
      if Options.NameOnly then
      begin
        EmitLine(Options.NameText(Path));
        Continue;
      end;
      if Options.NameStatus or Options.Raw then
      begin
        var Letters := '';
        var Line := StringOfChar(':', Length(Items));
        for var Item in Items do
        begin
          Letters := Letters + Item.Status;
          Line := Line + IntToOctal(Item.OldMode).PadLeft(6, '0') + ' ';
        end;
        Line := Line + IntToOctal(Items[0].NewMode).PadLeft(6, '0') + ' ';
        for var Item in Items do
          Line := Line + RawIdText(Repo, Options, Item.OldId) + ' ';
        Line := Line + RawIdText(Repo, Options, Items[0].NewId) + ' ';
        if Options.NameStatus then
          Line := '';
        EmitLine(Line + Letters + #9 + Options.NameText(Path));
        if not Options.Patch then
          Continue;
      end;
    end;
    if not Options.Patch then
      Exit;
    if Options.Raw and (Length(Paths) > 0) then
      EmitLine('');
    for var Path in Paths do
    begin
      var Items := Changes[Path];
      if Length(Items) < Length(Commit.Parents) then
        Continue;
      var Parents: TArray<TParentFile> := [];
      for var Change in Items do
      begin
        var Parent := Default(TParentFile);
        Parent.Mode := Change.OldMode;
        Parent.Id := Change.OldId;
        if Change.OldMode <> 0 then
          Parent.Data := LoadContents(Repo, Change, nil, nil).Old;
        Parents := Parents + [Parent];
      end;
      var Data: TBytes := [];
      if Items[0].NewMode <> 0 then
        Data := LoadContents(Repo, Items[0], nil, nil).New;
      ShowCombined(Repo, Path, Parents, Items[0].NewMode, Items[0].NewId, Data, Options);
    end;
  finally
    Changes.Free;
  end;
end;

procedure TCommitWriter.Restart;
begin
  FShown := False;
end;

procedure TCommitWriter.ShowRemerge(const Commit: TCommit);
begin
  // Nothing of it is stored
  FRepo.Objects.KeepInMemory;
  var LabelOf: TFunc<TOid, string> :=
      function(Id: TOid): string
      begin
        Result := FRepo.Objects.Abbreviate(Id) + ' (' + FRepo.Objects.ReadCommit(Id).Subject + ')';
      end;
  var Merging := Default(TMergeOptions);
  Merging.Labels.Ours := LabelOf(Commit.Parents[0]);
  Merging.Labels.Theirs := LabelOf(Commit.Parents[1]);
  Merging.Labels.Base := 'merged common ancestors';
  var Bases := MergeBases(FRepo.Objects, Commit.Parents[0], Commit.Parents[1]);
  if Length(Bases) = 1 then
    Merging.Labels.Base := FRepo.Objects.Abbreviate(Bases[0])
  else if Length(Bases) = 0 then
    Merging.Labels.Base := 'empty tree';
  if FRepo.Config.Get('merge.conflictstyle').ToLower.EndsWith('diff3') then
    Merging.Style := TConflictStyle.Diff3;
  var Merged := MergeCommits(FRepo.Objects, Commit.Parents[0], Commit.Parents[1], Merging);
  var Shown := Options;
  Shown.Remarks := TDictionary<string, TArray<string>>.Create;
  for var I := 0 to High(Merged.Messages) do
  begin
    var Lines: TArray<string> := [];
    for var Line in Chomp(Merged.Messages[I]).Split([NewLine]) do
      if Line.StartsWith('CONFLICT') then
        Lines := Lines + ['remerge ' + Line];
    if (Length(Lines) > 0) and
        ((Spec = nil) or Spec.IsEmpty or Spec.Matches(Merged.MessagePaths[I])) then
      Shown.Remarks.Add(Merged.MessagePaths[I], Lines);
  end;
  var Changes := Filter.Apply(
    FilterChanges(DiffTrees(FRepo.Objects, Merged.Tree, Commit.Tree), Spec),
    Merged.Tree
  );
  if Filter.IsSearch then
    for var Path in Shown.Remarks.Keys.ToArray do
    begin
      // Only with the changes that were found
      var IsFound := False;
      for var Change in Changes do
        IsFound := IsFound or (Change.Path = Path);
      if not IsFound then
        Shown.Remarks.Remove(Path);
    end;
  if (Length(Changes) = 0) and (Shown.Remarks.Count = 0) then
    Exit;
  FHasChanges := True;
  if Options.HasAny then
    ShowChanges(FRepo, Changes, Shown);
  Shown.Remarks.Free;
end;

function TCommitWriter.DiffOf(
  const Commit: TCommit;
  const Parent: TOid;
  const Style: TMergeStyle
): TBytes;
begin
  if not Options.HasAny and not Filter.IsSearch and (Follow = '') and not SkipsEmpty then
    Exit([]);
  if Parent.IsZero and not ShowsRoot then
    Exit([]);
  var OldTree := TreeOf(FRepo, Parent);
  Result := Capture(
    procedure
    begin
      if Style = TMergeStyle.Remerge then
      begin
        ShowRemerge(Commit);
        Exit;
      end;
      if Style in [TMergeStyle.Combined, TMergeStyle.Dense] then
      begin
        var Merged := Options;
        Merged.AllCombined := Style = TMergeStyle.Combined;
        if Options.Stat or Options.ShortStat or Options.NumStat or Options.Summary or
            Options.DirStat then
        begin
          // Numbers are against the first parent
          var Numbers := Options;
          Numbers.Patch := False;
          Numbers.Raw := False;
          ShowChanges(
            FRepo,
            Filter.Apply(
              FilterChanges(DiffTrees(FRepo.Objects, OldTree, Commit.Tree), Spec),
              OldTree
            ),
            Numbers
          );
          Merged.Raw := False;
          var Rest := Capture(
            procedure
            begin
              ShowMergeCombined(FRepo, Commit, Spec, Merged);
            end
          );
          if Length(Rest) > 0 then
            EmitLine('');
          EmitBytes(Rest);
          Exit;
        end;
        ShowMergeCombined(FRepo, Commit, Spec, Merged);
        Exit;
      end;
      var Changes := DiffTrees(FRepo.Objects, OldTree, Commit.Tree);
      if Follow <> '' then
        Changes := FollowPath(FRepo, Changes, OldTree, Options, Follow)
      else
        Changes := FilterChanges(Changes, Spec);
      Changes := Filter.Apply(Changes, OldTree);
      if Length(Changes) = 0 then
        Exit;
      FHasChanges := True;
      if Options.Check then
        HasErrors := CheckChanges(FRepo, Changes, Options) or HasErrors
      else if Options.HasAny then
        ShowChanges(FRepo, Changes, Options);
    end
  );
end;

procedure TCommitWriter.DrawNext;
begin
  if Assigned(MoveGraph) then
    MoveGraph();
  MoveGraph := nil;
end;

procedure TCommitWriter.EmitText(const Text: TBytes);
begin
  if Graph = nil then
  begin
    EmitBytes(Text);
    Exit;
  end;
  var At := 0;
  while At < Length(Text) do
  begin
    var Stop := IndexOfByte(Text, 10, At);
    if Stop < 0 then
      Stop := Length(Text);
    // git forgets the graph before this line of the patch of a merge
    var IsBare := FIsMerged and (At > 0) and (Stop - At > 20) and
        SameBytes(Copy(Text, At, 5), BytesOf('mode '));
    if not FInLine and not IsBare then
    begin
      while not Graph.IsCommitDrawn and not Graph.IsAtCommit do
        EmitLine(Graph.NextLine);
      Emit(Graph.NextLine);
    end;
    EmitBytes(Copy(Text, At, Stop - At + 1));
    FInLine := Stop = Length(Text);
    At := Stop + 1;
  end;
end;

procedure TCommitWriter.ShowOne(
  const Commit: TCommit;
  const Context: TCommitContext;
  const Diff: TBytes
);
begin
  if FShown and (Format.IsLong or Format.Separated) then
  begin
    if FInLine then
      EmitLine('')
    else if Graph <> nil then
      EmitLine(Graph.Padding)
    else if Options.Zeros then
      Emit(#0)
    else
      EmitLine('');
    FInLine := False;
  end;
  FShown := True;
  var Text := Format.Show(Commit, Context);
  if Options.Zeros and not Format.IsLong and not Format.Separated then
    Text := Chomp(Text) + #0;
  if (Graph <> nil) and Format.IsUser and not Format.Separated then
  begin
    // The line break at the end is a line of its own after the text has ended with one
    Text := Chomp(Text);
    EmitText(BytesOf(Text));
    if Text.EndsWith(NewLine) then
    begin
      FinishGraph;
      EmitLine(Graph.Padding);
    end
    else if FInLine then
    begin
      EmitLine('');
      FInLine := False;
    end
    else
      EmitLine(Graph.NextLine);
  end
  else
    EmitText(BytesOf(Text));
  FinishGraph;
  FIsMerged := Options.HasAny and (Merges in [TMergeStyle.Combined, TMergeStyle.Dense]) and
      (Commit.ParentCount > 1);
  if (not FHasChanges or not Options.HasAny) and not FIsMerged then
    Exit;
  if FIsMerged then
    EmitText([10])
  else if not Format.IsOneLine and Options.Patch and Options.Stat then
    // Statistics before a patch are after a line of their own
    EmitText(BytesOf('---'#10))
  else if not Format.IsOneLine then
    EmitText([10]);
  EmitText(Diff);
  FIsMerged := False;
end;

// Draws what is left of the edges of the commit
procedure TCommitWriter.FinishGraph;
begin
  if Graph = nil then
    Exit;
  while not Graph.IsDone do
  begin
    if FInLine then
    begin
      EmitLine('');
      Emit(Graph.NextLine);
    end
    else
      EmitLine(Graph.NextLine);
  end;
end;

function TCommitWriter.Show(const Commit: TCommit; const Context: TCommitContext): Boolean;
begin
  // Also a commit that is not shown has its place in the graph
  DrawNext;
  if Graph <> nil then
    Options.Margin := Graph.PaddingSize;
  var IsLimited := SkipsEmpty or Filter.IsSearch or (Follow <> '') or (Lines <> nil);
  if Lines <> nil then
  begin
    ShowOne(Commit, Context, []);
    if Options.Patch then
    begin
      // The empty line comes also after `--oneline`
      EmitText([10]);
      EmitText(Lines.Show(Commit, Options));
    end;
    Exit(True);
  end;
  if not IsLimited and not Options.HasAny then
  begin
    // The changes are not looked at
    FHasChanges := False;
    ShowOne(Commit, Context, []);
    Exit(True);
  end;
  var IsMerge := Commit.ParentCount > 1;
  if IsMerge and (Merges = TMergeStyle.None) then
  begin
    if IsLimited then
      Exit(False);
    FHasChanges := False;
    ShowOne(Commit, Context, []);
    Exit(True);
  end;
  if IsMerge and (Merges = TMergeStyle.Separate) then
  begin
    Result := False;
    for var Parent in Commit.Parents do
    begin
      FHasChanges := False;
      var Diff := DiffOf(Commit, Parent, Merges);
      if not FHasChanges then
        Continue;
      var Details := Context;
      Details.From := Parent;
      ShowOne(Commit, Details, Diff);
      Result := True;
    end;
    if not Result and not IsLimited then
    begin
      ShowOne(Commit, Context, []);
      Result := True;
    end;
    Exit;
  end;
  if (Merges = TMergeStyle.Remerge) and (Length(Commit.Parents) > 2) then
  begin
    FHasChanges := False;
    ShowOne(Commit, Context, []);
    if Options.HasAny then
      EmitLine('diff: warning: Skipping remerge-diff for octopus merges.');
    Exit(True);
  end;
  FHasChanges := False;
  var Style := Merges;
  if not IsMerge then
    Style := TMergeStyle.FirstParent;
  var Diff := DiffOf(Commit, Commit.FirstParent, Style);
  if IsLimited and not FHasChanges and (Length(Diff) = 0) then
    Exit(False);
  ShowOne(Commit, Context, Diff);
  Result := True;
end;

{ Commands }

function MarkOf(const Item: TRevItem; const Args: TArgs): Char;
begin
  Result := #0;
  if Item.IsBoundary then
    Exit('-');
  if Item.IsCopy and (Args.Has('cherry-mark') or Args.Has('cherry')) then
    Exit('=');
  if Args.Has('left-right') then
    if Item.IsLeft then
      Exit('<')
    else
      Exit('>');
  if Args.Has('cherry-mark') or Args.Has('cherry') then
    Exit('+');
end;

function SideOf(const Item: TRevItem; const Args: TArgs): Char;
begin
  if Item.IsBoundary then
    Result := '-'
  else if Item.IsCopy and (Args.Has('cherry-mark') or Args.Has('cherry')) then
    Result := '='
  else if Item.IsLeft then
    Result := '<'
  else
    Result := '>';
end;

// The conditions of `--grep-reflog`
function ReflogPatterns(const Repo: TRepo; const Args: TArgs): TArray<TPattern>;
begin
  Result := [];
  for var Text in Args.GetAll('grep-reflog') do
    Result := Result +
        [
          TPattern.Create(Text, DefaultPatternKind(Repo.Config), Args.Has('regexp-ignore-case'))
        ];
  if (Length(Result) > 0) and not Args.Has('walk-reflogs') then
    raise EPit.Create('the option ''--grep-reflog'' requires ''--walk-reflogs''');
end;

function AnyMatches(const Patterns: TArray<TPattern>; const Text: string): Boolean;
begin
  Result := Length(Patterns) = 0;
  for var Pattern in Patterns do
    Result := Result or Pattern.Matches(Text);
end;

type
  // The log of a reference, from its newest entry on
  TLogCursor = class(TRefObject)
  public
    Name, FullName: string;
    Entries: TArray<TReflogEntry>;
    // Counts from the end
    Next: Integer;
    WithDates: Boolean;
    function Time: Int64;
  end;

function TLogCursor.Time: Int64;
begin
  var Name_: string;
  var Email: string;
  var Zone: string;
  SplitIdent(Entries[High(Entries) - Next].Who, Name_, Email, Result, Zone);
end;

// Shows the entries of the logs of references, the newest first
procedure ShowReflogs(
  const Repo: TRepo;
  const Args: TArgs;
  const Names: TArray<string>;
  const Walk: TRevOptions;
  const Writer: TCommitWriter
);
begin
  if Args.Has('reverse') then
    raise EPit.Create('options ''--reverse'' and ''--walk-reflogs'' cannot be used together');
  if Args.Has('graph') then
    raise EPit.Create('options ''--walk-reflogs'' and ''--graph'' cannot be used together');
  var Shown := 0;
  var Skipped := 0;
  var Patterns := ReflogPatterns(Repo, Args);
  var List := Names;
  if Length(List) = 0 then
    List := ['HEAD'];
  var Dates := TDateMode.Parse(Args.Get('date', Repo.Config.Get('log.date', 'default')));
  var Logs: TArray<TLogCursor> := [];
  for var Given in List do
  begin
    var Log := TLogCursor.Create;
    Logs := Logs + [Log];
    Log.Name := Given;
    Log.WithDates := Args.Has('date');
    var Inside := '';
    var At := Given.IndexOf('@{');
    if At >= 0 then
    begin
      Inside := Given.Substring(At + 2, Given.IndexOf('}', At) - At - 2);
      Log.Name := Given.Substring(0, At);
      if Log.Name = '' then
        Log.Name := 'HEAD';
    end;
    Log.FullName := FullRefName(Repo, Log.Name);
    if Log.FullName = '' then
      raise UnknownRevision(Given);
    Log.Entries := Repo.Refs.ReadLog(Log.FullName);
    if (Inside <> '') and not TryStrToInt(Inside, Log.Next) then
    begin
      // From a time on
      Log.WithDates := True;
      Log.Next := 0;
      var Limit := ParseLooseDate(Inside);
      while (Log.Next < Length(Log.Entries)) and (Log.Time > Limit) do
        Inc(Log.Next);
    end;
  end;
  while (Walk.MaxCount < 0) or (Shown < Walk.MaxCount) do
  begin
    // The newest entry of all logs
    var Log: TLogCursor := nil;
    for var Item in Logs do
      if (Item.Next < Length(Item.Entries)) and ((Log = nil) or (Item.Time > Log.Time)) then
        Log := Item;
    if Log = nil then
      Break;
    var Place := Log.Next;
    var Entry := Log.Entries[High(Log.Entries) - Place];
    Inc(Log.Next);
    var Id: TOid;
    if Entry.NewId.IsZero or not Repo.Objects.TryPeel(Entry.NewId, TObjectKind.Commit, Id) then
      Continue;
    var Commit := Repo.Objects.ReadCommit(Id);
    if (Length(Commit.Parents) < Walk.MinParents) or
        (Length(Commit.Parents) > Walk.MaxParents) or (Commit.Time < Walk.Since) or
        (Commit.Time > Walk.Until_) then
      Continue;
    if Assigned(Walk.Filter) and not Walk.Filter(Commit) or
        not AnyMatches(Patterns, Entry.Message) then
      Continue;
    if (Walk.Spec <> nil) and not Walk.Spec.IsEmpty and
        SameIn(Repo, TreeOf(Repo, Commit.FirstParent), Commit.Tree, Walk.Spec) then
      Continue;
    if Skipped < Walk.Skip then
    begin
      Inc(Skipped);
      Continue;
    end;
    var Selector := Place.ToString;
    if Log.WithDates then
      Selector := Dates.ShowIdent(Entry.Who);
    var Context := TCommitContext.None;
    Context.LogName := Log.FullName + '@{' + Selector + '}';
    Context.ShortLogName := Log.Name + '@{' + Selector + '}';
    if Log.Name.StartsWith('refs/') then
      Context.ShortLogName := ShortRefName(Log.Name) + '@{' + Selector + '}';
    Context.LogWho := Entry.Who;
    Context.LogMessage := Entry.Message;
    if Writer.Show(Commit, Context) then
      Inc(Shown);
  end;
end;

function MoveTo(const Graph: TGraph; const Item: TRevItem; Dot: Char): TProc;
begin
  Result := procedure
  begin
    Graph.Next(Item.Commit.Id, Item.Drawn, Dot);
  end;
end;

function RunLogWith(const Context: TContext; IsRaw: Boolean): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, LogFlags);
  var Repo := Context.Repo;
  if not Args.Has('output') then
    StartPager(Repo.Config, 'log');
  var Input := TRevInput.Create(Repo, Args);
  if Input.IsEmpty then
  begin
    if Repo.HeadCommit.IsZero then
      raise EPit.CreateFmt(
        'your current branch ''%s'' does not have any commits yet',
        [ShortRefName(Repo.Refs.HeadBranch)]
      );
    Input.AddName('HEAD');
  end;
  var Paths := Input.Paths;
  var Spec := TPathSpec.Create(Repo, Paths);
  var Walk := ParseRevOptions(Repo, Args, Input, Spec);
  var Writer := TCommitWriter.Create(Repo);
  Writer.Options := ParseShowOptions(Repo, Args);
  if IsRaw and not Writer.Options.HasAny then
    Writer.Options.Raw := True;
  if (Args.Has('c') or Args.Has('cc') or Args.Has('remerge-diff')) and not Writer.Options.HasAny and
      not Args.Has('no-patch') then
    Writer.Options.Patch := True;
  SwapPrefixes(Writer.Options, Args);
  Writer.Merges := MergeStyleOf(Repo, Args, TMergeStyle.None);
  // Each parent of a merge matters then
  if Writer.Merges in [TMergeStyle.Separate, TMergeStyle.Remerge] then
    Walk.FullHistory := True;
  Writer.ShowsRoot := Repo.Config.GetBool('log.showroot', True) or Args.Has('root');
  Writer.Filter := TChangeFilter.Create(Repo, Args, Writer.Options);
  Writer.Format := FormatFrom(Repo, Args, Writer.Options);
  if not Args.Has('full-diff') then
    Writer.Spec := Spec;
  if Args.Has('follow') or
      Repo.Config.GetBool('log.follow', False) and (Length(Paths) = 1) and
      not Args.Has('no-follow') then
  begin
    if Length(Paths) <> 1 then
      raise EPit.Create('--follow requires exactly one pathspec');
    Writer.Follow := RepoPath(Repo, Paths[0]);
    Walk.Spec := nil;
  end;
  if Args.Has('L') then
  begin
    if Length(Paths) > 0 then
      raise EPit.Create('-L<range>:<file> cannot be used with pathspec');
    if Writer.Options.Stat or Writer.Options.NameOnly or Writer.Options.NameStatus or
        Writer.Options.Raw or Writer.Options.NumStat or Writer.Options.ShortStat or
        Writer.Options.Summary then
      raise EPit.Create('-L does not yet support diff formats besides -p and -s');
    if not Args.Has('no-patch') then
      Writer.Options.Patch := True;
    if Length(Walk.Tips) <> 1 then
      raise EPit.Create('More than one commit to dig from');
    Writer.Lines := TLineLog.Create(Repo, Walk.Tips[0].Id, Args.GetAll('L'));
    Walk.Follow := Writer.Lines.Follow;
    if Walk.Order = TRevOrder.ByDate then
      Walk.Order := TRevOrder.Topological;
  end;
  if IsRaw then
    Writer.SkipsEmpty := True;
  Result := 0;
  if Args.Has('walk-reflogs') then
  begin
    ShowReflogs(Repo, Args, Input.Names, Walk, Writer);
    Exit;
  end;
  var ShowsGraph := Args.LastOf('graph no-graph') = 'graph';
  if ShowsGraph then
  begin
    if Walk.Reversed then
      raise EPit.Create('options ''--reverse'' and ''--graph'' cannot be used together');
    if Walk.NoWalk then
      raise EPit.Create('options ''--no-walk'' and ''--graph'' cannot be used together');
    Writer.Graph := TGraph.Create(Writer.Options.Colors.GraphColors);
    Walk.Graph := True;
    Walk.Rewrite := True;
    if Walk.Order = TRevOrder.ByDate then
      Walk.Order := TRevOrder.Topological;
  end;
  if Args.Has('walk-reflogs') and ShowsGraph then
    raise EPit.Create('options ''--walk-reflogs'' and ''--graph'' cannot be used together');
  var ShowsParents := Args.Has('parents');
  var ShowsChildren := Args.Has('children');
  var ShowsSource := Args.Has('source');
  var HasMarks := Args.Has('left-right') or Args.Has('cherry-mark') or Args.Has('cherry');
  WalkRevisions(
    Repo,
    Walk,
    function(Item: TRevItem): Boolean
    begin
      var Details := TCommitContext.None;
      var Mark := #0;
      if HasMarks or Item.IsBoundary then
        Mark := MarkOf(Item, Args);
      if ShowsGraph then
      begin
        var Dot := '*';
        if Item.IsBoundary then
          Dot := 'o'
        else if Mark <> #0 then
          Dot := Mark;
        Writer.MoveGraph := MoveTo(Writer.Graph, Item, Dot);
      end
      else
        Details.Mark := Mark;
      Details.Side := SideOf(Item, Args);
      if ShowsParents then
        Details.Links := Item.Parents;
      if ShowsChildren then
        Details.Links := Item.Children;
      Details.Source := Item.Source;
      Details.ShowsSource := ShowsSource;
      Result := Writer.Show(Item.Commit, Details);
    end
  );
  Result := 2 * Ord(Writer.HasErrors);
end;

function RunLog(const Context: TContext): Integer;
begin
  Result := RunLogWith(Context, False);
end;

function RunWhatChanged(const Context: TContext): Integer;
begin
  Result := RunLogWith(Context, True);
end;

function RunShow(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, LogFlags);
  var Repo := Context.Repo;
  if not Args.Has('output') then
    StartPager(Repo.Config, 'show');
  var Input := TRevInput.Create(Repo, Args);
  if Length(Input.Names) = 0 then
    Input.AddName('HEAD');
  var Names := Input.Names;
  var Spec := TPathSpec.Create(Repo, Input.Paths);
  // Without a common commit even `A...B` only stands for these two
  var HasRange := Length(Input.Hidden) > 0;
  var Options := ParseShowOptions(Repo, Args);
  if not Options.HasAny and not Args.Has('no-patch') then
    Options.Patch := True;
  SwapPrefixes(Options, Args);
  var Writer := TCommitWriter.Create(Repo);
  Writer.Options := Options;
  Writer.Merges := MergeStyleOf(Repo, Args, TMergeStyle.Dense);
  Writer.Filter := TChangeFilter.Create(Repo, Args, Options);
  Writer.Format := FormatFrom(Repo, Args, Options);
  Writer.Spec := Spec;
  Writer.SkipsEmpty := not Spec.IsEmpty and (Writer.Merges = TMergeStyle.Separate);
  Result := 0;
  var ShowCommit: TFunc<TRevItem, Boolean> :=
      function(Item: TRevItem): Boolean
      begin
        Result := False;
        if not HasRange and not Spec.IsEmpty and (Writer.Merges <> TMergeStyle.Separate) then
        begin
          // Only what changes the paths. A merge does when it has files of no parent.
          var Parents := Item.Commit.Parents;
          if (Length(Parents) = 0) or (Writer.Merges = TMergeStyle.FirstParent) then
            Parents := [Item.Commit.FirstParent];
          var Same := 0;
          for var Parent in Parents do
            if SameIn(Repo, TreeOf(Repo, Parent), Item.Commit.Tree, Spec) then
              Inc(Same);
          if (Same = Length(Parents)) or (Same > 0) and (Writer.Merges <> TMergeStyle.Remerge) then
            Exit;
        end;
        var Details := TCommitContext.None;
        Details.Mark := MarkOf(Item, Args);
        Details.Side := SideOf(Item, Args);
        Details.Source := Item.Source;
        Details.ShowsSource := Args.Has('source');
        Result := Writer.Show(Item.Commit, Details);
      end;
  if HasRange then
  begin
    WalkRevisions(Repo, ParseRevOptions(Repo, Args, Input, Spec), ShowCommit);
    Exit;
  end;
  var IsFirst := True;
  // Commits are shown only once
  var Known: TArray<TOid> := [];
  // `A...B` stands for the two commits
  var Singles: TArray<string> := [];
  var Lefts: TArray<string> := [];
  for var Name in Names do
    if Name.Contains('...') then
    begin
      for var Tip in Input.Tips do
        if Tip.Source = Name then
        begin
          Singles := Singles + [Tip.Id.ToHex];
          if Tip.IsLeft then
            Lefts := Lefts + [Tip.Id.ToHex];
        end;
    end
    else
      Singles := Singles + [Name];
  for var Name in Singles do
  begin
    var Id := Resolve(Repo, Name);
    while True do
    begin
      var Item := Repo.Objects.Read(Id);
      if (Item.Kind <> TObjectKind.Commit) and (Item.Kind <> TObjectKind.Blob) then
      begin
        if not IsFirst then
          EmitLine('');
        // The next commit has no empty line before it
        Writer.Restart;
      end;
      IsFirst := False;
      case Item.Kind of
        TObjectKind.Tag:
        begin
          var Tag := ParseTag(Item.Data);
          EmitLine(Options.Paint('diff.commit', 'tag ' + Tag.Name));
          if Tag.Tagger <> '' then
            Emit(Writer.Format.TaggerText(Tag.Tagger));
          EmitLine('');
          Emit(Tag.Message);
          // An empty line comes before the commit
          Writer.FShown := True;
          Id := Tag.Target;
          Continue;
        end;
        TObjectKind.Tree:
        begin
          EmitLine(Options.Paint('diff.commit', 'tree ' + Name));
          EmitLine('');
          for var Entry in ParseTree(Item.Data) do
            if Entry.IsTree then
              EmitLine(Entry.Name + '/')
            else
              EmitLine(Entry.Name);
        end;
        TObjectKind.Commit:
          if not TArray.Contains<TOid>(Known, Id) then
          begin
            Known := Known + [Id];
            var Shown := TRevItem.Create;
            Shown.Commit := Repo.Objects.ReadCommit(Id);
            Shown.Source := Name;
            Shown.IsLeft := TArray.Contains<string>(Lefts, Name);
            ShowCommit(Shown);
          end;
      else
        EmitBytes(Item.Data);
      end;
      Break;
    end;
  end;
end;

procedure RegisterLog;
begin
  RegisterCommand('log', 'Show the history', RunLog);
  RegisterCommand('show', 'Show objects with their changes', RunShow);
  RegisterCommand('whatchanged', 'Show the history with the files that changed', RunWhatChanged);
end;

end.
