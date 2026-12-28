unit Pit.RangeDiff;

// Compares series of patches: range-diff, cherry, patch-id and request-pull.

interface

uses
  Pit.Color,
  Pit.NotesStore,
  Pit.Repo,
  System.SysUtils;

// How two versions of a series differ, as range-diff shows it. The ranges are `A..B`. Notes can be
// nil.
type
  TRangeDiffOptions = record
    CreationFactor: Integer;
    NoPatches, OnlyLeft, OnlyRight: Boolean;
    // Lines around a change
    Context: Integer;
    // The digits of names; 0 for the usual ones
    AbbrevSize: Integer;
    // nil for no colors. Plain only looks at the outer marks
    Colors: TColors;
    IsPlain: Boolean;
    class function Default: TRangeDiffOptions; static;
  end;

function RangeDiffText(
  const Repo: TRepo;
  const OldRange, NewRange: string;
  const Notes: TNotesReader;
  const Options: TRangeDiffOptions
): TBytes;

procedure RegisterRangeDiff;

implementation

uses
  Pit.Base,
  Pit.Changes,
  Pit.Command,
  Pit.CommitPatch,
  Pit.Dates,
  Pit.Diff,
  Pit.DiffOptions,
  Pit.History,
  Pit.Input,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.Pager,
  Pit.Patch,
  Pit.PathSpec,
  Pit.Refs,
  Pit.Revisions,
  Pit.ShortLog,
  System.Generics.Collections,
  System.Math;

{ range-diff }

const
  ReverseVideo = #27'[7m';

class function TRangeDiffOptions.Default: TRangeDiffOptions;
begin
  Result := System.Default(TRangeDiffOptions);
  Result.CreationFactor := 60;
  Result.Context := 3;
end;

type
  TSeriesPatch = class(TRefObject)
  public
    Commit: TCommit;
    // The message and the changes, without what moves when other patches change
    Text: TBytes;
    // Only the changes
    Changes: string;
    Lines: Integer;
    // Patches with the same key are the same: their changes, or the message when there are none
    Key: string;
    // The index in the other series, or -1
    Other: Integer;
    IsShown: Boolean;
  end;

function ChangeTitle(const Change: TChange): string;
begin
  Result := Change.Path;
  if Change.OldMode = 0 then
    Result := Result + ' (new)'
  else if Change.NewMode = 0 then
    Result := Result + ' (deleted)'
  else if Change.Status = 'R' then
    Result := Change.OldPath + ' => ' + Change.Path;
  if (Change.OldMode <> 0) and (Change.NewMode <> 0) and (Change.OldMode <> Change.NewMode) then
    Result := Result + ' (mode change ' + IntToOctal(Change.OldMode) + ' => ' +
        IntToOctal(Change.NewMode) + ')';
end;

function LoadPatch(
  const Repo: TRepo;
  const Commit: TCommit;
  const Notes: TNotesReader
): TSeriesPatch;
begin
  Result := TSeriesPatch.Create;
  Result.Commit := Commit;
  Result.Other := -1;
  var Target := TByteBuilder.Create;
  Target.AddText(
    ' ## Metadata ##'#10'Author: ' +
        Commit.Author.Substring(0, Commit.Author.LastIndexOf('>') + 1) +
        #10#10' ## Commit message ##'#10
  );
  for var Line in Commit.Message.TrimRight.Split([NewLine]) do
    if Line.TrimRight = '' then
      Target.AddText(NewLine)
    else
      Target.AddText('    ' + Line.TrimRight + NewLine);
  if (Notes <> nil) and (Notes.Describe(Commit.Id) <> '') then
    for var Line in Chomp(Notes.Describe(Commit.Id)).Split([NewLine]) do
      if Line.StartsWith('Notes') then
        Target.AddText(NewLine + ' ## ' + Line.TrimRight([':']) + ' ##' + NewLine)
      else
        Target.AddText(Line.TrimRight + NewLine);
  var Head := Target.Size;
  var Options := TShowOptions.Default;
  Options.Patch := True;
  var Changes := ChangesOf(Repo, Commit, nil, Options.RenameScore);
  for var Change in Changes do
  begin
    Target.AddText(NewLine + ' ## ' + ChangeTitle(Change) + ' ##' + NewLine);
    var InHunks := False;
    var Text := ToLossless(ChangesText(Repo, [Change], Options), False);
    for var Item in Chomp(Text).Split([NewLine]) do
    begin
      var Line := Item;
      if Line.StartsWith('@@ ') then
      begin
        InHunks := True;
        // The numbers of the lines change too easily
        var Heading := Line.Substring(Line.IndexOf(' @@') + 3).Trim;
        Line := '@@';
        if Heading <> '' then
          Line := Line + ' ' + ToLossless(BytesOf(Change.Path), False) + ': ' + Heading;
      end
      else if Line.StartsWith('Binary files ') then
        Line := ' ' + Line
      else if not InHunks then
        Continue
      else if Line.StartsWith('\') then
        Line := ' ' + Line;
      Target.Add(FromLossless(Line + NewLine, False));
    end;
  end;
  Result.Text := Target.ToBytes;
  // The empty line before the first file does not count
  Result.Changes := ToLossless(Copy(Result.Text, Head + 1, Length(Result.Text)), False);
  Result.Lines := Length(Result.Changes.Split([NewLine])) - 1;
  Result.Key := Result.Changes;
  if Result.Key = '' then
    Result.Key := ToLossless(Result.Text, False);
end;

function LoadSeries(
  const Repo: TRepo;
  const Range: string;
  const Notes: TNotesReader
): TArray<TSeriesPatch>;
begin
  var Revisions := RevisionsOf(Repo, [Range]);
  var Walk := Default(TWalkOptions);
  Walk.Order := TWalkOrder.Topological;
  Walk.Reversed := True;
  Walk.Filter :=
      function(Commit: TCommit): Boolean
      begin
        Result := Length(Commit.Parents) < 2;
      end;
  Result := [];
  for var Commit in WalkCommits(Repo.Objects, Revisions.Shown, Revisions.Hidden, Walk) do
    Result := Result + [LoadPatch(Repo, Commit, Notes)];
end;

// How many lines the difference of the changes of two patches has
function DifferenceOf(const A, B: TSeriesPatch): Integer;
begin
  var Diff := CompareTexts(FromLossless(A.Changes, False), FromLossless(B.Changes, False));
  var Shown := TByteBuilder.Create;
  WriteUnified(Shown, Diff, 3);
  Result := Length(Chomp(ToLossless(Shown.ToBytes, False)).Split([NewLine]));
  if Shown.Size = 0 then
    Result := 0;
end;

// The assignment with the lowest total cost: which column each row gets (the Hungarian method
// with potentials)
function Assign(const Cost: TArray<TArray<Int64>>): TArray<Integer>;
begin
  var N := Length(Cost);
  var RowPotential: TArray<Int64>;
  var ColumnPotential: TArray<Int64>;
  // Rows and columns count from 1; 0 is the start of a path
  var RowOf: TArray<Integer>;
  var Before: TArray<Integer>;
  SetLength(RowPotential, N + 1);
  SetLength(ColumnPotential, N + 1);
  SetLength(RowOf, N + 1);
  SetLength(Before, N + 1);
  for var Row := 1 to N do
  begin
    RowOf[0] := Row;
    var Column := 0;
    var Slack: TArray<Int64> := [];
    var Used: TArray<Boolean> := [];
    SetLength(Slack, N + 1);
    SetLength(Used, N + 1);
    for var J := 0 to N do
      Slack[J] := High(Int64);
    repeat
      Used[Column] := True;
      var Delta := High(Int64);
      var Next := 0;
      for var J := 1 to N do
      begin
        if Used[J] then
          Continue;
        var Current := Cost[RowOf[Column] - 1][J - 1] - RowPotential[RowOf[Column]] -
            ColumnPotential[J];
        if Current < Slack[J] then
        begin
          Slack[J] := Current;
          Before[J] := Column;
        end;
        if Slack[J] < Delta then
        begin
          Delta := Slack[J];
          Next := J;
        end;
      end;
      for var J := 0 to N do
        if Used[J] then
        begin
          Inc(RowPotential[RowOf[J]], Delta);
          Dec(ColumnPotential[J], Delta);
        end
        else if J > 0 then
          Dec(Slack[J], Delta);
      Column := Next;
    until RowOf[Column] = 0;
    repeat
      var Previous := Before[Column];
      RowOf[Column] := RowOf[Previous];
      Column := Previous;
    until Column = 0;
  end;
  SetLength(Result, N);
  for var J := 1 to N do
    Result[RowOf[J] - 1] := J - 1;
end;

procedure MatchSeries(const Old, New: TArray<TSeriesPatch>; CreationFactor: Integer);
const
  // Never the cheapest
  Forbidden = Int64(1) shl 40;
begin
  // Patches with the same changes belong together
  var ByChanges := TDictionary<string, TArray<Integer>>.Create;
  try
    for var I := High(Old) downto 0 do
    begin
      var Items: TArray<Integer>;
      if not ByChanges.TryGetValue(Old[I].Key, Items) then
        Items := [];
      ByChanges.AddOrSetValue(Old[I].Key, Items + [I]);
    end;
    for var J := 0 to High(New) do
    begin
      var Items: TArray<Integer>;
      if not ByChanges.TryGetValue(New[J].Key, Items) or (Length(Items) = 0) then
        Continue;
      New[J].Other := Items[High(Items)];
      Old[Items[High(Items)]].Other := J;
      SetLength(Items, Length(Items) - 1);
      ByChanges.AddOrSetValue(New[J].Key, Items);
    end;
  finally
    ByChanges.Free;
  end;
  // A row for each old patch and each way to make a new one, a column for each new patch and each
  // way to give an old one up
  var N := Length(Old) + Length(New);
  var Cost: TArray<TArray<Int64>>;
  SetLength(Cost, N);
  for var I := 0 to N - 1 do
  begin
    SetLength(Cost[I], N);
    for var J := 0 to N - 1 do
    begin
      if (I <= High(Old)) and (J <= High(New)) then
      begin
        if Old[I].Other = J then
          Cost[I][J] := 0
        else if (Old[I].Lines = 0) and (New[J].Lines = 0) then
          // Nothing says that they belong together
          Cost[I][J] := 1
        else if (Old[I].Other < 0) and (New[J].Other < 0) then
          Cost[I][J] := DifferenceOf(Old[I], New[J])
        else
          Cost[I][J] := Forbidden;
      end
      else if I <= High(Old) then
      begin
        Cost[I][J] := Forbidden;
        if Old[I].Other < 0 then
          Cost[I][J] := Int64(Old[I].Lines) * CreationFactor div 100;
      end
      else if J <= High(New) then
      begin
        Cost[I][J] := Forbidden;
        if New[J].Other < 0 then
          Cost[I][J] := Int64(New[J].Lines) * CreationFactor div 100;
      end;
    end;
  end;
  // Of ways that cost the same the one with more pairs wins
  for var I := 0 to N - 1 do
    for var J := 0 to N - 1 do
    begin
      Cost[I][J] := Cost[I][J] * (N + 1);
      if (I <= High(Old)) and (J <= High(New)) then
        Dec(Cost[I][J]);
    end;
  var Chosen := Assign(Cost);
  for var I := 0 to High(Old) do
    if (Old[I].Other < 0) and (Chosen[I] <= High(New)) then
    begin
      Old[I].Other := Chosen[I];
      New[Chosen[I]].Other := I;
    end;
end;

// The heading of a hunk: the section or the file it is in
function SectionBefore(const Lines: TTextLines; At: Integer): string;
begin
  for var I := At - 1 downto 0 do
  begin
    var Text := Lines.LineText(I).TrimRight;
    if Text.StartsWith(' ## ') and Text.EndsWith(' ##') then
      Exit(' ' + Copy(Text, 5, Length(Text) - 7));
    if Text.StartsWith('@@ ') then
      Exit(' ' + Text.Substring(3));
  end;
  Result := '';
end;

// One line of the difference of two patches. Mark is the outer one, and Line starts with the inner
// one. The outer mark is turned around, and what is inside has the colors it has in a patch: weak
// for the old one and strong for the new one.
procedure PaintLine(
  const Target: TByteBuilder;
  const Colors: TColors;
  IsPlain: Boolean;
  Mark: Char;
  const Line: TBytes
);
begin
  var Slot := 'diff.context';
  if Mark = '-' then
    Slot := 'diff.old'
  else if Mark = '+' then
    Slot := 'diff.new';
  if IsPlain then
  begin
    // git paints the mark of a new line on its own
    if Mark = '+' then
      Target.AddText(Colors.Paint(Slot, Mark) + Colors.Start(Slot))
    else
      Target.AddText(Colors.Start(Slot) + Mark);
    Target.Add(Line);
    Target.AddText(Colors.Stop);
    Exit;
  end;
  var Inner := #0;
  if Length(Line) > 0 then
    Inner := Chr(Line[0]);
  var Part := 'context';
  case Inner of
    '+': Part := 'new';
    '-': Part := 'old';
    '@': Part := 'frag';
  end;
  if Mark <> ' ' then
  begin
    Target.AddText(ReverseVideo + Colors.Paint(Slot, Mark));
    if Part <> 'frag' then
      if Mark = '-' then
        Part := Part + 'dimmed'
      else
        Part := Part + 'bold';
  end;
  Target.AddText(Colors.Start('diff.' + Part));
  if Mark = ' ' then
    Target.AddText(' ');
  Target.Add(Line);
  Target.AddText(Colors.Stop);
end;

procedure ShowPatchDiff(
  const Target: TByteBuilder;
  const Old, New: TBytes;
  const Options: TRangeDiffOptions;
  const Colors: TColors
);
const
  Indent = '    ';
begin
  var Context := Options.Context;
  var Diff := CompareTexts(Old, New);
  var I := 0;
  while I <= High(Diff.Hunks) do
  begin
    // Changes with little between them are shown together
    var Last := I;
    while (Last < High(Diff.Hunks)) and
        (Diff.Hunks[Last + 1].OldStart - Diff.Hunks[Last].OldStart - Diff.Hunks[Last].OldCount <=
        2 * Context) do
      Inc(Last);
    var At := Max(Diff.Hunks[I].OldStart - Context, 0);
    var Section := SectionBefore(Diff.OldLines, At);
    if Colors.Enabled then
    begin
      Target.AddText(Indent);
      if not Options.IsPlain then
        Target.AddText(ReverseVideo);
      Target.AddText(Colors.Paint('diff.frag', '@@'));
      if Section <> '' then
        Target.AddText(
          ' ' + Colors.Stop + Colors.Start('diff.func') + Section.Substring(1) + Colors.Stop
        );
      Target.AddText(NewLine);
    end
    else
      Target.AddText(Indent + '@@' + Section + NewLine);
    var Add: TProc<Char, TTextLines, Integer> :=
        procedure(Mark: Char; Lines: TTextLines; Index: Integer)
        begin
          Target.AddText(Indent);
          var Line := Lines.LineBytes(Index);
          if not Colors.Enabled then
          begin
            Target.AddText(Mark);
            Target.Add(Line);
            Exit;
          end;
          if (Length(Line) > 0) and (Line[High(Line)] = 10) then
            SetLength(Line, Length(Line) - 1);
          PaintLine(Target, Colors, Options.IsPlain, Mark, Line);
          Target.AddText(NewLine);
        end;
    for var K := I to Last do
    begin
      var Hunk := Diff.Hunks[K];
      while At < Hunk.OldStart do
      begin
        Add(' ', Diff.OldLines, At);
        Inc(At);
      end;
      for var J := Hunk.OldStart to Hunk.OldStart + Hunk.OldCount - 1 do
        Add('-', Diff.OldLines, J);
      for var J := Hunk.NewStart to Hunk.NewStart + Hunk.NewCount - 1 do
        Add('+', Diff.NewLines, J);
      At := Hunk.OldStart + Hunk.OldCount;
    end;
    for var J := At to Min(At + Context, Diff.OldLines.Count) - 1 do
      Add(' ', Diff.OldLines, J);
    I := Last + 1;
  end;
end;

function RangeDiffText(
  const Repo: TRepo;
  const OldRange, NewRange: string;
  const Notes: TNotesReader;
  const Options: TRangeDiffOptions
): TBytes;
begin
  var Colors := Options.Colors;
  if Colors = nil then
    Colors := TColors.Create(Repo.Config, False);

  var Old := LoadSeries(Repo, OldRange, Notes);
  var New := LoadSeries(Repo, NewRange, Notes);
  MatchSeries(Old, New, Options.CreationFactor);
  var Target := TByteBuilder.Create;
  var Width := Length((1 + Max(Length(Old), Length(New))).ToString);
  var Show: TProc<Integer, Integer> :=
      procedure(I, J: Integer)
      begin
        var Known := -1;
        if I < 0 then
          Known := J;
        var NameOf: TFunc<TCommit, string> :=
            function(Commit: TCommit): string
            begin
              Result := Repo.Objects.Abbreviate(Commit.Id, Options.AbbrevSize);
            end;
        var Size := 0;
        if Known >= 0 then
          Size := Length(NameOf(New[Known].Commit))
        else
          Size := Length(NameOf(Old[I].Commit));
        var Dashes := StringOfChar('-', Size);
        var Left := StringOfChar(' ', Width - 1) + '-:  ';
        var Right := Left;
        var Mark := '=';
        var Commit: TCommit := nil;
        if I >= 0 then
        begin
          Commit := Old[I].Commit;
          Left := (I + 1).ToString.PadLeft(Width) + ':  ' + NameOf(Commit);
        end
        else
          Left := Left + Dashes;
        if J >= 0 then
        begin
          Commit := New[J].Commit;
          Right := (J + 1).ToString.PadLeft(Width) + ':  ' + NameOf(Commit);
        end
        else
          Right := Right + Dashes;
        if I < 0 then
          Mark := '>'
        else if J < 0 then
          Mark := '<'
        else if not SameBytes(Old[I].Text, New[J].Text) then
          Mark := '!';
        // The subject is the one of the old patch, when there is one
        if I >= 0 then
          Commit := Old[I].Commit;
        case Mark of
          '!':
            Target.AddText(
              Colors.Paint('diff.old', Left + ' ') + Colors.Paint('diff.commit', Mark) +
                  Colors.Paint('diff.new', ' ' + Right) +
                  Colors.Paint('diff.commit', ' ' + Commit.Subject) + NewLine
            );
        else
          var Slot := 'diff.commit';
          if Mark = '<' then
            Slot := 'diff.old'
          else if Mark = '>' then
            Slot := 'diff.new';
          Target.AddText(
            Colors.Paint(Slot, Left + ' ' + Mark + ' ' + Right + ' ' + Commit.Subject) + NewLine
          );
        end;
        if (Mark = '!') and not Options.NoPatches then
          ShowPatchDiff(Target, Old[I].Text, New[J].Text, Options, Colors);
      end;
  var I := 0;
  var J := 0;
  while (I < Length(Old)) or (J < Length(New)) do
  begin
    while (I < Length(Old)) and Old[I].IsShown do
      Inc(I);
    if (I < Length(Old)) and (Old[I].Other < 0) then
    begin
      if not Options.OnlyRight then
        Show(I, -1);
      Inc(I);
      Continue;
    end;
    while (J < Length(New)) and (New[J].Other < 0) do
    begin
      if not Options.OnlyLeft then
        Show(-1, J);
      Inc(J);
    end;
    if J < Length(New) then
    begin
      Show(New[J].Other, J);
      Old[New[J].Other].IsShown := True;
      Inc(J);
    end;
  end;
  Result := Target.ToBytes;
end;

function RunRangeDiff(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'creation-factor= dual-color no-dual-color left-only right-only s|no-patch p|patch|u color=? no-color ' +
        'U|unified= abbrev=? no-abbrev notes=? no-notes'
  );
  var Repo := Context.Repo;
  StartPager(Repo.Config, 'range-diff');
  if Args.Has('left-only') and Args.Has('right-only') then
    raise EPit.Create('options ''--left-only'' and ''--right-only'' cannot be used together');
  var Names := Args.All;
  var OldRange := '';
  var NewRange := '';
  if Length(Names) = 3 then
  begin
    for var Name in Names do
      ResolveCommit(Repo, Name);
    OldRange := Names[0] + '..' + Names[1];
    NewRange := Names[0] + '..' + Names[2];
  end
  else if Length(Names) = 2 then
  begin
    for var Name in Names do
      if not Name.Contains('..') and not Name.Contains('^!') and not Name.Contains('^-') then
        raise EPit.Create('not a commit range: ''' + Name + '''');
    OldRange := Names[0];
    NewRange := Names[1];
  end
  else if (Length(Names) = 1) and Names[0].Contains('...') then
  begin
    var Dots := Names[0].IndexOf('...');
    var Left := Names[0].Substring(0, Dots);
    var Right := Names[0].Substring(Dots + 3);
    if Left = '' then
      Left := 'HEAD';
    if Right = '' then
      Right := 'HEAD';
    OldRange := Right + '..' + Left;
    NewRange := Left + '..' + Right;
  end
  else
    raise EPit.Create('need two commit ranges');
  var Options := TRangeDiffOptions.Default;
  Options.CreationFactor := Args.GetInt('creation-factor', 60);
  Options.NoPatches := Args.LastOf('no-patch patch') = 'no-patch';
  Options.OnlyLeft := Args.Has('left-only');
  Options.OnlyRight := Args.Has('right-only');
  Options.Context := Args.GetInt('unified', Repo.Config.GetInt('diff.context', 3));
  Options.AbbrevSize := AbbrevSizeOf(Repo, Args);
  Options.Colors := TColors.Create(
    Repo.Config,
    WantsColor(Repo.Config, 'diff', ColorChoice(Args))
  );
  Options.IsPlain := Args.LastOf('dual-color no-dual-color') = 'no-dual-color';
  EmitBytes(RangeDiffText(Repo, OldRange, NewRange, NotesFrom(Repo, Args, True), Options));
  Result := 0;
end;

{ cherry and patch-id }

function RunCherry(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'v|verbose abbrev=?');
  var Repo := Context.Repo;
  var Names := Args.All;
  var CommitOf: TFunc<string, TOid> :=
      function(Name: string): TOid
      begin
        if not TryResolveCommit(Repo, Name, Result) then
          raise EPit.CreateFmt('unknown commit %s', [Name]);
      end;
  if Length(Names) = 0 then
  begin
    var Upstream := UpstreamOf(Repo, ShortRefName(Repo.Refs.HeadBranch));
    if Upstream = '' then
    begin
      Note(
        'Could not find a tracked remote branch, please specify <upstream> manually.'
      );
      raise EPit.CreateSilent(129);
    end;
    Names := [Upstream];
  end;
  var Upstream := CommitOf(Names[0]);
  var Head := Repo.HeadCommit;
  if Length(Names) > 1 then
    Head := CommitOf(Names[1]);
  Result := 0;
  if Upstream = Head then
    Exit;
  var Hidden: TArray<TOid> := [Upstream];
  if Length(Names) > 2 then
    Hidden := Hidden + [CommitOf(Names[2])];
  var Walk := Default(TWalkOptions);
  Walk.Filter :=
      function(Commit: TCommit): Boolean
      begin
        Result := Length(Commit.Parents) < 2;
      end;
  var Known := THashSet<TOid>.Create;
  try
    for var Commit in WalkCommits(Repo.Objects, [Upstream], [Head], Walk) do
      Known.Add(PatchIdOf(Repo, Commit));
    Walk.Reversed := True;
    for var Commit in WalkCommits(Repo.Objects, [Head], Hidden, Walk) do
    begin
      var Line := '+ ';
      if (Known.Count > 0) and Known.Contains(PatchIdOf(Repo, Commit)) then
        Line := '- ';
      if Args.Has('abbrev') then
        Line := Line +
            Repo.Objects.Abbreviate(
              Commit.Id,
              StrToIntDef(Args.Get('abbrev'), 7)
            )
      else
        Line := Line + Commit.Id.ToHex;
      if Args.Has('verbose') then
        Line := Line + ' ' + Commit.Subject;
      EmitLine(Line);
    end;
  finally
    Known.Free;
  end;
end;

function RunPatchId(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'stable unstable verbatim');
  Context.AdoptObjectFormat;
  var Mode := TPatchIdMode.Unstable;
  try
    if Context.Repo.Config.GetBool('patchid.stable', False) then
      Mode := TPatchIdMode.Stable;
    if Context.Repo.Config.GetBool('patchid.verbatim', False) then
      Mode := TPatchIdMode.Verbatim;
  except
    // Outside of a repository there are the global settings, which only matter in a repository
    on EPit do;
  end;
  if Args.Has('stable') then
    Mode := TPatchIdMode.Stable;
  if Args.Has('unstable') then
    Mode := TPatchIdMode.Unstable;
  if Args.Has('verbatim') then
    Mode := TPatchIdMode.Verbatim;
  for var Item in PatchIds(ReadInput, Mode) do
    EmitLine(Item.Id.ToHex + ' ' + Item.Commit.ToHex);
  Result := 0;
end;

{ request-pull }

function DateOf(const Commit: TCommit): string;
begin
  var Name: string;
  var Email: string;
  var Time: Int64;
  var Zone: string;
  SplitIdent(Commit.Committer, Name, Email, Time, Zone);
  Result := FormatIsoDate(Time, Zone);
end;

function RunRequestPull(const Context: TContext): Integer;
const
  Rule = '----------------------------------------------------------------';
begin
  var Args := TArgs.Create(Context.Arguments, 'p');
  var Names := Args.All;
  if Length(Names) < 2 then
  begin
    EmitLine('usage: git request-pull [options] start url [end]');
    EmitLine('');
    EmitLine('    -p                    show patch text as well');
    EmitLine('');
    Exit(1);
  end;
  var Repo := Context.Repo;
  var Base: TOid;
  if not TryResolveCommit(Repo, Names[0], Base) then
    raise EPit.CreateError('Not a valid revision: ' + Names[0]);
  var Local := 'HEAD';
  var Remote := '';
  if Length(Names) > 2 then
  begin
    Local := Names[2];
    Remote := Names[2];
    if Names[2].Contains(':') then
    begin
      Local := Names[2].Substring(0, Names[2].IndexOf(':'));
      Remote := Names[2].Substring(Names[2].IndexOf(':') + 1);
    end;
  end;
  var LocalId := Resolve(Repo, Local);
  var Head := ResolveCommit(Repo, Local);
  var Bases := MergeBases(Repo.Objects, Base, Head);
  if Length(Bases) = 0 then
    raise EPit.Create('No commits in common between ' + Names[0] + ' and ' + Local);

  // What the other side has there. HEAD stands for whatever has the commit
  var Found := '';
  var Wanted := Remote;
  if Wanted = '' then
    Wanted := 'HEAD';
  var Listing: TCommandProc;
  if FindCommand('ls-remote', Listing) then
  begin
    Context.Arguments := [Names[1]];
    BeginCapture;
    try
      Listing(Context);
    finally
      var Text := TextOf(EndCapture);
      for var Line in Chomp(Text).Split([NewLine]) do
      begin
        var Words := Line.Split([#9]);
        if Length(Words) <> 2 then
          Continue;
        var Name := Words[1];
        if Name.EndsWith('^{}') then
          Name := Copy(Name, 1, Length(Name) - 3);
        if ((Words[0] = Head.ToHex) or (Words[0] = LocalId.ToHex)) and
            ((Name = Wanted) or Name.EndsWith('/' + Wanted)) then
          Found := Name;
      end;
    end;
  end;
  var Shown := Remote;
  if Found.StartsWith('refs/tags/') then
    Shown := Found.Substring(5)
  else if Found.StartsWith('refs/heads/') then
    Shown := Found.Substring(11);

  var BaseCommit := Repo.Objects.ReadCommit(Bases[0]);
  var HeadCommit := Repo.Objects.ReadCommit(Head);
  EmitLine('The following changes since commit ' + Bases[0].ToHex + ':');
  EmitLine('');
  EmitLine('  ' + BaseCommit.Subject + ' (' + DateOf(BaseCommit) + ')');
  EmitLine('');
  EmitLine('are available in the Git repository at:');
  EmitLine('');
  EmitLine('  ' + Names[1] + ' ' + Shown);
  EmitLine('');
  EmitLine('for you to fetch changes up to ' + Head.ToHex + ':');
  EmitLine('');
  EmitLine('  ' + HeadCommit.Subject + ' (' + DateOf(HeadCommit) + ')');
  EmitLine('');
  EmitLine(Rule);
  var Branch := '';
  var Full := FullRefName(Repo, Local);
  if Full = 'HEAD' then
    Full := Repo.Refs.HeadBranch;
  if Full.StartsWith('refs/heads/') then
    Branch := Full.Substring(11);
  var Item := Repo.Objects.Read(LocalId);
  if Item.Kind = TObjectKind.Tag then
  begin
    EmitLine(Chomp(ParseTag(Item.Data).Message));
    EmitLine('');
    EmitLine(Rule);
  end
  else if (Length(Names) > 2) and (Branch <> '') and
      (Repo.Config.Get('branch.' + Branch + '.description') <> '') then
  begin
    EmitLine('(from the branch description for ' + Branch + ' local branch)');
    EmitLine('');
    EmitLine(Chomp(Repo.Config.Get('branch.' + Branch + '.description')));
    EmitLine(Rule);
  end;
  var Log := TShortLog.Create;
  for var Commit in WalkCommits(Repo.Objects, [Head], [Base], Default(TWalkOptions)) do
    if Length(Commit.Parents) < 2 then
      Log.Insert(
        Commit.Author.Substring(0, Commit.Author.IndexOf('<')).TrimRight,
        CleanLogSubject(Commit.Subject)
      );
  Emit(Log.Text(Default(TShortLogOptions)));
  var Options := TShowOptions.Default;
  Options.Stat := True;
  Options.Summary := True;
  Options.Patch := Args.Has('p');
  Options.Colors := ColorsFor(Repo.Config, 'diff');
  EmitBytes(
    ChangesText(
      Repo,
      DetectRenames(
        Repo.Objects,
        DiffTrees(Repo.Objects, BaseCommit.Tree, HeadCommit.Tree)
      ),
      Options
    )
  );
  Result := 0;
  if Found = '' then
  begin
    Note('warn: No match for commit ' + Head.ToHex + ' found at ' + Names[1]);
    Note('warn: Are you sure you pushed ''' + Wanted + ''' there?');
    Result := 1;
  end;
end;

procedure RegisterRangeDiff;
begin
  RegisterCommand('range-diff', 'Compare two versions of a series of commits', RunRangeDiff);
  RegisterCommand('cherry', 'Find commits whose changes are not upstream yet', RunCherry);
  RegisterCommand('patch-id', 'Name patches by their changes', RunPatchId);
  RegisterCommand('request-pull', 'Write a summary of changes to be pulled', RunRequestPull);
end;

end.
