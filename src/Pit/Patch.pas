unit Pit.Patch;

// Shows changes: patches, statistics and lists of names (git-diff, "GENERATING PATCH TEXT").

interface

uses
  Pit.Base,
  Pit.Changes,
  Pit.Color,
  Pit.Diff,
  Pit.Drivers,
  Pit.MovedLines,
  Pit.Oid,
  Pit.Repo,
  Pit.WordDiff,
  System.Generics.Collections,
  System.SysUtils;

type
  TShowOptions = record
    Patch: Boolean;
    Stat: Boolean;
    ShortStat: Boolean;
    NumStat: Boolean;
    Summary: Boolean;
    NameOnly: Boolean;
    NameStatus: Boolean;
    Raw: Boolean;
    Context: Integer;
    FullIndex: Boolean;
    // Show nothing
    Quiet: Boolean;
    // Show the contents as they are and not what the programs of the attributes make of them
    NoTextConv: Boolean;
    // Let the programs of the attributes and of GIT_EXTERNAL_DIFF show the differences
    ExternalDiff: Boolean;
    // Percent; 0 looks for no renames
    RenameScore: Integer;
    // Percent; 0 looks for no copies. AllSources also takes files that did not change
    CopyScore: Integer;
    AllSources: Boolean;
    // Percent for `-B`; 0 to not look for files that were written anew
    BreakScore, RewriteScore: Integer;
    // How the lines are compared. HasAlgorithm when the user chose one
    Settings: TDiffSettings;
    HasAlgorithm: Boolean;
    // Lines between hunks that are joined
    Between: Integer;
    WholeFunctions: Boolean;
    WordDiff: TWordDiff;
    WordPattern: string;
    // Before the names of the files, usually `a/` and `b/`
    OldPrefix, NewPrefix: string;
    // Lines end with #0, and names have no quotes
    Zeros: Boolean;
    // Names are shown without this start
    Relative: string;
    // nil for no colors
    Colors: TColors;
    // Whose errors of white space get a color: `+`, `-` and a space
    SpaceMarks: string;
    // nil when lines that were moved look as others
    Moves: TMovedLines;
    MoveMode: TMoveMode;
    // More lines for the headers of patches by path, or nil. Such a path has a header even without
    // a change.
    Remarks: TDictionary<string, TArray<string>>;
    MoveSpaces: TMoveSpaces;
    // Show errors of white space and nothing else. The errors that were found
    Check: Boolean;
    // Show the contents of binary files, or take them for text
    Binary: Boolean;
    AsText: Boolean;
    CompactSummary: Boolean;
    // 0 for the usual widths
    StatWidth, StatNameWidth, StatGraphWidth, StatCount: Integer;
    // The columns before each line, of the graph
    Margin: Integer;
    // The arguments of --dirstat with commas, and whether it was given
    DirStat: Boolean;
    DirStatRules: string;
    // The digits of names of objects; 0 for the shortest
    AbbrevSize: Integer;
    // Lists of files have full names, as the plumbing commands show them
    RawFull: Boolean;
    // Where the old contents are when they are not in the object database (`-R`)
    ReadOld: TContentReader;
    // The names are of files outside of repositories, and can differ without a rename
    Outside: Boolean;
    // Whether the name of the object in the work tree is the one of the index; nil when it is not
    KnownId: TFunc<string, Boolean>;
    // In the patches of merges, also changes that are as in one of the parents (`-c`)
    AllCombined: Boolean;
    // How submodules are shown: short, log or diff
    Submodule: string;
    class function Default: TShowOptions; static;
    function HasAny: Boolean;
    // Without colors when there are none
    function Paint(const Slot, Text: string): string;
    // A name in the form of -z and --relative
    function NameText(const Path: string): string;
  end;

type
  TContents = record
    Old, New: TBytes;
    Driver: TDiffDriver;
    Total: Integer;
    // The new version is a file of the work tree
    IsFile: Boolean;
  end;

// What a change is about. The readers give contents that are not in the object database, or are nil
function LoadContents(
  const Repo: TRepo;
  const Change: TChange;
  const ReadNew, ReadOld: TContentReader
): TContents;

procedure ShowChanges(
  const Repo: TRepo;
  const Changes: TArray<TChange>;
  const Given: TShowOptions;
  const ReadNew: TContentReader = nil;
  // Shows the patch of an unmerged path
  const Combined: TProc<TChange> = nil
);

type
  TSubmoduleViewer = procedure(
    const Repo: TRepo;
    const Change: TChange;
    const Options: TShowOptions
  );

var
  // Shows a submodule as log or diff. Set by the unit that knows submodules
  ShowSubmodule: TSubmoduleViewer;

// `create mode`, `rename` and so on, as commit and merge show them
procedure ShowSummary(const Changes: TArray<TChange>);

procedure ShowSummaryWith(const Changes: TArray<TChange>; const Options: TShowOptions);
// ` 2 files changed, 1 insertion(+)`
procedure EmitTotals(Files, Added, Deleted: Integer);
// myers, minimal, patience or histogram
function ParseAlgorithm(const Name: string): TDiffAlgorithm;

// Shows the errors of white space. Returns whether there are any
function CheckChanges(
  const Repo: TRepo;
  const Changes: TArray<TChange>;
  const Options: TShowOptions;
  const ReadNew: TContentReader = nil
): Boolean;

// The patch of `log -L`: exactly the lines of the groups
procedure ShowLineChanges(
  const Repo: TRepo;
  const Change: TChange;
  const Diff: TTextDiff;
  const Groups: TArray<THunkGroup>;
  const Options: TShowOptions
);

// Text on lines, each with its color and the end of it
procedure AddPainted(const Target: TByteBuilder; const Start, Stop: string; const Text: TBytes);
// A name of an object in the length the options ask for
function RawIdText(const Repo: TRepo; const Options: TShowOptions; const Id: TOid): string;
function ShownId(const Repo: TRepo; const Options: TShowOptions; const Id: TOid): string;

// `a/{b => c}/d`
function RenameText(const OldPath, NewPath: string): string;

implementation

uses
  Pit.DirStat,
  Pit.Objects,
  Pit.Output,
  Pit.PatchText,
  Pit.TextWidth,
  Pit.Whitespace,
  System.Math;

class function TShowOptions.Default: TShowOptions;
begin
  Result := System.Default(TShowOptions);
  Result.Context := 3;
  Result.StatWidth := 80;
  Result.RenameScore := DefaultRenameScore;
  Result.OldPrefix := 'a/';
  Result.NewPrefix := 'b/';
  Result.SpaceMarks := '+';
  Result.Submodule := 'short';
end;

function TShowOptions.Paint(const Slot, Text: string): string;
begin
  if Colors = nil then
    Result := Text
  else
    Result := Colors.Paint(Slot, Text);
end;

function TShowOptions.NameText(const Path: string): string;
begin
  Result := Path;
  if (Relative <> '') and Path.StartsWith(Relative) then
    Result := Path.Substring(Length(Relative)).TrimLeft(['/']);
  if not Zeros then
    Result := QuotePath(Result);
end;

function TShowOptions.HasAny: Boolean;
begin
  Result := Patch or Stat or ShortStat or NumStat or Summary or NameOnly or NameStatus or Raw or
      Quiet or Check or DirStat;
end;

function SubmoduleText(const Id: TOid; IsDirty: Boolean = False): TBytes;
begin
  if Id.IsZero then
    Exit([]);
  var Text := 'Subproject commit ' + Id.ToHex;
  if IsDirty then
    Text := Text + '-dirty';
  Result := BytesOf(Text + NewLine);
end;

function LoadContents(
  const Repo: TRepo;
  const Change: TChange;
  const ReadNew, ReadOld: TContentReader
): TContents;
begin
  Result := Default(TContents);
  Result.Driver := DiffDriverOf(Repo, Change.Path);
  if Change.OldMode = ModeSubmodule then
    Result.Old := SubmoduleText(Change.OldId)
  else if (Change.OldMode <> 0) and Assigned(ReadOld) then
    Result.Old := ReadOld(Change)
  else if (Change.OldMode <> 0) and not Change.OldId.IsZero then
    Result.Old := Repo.Objects.ReadBlob(Change.OldId);
  if Change.NewMode = ModeSubmodule then
    Result.New := SubmoduleText(Change.NewId, (Change.Dirt and not DirtCommits) <> 0)
  else if Change.NewMode <> 0 then
    if Assigned(ReadNew) then
    begin
      Result.New := ReadNew(Change);
      Result.IsFile := True;
    end
    else if not Change.NewId.IsZero then
      Result.New := Repo.Objects.ReadBlob(Change.NewId);
end;

// A name in the lines `---` and `+++`: a tab follows one with spaces
function SideName(const Prefix, Path: string): string;
begin
  Result := QuotePath(Prefix + Path);
  if Path.Contains(' ') then
    Result := Result + #9;
end;

function ShownId(const Repo: TRepo; const Options: TShowOptions; const Id: TOid): string;
begin
  if Options.AbbrevSize > 0 then
    Result := Repo.Objects.Abbreviate(Id, Options.AbbrevSize)
  else
    Result := Repo.Objects.Abbreviate(Id);
end;

procedure AddPainted(const Target: TByteBuilder; const Start, Stop: string; const Text: TBytes);
begin
  var Count := Length(Text);
  var HasEnd := (Count > 0) and (Text[Count - 1] = 10);
  if HasEnd then
    Dec(Count);
  // A carriage return is not in the color either
  var HasReturn := (Stop <> '') and (Count > 0) and (Text[Count - 1] = 13);
  if HasReturn then
    Dec(Count);
  Target.AddText(Start);
  Target.Add(Text, 0, Count);
  Target.AddText(Stop);
  if HasReturn then
    Target.AddByte(13);
  if HasEnd then
    Target.AddByte(10);
end;

// An added line with its errors of white space in a color of their own
procedure AddWithErrors(
  const Target: TByteBuilder;
  const Color, ErrorColor: string;
  const Line: string;
  const Rules: TSpaceRules;
  Utf8: Boolean
);
begin
  var Add: TProc<string, string> :=
      procedure(Start, Text: string)
      begin
        if Text = '' then
          Exit;
        Target.AddText(Start);
        Target.Add(FromLossless(Text, Utf8));
        if Start <> '' then
          Target.AddText(ColorReset);
      end;
  var AddPlain: TProc<string> :=
      procedure(Text: string)
      begin
        if Text = '' then
          Exit;
        Target.AddText(Color);
        Target.Add(FromLossless(Text, Utf8));
        Target.AddText(ColorReset);
      end;
  var Trailing := Rules.TrailingSize(Line);
  var Rest := Copy(Line, 1, Length(Line) - Trailing);
  // The indentation up to its last tab
  var Head := 0;
  for var I := 1 to Length(Rest) do
    if Rest[I] = #9 then
      Head := I
    else if Rest[I] <> ' ' then
      Break;
  var At := 1;
  while At <= Head do
  begin
    var Stop := At;
    while (Stop < Head) and (Rest[Stop] = ' ') do
      Inc(Stop);
    if Stop > At then
      if Rules.BeforeTab then
        Add(ErrorColor, Copy(Rest, At, Stop - At))
      else
        Add('', Copy(Rest, At, Stop - At));
    if Rules.TabsInIndent then
      Add(ErrorColor, #9)
    else
      Add('', #9);
    At := Stop + 1;
  end;
  if Rules.SpacesInIndent then
  begin
    var Spaces := 0;
    while Copy(Rest, At + Spaces, 1) = ' ' do
      Inc(Spaces);
    if Spaces >= Rules.TabWidth then
    begin
      Add(ErrorColor, Copy(Rest, At, Spaces));
      Inc(At, Spaces);
    end;
  end;
  AddPlain(Copy(Rest, At, Length(Rest)));
  Add(ErrorColor, Copy(Line, Length(Line) - Trailing + 1, Trailing));
end;

procedure WriteLines(
  const Target: TByteBuilder;
  Mark: Char;
  const Lines: TTextLines;
  First, Stop: Integer;
  const Options: TShowOptions;
  const Rules: TSpaceRules;
  // Where empty lines at the end begin that were not there before; less than 0 to show no errors
  BlankEnd: Integer
);
begin
  var Color := '';
  var ColorEnd := '';
  var ErrorColor := '';
  if (Options.Colors <> nil) and Options.Colors.Enabled then
  begin
    ColorEnd := ColorReset;
    ErrorColor := Options.Colors.Start('diff.whitespace');
    case Mark of
      '-': Color := Options.Colors.Start('diff.old');
      '+': Color := Options.Colors.Start('diff.new');
    else
      Color := Options.Colors.Start('diff.context');
    end;
  end;
  var LineColor := Color;
  for var I := First to Stop - 1 do
  begin
    var Text := Lines.LineBytes(I);
    var IsCut := Lines.NoNewLine and (I = Lines.Count - 1);
    if Options.Moves <> nil then
    begin
      if not Options.Moves.IsReady then
      begin
        Options.Moves.Add(Mark, ToLossless(Text, Lines.Utf8).TrimRight([#10]));
        if IsCut then
          Options.Moves.Add('\', '');
        Continue;
      end;
      Color := LineColor;
      var Slot := Options.Moves.Take;
      if Slot <> '' then
        Color := Options.Colors.Start(Slot);
      if IsCut then
        Options.Moves.Take;
    end;
    if (ColorEnd = '') and not IsCut then
    begin
      Target.AddByte(Ord(Mark));
      Target.Add(Text);
      Continue;
    end;
    if (ErrorColor <> '') and Options.SpaceMarks.Contains(Mark) and (BlankEnd >= 0) then
    begin
      if (Mark = '+') and (I >= BlankEnd) then
        AddPainted(Target, ErrorColor + Mark, ColorReset, Text)
      else
      begin
        Target.AddText(Color + Mark + ColorReset);
        AddWithErrors(
          Target,
          Color,
          ErrorColor,
          ToLossless(Text, Lines.Utf8).TrimRight([#10]),
          Rules,
          Lines.Utf8
        );
        if not IsCut then
          Target.AddByte(10);
      end;
    end
    else
      AddPainted(Target, Color + Mark, ColorEnd, Text);
    if IsCut then
      Target.AddText(
        NewLine + Options.Paint('diff.context', '\ No newline at end of file') + ColorEnd + NewLine
      );
  end;
end;

// The number of empty lines at the end, without the first line of the text
function BlanksAtEnd(const Lines: TTextLines): Integer;
begin
  Result := 0;
  while (Result < Lines.Count - 1) and (Lines.LineText(Lines.Count - 1 - Result).Trim = '') do
    Inc(Result);
end;

// The line where empty lines at the end begin when there are more than before, or MaxInt
function NewBlanksAtEnd(const Diff: TTextDiff): Integer;
begin
  var Count := BlanksAtEnd(Diff.NewLines);
  if Count <= BlanksAtEnd(Diff.OldLines) then
    Exit(MaxInt);
  Result := Diff.NewLines.Count - Count;
end;

// Writes the hunks in the way the options ask for
procedure WriteHunks(
  const Repo: TRepo;
  const Target: TByteBuilder;
  const Diff: TTextDiff;
  const Path: string;
  const Options: TShowOptions;
  const Driver: TDiffDriver
);
begin
  var HasColor := (Options.Colors <> nil) and Options.Colors.Enabled;
  var Rules := Default(TSpaceRules);
  var BlankEnd := MaxInt;
  if HasColor then
  begin
    Rules := TSpaceRules.Parse(WhitespaceRulesOf(Repo, Path));
    // Everything is new after an empty file
    if Rules.AtFileEnd and (Diff.OldLines.Count > 0) then
      BlankEnd := NewBlanksAtEnd(Diff);
  end;
  for var Group in GroupHunks(Diff, Options.Context, Options.Between, Options.WholeFunctions) do
  begin
    if Options.Moves <> nil then
      if Options.Moves.IsReady then
        Options.Moves.Take
      else
        Options.Moves.Add('@', '');
    var Header := Options.Paint('diff.frag', GroupHeader(Group));
    Target.AddText(Header);
    var Heading := HeadingBefore(Diff.OldLines, Group.OldStart, Diff.FindHeading);
    if Heading <> '' then
      if HasColor then
      begin
        Target.AddText(Options.Colors.Start('diff.context') + ' ' + ColorReset);
        Target.AddText(Options.Colors.Start('diff.func'));
        Target.Add(FromLossless(Heading.Substring(1), Diff.OldLines.Utf8));
        Target.AddText(ColorReset);
      end
      else
        Target.Add(FromLossless(Heading, Diff.OldLines.Utf8));
    Target.AddByte(10);
    if Options.WordDiff <> TWordDiff.None then
    begin
      var Pattern := Options.WordPattern;
      if Pattern = '' then
        Pattern := Driver.WordRegex;
      if Pattern = '' then
        Pattern := Repo.Config.Get('diff.wordregex');
      var Colors := Options.Colors;
      if not HasColor then
        Colors := nil;
      WriteWords(Target, Diff, Group, Options.WordDiff, Pattern, Colors);
      Continue;
    end;
    var At := Group.NewStart;
    for var H := Group.First to Group.Last do
    begin
      var Hunk := Diff.Hunks[H];
      WriteLines(Target, ' ', Diff.NewLines, At, Hunk.NewStart, Options, Rules, BlankEnd);
      WriteLines(
        Target,
        '-',
        Diff.OldLines,
        Hunk.OldStart,
        Hunk.OldStart + Hunk.OldCount,
        Options,
        Rules,
        BlankEnd
      );
      At := Hunk.NewStart + Hunk.NewCount;
      // Only where nothing but empty lines follows in the old text
      var First := MaxInt;
      if (BlankEnd < MaxInt) and
          (Hunk.OldStart + Hunk.OldCount >= Diff.OldLines.Count - BlanksAtEnd(Diff.OldLines)) then
        First := BlankEnd;
      WriteLines(Target, '+', Diff.NewLines, Hunk.NewStart, At, Options, Rules, First);
    end;
    WriteLines(Target, ' ', Diff.NewLines, At, Group.NewEnd, Options, Rules, BlankEnd);
  end;
end;

// The settings with the algorithm of the attributes, unless the user chose another one
function SettingsFor(const Options: TShowOptions; const Driver: TDiffDriver): TDiffSettings;
begin
  Result := Options.Settings;
  if not Options.HasAlgorithm and (Driver.Algorithm <> '') then
    Result.Algorithm := ParseAlgorithm(Driver.Algorithm);
end;

function ParseAlgorithm(const Name: string): TDiffAlgorithm;
begin
  case Name.ToLower of
    'default', 'myers': Result := TDiffAlgorithm.Myers;
    'minimal': Result := TDiffAlgorithm.Minimal;
    'patience': Result := TDiffAlgorithm.Patience;
    'histogram': Result := TDiffAlgorithm.Histogram;
  else
    raise EPit.CreateError(
      'option diff-algorithm accepts "myers", "minimal", "patience" and "histogram"',
      129
    );
  end;
end;

// The tab after a name is not in its color
procedure EmitSide(const Mark, Name: string; const Options: TShowOptions);
begin
  var Rest := Name.TrimRight([#9]);
  EmitLine(Options.Paint('diff.meta', Mark + Rest) + Name.Substring(Length(Rest)));
end;

procedure ShowLineChanges(
  const Repo: TRepo;
  const Change: TChange;
  const Diff: TTextDiff;
  const Groups: TArray<THunkGroup>;
  const Options: TShowOptions
);
begin
  EmitLine(
    Options.Paint(
      'diff.meta',
      'diff --git ' + QuotePath(Options.OldPrefix + Change.OldPath) + ' ' +
          QuotePath(Options.NewPrefix + Change.Path)
    )
  );
  if Change.OldMode = 0 then
    EmitSide('--- ', '/dev/null', Options)
  else
    EmitSide('--- ', SideName(Options.OldPrefix, Change.OldPath), Options);
  EmitSide('+++ ', SideName(Options.NewPrefix, Change.Path), Options);
  var Rules := Default(TSpaceRules);
  var Target := TByteBuilder.Create;
  for var Group in Groups do
  begin
    var Header := '@@ -' + (Group.OldStart + Ord(Change.OldMode <> 0)).ToString + ',' +
        (Group.OldEnd - Group.OldStart).ToString + ' +' + (Group.NewStart + 1).ToString + ',' +
        (Group.NewEnd - Group.NewStart).ToString + ' @@';
    Target.AddLine(Options.Paint('diff.frag', Header));
    var At := Group.NewStart;
    for var H := Group.First to Group.Last do
    begin
      var Hunk := Diff.Hunks[H];
      WriteLines(Target, ' ', Diff.NewLines, At, Hunk.NewStart, Options, Rules, -1);
      WriteLines(
        Target,
        '-',
        Diff.OldLines,
        Hunk.OldStart,
        Hunk.OldStart + Hunk.OldCount,
        Options,
        Rules,
        -1
      );
      var Stop := Min(Hunk.NewStart + Hunk.NewCount, Group.NewEnd);
      WriteLines(
        Target,
        '+',
        Diff.NewLines,
        Max(Hunk.NewStart, Group.NewStart),
        Stop,
        Options,
        Rules,
        -1
      );
      At := Max(At, Stop);
    end;
    WriteLines(Target, ' ', Diff.NewLines, At, Group.NewEnd, Options, Rules, -1);
  end;
  EmitBytes(Target.ToBytes);
end;

procedure ShowOnePatch(
  const Repo: TRepo;
  const Change: TChange;
  const Contents: TContents;
  const Options: TShowOptions
);
begin
  if Change.Status = 'U' then
  begin
    EmitLine('* Unmerged path ' + Options.NameText(Change.Path));
    Exit;
  end;
  var External := '';
  if Options.ExternalDiff then
    External := Contents.Driver.Command;
  if Options.ExternalDiff and (External = '') then
    External := EnvVar('GIT_EXTERNAL_DIFF');
  if Options.ExternalDiff and (External = '') then
    External := Repo.Config.Get('diff.external');
  if External <> '' then
  begin
    var NewId := Change.NewId;
    if Contents.IsFile then
      NewId := TOid.Zero;
    RunExternalDiff(
      Repo,
      External,
      Change.Path,
      Contents.Old,
      Contents.New,
      Change.OldId,
      NewId,
      Change.OldMode,
      Change.NewMode,
      Contents.Total
    );
    Exit;
  end;
  // A program that fails ends the command before the header
  var Old := Contents.Old;
  var New := Contents.New;
  var IsConverted := not Options.NoTextConv and (Contents.Driver.TextConv <> '') and
      (Change.OldMode <> ModeLink) and (Change.NewMode <> ModeLink);
  if IsConverted and (Change.OldId <> Change.NewId) then
  begin
    if Change.OldMode <> 0 then
      Old := ConvertToText(Repo, Contents.Driver, Old, Change.OldId);
    if Change.NewMode <> 0 then
      New := ConvertToText(Repo, Contents.Driver, New, Change.NewId);
  end;
  var OldPath := Change.OldPath;
  var NewPath := Change.Path;
  if (Options.Relative <> '') and OldPath.StartsWith(Options.Relative) then
    OldPath := OldPath.Substring(Length(Options.Relative)).TrimLeft(['/']);
  if (Options.Relative <> '') and NewPath.StartsWith(Options.Relative) then
    NewPath := NewPath.Substring(Length(Options.Relative)).TrimLeft(['/']);
  var Header: TArray<string> := [];
  Header := Header +
      [
        'diff --git ' + QuotePath(Options.OldPrefix + OldPath) + ' ' +
            QuotePath(Options.NewPrefix + NewPath)
      ];
  var Remarks: TArray<string>;
  if (Options.Remarks <> nil) and Options.Remarks.TryGetValue(Change.Path, Remarks) then
    Header := Header + Remarks;
  if Change.NewMode + Change.OldMode = 0 then
  begin
  end
  else if Change.OldMode = 0 then
    Header := Header + ['new file mode ' + IntToOctal(Change.NewMode)]
  else if Change.NewMode = 0 then
    Header := Header + ['deleted file mode ' + IntToOctal(Change.OldMode)]
  else if Change.OldMode <> Change.NewMode then
    Header := Header +
        [
          'old mode ' + IntToOctal(Change.OldMode),
          'new mode ' + IntToOctal(Change.NewMode)
        ];
  if Change.Status = 'R' then
    Header := Header +
        [
          'similarity index ' + Change.Score.ToString + '%',
          'rename from ' + QuotePath(OldPath),
          'rename to ' + QuotePath(NewPath)
        ]
  else if Change.Status = 'C' then
    Header := Header +
        [
          'similarity index ' + Change.Score.ToString + '%',
          'copy from ' + QuotePath(OldPath),
          'copy to ' + QuotePath(NewPath)
        ];
  // Without these the patch is only shown when there are lines to show
  var HasHeader := Length(Header) > 1;
  var EmitHeader: TProc :=
      procedure
      begin
        for var Line in Header do
          EmitLine(Options.Paint('diff.meta', Line));
      end;
  if Change.IsRewrite then
    Header := Header + ['dissimilarity index ' + Change.Score.ToString + '%'];
  var IsDirtyOnly := Change.OldId = Change.NewId;
  if IsDirtyOnly and ((Change.Dirt = 0) or (Change.NewMode <> ModeSubmodule)) then
  begin
    EmitHeader();
    Exit;
  end;
  var BinaryFiles := not IsConverted and not Options.AsText and
      (Contents.Driver.IsBinary(Old) or Contents.Driver.IsBinary(New));
  var Line := 'index ';
  if Options.FullIndex or Options.Binary and BinaryFiles then
    Line := Line + Change.OldId.ToHex + '..' + Change.NewId.ToHex
  else
    Line := Line + ShownId(Repo, Options, Change.OldId) + '..' +
        ShownId(Repo, Options, Change.NewId);
  if Change.OldMode = Change.NewMode then
    Line := Line + ' ' + IntToOctal(Change.NewMode);
  if not IsDirtyOnly then
    Header := Header + [Line];
  var OldSide := '/dev/null';
  if Change.OldMode <> 0 then
    OldSide := SideName(Options.OldPrefix, OldPath);
  var NewSide := '/dev/null';
  if Change.NewMode <> 0 then
    NewSide := SideName(Options.NewPrefix, NewPath);
  if BinaryFiles then
  begin
    EmitHeader();
    if Options.Binary then
      Emit(BinaryPatchText(Old, New))
    else
      EmitLine('Binary files ' + OldSide.TrimRight + ' and ' + NewSide.TrimRight + ' differ');
    Exit;
  end;
  var Diff := CompareTexts(Old, New, SettingsFor(Options, Contents.Driver));
  if Change.IsRewrite then
    Diff.ReplaceAll;
  Diff.FindHeading := Contents.Driver.Heading;
  var Target := TByteBuilder.Create;
  WriteHunks(Repo, Target, Diff, Change.Path, Options, Contents.Driver);
  if Target.Size = 0 then
  begin
    if HasHeader then
      EmitHeader();
    Exit;
  end;
  EmitHeader();
  EmitSide('--- ', OldSide, Options);
  EmitSide('+++ ', NewSide, Options);
  EmitBytes(Target.ToBytes);
end;

procedure ShowPatch(
  const Repo: TRepo;
  const Change: TChange;
  const Contents: TContents;
  const Options: TShowOptions
);
begin
  if (Options.Submodule <> 'short') and (Change.Status <> 'U') and
      ((Change.OldMode = ModeSubmodule) or (Change.NewMode = ModeSubmodule)) and
      Assigned(ShowSubmodule) then
  begin
    ShowSubmodule(Repo, Change, Options);
    Exit;
  end;
  if Change.Status <> 'T' then
  begin
    ShowOnePatch(Repo, Change, Contents, Options);
    Exit;
  end;
  // A file that became a link is shown as deleted and made again
  var Old := Change;
  Old.Status := 'D';
  Old.NewMode := 0;
  Old.NewId := TOid.Zero;
  var OldContents := Contents;
  OldContents.New := [];
  ShowOnePatch(Repo, Old, OldContents, Options);
  var New := Change;
  New.Status := 'A';
  New.OldMode := 0;
  New.OldId := TOid.Zero;
  var NewContents := Contents;
  NewContents.Old := [];
  ShowOnePatch(Repo, New, NewContents, Options);
end;

// `<<<<<<< ` and the like
function IsConflictMarker(const Line: string): Boolean;
const
  Size = 7;
begin
  if Length(Line) < Size then
    Exit(False);
  var C := Line[1];
  if not CharInSet(C, ['=', '<', '>', '|']) or not Line.StartsWith(StringOfChar(C, Size)) then
    Exit(False);
  // Text follows all of them but `=======`
  Result := (Length(Line) = Size) and (C = '=') or
      (Length(Line) > Size) and CharInSet(Line[Size + 1], [' ', #9]);
end;

function CheckChanges(
  const Repo: TRepo;
  const Changes: TArray<TChange>;
  const Options: TShowOptions;
  const ReadNew: TContentReader
): Boolean;
begin
  Result := False;
  for var Change in Changes do
  begin
    if (Change.Status = 'U') or (Change.NewMode = 0) or (Change.NewMode = ModeSubmodule) or
        (Change.OldId = Change.NewId) then
      Continue;
    var Contents := LoadContents(Repo, Change, ReadNew, Options.ReadOld);
    if Contents.Driver.IsBinary(Contents.Old) or Contents.Driver.IsBinary(Contents.New) then
      Continue;
    var Rules := TSpaceRules.Parse(WhitespaceRulesOf(Repo, Change.Path));
    var Name := Change.Path;
    if (Options.Relative <> '') and Name.StartsWith(Options.Relative) then
      Name := Name.Substring(Length(Options.Relative)).TrimLeft(['/']);
    var Diff := CompareTexts(
      Contents.Old,
      Contents.New,
      SettingsFor(Options, Contents.Driver)
    );
    for var Hunk in Diff.Hunks do
      for var I := Hunk.NewStart to Hunk.NewStart + Hunk.NewCount - 1 do
      begin
        var Bytes := Diff.NewLines.LineBytes(I);
        var Line := ToLossless(Bytes, Diff.NewLines.Utf8).TrimRight([#10]);
        if IsConflictMarker(Line) then
        begin
          Result := True;
          EmitLine(Name + ':' + (I + 1).ToString + ': leftover conflict marker');
        end;
        var Problem := Rules.Describe(Line);
        if Problem = '' then
          Continue;
        Result := True;
        EmitLine(Name + ':' + (I + 1).ToString + ': ' + Problem + '.');
        Emit(Options.Paint('diff.new', '+'));
        if (Options.Colors <> nil) and Options.Colors.Enabled then
        begin
          var Target := TByteBuilder.Create;
          AddWithErrors(
            Target,
            Options.Colors.Start('diff.new'),
            Options.Colors.Start('diff.whitespace'),
            Line,
            Rules,
            Diff.NewLines.Utf8
          );
          EmitBytes(Target.ToBytes);
        end
        else
          EmitBytes(FromLossless(Line, Diff.NewLines.Utf8));
        EmitLine('');
      end;
    // Empty lines at the end that were not there before
    if Rules.AtFileEnd and (Length(Diff.Hunks) > 0) then
    begin
      var First := NewBlanksAtEnd(Diff);
      var Last := Diff.Hunks[High(Diff.Hunks)];
      if Last.NewStart + Last.NewCount > First then
      begin
        Result := True;
        EmitLine(Name + ':' + (First + 1).ToString + ': new blank line at EOF.');
      end;
    end;
  end;
end;

function RenameText(const OldPath, NewPath: string): string;
begin
  if (QuotePath(OldPath) <> OldPath) or (QuotePath(NewPath) <> NewPath) then
    Exit(QuotePath(OldPath) + ' => ' + QuotePath(NewPath));
  // The directories that are the same at the start and at the end
  var Head := 0;
  for var I := 1 to Min(Length(OldPath), Length(NewPath)) do
  begin
    if OldPath[I] <> NewPath[I] then
      Break;
    if OldPath[I] = '/' then
      Head := I;
  end;
  var Tail := 0;
  var I := 0;
  // The slash that ends the common start may also begin the common end
  while (I < Length(OldPath) - Max(Head - 1, 0)) and (I < Length(NewPath) - Max(Head - 1, 0)) and
      (OldPath[Length(OldPath) - I] = NewPath[Length(NewPath) - I]) do
  begin
    Inc(I);
    if OldPath[Length(OldPath) - I + 1] = '/' then
      Tail := I;
  end;
  if Head + Tail = 0 then
    Exit(OldPath + ' => ' + NewPath);
  var OldMiddle := Copy(OldPath, Head + 1, Max(Length(OldPath) - Head - Tail, 0));
  var NewMiddle := Copy(NewPath, Head + 1, Max(Length(NewPath) - Head - Tail, 0));
  Result := Copy(NewPath, 1, Head) + '{' + OldMiddle + ' => ' + NewMiddle + '}' +
      Copy(NewPath, Length(NewPath) - Tail + 1, Tail);
end;

type
  TFileStat = record
    Name: string;
    // After the name: `(new)` and so on
    Comment: string;
    OldPath, Path: string;
    IsMoved: Boolean;
    Added, Deleted: Integer;
    Binary: Boolean;
    OldSize, NewSize: Integer;
    Unmerged: Boolean;
  end;

function Scale(Value, Width, Highest: Integer): Integer;
begin
  if Value = 0 then
    Exit(0);
  Result := 1 + Integer(Int64(Value) * (Width - 1) div Highest);
end;

procedure ShowStat(const Stats: TArray<TFileStat>; const Options: TShowOptions);
begin
  var LineWidth := Options.StatWidth;
  if LineWidth = 0 then
    LineWidth := TerminalColumns - Options.Margin;
  var Shown := Stats;
  if (Options.StatCount > 0) and (Options.StatCount < Length(Stats)) then
    Shown := Copy(Stats, 0, Options.StatCount);
  var NameWidth := 0;
  var Highest := 0;
  var NumberWidth := 1;
  var BinaryWidth := 0;
  for var Item in Shown do
  begin
    NameWidth := Max(NameWidth, DisplayWidth(Item.Name + Item.Comment));
    if Item.Unmerged then
      // `Unmerged` takes the place of the number and the graph
      BinaryWidth := Max(BinaryWidth, 8)
    else if Item.Binary then
    begin
      BinaryWidth := Max(
        BinaryWidth,
        14 + Length(Item.OldSize.ToString) + Length(Item.NewSize.ToString)
      );
      NumberWidth := Max(NumberWidth, 3);
    end
    else
      Highest := Max(Highest, Item.Added + Item.Deleted);
  end;
  NumberWidth := Max(NumberWidth, Highest.ToString.Length);
  // ` name | number graph`: the graph gets at least 3/8 of the line when there is not enough room
  LineWidth := Max(LineWidth, 16 + 6 + NumberWidth);
  var GraphWidth := Highest;
  if Highest + 4 <= BinaryWidth then
    GraphWidth := Max(BinaryWidth - 4, 0);
  if (Options.StatGraphWidth > 0) and (GraphWidth > Options.StatGraphWidth) then
    GraphWidth := Options.StatGraphWidth;
  if (Options.StatNameWidth > 0) and (NameWidth > Options.StatNameWidth) then
    NameWidth := Options.StatNameWidth;
  if NameWidth + NumberWidth + 6 + GraphWidth > LineWidth then
  begin
    if GraphWidth > LineWidth * 3 div 8 - NumberWidth - 6 then
      GraphWidth := Max(LineWidth * 3 div 8 - NumberWidth - 6, 6);
    if (Options.StatGraphWidth > 0) and (GraphWidth > Options.StatGraphWidth) then
      GraphWidth := Options.StatGraphWidth;
    if NameWidth > LineWidth - NumberWidth - 6 - GraphWidth then
      NameWidth := LineWidth - NumberWidth - 6 - GraphWidth
    else
      GraphWidth := LineWidth - NumberWidth - 6 - NameWidth;
  end;
  for var Item in Shown do
  begin
    var Name := Item.Name + Item.Comment;
    if DisplayWidth(Name) > NameWidth then
    begin
      Name := TakeLastColumns(Name, Max(NameWidth - 3, 0));
      var Slash := Name.IndexOf('/');
      if Slash >= 0 then
        Name := Name.Substring(Slash);
      Name := '...' + Name;
    end;
    var Line := ' ' + Name + StringOfChar(' ', Max(NameWidth - DisplayWidth(Name), 0)) + ' | ';
    if Item.Unmerged then
      Line := Line + 'Unmerged'
    else if Item.Binary then
    begin
      Line := Line + 'Bin'.PadLeft(NumberWidth);
      if (Item.OldSize > 0) or (Item.NewSize > 0) then
        Line := Line + ' ' + Options.Paint('diff.old', Item.OldSize.ToString) + ' -> ' +
            Options.Paint('diff.new', Item.NewSize.ToString) + ' bytes';
    end
    else
    begin
      var Total := Item.Added + Item.Deleted;
      Line := Line + Total.ToString.PadLeft(NumberWidth);
      if Total > 0 then
      begin
        var Plus := Item.Added;
        var Minus := Item.Deleted;
        if Highest > GraphWidth then
        begin
          var Both := Scale(Total, GraphWidth, Highest);
          if (Both < 2) and (Plus > 0) and (Minus > 0) then
            Both := 2;
          if Plus < Minus then
          begin
            Plus := Scale(Plus, GraphWidth, Highest);
            Minus := Both - Plus;
          end
          else
          begin
            Minus := Scale(Minus, GraphWidth, Highest);
            Plus := Both - Minus;
          end;
        end;
        Line := Line + ' ';
        if Plus > 0 then
          Line := Line + Options.Paint('diff.new', StringOfChar('+', Plus));
        if Minus > 0 then
          Line := Line + Options.Paint('diff.old', StringOfChar('-', Minus));
      end;
    end;
    EmitLine(Line);
  end;
  if Length(Shown) < Length(Stats) then
    EmitLine(' ...');
end;

procedure ShowTotals(const Stats: TArray<TFileStat>);
begin
  var Files := 0;
  var Added := 0;
  var Deleted := 0;
  for var Item in Stats do
  begin
    if Item.Unmerged then
      Continue;
    Inc(Files);
    Inc(Added, Item.Added);
    Inc(Deleted, Item.Deleted);
  end;
  if Length(Stats) > 0 then
    EmitTotals(Files, Added, Deleted);
end;

procedure EmitTotals(Files, Added, Deleted: Integer);
begin
  var Line := ' ' + Files.ToString + ' file';
  if Files <> 1 then
    Line := Line + 's';
  Line := Line + ' changed';
  if Files = 0 then
  begin
    EmitLine(Line);
    Exit;
  end;
  if (Added > 0) or (Deleted = 0) then
  begin
    Line := Line + ', ' + Added.ToString + ' insertion';
    if Added <> 1 then
      Line := Line + 's';
    Line := Line + '(+)';
  end;
  if (Deleted > 0) or (Added = 0) then
  begin
    Line := Line + ', ' + Deleted.ToString + ' deletion';
    if Deleted <> 1 then
      Line := Line + 's';
    Line := Line + '(-)';
  end;
  EmitLine(Line);
end;

procedure ShowSummary(const Changes: TArray<TChange>);
begin
  ShowSummaryWith(Changes, TShowOptions.Default);
end;

procedure ShowSummaryWith(const Changes: TArray<TChange>; const Options: TShowOptions);
begin
  for var Change in Changes do
  begin
    var Name := Options.NameText(Change.Path);
    case Change.Status of
      'A': EmitLine(' create mode ' + IntToOctal(Change.NewMode) + ' ' + Name);
      'D': EmitLine(' delete mode ' + IntToOctal(Change.OldMode) + ' ' + Name);
      'R', 'C':
      begin
        var Verb := ' rename ';
        if Change.Status = 'C' then
          Verb := ' copy ';
        EmitLine(
          Verb + RenameText(Change.OldPath, Change.Path) + ' (' + Change.Score.ToString + '%)'
        );
        if Change.OldMode <> Change.NewMode then
          EmitLine(
            ' mode change ' + IntToOctal(Change.OldMode) + ' => ' + IntToOctal(Change.NewMode)
          );
      end;
      'M', 'T':
      begin
        if Change.IsRewrite then
          EmitLine(' rewrite ' + Name + ' (' + Change.Score.ToString + '%)');
        if Change.OldMode <> Change.NewMode then
          EmitLine(
            ' mode change ' + IntToOctal(Change.OldMode) + ' => ' + IntToOctal(Change.NewMode) +
                ' ' + Name
          );
      end;
    end;
  end;
end;

function StatusText(const Change: TChange): string;
begin
  Result := Change.Status;
  if (Change.Status = 'R') or (Change.Status = 'C') or Change.IsRewrite then
    Result := Result + PadNumber(Change.Score, 3);
end;

// The name in lists, which outside of repositories is the old one
function ListedName(const Change: TChange; const Options: TShowOptions): string;
begin
  if Options.Outside and (Change.OldMode <> 0) then
    Result := Options.NameText(Change.OldPath)
  else
    Result := Options.NameText(Change.Path);
end;

// The names of a change after its status, with the end of the line
function NameFields(const Change: TChange; const Options: TShowOptions): string;
begin
  var Between: string := #9;
  var LineEnd := NewLine;
  if Options.Zeros then
  begin
    Between := #0;
    LineEnd := #0;
  end;
  Result := '';
  if (Change.Status = 'R') or (Change.Status = 'C') then
    Result := Between + Options.NameText(Change.OldPath);
  Result := Result + Between + ListedName(Change, Options) + LineEnd;
end;

procedure ShowNames(const Changes: TArray<TChange>; const Options: TShowOptions);
begin
  for var Change in Changes do
    if Options.NameStatus then
      Emit(StatusText(Change) + NameFields(Change, Options))
    else if Options.Zeros then
      Emit(ListedName(Change, Options) + #0)
    else
      EmitLine(ListedName(Change, Options));
end;

function RawIdText(const Repo: TRepo; const Options: TShowOptions; const Id: TOid): string;
begin
  if Options.FullIndex or Options.RawFull or (Options.AbbrevSize >= HexSize) then
    Result := Id.ToHex
  else
    Result := ShownId(Repo, Options, Id);
end;

procedure ShowRaw(
  const Repo: TRepo;
  const Changes: TArray<TChange>;
  const Options: TShowOptions;
  const ReadNew: TContentReader
);
begin
  // A search for renames has read the new files
  var IsRead := False;
  if Options.RenameScore > 0 then
    for var Change in Changes do
      IsRead := IsRead or (Change.Status = 'D') or (Change.Status = 'R');
  for var Change in Changes do
  begin
    // The work tree has no names of objects, except where the contents had to be compared
    var OldId := Change.OldId;
    var NewId := Change.NewId;
    var IsUnknown := (Change.OldId <> Change.NewId) and (Change.Status <> 'R') and
        (Change.Status <> 'C') and not Change.IsKnown and not (IsRead and (Change.Status = 'A')) and
        not (Assigned(Options.KnownId) and Options.KnownId(Change.Path));
    if IsUnknown and Assigned(ReadNew) then
      NewId := TOid.Zero;
    if IsUnknown and Assigned(Options.ReadOld) then
      OldId := TOid.Zero;
    Emit(
      ':' + IntToOctal(Change.OldMode).PadLeft(6, '0') + ' ' +
          IntToOctal(Change.NewMode).PadLeft(6, '0') + ' ' + RawIdText(Repo, Options, OldId) + ' ' +
          RawIdText(Repo, Options, NewId) +
          ' ' +
          StatusText(Change) + NameFields(Change, Options)
    );
  end;
end;

// `(new)`, `(gone)`, `(new +x)` and so on
function CompactComment(const Change: TChange): string;
begin
  Result := '';
  if Change.OldMode = 0 then
  begin
    Result := 'new';
    if Change.NewMode = ModeLink then
      Result := 'new +l'
    else if Change.NewMode = ModeExecutable then
      Result := 'new +x';
  end
  else if Change.NewMode = 0 then
    Result := 'gone'
  else if Change.OldMode <> Change.NewMode then
    if (Change.OldMode = ModeLink) and (Change.NewMode = ModeExecutable) then
      Result := 'mode -l+x'
    else if Change.NewMode = ModeLink then
      Result := 'mode +l'
    else if Change.OldMode = ModeLink then
      Result := 'mode -l'
    else if Change.NewMode = ModeExecutable then
      Result := 'mode +x'
    else if Change.OldMode = ModeExecutable then
      Result := 'mode -x';
  if Result <> '' then
    Result := ' (' + Result + ')';
end;

procedure ShowDirStat(
  const Repo: TRepo;
  const Changes: TArray<TChange>;
  const Loaded: TArray<TContents>;
  const Stats: TArray<TFileStat>;
  const Options: TShowOptions
);
begin
  var Rules := TDirStatRules.Default;
  Rules.Add(Repo.Config.Get('diff.dirstat'));
  Rules.Add(Options.DirStatRules);
  var Items: TArray<TFileDamage>;
  SetLength(Items, Length(Changes));
  for var I := 0 to High(Changes) do
  begin
    Items[I].Path := Changes[I].Path;
    if (Options.Relative <> '') and Items[I].Path.StartsWith(Options.Relative) then
      Items[I].Path := Items[I].Path.Substring(Length(Options.Relative)).TrimLeft(['/']);
    if Changes[I].Status = 'U' then
      Continue;
    case Rules.Mode of
      TDirStatMode.Files:
        // A new mode alone does not count
        if Changes[I].OldId <> Changes[I].NewId then
          Items[I].Damage := 1;
      TDirStatMode.Lines:
        if Stats[I].Binary then
          Items[I].Damage := (Stats[I].OldSize + Stats[I].NewSize + 63) div 64
        else
          Items[I].Damage := Stats[I].Added + Stats[I].Deleted;
    else
      if (Changes[I].OldMode = 0) or (Changes[I].NewMode = 0) then
        Items[I].Damage := Length(Loaded[I].Old) + Length(Loaded[I].New)
      else if Changes[I].OldId <> Changes[I].NewId then
        Items[I].Damage := DamageOf(Loaded[I].Old, Loaded[I].New);
    end;
  end;
  Emit(DirStatText(Items, Rules));
end;

procedure ShowChanges(
  const Repo: TRepo;
  const Changes: TArray<TChange>;
  const Given: TShowOptions;
  const ReadNew: TContentReader;
  const Combined: TProc<TChange>
);
begin
  var Options := Given;
  if Options.MoveMode <> TMoveMode.None then
    if (Options.Colors <> nil) and Options.Colors.Enabled and
        (Options.WordDiff = TWordDiff.None) then
      Options.Moves := TMovedLines.Create(Options.MoveMode, Options.MoveSpaces);
  // These two leave out everything else
  if Options.NameOnly or Options.NameStatus then
  begin
    ShowNames(Changes, Options);
    Exit;
  end;
  var NeedsStat := Options.Stat or Options.ShortStat or Options.NumStat or Options.DirStat;
  var Loaded: TArray<TContents> := [];
  if Options.Patch or NeedsStat then
  begin
    SetLength(Loaded, Length(Changes));
    PrefetchChanges(Repo.Objects, Changes, not Assigned(ReadNew));
    for var I := 0 to High(Changes) do
      if Changes[I].Status <> 'U' then
      begin
        Loaded[I] := LoadContents(Repo, Changes[I], ReadNew, Options.ReadOld);
        Loaded[I].Total := Length(Changes);
      end;
  end;

  if Options.Raw then
    ShowRaw(Repo, Changes, Options, ReadNew);

  if NeedsStat then
  begin
    var Stats: TArray<TFileStat> := [];
    for var I := 0 to High(Changes) do
    begin
      var Item := Default(TFileStat);
      Item.IsMoved := (Changes[I].Status = 'R') or (Changes[I].Status = 'C');
      Item.OldPath := Changes[I].OldPath;
      Item.Path := Changes[I].Path;
      if Item.IsMoved and (Options.Relative = '') then
        Item.Name := RenameText(Item.OldPath, Item.Path)
      else if Item.IsMoved then
        Item.Name := RenameText(
          Item.OldPath.Substring(Length(Options.Relative)).TrimLeft(['/']),
          Item.Path.Substring(Length(Options.Relative)).TrimLeft(['/'])
        )
      else
      begin
        var Quoted := Options;
        Quoted.Zeros := False;
        Item.Name := Quoted.NameText(Item.Path);
      end;
      if Options.Outside then
        if Changes[I].OldMode = 0 then
          Item.Name := '/dev/null => ' + Item.Path
        else if Changes[I].NewMode = 0 then
          Item.Name := Item.OldPath + ' => /dev/null'
        else if Item.OldPath <> Item.Path then
          Item.Name := RenameText(Item.OldPath, Item.Path);
      if Options.CompactSummary then
        Item.Comment := CompactComment(Changes[I]);
      Item.Unmerged := Changes[I].Status = 'U';
      Item.OldSize := Length(Loaded[I].Old);
      Item.NewSize := Length(Loaded[I].New);
      Item.Binary := not Options.AsText and not Item.Unmerged and
          (Loaded[I].Driver.IsBinary(Loaded[I].Old) or Loaded[I].Driver.IsBinary(Loaded[I].New));
      if not Item.Binary and (Changes[I].OldId <> Changes[I].NewId) then
      begin
        var Diff := CompareTexts(
          Loaded[I].Old,
          Loaded[I].New,
          SettingsFor(Options, Loaded[I].Driver)
        );
        if Changes[I].IsRewrite then
          Diff.ReplaceAll;
        if Length(Diff.Minor) = 0 then
        begin
          Item.Added := Diff.Added;
          Item.Deleted := Diff.Deleted;
        end
        else
          // Without what would not be shown
          for var Group in GroupHunks(Diff, Options.Context, Options.Between) do
            for var H := Group.First to Group.Last do
            begin
              Inc(Item.Added, Diff.Hunks[H].NewCount);
              Inc(Item.Deleted, Diff.Hunks[H].OldCount);
            end;
        // A file whose changes do not count
        if (Item.Added + Item.Deleted = 0) and Options.Settings.IgnoresAny and
            (Changes[I].Status = 'M') and (Changes[I].OldMode = Changes[I].NewMode) then
          Continue;
      end;
      Stats := Stats + [Item];
    end;
    if Options.NumStat then
      for var Item in Stats do
      begin
        var Numbers := Item.Added.ToString + #9 + Item.Deleted.ToString + #9;
        if Item.Unmerged then
          Numbers := '0'#9'0'#9
        else if Item.Binary then
          Numbers := '-'#9'-'#9;
        if not Options.Zeros then
          EmitLine(Numbers + Item.Name)
        else if Item.IsMoved then
          Emit(
            Numbers + #0 + Options.NameText(Item.OldPath) + #0 + Options.NameText(Item.Path) + #0
          )
        else
          Emit(Numbers + Options.NameText(Item.Path) + #0);
      end;
    if Options.Stat then
      ShowStat(Stats, Options);
    if Options.Stat or Options.ShortStat then
      ShowTotals(Stats);
    if Options.DirStat then
      ShowDirStat(Repo, Changes, Loaded, Stats, Options);
  end;

  if Options.Summary and not Options.CompactSummary then
    ShowSummaryWith(Changes, Options);

  if Options.Patch then
  begin
    // After a list there is an empty line
    if (Options.Raw or NeedsStat or Options.Summary) and (Length(Changes) > 0) then
      if Options.Zeros then
        Emit(#0)
      else
        EmitLine('');
    if Options.Moves <> nil then
    begin
      // All lines are compared before the first one is shown
      BeginCapture;
      try
        for var I := 0 to High(Changes) do
          if Changes[I].Status <> 'U' then
            ShowPatch(Repo, Changes[I], Loaded[I], Options);
      finally
        EndCapture;
      end;
      Options.Moves.Find;
    end;
    var Bare: TArray<string> := [];
    if Options.Remarks <> nil then
    begin
      Bare := Options.Remarks.Keys.ToArray;
      TArray.Sort<string>(Bare);
    end;
    // Headers of paths without a change come before the change of the path
    var ShowBare: TProc<string> :=
        procedure(Stop: string)
        begin
          while (Length(Bare) > 0) and ((Stop = '') or (Bare[0] < Stop)) do
          begin
            var Change := Default(TChange);
            Change.Status := 'M';
            Change.Path := Bare[0];
            Change.OldPath := Bare[0];
            ShowOnePatch(Repo, Change, Default(TContents), Options);
            Bare := Copy(Bare, 1, Length(Bare));
          end;
          if (Length(Bare) > 0) and (Bare[0] = Stop) then
            Bare := Copy(Bare, 1, Length(Bare));
        end;
    for var I := 0 to High(Changes) do
      if not Assigned(Combined) then
      begin
        ShowBare(Changes[I].Path);
        ShowPatch(Repo, Changes[I], Loaded[I], Options)
      end
      else if Changes[I].Status = 'U' then
        Combined(Changes[I])
      else if (I = 0) or (Changes[I - 1].Status <> 'U') or
          (Changes[I - 1].Path <> Changes[I].Path) then
        // The patch of an unmerged path already has the difference to our version
        ShowPatch(Repo, Changes[I], Loaded[I], Options);
    ShowBare('');
  end;
end;

end.
