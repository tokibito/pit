unit Pit.Apply;

// Applies patches to files, the index or both (git-apply).

interface

uses
  Pit.Base,
  Pit.PatchText,
  Pit.Repo,
  System.SysUtils;

type
  TWhitespaceAction = (Ignore, Warn, Fix, Fail, FailAll);

  TPathRule = record
    Pattern: string;
    Excluded: Boolean;
  end;

  TApplyOptions = record
    // Changes the files and the index
    WithIndex: Boolean;
    // Changes only the index
    Cached: Boolean;
    ThreeWay: Boolean;
    CheckOnly: Boolean;
    KeepRejects: Boolean;
    Verbose: Boolean;
    // Says nothing about patches that fail
    Quiet: Boolean;
    // Lines of context that have to match at least; negative for all of them
    MinContext: Integer;
    UnidiffZero: Boolean;
    // A hunk may change lines that another one has changed
    AllowOverlap: Boolean;
    IgnoreSpaceChange: Boolean;
    UnsafePaths: Boolean;
    // The patches were turned around
    Reversed: Boolean;
    Whitespace: TWhitespaceAction;
    // Another index than the one of the repository, with Cached
    IndexPath: string;
    // The first one that matches decides
    Rules: TArray<TPathRule>;
    // How messages call the patch
    Source: string;
    // How conflicts of a three-way merge call the sides
    OursLabel, TheirsLabel: string;
    class function Default: TApplyOptions; static;
  end;

// Applies the patches to the repository, or to the files below Directory when Repo is nil. All of
// them or none, except with KeepRejects. Returns the exit code; the reasons go to the error output.
function ApplyPatches(
  const Repo: TRepo;
  const Directory: string;
  const Patches: TArray<TFilePatch>;
  const Options: TApplyOptions
): Integer;

// The patches of files the rules do not leave out
function SelectPatches(
  const Patches: TArray<TFilePatch>;
  const Rules: TArray<TPathRule>
): TArray<TFilePatch>;

// Reads the value of --whitespace. False when there is no such action
function ParseWhitespaceAction(const Text: string; out Action: TWhitespaceAction): Boolean;

// Applies the hunks to contents. False when one does not match
function TryPatchContents(
  const Item: TFilePatch;
  const Old: TBytes;
  out New: TBytes
): Boolean;

// The same for a patch as a text
function ApplyPatchText(
  const Repo: TRepo;
  const Data: TBytes;
  const Options: TApplyOptions
): Integer;

procedure RegisterApply;

implementation

uses
  Pit.Command,
  Pit.Diff,
  Pit.Drivers,
  Pit.Files,
  Pit.Index,
  Pit.Input,
  Pit.Merge,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.Patch,
  Pit.PathSpec,
  Pit.Platform,
  Pit.Wild,
  Pit.WorkTree,
  System.Generics.Collections,
  System.Math;

class function TApplyOptions.Default: TApplyOptions;
begin
  Result := System.Default(TApplyOptions);
  Result.MinContext := -1;
  Result.Whitespace := TWhitespaceAction.Warn;
  Result.OursLabel := 'ours';
  Result.TheirsLabel := 'theirs';
end;

function ParseWhitespaceAction(const Text: string; out Action: TWhitespaceAction): Boolean;
begin
  Result := True;
  Action := TWhitespaceAction.Warn;
  case Text of
    'warn': Action := TWhitespaceAction.Warn;
    'nowarn': Action := TWhitespaceAction.Ignore;
    'fix', 'strip': Action := TWhitespaceAction.Fix;
    'error': Action := TWhitespaceAction.Fail;
    'error-all': Action := TWhitespaceAction.FailAll;
  else
    Result := False;
  end;
end;

{ Whitespace }

type
  // core.whitespace
  TSpaceRules = record
    TrailingSpace: Boolean;
    SpaceBeforeTab: Boolean;
    IndentWithNonTab: Boolean;
    TabInIndent: Boolean;
    BlankAtEof: Boolean;
    KeepReturn: Boolean;
    TabWidth: Integer;
  end;

function SpaceRulesOf(const Text: string): TSpaceRules;
begin
  Result := Default(TSpaceRules);
  Result.TrailingSpace := True;
  Result.SpaceBeforeTab := True;
  Result.BlankAtEof := True;
  Result.TabWidth := 8;
  for var Part in Text.Split([',', ' ']) do
  begin
    var Name := Part.Trim;
    var Flag := not Name.StartsWith('-');
    Name := Name.TrimLeft(['-']);
    case Name of
      'trailing-space':
      begin
        Result.TrailingSpace := Flag;
        Result.BlankAtEof := Flag;
      end;
      'blank-at-eol': Result.TrailingSpace := Flag;
      'blank-at-eof': Result.BlankAtEof := Flag;
      'space-before-tab': Result.SpaceBeforeTab := Flag;
      'indent-with-non-tab': Result.IndentWithNonTab := Flag;
      'tab-in-indent': Result.TabInIndent := Flag;
      'cr-at-eol': Result.KeepReturn := Flag;
    else
      if Name.StartsWith('tabwidth=') then
        Result.TabWidth := Max(StrToIntDef(Name.Substring(9), 8), 1);
    end;
  end;
end;

function IsBlank(C: Char): Boolean;
begin
  Result := (C = ' ') or (C = #9) or (C = #10) or (C = #11) or (C = #12) or (C = #13);
end;

// The length of a line without the spaces at its end
function TrimmedLength(const Text: string; const Rules: TSpaceRules): Integer;
begin
  Result := Length(Text);
  if Text.EndsWith(#10) then
    Dec(Result);
  var Stop := Result;
  if Rules.KeepReturn and (Stop > 0) and (Text[Stop] = #13) then
    Dec(Stop);
  var Start := Stop;
  while (Stop > 0) and IsBlank(Text[Stop]) do
    Dec(Stop);
  if Stop < Start then
    Result := Stop;
end;

// What is wrong with an added line, or an empty string
function SpaceErrors(const Text: string; const Rules: TSpaceRules): string;
begin
  var Found: TArray<string> := [];
  var Stop := Length(Chomp(Text));
  if Rules.KeepReturn and Chomp(Text).EndsWith(#13) then
    Dec(Stop);
  if Rules.TrailingSpace and (Stop > 0) and IsBlank(Text[Stop]) then
    Found := Found + ['trailing whitespace'];
  var Indent := 0;
  while (Indent < Length(Text)) and ((Text[Indent + 1] = ' ') or (Text[Indent + 1] = #9)) do
    Inc(Indent);
  var Head := Copy(Text, 1, Indent);
  if Rules.SpaceBeforeTab and Head.Contains(' '#9) then
    Found := Found + ['space before tab in indent'];
  if Rules.IndentWithNonTab and (Length(Head) - Head.LastIndexOf(#9) - 1 >= Rules.TabWidth) then
    Found := Found + ['indent with spaces'];
  if Rules.TabInIndent and Head.Contains(#9) then
    Found := Found + ['tab in indent'];
  Result := string.Join(', ', Found);
end;

function FixSpaces(const Text: string; const Rules: TSpaceRules): string;
begin
  Result := Text;
  if Rules.TrailingSpace then
  begin
    var Kept := TrimmedLength(Text, Rules);
    var Ending := '';
    if Rules.KeepReturn and Chomp(Text).EndsWith(#13) and (Kept < Length(Chomp(Text))) then
      Ending := #13;
    if Text.EndsWith(#10) then
      Ending := Ending + #10;
    Result := Copy(Text, 1, Kept) + Ending;
  end;
  var Indent := 0;
  while (Indent < Length(Result)) and ((Result[Indent + 1] = ' ') or (Result[Indent + 1] = #9)) do
    Inc(Indent);
  var Head := Copy(Result, 1, Indent);
  var Fixed := Head;
  if Rules.TabInIndent then
  begin
    Fixed := '';
    for var C in Head do
      if C = #9 then
        Fixed := Fixed + StringOfChar(' ', Rules.TabWidth - Length(Fixed) mod Rules.TabWidth)
      else
        Fixed := Fixed + C;
  end
  else if Rules.SpaceBeforeTab and Head.Contains(' '#9) or
      Rules.IndentWithNonTab and (Length(Head) - Head.LastIndexOf(#9) - 1 >= Rules.TabWidth) then
  begin
    // Spaces before a tab do not count, and a full width of them is a tab
    Fixed := '';
    var Spaces := 0;
    for var C in Head do
      if C = #9 then
      begin
        Fixed := Fixed + #9;
        Spaces := 0;
      end
      else
      begin
        Inc(Spaces);
        if Rules.IndentWithNonTab and (Spaces = Rules.TabWidth) then
        begin
          Fixed := Fixed + #9;
          Spaces := 0;
        end;
      end;
    Fixed := Fixed + StringOfChar(' ', Spaces);
  end;
  Result := Fixed + Result.Substring(Indent);
end;

// Runs of spaces as one space
function JoinSpaces(const Text: string): string;
begin
  Result := '';
  for var C in Text do
    if (C <> ' ') and (C <> #9) then
      Result := Result + C
    else if not Result.EndsWith(' ') then
      Result := Result + ' ';
end;

{ Hunks }

type
  THunkResult = record
    Found: Boolean;
    // From 1
    Line: Integer;
    Offset: Integer;
    IsReduced: Boolean;
    Leading, Trailing: Integer;
    // Nothing comes after it
    IsAtEnd: Boolean;
  end;

  TLineTest = reference to function(const Image, Wanted: string): Boolean;

function SplitLines(const Data: TBytes): TArray<string>;
begin
  var Text := ToLossless(Data, False);
  if Text = '' then
    Exit([]);
  Result := Text.Split([NewLine]);
  for var I := 0 to High(Result) - 1 do
    Result[I] := Result[I] + NewLine;
  if Result[High(Result)] = '' then
    SetLength(Result, Length(Result) - 1);
end;

function MatchesAt(
  const Image, Wanted: TArray<string>;
  const Taken: TArray<Boolean>;
  At: Integer;
  const Same: TLineTest
): Boolean;
begin
  if (At < 0) or (At + Length(Wanted) > Length(Image)) then
    Exit(False);
  for var I := 0 to High(Wanted) do
    if Taken[At + I] or (Image[At + I] <> Wanted[I]) and not Same(Image[At + I], Wanted[I]) then
      Exit(False);
  Result := True;
end;

// The place of the lines that is the nearest to Start, the later one of two; -1 when there is none
function FindLines(
  const Image, Wanted: TArray<string>;
  const Taken: TArray<Boolean>;
  Start: Integer;
  AtBegin, AtEnd: Boolean;
  const Same: TLineTest
): Integer;
begin
  if AtBegin then
  begin
    if (AtEnd and (Length(Wanted) <> Length(Image))) or
        not MatchesAt(Image, Wanted, Taken, 0, Same) then
      Exit(-1);
    Exit(0);
  end;
  var Last := Length(Image) - Length(Wanted);
  if AtEnd then
  begin
    if MatchesAt(Image, Wanted, Taken, Last, Same) then
      Exit(Last);
    Exit(-1);
  end;
  // Too many left out lines at the start lead to a search from the end
  if (Start < 0) or (Start > Last) then
    Start := Max(Last, 0);
  for var Distance := 0 to Max(Start, Last - Start) do
  begin
    if MatchesAt(Image, Wanted, Taken, Start + Distance, Same) then
      Exit(Start + Distance);
    if (Distance > 0) and MatchesAt(Image, Wanted, Taken, Start - Distance, Same) then
      Exit(Start - Distance);
  end;
  Result := -1;
end;

// Changes the lines by one hunk
function ApplyHunk(
  var Image: TArray<string>;
  // Lines that belong to a hunk before
  var Taken: TArray<Boolean>;
  const Hunk: TPatchHunk;
  const Options: TApplyOptions;
  const Rules: TSpaceRules
): THunkResult;
begin
  Result := Default(THunkResult);
  var Lines := Hunk.Lines;
  Result.Leading := Hunk.Leading;
  Result.Trailing := Hunk.Trailing;
  var MinContext := Options.MinContext;
  if MinContext < 0 then
    MinContext := High(Integer);
  // Without lines before or after the change, the file starts or ends there
  var AtBegin := (Hunk.OldStart = 0) or (Hunk.OldStart = 1) and not Options.UnidiffZero;
  var AtEnd := not Options.UnidiffZero and (Hunk.Trailing = 0);
  var Expected := Max(Hunk.NewStart - 1, 0);
  // Except at the end of the file, a last line without a line break is like one that has it
  var Same: TLineTest :=
      function(const X, Y: string): Boolean
      begin
        Result := not AtEnd and (X = Y + NewLine);
      end;
  if (Options.Whitespace = TWhitespaceAction.Fix) and not Options.IgnoreSpaceChange then
    Same :=
        function(const X, Y: string): Boolean
        begin
          Result := (FixSpaces(Chomp(X), Rules) = FixSpaces(Chomp(Y), Rules)) and
              (not AtEnd or (X.EndsWith(NewLine) = Y.EndsWith(NewLine)));
        end
  else if Options.IgnoreSpaceChange then
    Same :=
        function(const X, Y: string): Boolean
        begin
          Result := JoinSpaces(X.TrimRight([#10, #13])) = JoinSpaces(Y.TrimRight([#10, #13]));
        end;
  var At := -1;
  while True do
  begin
    var Wanted := TVec<string>.Create;
    for var Entry in Lines do
      if Entry.Kind <> '+' then
        Wanted.Add(Entry.Text);
    At := FindLines(Image, Wanted.ToArray, Taken, Expected, AtBegin, AtEnd, Same);
    if At >= 0 then
      Break;
    if (Result.Leading <= MinContext) and (Result.Trailing <= MinContext) then
      Exit;
    if AtBegin or AtEnd then
    begin
      AtBegin := False;
      AtEnd := False;
      Continue;
    end;
    // The longer side gets shorter, or both
    Result.IsReduced := True;
    var Before := Result.Leading;
    var After := Result.Trailing;
    if Before >= After then
    begin
      Lines := Copy(Lines, 1, Length(Lines));
      Dec(Expected);
      Dec(Result.Leading);
    end;
    if After > Before - Ord(Before >= After) then
    begin
      SetLength(Lines, Length(Lines) - 1);
      Dec(Result.Trailing);
    end;
  end;
  var Part := TVec<string>.Create;
  var From := At;
  var IsExact := True;
  for var Entry in Lines do
    if Entry.Kind <> '+' then
    begin
      IsExact := IsExact and
          ((Image[From] = Entry.Text) or (Image[From] = Entry.Text + NewLine));
      Inc(From);
    end;
  From := At;
  for var Entry in Lines do
    case Entry.Kind of
      ' ':
      begin
        // A line that is only alike is taken over as it should have been
        if Image[From] = Entry.Text + NewLine then
          Part.Add(Entry.Text)
        else if (Options.Whitespace = TWhitespaceAction.Fix) and not IsExact then
          Part.Add(FixSpaces(Image[From], Rules))
        else
          Part.Add(Image[From]);
        Inc(From);
      end;
      '-': Inc(From);
    else
      if Options.Whitespace = TWhitespaceAction.Fix then
        Part.Add(FixSpaces(Entry.Text, Rules))
      else
        Part.Add(Entry.Text);
    end;
  // Empty lines that would become the end of the file
  if (Options.Whitespace = TWhitespaceAction.Fix) and Rules.BlankAtEof and
      (From = Length(Image)) then
    for var I := High(Lines) downto 0 do
    begin
      if (Lines[I].Kind <> '+') or (Lines[I].Text.Trim <> '') then
        Break;
      Part.Truncate(Part.Count - 1);
    end;
  Result.IsAtEnd := From = Length(Image);
  Image := Copy(Image, 0, At) + Part.ToArray + Copy(Image, From, Length(Image));
  var Marks: TArray<Boolean>;
  SetLength(Marks, Part.Count);
  if not Options.AllowOverlap then
    for var I := 0 to High(Marks) do
      Marks[I] := True;
  Taken := Copy(Taken, 0, At) + Marks + Copy(Taken, From, Length(Taken));
  Result.Found := True;
  Result.Line := At + 1;
  Result.Offset := At - Expected;
  if Options.Reversed then
    Result.Offset := -Result.Offset;
end;

// What core.whitespace and the attribute say. A file that already has CR LF at the ends of its lines
// can get more of them. Repo can be nil
function RulesFor(const Repo: TRepo; const Item: TFilePatch): TSpaceRules;
begin
  var Path := Item.NewName;
  if Path = '' then
    Path := Item.OldName;
  var Setting := '';
  if Repo <> nil then
    Setting := WhitespaceRulesOf(Repo, Path);
  Result := SpaceRulesOf(Setting);
  for var Hunk in Item.Hunks do
    for var Entry in Hunk.Lines do
      if (Entry.Kind <> '+') and Entry.Text.EndsWith(#13#10) then
      begin
        Result.KeepReturn := True;
        Exit;
      end;
end;

{ TSpaceReport }

const
  MaxShown = 5;

type
  // The bad spaces in added lines
  TSpaceReport = class(TRefObject)
  private
    FOptions: TApplyOptions;
    FRepo: TRepo;
    FCount, FFixed: Integer;
    procedure Show(Number: Integer; const Problem, Text: string);
    function Lines(Count: Integer): string;
    procedure ShowSquelched;
  public
    constructor Create(const Repo: TRepo; const Options: TApplyOptions);
    // The lines on their own
    procedure CheckLines(const Patches: TArray<TFilePatch>);
    // Empty lines a hunk adds, which has become the end of the file
    procedure CheckEnd(const Item: TFilePatch; const Hunk: TPatchHunk);
    // Raises when there were any and they are errors
    procedure CheckErrors;
    procedure ShowWarning;
  end;

constructor TSpaceReport.Create(const Repo: TRepo; const Options: TApplyOptions);
begin
  inherited Create;
  FOptions := Options;
  FRepo := Repo;
end;

procedure TSpaceReport.Show(Number: Integer; const Problem, Text: string);
begin
  Inc(FCount);
  if ((FCount <= MaxShown) or (FOptions.Whitespace = TWhitespaceAction.FailAll)) and
      not FOptions.Quiet then
    Note(
      FOptions.Source + ':' + Number.ToString + ': ' + Problem + '.'#10 +
          TextOf(FromLossless(Chomp(Text), False))
    );
end;

procedure TSpaceReport.CheckLines(const Patches: TArray<TFilePatch>);
begin
  if FOptions.Whitespace = TWhitespaceAction.Ignore then
    Exit;
  for var Item in Patches do
  begin
    var Rules := RulesFor(FRepo, Item);
    for var Hunk in Item.Hunks do
      for var Entry in Hunk.Lines do
      begin
        // Unchanged lines are looked at too when they could be fixed
        if (Entry.Kind = '-') or
            (Entry.Kind = ' ') and
            (FOptions.Reversed or (FOptions.Whitespace <> TWhitespaceAction.Fix)) then
          Continue;
        var Problem := SpaceErrors(Entry.Text, Rules);
        if Problem = '' then
          Continue;
        Show(Entry.Number, Problem, Entry.Text);
        if Entry.Kind = '+' then
          Inc(FFixed);
      end;
  end;
end;

procedure TSpaceReport.CheckEnd(const Item: TFilePatch; const Hunk: TPatchHunk);
begin
  if (FOptions.Whitespace = TWhitespaceAction.Ignore) or
      not RulesFor(FRepo, Item).BlankAtEof then
    Exit;
  // The first of them is the one that is told about
  var First := -1;
  for var I := High(Hunk.Lines) downto 0 do
  begin
    if (Hunk.Lines[I].Kind <> '+') or (Hunk.Lines[I].Text.Trim <> '') then
      Break;
    First := I;
  end;
  if First >= 0 then
    Show(Hunk.Lines[First].Number, 'new blank line at EOF', '+');
end;

function TSpaceReport.Lines(Count: Integer): string;
begin
  if Count = 1 then
    Result := '1 line'
  else
    Result := Count.ToString + ' lines';
end;

procedure TSpaceReport.ShowSquelched;
begin
  if (FCount <= MaxShown) or (FOptions.Whitespace = TWhitespaceAction.FailAll) then
    Exit;
  var Plural: string := 's';
  if FCount - MaxShown = 1 then
    Plural := '';
  Note(Format('warning: squelched %d whitespace error%s', [FCount - MaxShown, Plural]));
end;

procedure TSpaceReport.CheckErrors;
begin
  if (FCount = 0) or (FOptions.Whitespace < TWhitespaceAction.Fail) then
    Exit;
  ShowSquelched;
  var Adds := ' add';
  if FCount = 1 then
    Adds := ' adds';
  raise EPit.CreateError(Lines(FCount) + Adds + ' whitespace errors.', 128);
end;

procedure TSpaceReport.ShowWarning;
begin
  if (FCount = 0) or FOptions.Quiet then
    Exit;
  ShowSquelched;
  if (FOptions.Whitespace = TWhitespaceAction.Fix) and (FFixed > 0) then
    Note('warning: ' + Lines(FFixed) + ' applied after fixing whitespace errors.')
  else if FCount = 1 then
    Note('warning: 1 line adds whitespace errors.')
  else
    Note('warning: ' + Lines(FCount) + ' add whitespace errors.');
end;

{ TApplier }

type
  // What a file is after the patches so far
  TPending = record
    Exists: Boolean;
    Mode: Integer;
    Data: TBytes;
  end;

  TOutcome = class(TRefObject)
  public
    Patch: TFilePatch;
    Mode: Integer;
    Data: TBytes;
    // For the file of rejected hunks
    Rejected: TArray<Integer>;
    // Of a three-way merge: the entries of the stages when there is a conflict
    Stages: TArray<TIndexEntry>;
  end;

  TApplier = class(TRefObject)
  private
    FRepo: TRepo;
    FDirectory: string;
    FOptions: TApplyOptions;
    FIndex: TIndex;
    FTree: TWorkTree;
    FPending: TDictionary<string, TPending>;
    // Paths that some patch takes away
    FLeaving: THashSet<string>;
    // Paths with the new file of another patch, whose own old contents are still to be taken away:
    // two files that change places
    FReplaced: THashSet<string>;
    procedure Fail(const Text: string);
    procedure Say(const Text: string);
    function FullPath(const Path: string): string;
    function UsesIndex: Boolean;
    function ReadOld(const Path: string; out Found: TPending): Boolean;
    function CheckNew(const Path: string): Boolean;
    function BehindLink(const Path: string): Boolean;
    function PatchBinary(const Item: TFilePatch; const Old: TBytes; out New: TBytes): Boolean;
    function PatchLines(const Outcome: TOutcome; const Old: TBytes): Boolean;
    function PatchData(const Outcome: TOutcome; const Old: TBytes): Boolean;
    function TryThreeWay(
      const Outcome: TOutcome;
      const Old: TPending;
      IsThere: Boolean;
      out Done: Boolean
    ): Boolean;
    function CheckOne(const Item: TFilePatch; out Outcome: TOutcome): Boolean;
    procedure WriteOne(const Outcome: TOutcome);
    procedure RemoveOne(const Outcome: TOutcome);
    procedure WriteRejects(const Outcome: TOutcome);
  public
    HasRejects: Boolean;
    Report: TSpaceReport;
    constructor Create(
      const Repo: TRepo;
      const Directory: string;
      const Options: TApplyOptions
    );
    destructor Destroy; override;
    function Run(const Patches: TArray<TFilePatch>): Integer;
  end;

constructor TApplier.Create(
  const Repo: TRepo;
  const Directory: string;
  const Options: TApplyOptions
);
begin
  inherited Create;
  FRepo := Repo;
  FDirectory := Directory;
  FOptions := Options;
  FPending := TDictionary<string, TPending>.Create;
  FLeaving := THashSet<string>.Create;
  FReplaced := THashSet<string>.Create;
  if Repo <> nil then
  begin
    if Options.IndexPath <> '' then
      FIndex := TIndex.Create(Options.IndexPath, '', True)
    else if UsesIndex then
      FIndex := TIndex.Create(Repo.IndexPath, Repo.WorkTree, not Options.CheckOnly);
    if Repo.WorkTree <> '' then
      FTree := TWorkTree.Create(Repo);
  end;
  Report := TSpaceReport.Create(Repo, Options);
end;

destructor TApplier.Destroy;
begin
  FPending.Free;
  FLeaving.Free;
  FReplaced.Free;
  inherited Destroy;
end;

function TApplier.UsesIndex: Boolean;
begin
  Result := FOptions.WithIndex or FOptions.Cached;
end;

procedure TApplier.Fail(const Text: string);
begin
  if not FOptions.Quiet then
    Note('error: ' + Text);
end;

procedure TApplier.Say(const Text: string);
begin
  if FOptions.Verbose and not FOptions.Quiet then
    Note(Text);
end;

function TApplier.FullPath(const Path: string): string;
begin
  Result := JoinPath(FDirectory, Path);
end;

function ModeOfState(const State: TFileState): Integer;
begin
  Result := ModeFile;
  if State.Kind = TFileKind.fkSymLink then
    Result := ModeLink
  else if State.Executable then
    Result := ModeExecutable;
end;

// The contents a patch is applied to
function TApplier.ReadOld(const Path: string; out Found: TPending): Boolean;
begin
  if not FReplaced.Contains(Path) and FPending.TryGetValue(Path, Found) then
  begin
    if Found.Exists then
      Exit(True);
    Fail('path ' + Path + ' has been renamed/deleted');
    Exit(False);
  end;
  Found := Default(TPending);
  Found.Exists := True;
  if UsesIndex then
  begin
    var Entry: TIndexEntry;
    if not FIndex.TryGet(Path, Entry) then
    begin
      Fail(Path + ': does not exist in index');
      Exit(False);
    end;
    Found.Mode := Entry.Mode;
    if Entry.Mode = ModeSubmodule then
    begin
      Found.Data := BytesOf('Subproject commit ' + Entry.Id.ToHex + NewLine);
      Exit(True);
    end;
    Found.Data := FRepo.Objects.ReadBlob(Entry.Id);
    if FOptions.Cached then
      Exit(True);
    var State := StateOf(FullPath(Path));
    if not State.Exists then
    begin
      // It can be made again from the index
      if not FOptions.CheckOnly then
        FTree.WriteEntry(Path, Entry.Mode, Entry.Id);
      Exit(True);
    end;
    if (State.Kind = TFileKind.fkDirectory) or
        (FTree.ModeOf(State, Entry.Mode) <> Entry.Mode) or
        not Entry.HasState(State) and
        not SameBytes(FTree.ReadContents(Path, State), Found.Data) then
    begin
      Fail(Path + ': does not match index');
      Exit(False);
    end;
    Exit(True);
  end;
  var State := StateOf(FullPath(Path));
  if not State.Exists then
  begin
    Fail(Path + ': No such file or directory');
    Exit(False);
  end;
  if State.Kind = TFileKind.fkDirectory then
  begin
    Found.Mode := ModeSubmodule;
    Exit(True);
  end;
  if FTree <> nil then
  begin
    Found.Mode := FTree.ModeOf(State);
    Found.Data := FTree.ReadContents(Path, State);
    Exit(True);
  end;
  Found.Mode := ModeOfState(State);
  if Found.Mode = ModeLink then
    Found.Data := BytesOf(ReadLink(FullPath(Path)))
  else
    Found.Data := ReadFile(FullPath(Path));
  Result := True;
end;

// Whether a file can be made at the path
function TApplier.CheckNew(const Path: string): Boolean;
begin
  Result := True;
  var Found: TPending;
  if FPending.TryGetValue(Path, Found) then
  begin
    if Found.Exists then
    begin
      Fail(Path + ': already exists in working directory');
      Result := False;
    end;
    Exit;
  end;
  if FLeaving.Contains(Path) then
    Exit;
  if UsesIndex and FIndex.Contains(Path) then
  begin
    Fail(Path + ': already exists in index');
    Exit(False);
  end;
  if FOptions.Cached then
    Exit;
  var State := StateOf(FullPath(Path));
  // An empty directory can give way
  if State.Exists and (State.Kind <> TFileKind.fkDirectory) then
  begin
    Fail(Path + ': already exists in working directory');
    Result := False;
  end;
end;

function TApplier.BehindLink(const Path: string): Boolean;
begin
  Result := False;
  var Parent := ParentOf(Path);
  while Parent <> '' do
  begin
    var Found: TPending;
    if FPending.TryGetValue(Parent, Found) then
    begin
      if Found.Exists and (Found.Mode = ModeLink) then
        Exit(True);
    end
    else if not FLeaving.Contains(Parent) then
    begin
      var Entry: TIndexEntry;
      if UsesIndex then
      begin
        if FIndex.TryGet(Parent, Entry) and (Entry.Mode = ModeLink) then
          Exit(True);
      end;
      if not FOptions.Cached and
          (StateOf(FullPath(Parent)).Exists) and
          (StateOf(FullPath(Parent)).Kind = TFileKind.fkSymLink) then
        Exit(True);
    end;
    Parent := ParentOf(Parent);
  end;
end;

function TApplier.PatchBinary(
  const Item: TFilePatch;
  const Old: TBytes;
  out New: TBytes
): Boolean;
begin
  New := [];
  var OldId: TOid;
  var NewId: TOid;
  if not TOid.TryParse(Item.OldId, OldId) or not TOid.TryParse(Item.NewId, NewId) then
  begin
    Fail('cannot apply binary patch to ''' + Item.Name + ''' without full index line');
    Exit(False);
  end;
  if Item.OldName <> '' then
  begin
    var Actual := HashObject(TObjectKind.Blob, Old);
    if Actual <> OldId then
    begin
      Fail(
        'the patch applies to ''' + Item.Name + ''' (' + Actual.ToHex +
            '), which does not match the current contents.'
      );
      Exit(False);
    end;
  end
  else if Length(Old) > 0 then
  begin
    Fail('the patch applies to an empty ''' + Item.Name + ''' but it is not empty');
    Exit(False);
  end;
  if NewId.IsZero then
    Exit(True);
  var Raw: TRawObject;
  if (FRepo <> nil) and FRepo.Objects.TryRead(NewId, Raw) then
  begin
    New := Raw.Data;
    Exit(True);
  end;
  case Item.Forward.Kind of
    TBinaryKind.Literal: New := Item.Forward.Data;
    TBinaryKind.Delta: New := ApplyDelta(Old, Item.Forward.Data);
  else
    if Item.Backward.Kind <> TBinaryKind.None then
      Fail('cannot reverse-apply a binary patch without the reverse hunk to ''' + Item.Name + '''')
    else
      Fail('missing binary patch data for ''' + Item.Name + '''');
    Exit(False);
  end;
  if HashObject(TObjectKind.Blob, New) <> NewId then
  begin
    Fail(
      'binary patch to ''' + Item.Name + ''' creates incorrect result (expecting ' + NewId.ToHex +
          ', got ' + HashObject(TObjectKind.Blob, New).ToHex + ')'
    );
    Exit(False);
  end;
  Result := True;
end;

function TApplier.PatchLines(const Outcome: TOutcome; const Old: TBytes): Boolean;
begin
  Result := True;
  var Item := Outcome.Patch;
  var Image := SplitLines(Old);
  var Taken: TArray<Boolean>;
  SetLength(Taken, Length(Image));
  var Name := Item.OldName;
  if Name = '' then
    Name := Item.NewName;
  for var I := 0 to High(Item.Hunks) do
  begin
    var Hunk := Item.Hunks[I];
    var Applied := ApplyHunk(Image, Taken, Hunk, FOptions, RulesFor(FRepo, Item));
    if Applied.Found then
    begin
      if Applied.IsAtEnd then
        Report.CheckEnd(Item, Hunk);
      if Applied.Offset <> 0 then
      begin
        var Plural: string := 's';
        if Applied.Offset = 1 then
          Plural := '';
        Say(
          Format(
            'Hunk #%d succeeded at %d (offset %d line%s).',
            [I + 1, Applied.Line, Applied.Offset, Plural]
          )
        );
      end;
      if Applied.IsReduced and not FOptions.Quiet then
        Note(
          Format(
            'Context reduced to (%d/%d) to apply fragment at %d',
            [Applied.Leading, Applied.Trailing, Applied.Line]
          )
        );
      Continue;
    end;
    if FOptions.Verbose or FOptions.KeepRejects then
    begin
      var Text := '';
      for var Entry in Hunk.Lines do
        if Entry.Kind <> '+' then
          Text := Text + Entry.Text;
      Fail('while searching for:'#10 + TextOf(FromLossless(Text, False)));
    end;
    Fail('patch failed: ' + Name + ':' + Hunk.OldStart.ToString);
    if not FOptions.KeepRejects then
      Exit(False);
    Outcome.Rejected := Outcome.Rejected + [I];
  end;
  Outcome.Data := FromLossless(string.Join('', Image), False);
end;

function TApplier.PatchData(const Outcome: TOutcome; const Old: TBytes): Boolean;
begin
  Outcome.Data := Old;
  Outcome.Rejected := [];
  if Outcome.Patch.IsBinary then
    Result := PatchBinary(Outcome.Patch, Old, Outcome.Data)
  else
    Result := PatchLines(Outcome, Old);
end;

function TryPatchContents(
  const Item: TFilePatch;
  const Old: TBytes;
  out New: TBytes
): Boolean;
begin
  var Options := TApplyOptions.Default;
  Options.Quiet := True;
  Options.Whitespace := TWhitespaceAction.Ignore;
  var Outcome := TOutcome.Create;
  Outcome.Patch := Item;
  Result := TApplier.Create(nil, '', Options).PatchData(Outcome, Old);
  New := Outcome.Data;
end;

// Merges the change of the patch with the contents that are there. Done is not set when that is
// not possible, for the caller to apply the patch as it is.
function TApplier.TryThreeWay(
  const Outcome: TOutcome;
  const Old: TPending;
  IsThere: Boolean;
  out Done: Boolean
): Boolean;
begin
  Done := False;
  Result := True;
  var Item := Outcome.Patch;
  if Item.IsDeleted or (Old.Mode = ModeSubmodule) or (Item.NewMode = ModeSubmodule) or
      Item.IsNew and not IsThere then
    Exit;
  var Base: TBytes := [];
  var BaseId := TOid.Zero;
  if Item.IsNew then
    BaseId := HashObject(TObjectKind.Blob, [])
  else
  begin
    var Raw: TRawObject;
    var Ids: TArray<TOid> := [];
    if IsHex(Item.OldId) then
      Ids := FRepo.Objects.FindByPrefix(Item.OldId);
    if (Length(Ids) <> 1) or not FRepo.Objects.TryRead(Ids[0], Raw) or
        (Raw.Kind <> TObjectKind.Blob) then
    begin
      Fail('repository lacks the necessary blob to perform 3-way merge.');
      Exit;
    end;
    Base := Raw.Data;
    BaseId := Ids[0];
  end;
  if Item.IsNew and not FOptions.Quiet then
    Note('Performing three-way merge...');
  var Patched := TOutcome.Create;
  Patched.Patch := Item;
  if not PatchData(Patched, Base) then
    Exit;
  Done := True;
  var Ours := Old.Data;
  var OursId := FRepo.Objects.Write(TObjectKind.Blob, Ours);
  var TheirsId := FRepo.Objects.Write(TObjectKind.Blob, Patched.Data);
  var IsClean := True;
  if (OursId = TheirsId) or (TheirsId = BaseId) and not Item.IsNew then
    Outcome.Data := Ours
  else if (OursId = BaseId) and not Item.IsNew then
    Outcome.Data := Patched.Data
  else if IsBinary(Ours) or IsBinary(Base) or IsBinary(Patched.Data) then
  begin
    Note(
      'warning: Cannot merge binary files: ' + Item.Name + ' (' + FOptions.OursLabel + ' vs. ' +
          FOptions.TheirsLabel + ')'
    );
    Outcome.Data := Ours;
    IsClean := False;
  end
  else
  begin
    var Settings := Default(TMergeOptions);
    Settings.Labels.Ours := FOptions.OursLabel;
    Settings.Labels.Theirs := FOptions.TheirsLabel;
    Settings.Labels.Base := 'base';
    if FRepo.Config.Get('merge.conflictstyle') = 'diff3' then
      Settings.Style := TConflictStyle.Diff3;
    var Merged := MergeTexts(Base, Ours, Patched.Data, Settings);
    Outcome.Data := Merged.Contents;
    IsClean := Merged.Conflicts = 0;
  end;
  if IsClean then
  begin
    if not FOptions.Quiet then
      Note('Applied patch to ''' + Item.Name + ''' cleanly.');
    Exit;
  end;
  if not FOptions.Quiet then
    Note('Applied patch to ''' + Item.Name + ''' with conflicts.');
  var Mode := Outcome.Mode;
  Outcome.Stages := [];
  if not Item.IsNew then
    Outcome.Stages := [MakeEntry(Item.Name, Mode, BaseId, 1)];
  Outcome.Stages := Outcome.Stages +
      [MakeEntry(Item.Name, Mode, OursId, 2), MakeEntry(Item.Name, Mode, TheirsId, 3)];
end;

function TApplier.CheckOne(const Item: TFilePatch; out Outcome: TOutcome): Boolean;
begin
  Outcome := TOutcome.Create;
  Outcome.Patch := Item;
  var Old := Default(TPending);
  var IsThere := False;
  if Item.OldName <> '' then
  begin
    if not ReadOld(Item.OldName, Old) then
      Exit(False);
    IsThere := True;
    if (Item.OldMode <> 0) and (Old.Mode <> Item.OldMode) then
    begin
      if (Item.OldMode and $F000) <> (Old.Mode and $F000) then
      begin
        Fail(Item.OldName + ': wrong type');
        Exit(False);
      end;
      if not FOptions.Quiet then
        Note(
          'warning: ' + Item.OldName + ' has type ' + IntToOctal(Old.Mode) + ', expected ' +
              IntToOctal(Item.OldMode)
        );
    end;
  end;
  if (Item.NewName <> '') and (Item.IsNew or Item.IsRename or Item.IsCopy) and
      (Item.NewName <> Item.OldName) then
  begin
    var InIndex := UsesIndex and FOptions.ThreeWay and Item.IsNew and
        FIndex.Contains(Item.NewName) and not FPending.ContainsKey(Item.NewName) and
        not FLeaving.Contains(Item.NewName);
    if InIndex then
    begin
      if not ReadOld(Item.NewName, Old) then
        Exit(False);
      IsThere := True;
    end
    else if not CheckNew(Item.NewName) then
      Exit(False);
  end;
  Outcome.Mode := Item.NewMode;
  if (Outcome.Mode = 0) or (Item.OldMode = Item.NewMode) and (Old.Mode <> 0) then
    Outcome.Mode := Old.Mode;
  if Outcome.Mode = 0 then
    Outcome.Mode := ModeFile;
  for var Path in [Item.OldName, Item.NewName] do
    if (Path <> '') and BehindLink(Path) then
    begin
      Fail('affected file ''' + Path + ''' is beyond a symbolic link');
      Exit(False);
    end;

  var Done := False;
  if FOptions.ThreeWay then
  begin
    TryThreeWay(Outcome, Old, IsThere, Done);
    if not Done then
    begin
      if not Item.IsDeleted and not (Item.IsNew and not IsThere) and not FOptions.Quiet then
        Note('Falling back to direct application...');
      if Item.IsNew and IsThere then
      begin
        Fail(Item.NewName + ': already exists in index');
        Exit(False);
      end;
    end;
  end;
  if not Done and not PatchData(Outcome, Old.Data) then
  begin
    Fail(Item.Name + ': patch does not apply');
    Exit(False);
  end;
  if Item.IsDeleted and (Length(Outcome.Data) > 0) then
  begin
    Fail('removal patch leaves file contents');
    Fail(Item.Name + ': patch does not apply');
    Exit(False);
  end;

  if (Item.OldName <> '') and (Item.IsDeleted or Item.IsRename) and
      not FReplaced.Remove(Item.OldName) then
    FPending.AddOrSetValue(Item.OldName, Default(TPending));
  if Item.NewName <> '' then
  begin
    var New := Default(TPending);
    New.Exists := True;
    New.Mode := Outcome.Mode;
    New.Data := Outcome.Data;
    if (Item.NewName <> Item.OldName) and FLeaving.Contains(Item.NewName) and
        not FPending.ContainsKey(Item.NewName) then
      FReplaced.Add(Item.NewName);
    FPending.AddOrSetValue(Item.NewName, New);
  end;
  Result := True;
end;

procedure TApplier.RemoveOne(const Outcome: TOutcome);
begin
  var Item := Outcome.Patch;
  if not Item.IsDeleted and not Item.IsRename then
    Exit;
  if UsesIndex then
    FIndex.Remove(Item.OldName);
  if FOptions.Cached then
    Exit;
  if (FTree <> nil) and not FOptions.UnsafePaths then
    FTree.Remove(Item.OldName)
  else
  begin
    RemoveFile(FullPath(Item.OldName));
    RemoveEmptyDirectories(ParentOf(FullPath(Item.OldName)), FDirectory);
  end;
end;

procedure TApplier.WriteOne(const Outcome: TOutcome);
begin
  var Item := Outcome.Patch;
  if Item.NewName = '' then
    Exit;
  var Entry := MakeEntry(Item.NewName, Outcome.Mode, TOid.Zero);
  if Outcome.Mode = ModeSubmodule then
  begin
    var Text := TextOf(Outcome.Data).Trim;
    if not Text.StartsWith('Subproject commit ') or
        not TOid.TryParse(Text.Substring(18), Entry.Id) then
      raise EPit.CreateFmt('corrupt patch for submodule %s', [Item.NewName]);
    if not FOptions.Cached then
      MakeDirectories(FullPath(Item.NewName));
  end
  else
  begin
    if UsesIndex then
      Entry.Id := FRepo.Objects.Write(TObjectKind.Blob, Outcome.Data);
    if not FOptions.Cached and IsDirectory(FullPath(Item.NewName)) then
      try
        RemoveEmptyTree(FullPath(Item.NewName));
      except
        on Exception do
          raise EPit.CreateError(
            'unable to write file ''' + Item.NewName + ''' mode ' + IntToOctal(Outcome.Mode) +
                ': Directory not empty',
            128
          );
      end;
    if not FOptions.Cached then
      if (FTree <> nil) and not FOptions.UnsafePaths then
        Entry.SetState(FTree.WriteStored(Item.NewName, Outcome.Mode, Outcome.Data))
      else
      begin
        var Path := FullPath(Item.NewName);
        RemoveFile(Path);
        MakeDirectories(ParentOf(Path));
        if (Outcome.Mode = ModeLink) and not IsWindows then
          MakeLink(TextOf(Outcome.Data), Path)
        else
        begin
          WriteNewFile(Path, Outcome.Data);
          if (Outcome.Mode = ModeExecutable) and not IsWindows then
            SetExecutable(Path);
        end;
      end;
  end;
  if not UsesIndex then
    Exit;
  FIndex.MakeRoom([Item.NewName]);
  if Length(Outcome.Stages) = 0 then
  begin
    FIndex.Put(Entry);
    Exit;
  end;
  FIndex.Remove(Item.NewName);
  for var Stage in Outcome.Stages do
    FIndex.Put(Stage);
end;

// How messages call a file with its old name
function TitleOf(const Item: TFilePatch): string;
begin
  Result := QuotePath(Item.Name);
  if (Item.OldName <> '') and (Item.NewName <> '') and (Item.OldName <> Item.NewName) then
    Result := QuotePath(Item.OldName) + ' => ' + QuotePath(Item.NewName);
end;

procedure TApplier.WriteRejects(const Outcome: TOutcome);
begin
  var Item := Outcome.Patch;
  if Length(Outcome.Rejected) = 0 then
  begin
    Say('Applied patch ' + TitleOf(Item) + ' cleanly.');
    Exit;
  end;
  HasRejects := True;
  if FOptions.Cached and (Item.NewName = '') then
    Exit;
  var Plural := '';
  if Length(Outcome.Rejected) > 1 then
    Plural := 's';
  Note(
    Format(
      'Applying patch %s with %d reject%s...',
      [TitleOf(Item), Length(Outcome.Rejected), Plural]
    )
  );
  var Target := TByteBuilder.Create;
  Target.AddLine('diff a/' + Item.Name + ' b/' + Item.Name + #9'(rejected hunks)');
  for var I := 0 to High(Item.Hunks) do
    if TArray.Contains<Integer>(Outcome.Rejected, I) then
    begin
      Note(Format('Rejected hunk #%d.', [I + 1]));
      Target.Add(FromLossless(Item.Hunks[I].Source, False));
      if not Item.Hunks[I].Source.EndsWith(NewLine) then
        Target.AddText(NewLine);
    end
    else
      Note(Format('Hunk #%d applied cleanly.', [I + 1]));
  WriteFile(FullPath(Item.Name + '.rej'), Target.ToBytes);
end;

function TApplier.Run(const Patches: TArray<TFilePatch>): Integer;
begin
  for var Item in Patches do
    if Item.IsDeleted or Item.IsRename then
      FLeaving.Add(Item.OldName);
  var Outcomes := TVec<TOutcome>.Create;
  var Failed := False;
  for var Item in Patches do
  begin
    Say('Checking patch ' + TitleOf(Item) + '...');
    var Outcome: TOutcome;
    if CheckOne(Item, Outcome) then
      Outcomes.Add(Outcome)
    else
    begin
      Failed := True;
      // The hunks of other files can still be applied
      if FOptions.KeepRejects then
        HasRejects := True;
    end;
  end;
  if Failed and not FOptions.KeepRejects then
    Exit(1);
  if FOptions.CheckOnly then
    Exit(Ord(Failed));
  Report.CheckErrors;
  for var Outcome in Outcomes.ToArray do
    RemoveOne(Outcome);
  for var Outcome in Outcomes.ToArray do
    WriteOne(Outcome);
  for var Outcome in Outcomes.ToArray do
    WriteRejects(Outcome);
  Result := Ord(HasRejects);
  if UsesIndex then
  begin
    FIndex.Save;
    for var Outcome in Outcomes.ToArray do
      if Length(Outcome.Stages) > 0 then
      begin
        if not FOptions.Quiet then
          Note('U ' + QuotePath(Outcome.Patch.NewName));
        Result := 1;
      end;
  end;
end;

function ApplyPatches(
  const Repo: TRepo;
  const Directory: string;
  const Patches: TArray<TFilePatch>;
  const Options: TApplyOptions
): Integer;
begin
  var Applier := TApplier.Create(Repo, Directory, Options);
  Applier.Report.CheckLines(Patches);
  if not Options.CheckOnly then
    Applier.Report.CheckErrors;
  if not Options.UnsafePaths then
    for var Item in Patches do
      for var Path in [Item.OldName, Item.NewName] do
        if (Path <> '') and not IsSafePath(Path) then
          raise EPit.CreateError('invalid path ''' + Path + '''', 128);
  Result := Applier.Run(Patches);
  if Result = 0 then
  begin
    Applier.Report.CheckErrors;
    Applier.Report.ShowWarning;
  end;
end;

function ApplyPatchText(
  const Repo: TRepo;
  const Data: TBytes;
  const Options: TApplyOptions
): Integer;
begin
  var Patches := ParsePatch(Data, TPatchSettings.Default);
  if Options.Reversed then
    for var I := 0 to High(Patches) do
      Patches[I].Turn;
  Result := ApplyPatches(Repo, Repo.WorkTree, Patches, Options);
end;

{ The command }

procedure ShowPatchStat(const Patches: TArray<TFilePatch>);
const
  Width = 80;
begin
  var NameWidth := 0;
  var Highest := 0;
  for var Item in Patches do
  begin
    NameWidth := Max(NameWidth, Length(QuotePath(Item.Name)));
    Highest := Max(Highest, Item.Added + Item.Deleted);
  end;
  NameWidth := Min(NameWidth, 50);
  var GraphWidth := Min(Highest, Width - 10 - NameWidth);
  var Added := 0;
  var Deleted := 0;
  for var Item in Patches do
  begin
    Inc(Added, Item.Added);
    Inc(Deleted, Item.Deleted);
    var Name := QuotePath(Item.Name);
    if Length(Name) > NameWidth then
    begin
      Name := Copy(Name, Length(Name) - (NameWidth - 3) + 1, NameWidth - 3);
      var Slash := Name.IndexOf('/');
      if Slash >= 0 then
        Name := Name.Substring(Slash);
      Name := '...' + Name;
    end;
    var Line := ' ' + Name.PadRight(NameWidth) + ' | ';
    if Item.IsBinary then
    begin
      EmitLine(Line + ' Bin');
      Continue;
    end;
    var Total := Item.Added + Item.Deleted;
    var Plus := Item.Added;
    var Minus := Item.Deleted;
    if Highest > GraphWidth then
    begin
      Total := (Total * GraphWidth + Highest div 2) div Highest;
      Plus := (Plus * GraphWidth + Highest div 2) div Highest;
      Minus := Total - Plus;
    end;
    EmitLine(
      Line + (Item.Added + Item.Deleted).ToString.PadLeft(4) + ' ' + StringOfChar('+', Plus) +
          StringOfChar('-', Minus)
    );
  end;
  EmitTotals(Length(Patches), Added, Deleted);
end;

procedure ShowPatchSummary(const Patches: TArray<TFilePatch>);
begin
  for var Item in Patches do
  begin
    var ModeChange := '';
    if (Item.OldMode <> 0) and (Item.NewMode <> 0) and (Item.OldMode <> Item.NewMode) then
      ModeChange := ' mode change ' + IntToOctal(Item.OldMode) + ' => ' + IntToOctal(Item.NewMode);
    if Item.IsNew then
      EmitLine(' create mode ' + IntToOctal(Item.NewMode) + ' ' + Item.NewName)
    else if Item.IsDeleted then
      EmitLine(' delete mode ' + IntToOctal(Item.OldMode) + ' ' + Item.OldName)
    else if Item.IsRename or Item.IsCopy then
    begin
      var Word := ' rename ';
      if Item.IsCopy then
        Word := ' copy ';
      EmitLine(
        Word + RenameText(Item.OldName, Item.NewName) + ' (' + Item.Score.ToString + '%)'
      );
      if ModeChange <> '' then
        EmitLine(ModeChange);
    end
    else
    begin
      if Item.IsRewrite then
      begin
        EmitLine(' rewrite ' + Item.NewName + ' (' + Item.Score.ToString + '%)');
        if ModeChange <> '' then
          EmitLine(ModeChange);
      end
      else if ModeChange <> '' then
        EmitLine(ModeChange + ' ' + Item.NewName);
    end;
  end;
end;

function IsWanted(const Rules: TArray<TPathRule>; const Path: string): Boolean;
begin
  var HasInclude := False;
  for var Rule in Rules do
  begin
    if WildMatch(Rule.Pattern, Path, False) then
      Exit(not Rule.Excluded);
    HasInclude := HasInclude or not Rule.Excluded;
  end;
  Result := not HasInclude;
end;

function SelectPatches(
  const Patches: TArray<TFilePatch>;
  const Rules: TArray<TPathRule>
): TArray<TFilePatch>;
begin
  Result := [];
  for var Item in Patches do
    if IsWanted(Rules, Item.Name) then
      Result := Result + [Item];
end;

function RunApply(const Context: TContext): Integer;
begin
  // The order of these two matters, which the parser does not keep
  var Rules: TArray<TPathRule> := [];
  var Rest: TArray<string> := [];
  var At := 0;
  while At < Length(Context.Arguments) do
  begin
    var Text := Context.Arguments[At];
    Inc(At);
    if Text = '--' then
    begin
      Rest := Rest + Copy(Context.Arguments, At - 1, Length(Context.Arguments));
      Break;
    end;
    var IsRule := False;
    for var Name in ['--include', '--exclude'] do
    begin
      if (Text <> Name) and not Text.StartsWith(Name + '=') then
        Continue;
      IsRule := True;
      var Rule := Default(TPathRule);
      Rule.Excluded := Name = '--exclude';
      Rule.Pattern := Text.Substring(Length(Name) + 1);
      if Text = Name then
      begin
        if At >= Length(Context.Arguments) then
          raise EPit.CreateError('option `' + Name.Substring(2) + ''' requires a value', 129);
        Rule.Pattern := Context.Arguments[At];
        Inc(At);
      end;
      Rules := Rules + [Rule];
    end;
    if not IsRule then
      Rest := Rest + [Text];
  end;
  var Args := TArgs.Create(
    Rest,
    'index cached 3way|3 R|reverse p= directory= check stat numstat summary reject recount ' +
        'whitespace= C= unidiff-zero allow-empty z apply v|verbose q|quiet unsafe-paths ' +
        'ignore-space-change|ignore-whitespace allow-overlap no-add inaccurate-eof N|intent-to-add'
  );
  for var Name in ['no-add', 'inaccurate-eof', 'intent-to-add'] do
    if Args.Has(Name) then
      raise EPit.CreateError('unknown option `' + Name + '''', 129);
  var Options := TApplyOptions.Default;
  Options.Rules := Rules;
  Options.Cached := Args.Has('cached');
  Options.ThreeWay := Args.Has('3');
  Options.WithIndex := (Args.Has('index') or Options.ThreeWay) and not Options.Cached;
  Options.CheckOnly := Args.Has('check');
  Options.KeepRejects := Args.Has('reject');
  Options.Verbose := Args.Has('verbose') or Options.KeepRejects;
  Options.Quiet := Args.Has('quiet');
  Options.AllowOverlap := Args.Has('allow-overlap');
  Options.UnidiffZero := Args.Has('unidiff-zero');
  Options.IgnoreSpaceChange := Args.Has('ignore-whitespace');
  Options.Reversed := Args.Has('reverse');
  Options.UnsafePaths := Args.Has('unsafe-paths');
  if Args.Has('C') then
    Options.MinContext := Args.GetInt('C', 0);
  if Options.ThreeWay and Options.KeepRejects then
    raise EPit.CreateError('options ''--reject'' and ''--3way'' cannot be used together', 128);

  var Repo: TRepo := nil;
  try
    Repo := Context.Repo;
  except
    on EPit do
      Repo := nil;
  end;
  if Repo = nil then
    for var Name in ['index', 'cached', '3'] do
      if Args.Has(Name) then
      begin
        raise EPit.CreateError(
          '''--' + Name.Replace('3', '3way') + ''' outside a repository',
          128
        );
      end;
  var Directory := Context.Directory;
  var Prefix := '';
  if Repo <> nil then
  begin
    if Options.WithIndex then
      Repo.NeedWorkTree;
    if Repo.WorkTree <> '' then
    begin
      Directory := Repo.WorkTree;
      Prefix := Repo.Prefix;
    end;
    var Setting := Repo.Config.Get('apply.whitespace', 'warn');
    if not ParseWhitespaceAction(Setting, Options.Whitespace) then
      raise EPit.CreateError('unrecognized whitespace option ''' + Setting + '''', 129);
    Setting := Repo.Config.Get('apply.ignorewhitespace', 'no');
    if Setting = 'change' then
      Options.IgnoreSpaceChange := True;
  end;
  if Args.Has('whitespace') and
      not ParseWhitespaceAction(Args.Get('whitespace'), Options.Whitespace) then
    raise EPit.CreateError(
      'unrecognized whitespace option ''' + Args.Get('whitespace') + '''',
      129
    );

  var Settings := TPatchSettings.Default;
  Settings.Strip := Args.GetInt('p', 1);
  Settings.StripKnown := Args.Has('p');
  Settings.Recount := Args.Has('recount');
  Settings.UnidiffZero := Options.UnidiffZero;
  if Args.Get('directory') <> '' then
  begin
    // `.` and `..` are taken out, but `..` can also lead out of the directory
    var Parts := TVec<string>.Create;
    for var Part in SlashPath(Args.Get('directory')).Split(['/']) do
      if (Part = '..') and (Parts.Count > 0) then
        Parts.Pop
      else if (Part <> '') and (Part <> '.') then
        Parts.Add(Part);
    if Parts.Count > 0 then
      Settings.Root := string.Join('/', Parts.ToArray) + '/';
  end;

  var Names := Args.All;
  if Length(Names) = 0 then
    Names := ['-'];
  Result := 0;
  var ShowsOnly := (Args.Has('stat') or Args.Has('numstat') or Args.Has('summary') or
      Options.CheckOnly) and not Args.Has('apply');
  for var Name in Names do
  begin
    var Data: TBytes := [];
    Options.Source := Name;
    if Name = '-' then
    begin
      Options.Source := '<stdin>';
      Data := ReadInput;
    end
    else
    begin
      var Path := Context.FullPath(Name);
      if not IsFile(Path) then
        raise EPit.CreateError(
          'can''t open patch ''' + Name + ''': No such file or directory',
          128
        );
      Data := ReadFile(Path);
    end;
    var Patches: TArray<TFilePatch> := [];
    try
      Patches := ParsePatch(Data, Settings);
    except
      on E: EPatch do
        if Options.Quiet then
          raise EPit.CreateSilent(128)
        else
          raise EPit.CreateError(E.Message, 128);
    end;
    if Length(Patches) = 0 then
    begin
      if Args.Has('allow-empty') then
        Continue;
      raise EPit.CreateError('No valid patches in input (allow with "--allow-empty")', 128);
    end;
    var Kept := TVec<TFilePatch>.Create;
    for var Item in Patches do
    begin
      // The names of a patch without a header of git are from the current directory
      if not Item.FromGit and (Prefix <> '') then
      begin
        if Item.OldName <> '' then
          Item.OldName := Prefix + Item.OldName;
        if Item.NewName <> '' then
          Item.NewName := Prefix + Item.NewName;
      end;
      if (Prefix <> '') and not Item.Name.StartsWith(Prefix) or
          not IsWanted(Rules, Item.Name) then
      begin
        if Options.Verbose then
          Note('Skipped patch ''' + Item.Name + '''.');
        Continue;
      end;
      Kept.Add(Item);
    end;
    Patches := Kept.ToArray;
    if Args.Has('reverse') then
    begin
      Kept.Clear;
      for var I := High(Patches) downto 0 do
      begin
        var Item := Patches[I];
        Item.Turn;
        Kept.Add(Item);
      end;
      Patches := Kept.ToArray;
    end;
    if not ShowsOnly or Options.CheckOnly then
      Result := Max(Result, ApplyPatches(Repo, Directory, Patches, Options));
    if Args.Has('stat') then
      ShowPatchStat(Patches);
    if Args.Has('numstat') then
      for var Item in Patches do
      begin
        var Counts := Item.Added.ToString + #9 + Item.Deleted.ToString;
        if Item.IsBinary then
          Counts := '-'#9'-';
        if Args.Has('z') then
          Emit(Counts + #9 + Item.Name + #0)
        else
          EmitLine(Counts + #9 + QuotePath(Item.Name));
      end;
    if Args.Has('summary') then
      ShowPatchSummary(Patches);
  end;
end;

procedure RegisterApply;
begin
  RegisterCommand('apply', 'Apply a patch to files or the index', RunApply);
end;

end.
