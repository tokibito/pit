unit Pit.Interactive;

// Lets the user choose changes hunk by hunk: `-p` of add, checkout, restore, reset, stash and
// commit, and the menu of `add -i`.

interface

uses
  Pit.Command,
  Pit.Index,
  Pit.Oid,
  Pit.Repo;

type
  // What happens to the changes that are chosen
  TPatchPurpose = (
    // From the work tree to the index
    Stage,
    // From the work tree to a new tree
    Stash,
    // Out of the index
    Unstage,
    // Of another commit to the index
    ApplyToIndex,
    // Out of the work tree
    Discard,
    // The same with a tree in place of the index
    DiscardToTree,
    // Out of the index and the work tree
    DiscardBoth,
    // Of another commit to the work tree, or to the index as well
    ApplyToFiles,
    ApplyToBoth
  );

// Goes through the changes. Tree is what is compared for all purposes but Stage and Discard.
// Chosen gets the changes of Stash: the caller fills it with the files of the tree before.
function ChooseHunks(
  const Repo: TRepo;
  Purpose: TPatchPurpose;
  const Tree: TOid;
  const Paths: TArray<string>;
  const Chosen: TIndex = nil
): Boolean;

// `add -p`, `add -i`
function RunAddPatch(const Context: TContext; const Paths: TArray<string>): Integer;
function RunAddInteractive(const Context: TContext; const Paths: TArray<string>): Integer;
// `checkout -p [TREE]` and `restore -p` for the files. TreeName is empty for the index
function RunCheckoutPatch(
  const Repo: TRepo;
  const TreeName: string;
  const Paths: TArray<string>
): Integer;
function RunRestorePatch(
  const Repo: TRepo;
  const TreeName: string;
  Staged, Files: Boolean;
  const Paths: TArray<string>
): Integer;
// `reset -p [TREE]`. TreeName is empty for HEAD
function RunResetPatch(
  const Repo: TRepo;
  const TreeName: string;
  const Paths: TArray<string>
): Integer;

// A line of the standard input. Returns False at its end
function ReadAnswer(out Line: string): Boolean;

const
  ChoiceHelp = 'Prompt help:'#10'1          - select a single item'#10 +
      '3-5        - select a range of items'#10'2-3,6-9    - select multiple ranges'#10 +
      'foo        - select item based on unique prefix'#10 +
      '-...       - unselect specified items'#10'*          - choose all items'#10 +
      '           - (empty) finish selecting'#10;

// Changes what is chosen from a list by an answer such as `1-3 5 -2` or `*`. Returns whether it
// was all of them. Refuse gets the words that name nothing.
function MarkChosen(
  const Line: string;
  const Names: TArray<string>;
  var Chosen: TArray<Boolean>;
  const Refuse: TProc<string>
): Boolean;

implementation

uses
  Pit.Apply,
  Pit.Base,
  Pit.Changes,
  Pit.Color,
  Pit.Committing,
  Pit.Config,
  Pit.Diff,
  Pit.Drivers,
  Pit.Files,
  Pit.Hunks,
  Pit.Objects,
  Pit.Output,
  Pit.Pack,
  Pit.PathSpec,
  Pit.Platform,
  Pit.Revisions,
  Pit.WorkTree,
  Puy.Console,
  Puy.OS,
  Puy.Process,
  System.Generics.Collections,
  System.Math,
  System.RegularExpressions,
  System.SysUtils;

function ReadAnswer(out Line: string): Boolean;
begin
  FlushOutput;
  var Bytes := TVec<Byte>.Create;
  var Buffer: TBytes;
  SetLength(Buffer, 1);
  Result := False;
  // Byte by byte: what comes after the line is for the programs that are started later
  while TConsole.Input.Read(Buffer, 1) = 1 do
  begin
    Result := True;
    if Buffer[0] = 10 then
      Break;
    Bytes.Add(Buffer[0]);
  end;
  Line := TextOf(Bytes.ToArray).TrimRight([#13]);
end;

var
  HasWarned: Boolean;

// The answer to a question that wants one letter. With interactive.singleKey nobody has to press
// Enter on a terminal
function ReadKey(const Repo: TRepo; out Line: string): Boolean;
begin
  if not Repo.Config.GetBool('interactive.singlekey', False) then
    Exit(ReadAnswer(Line));
  if not TConsole.IsTerminal(TStandardStream.Input) then
  begin
    if not HasWarned then
      Note(
        'warning: reading single keystrokes not supported on this platform; reading line instead'
      );
    HasWarned := True;
    Result := ReadAnswer(Line);
    EmitLine(Line);
    Exit;
  end;
  FlushOutput;
  var Key: TBytes;
  SetLength(Key, 1);
  var Count := 0;
  TConsole.WithRawMode(
    procedure
    begin
      Count := TConsole.Input.Read(Key, 1);
    end
  );
  Line := '';
  // Ctrl+D is the end
  if (Count = 0) or (Key[0] = 4) then
    Exit(False);
  if (Key[0] <> 10) and (Key[0] <> 13) then
    Line := Char(Key[0]);
  EmitLine(Line);
  // Enter is no answer here, and gets the help
  if Line = '' then
  begin
    EmitLine('');
    Line := ' ';
  end;
  Result := True;
end;

{ Colors }

// The settings color.interactive.*, with what they are without one
function ColorOf(const Config: TConfig; const Slot: string): string;
begin
  var Usual := 'bold red';
  if Slot = 'prompt' then
    Usual := 'bold blue'
  else if Slot = 'header' then
    Usual := 'bold'
  else if Slot = 'error' then
    Usual := Config.Get('color.interactive.help', Usual);
  Result := ParseColor(Config.Get('color.interactive.' + Slot, Usual));
end;

type
  // Writes the parts of the questions, in color where the user wants it
  TPainter = class(TRefObject)
  private
    FConfig: TConfig;
  public
    // For the questions, and for the patches
    IsOn, IsPatchOn: Boolean;
    // Like git, only `add` and `commit` look at color.ui
    constructor Create(const Repo: TRepo; UsesSetting: Boolean = True);
    function Paint(const Slot, Text: string): string;
    // A line of a patch. Heading is what follows the second @@
    function PatchLine(const Line: string): string;
    procedure Error(const Text: string);
    function Hint(const Text: string): string;
  end;

constructor TPainter.Create(const Repo: TRepo; UsesSetting: Boolean);
begin
  inherited Create;
  FConfig := Repo.Config;
  var Usual := 'auto';
  if UsesSetting then
    Usual := FConfig.Get('color.ui', Usual);
  IsOn := WantsColor(FConfig, 'interactive', FConfig.Get('color.interactive', Usual));
  IsPatchOn := WantsColor(FConfig, 'interactive', Usual);
end;

function TPainter.Paint(const Slot, Text: string): string;
begin
  if not IsOn then
    Exit(Text);
  Result := ColorOf(FConfig, Slot) + Text + ColorReset;
end;

procedure TPainter.Error(const Text: string);
begin
  Note(Paint('error', Text));
end;

function TPainter.Hint(const Text: string): string;
begin
  if not WantsColor(FConfig, 'advice', '') then
    Exit(Text);
  Result := ParseColor(FConfig.Get('color.advice.hint', 'yellow')) + Text + ColorReset;
end;

function TPainter.PatchLine(const Line: string): string;
begin
  if not IsPatchOn then
    Exit(Line);
  var Colors := TColors.Create(FConfig, True);
  if Line.StartsWith('@@') then
  begin
    var Stop := Line.IndexOf(' @@', 3) + 3;
    Result := Colors.Start('diff.frag') + Line.Substring(0, Stop) + ColorReset;
    if Stop < Length(Line) then
      Result := Result + ' ' + Colors.Start('diff.func') + ColorReset + Line.Substring(Stop + 1) +
          ColorReset;
    Exit;
  end;
  if Line.StartsWith('-') then
    Exit(Colors.Start('diff.old') + Line + ColorReset);
  if not Line.StartsWith('+') then
    Exit(Colors.Start('diff.context') + Line + ColorReset);
  // Spaces at the end are shown
  var Text := Line.Substring(1).TrimRight([' ', #9, #13]);
  Result := Colors.Start('diff.new') + '+' + ColorReset;
  if Text <> '' then
    Result := Result + Colors.Start('diff.new') + Text + ColorReset;
  if Length(Text) + 1 < Length(Line) then
    Result := Result + Colors.Start('diff.whitespace') + Line.Substring(Length(Text) + 1) +
        ColorReset;
end;

type
  TPurposeWords = record
    // As in `Stage this hunk`: what is before and after the kind of the change
    Verb, Where: string;
    // As in `marked for staging`
    Marked: string;
    // The changes are shown from the old to the new side and taken back
    Reversed: Boolean;
    ToIndex, ToFiles: Boolean;
  end;

  TDecision = (Undecided, Wanted, Unwanted);

  TChoice = record
    Hunk: TPatchHunk;
    // The change of the mode, or a whole file: it can neither be split nor edited
    IsMode, IsWhole: Boolean;
    Parts: Integer;
    Decision: TDecision;
    // Its lines as interactive.diffFilter has made them. Empty without one
    Shown: TArray<string>;
  end;

  TFileSide = record
    Mode: Integer;
    Id: TOid;
    Data: TBytes;
  end;

  // The changes of one file
  TFilePatch = class(TRefObject)
  public
    Path: string;
    Old, New: TFileSide;
    Utf8: Boolean;
    Choices: TArray<TChoice>;
    // The lines of the header after interactive.diffFilter
    HeadShown: TArray<string>;
    // The attribute `diff` says that this is no text
    IsMarkedBinary: Boolean;
    function IsBinary: Boolean;
    // The lines before the first hunk. Swapped shows b as the old side
    function Header(const Repo: TRepo; Swapped: Boolean): string;
  end;

function WordsOf(Purpose: TPatchPurpose): TPurposeWords;
begin
  Result := Default(TPurposeWords);
  Result.Verb := 'Apply';
  Result.Marked := 'applying';
  case Purpose of
    TPatchPurpose.Stage:
    begin
      Result.Verb := 'Stage';
      Result.Marked := 'staging';
      Result.ToIndex := True;
    end;
    TPatchPurpose.Stash:
    begin
      Result.Verb := 'Stash';
      Result.Marked := 'stashing';
      Result.ToIndex := True;
    end;
    TPatchPurpose.Unstage:
    begin
      Result.Verb := 'Unstage';
      Result.Marked := 'unstaging';
      Result.Reversed := True;
      Result.ToIndex := True;
    end;
    TPatchPurpose.ApplyToIndex:
    begin
      Result.Where := ' to index';
      Result.ToIndex := True;
    end;
    TPatchPurpose.Discard, TPatchPurpose.DiscardToTree:
    begin
      Result.Verb := 'Discard';
      Result.Where := ' from worktree';
      Result.Marked := 'discarding';
      Result.Reversed := True;
      Result.ToFiles := True;
    end;
    TPatchPurpose.DiscardBoth:
    begin
      Result.Verb := 'Discard';
      Result.Where := ' from index and worktree';
      Result.Marked := 'discarding';
      Result.Reversed := True;
      Result.ToIndex := True;
      Result.ToFiles := True;
    end;
    TPatchPurpose.ApplyToFiles:
    begin
      Result.Where := ' to worktree';
      Result.ToFiles := True;
    end;
    TPatchPurpose.ApplyToBoth:
    begin
      Result.Where := ' to index and worktree';
      Result.ToIndex := True;
      Result.ToFiles := True;
    end;
  end;
end;

{ TFilePatch }

function TFilePatch.IsBinary: Boolean;
begin
  Result := IsMarkedBinary;
end;

function SideOf(const Letter, Name: string): string;
begin
  Result := QuotePath(Letter + '/' + Name);
end;

function TFilePatch.Header(const Repo: TRepo; Swapped: Boolean): string;
begin
  var OldName := SideOf('a', Path);
  var NewName := SideOf('b', Path);
  if Swapped then
  begin
    OldName := SideOf('b', Path);
    NewName := SideOf('a', Path);
  end;
  Result := 'diff --git ' + OldName + ' ' + NewName + NewLine;
  // A name with a space is ended by a tab
  var Tail := '';
  if Path.Contains(' ') then
    Tail := #9;
  if Old.Mode = 0 then
  begin
    Result := Result + 'new file mode ' + IntToOctal(New.Mode) + NewLine;
    OldName := '/dev/null';
  end
  else if New.Mode = 0 then
  begin
    Result := Result + 'deleted file mode ' + IntToOctal(Old.Mode) + NewLine;
    NewName := '/dev/null';
  end
  else if Old.Mode <> New.Mode then
    Result := Result + 'old mode ' + IntToOctal(Old.Mode) + NewLine + 'new mode ' +
        IntToOctal(New.Mode) + NewLine;
  if Old.Id = New.Id then
    Exit;
  Result := Result + 'index ' + Repo.Objects.Abbreviate(Old.Id) + '..' +
      Repo.Objects.Abbreviate(New.Id);
  if Old.Mode = New.Mode then
    Result := Result + ' ' + IntToOctal(New.Mode);
  Result := Result + NewLine;
  if (Length(Old.Data) = 0) and (Length(New.Data) = 0) then
    Exit;
  if OldName <> '/dev/null' then
    OldName := OldName + Tail;
  if NewName <> '/dev/null' then
    NewName := NewName + Tail;
  Result := Result + '--- ' + OldName + NewLine + '+++ ' + NewName + NewLine;
end;

{ Loading the changes }

// The files of the work tree that the index knows
function FilesOnDisk(const Repo: TRepo; const Index: TIndex; const Tree: TWorkTree): TArray<
  TFileEntry
>;
begin
  var Files := TVec<TFileEntry>.Create;
  for var Item in Index.Entries do
  begin
    if Item.Stage > 0 then
      Continue;
    var Entry := Item;
    var File_ := Default(TFileEntry);
    var Refreshed: Boolean;
    File_.Path := Item.Path;
    if Tree.Check(Index, Entry, File_.Mode, File_.Id, Refreshed) <> TWorkState.Deleted then
      Files.Add(File_);
  end;
  Result := Files.ToArray;
end;

function LoadPatches(
  const Repo: TRepo;
  Purpose: TPatchPurpose;
  const Tree: TOid;
  const Spec: TPathSpec;
  // Tells which files are looked at, when it is not the one of the repository
  const Known: TIndex
): TArray<TFilePatch>;
begin
  var Index := Known;
  if Index = nil then
    Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
  var Files := TWorkTree.Create(Repo);
  var Changes: TArray<TChange>;
  // Which side has its contents in the work tree
  var OldOnDisk := False;
  var NewOnDisk := False;
  case Purpose of
    TPatchPurpose.Stage, TPatchPurpose.Discard:
    begin
      Changes := Files.Changes(Index, Spec, True);
      NewOnDisk := True;
    end;
    TPatchPurpose.Unstage:
      Changes := DiffFiles(FlattenTree(Repo.Objects, Tree), IndexFiles(Index));
    TPatchPurpose.ApplyToIndex:
      Changes := DiffFiles(IndexFiles(Index), FlattenTree(Repo.Objects, Tree));
    TPatchPurpose.ApplyToFiles, TPatchPurpose.ApplyToBoth:
    begin
      Changes := DiffFiles(
        FilesOnDisk(Repo, Index, Files),
        FlattenTree(Repo.Objects, Tree)
      );
      OldOnDisk := True;
    end;
  else
    Changes := DiffFiles(
      FlattenTree(Repo.Objects, Tree),
      FilesOnDisk(Repo, Index, Files)
    );
    NewOnDisk := True;
  end;
  var Load: TFunc<TFileSide, Boolean, string, TFileSide> :=
      function(Side: TFileSide; OnDisk: Boolean; Path: string): TFileSide
      begin
        Result := Side;
        if Side.Mode = ModeSubmodule then
          Result.Data := BytesOf('Subproject commit ' + Side.Id.ToHex + NewLine)
        else if Side.Mode <> 0 then
          if OnDisk then
            Result.Data := Files.ReadContents(Path, StateOf(Repo.FullPath(Path)))
          else
            Result.Data := Repo.Objects.ReadBlob(Side.Id);
      end;
  var Found := TVec<TFilePatch>.Create;
  for var Path in Index.UnmergedPaths do
    if (Purpose = TPatchPurpose.Stage) and Spec.Matches(Path) then
      Note('ignoring unmerged: ' + Path);
  for var Change in Changes do
  begin
    if not Spec.Matches(Change.Path) or Index.IsUnmerged(Change.Path) or
        (Change.OldMode = ModeSubmodule) or (Change.NewMode = ModeSubmodule) then
      Continue;
    var Patch := TFilePatch.Create;
    Patch.Path := Change.Path;
    Patch.Old.Mode := Change.OldMode;
    Patch.Old.Id := Change.OldId;
    Patch.New.Mode := Change.NewMode;
    Patch.New.Id := Change.NewId;
    Patch.Old := Load(Patch.Old, OldOnDisk, Change.Path);
    Patch.New := Load(Patch.New, NewOnDisk, Change.Path);
    Patch.Utf8 := IsUtf8(Patch.Old.Data) and IsUtf8(Patch.New.Data);
    var Driver := DiffDriverOf(Repo, Change.Path);
    Patch.IsMarkedBinary := Driver.IsBinary(Patch.Old.Data) or Driver.IsBinary(Patch.New.Data);
    if (Change.Status = 'T') and not Patch.IsBinary then
    begin
      // Shown as one file that goes and another one that comes
      var Gone := TFilePatch.Create;
      Gone.Path := Patch.Path;
      Gone.Old := Patch.Old;
      Gone.New := Default(TFileSide);
      Gone.Utf8 := Patch.Utf8;
      Found.Add(Gone);
      Patch.Old := Default(TFileSide);
    end;
    Found.Add(Patch);
  end;
  Result := Found.ToArray;
  for var Patch in Result do
  begin
    if Patch.IsBinary then
      Continue;
    var IsWhole := (Patch.Old.Mode = 0) or (Patch.New.Mode = 0);
    if not IsWhole and (Patch.Old.Mode <> Patch.New.Mode) then
    begin
      var Choice := Default(TChoice);
      Choice.IsMode := True;
      Patch.Choices := [Choice];
    end;
    var Hunks := HunksOf(Patch.Old.Data, Patch.New.Data, Patch.Utf8);
    if IsWhole and (Length(Hunks) = 0) then
      // An empty file
      Hunks := [Default(TPatchHunk)];
    for var Hunk in Hunks do
    begin
      var Choice := Default(TChoice);
      Choice.Hunk := Hunk;
      Choice.IsWhole := IsWhole;
      Choice.Parts := Hunk.PartCount;
      Patch.Choices := Patch.Choices + [Choice];
    end;
  end;
end;

{ Applying what was chosen }

// The new state of a file, whose mode is 0 when it goes away
function TargetOf(
  const Patch: TFilePatch;
  const Words: TPurposeWords;
  const Current: TFileSide;
  out FailedAt: Integer
): TFileSide;
begin
  Result := Current;
  FailedAt := 0;
  var From := Patch.Old;
  var Into := Patch.New;
  if Words.Reversed then
  begin
    From := Patch.New;
    Into := Patch.Old;
  end;
  var Hunks: TArray<TPatchHunk> := [];
  for var Choice in Patch.Choices do
  begin
    if Choice.Decision <> TDecision.Wanted then
      Continue;
    if Choice.IsMode then
      Result.Mode := Into.Mode
    else if Choice.IsWhole then
    begin
      Result := Into;
      if ((From.Mode = 0) <> (Current.Mode = 0)) or not SameBytes(Current.Data, From.Data) then
        FailedAt := IfThen(From.Mode = 0, -1, 1)
      else if (From.Mode = 0) and
          not ApplyHunks([], [Choice.Hunk], Patch.Utf8, Words.Reversed, Result.Data) then
        FailedAt := 1;
      Exit;
    end
    else
      Hunks := Hunks + [Choice.Hunk];
  end;
  if Length(Hunks) = 0 then
    Exit;
  var Changed: TBytes;
  if not ApplyHunks(From.Data, Hunks, Patch.Utf8, Words.Reversed, Changed) then
    FailedAt := Hunks[0].OldStart
  else if Current.Mode = 0 then
    FailedAt := Hunks[0].OldStart
  else
  begin
    var Data: TBytes;
    if ApplyChange(Current.Data, From.Data, Changed, Data, FailedAt) then
      Result.Data := Data;
  end;
end;

procedure PutSide(
  const Repo: TRepo;
  const Index: TIndex;
  const Path: string;
  const Side: TFileSide
);
begin
  if Side.Mode = 0 then
    Index.Remove(Path)
  else
    Index.Put(MakeEntry(Path, Side.Mode, Repo.Objects.Write(TObjectKind.Blob, Side.Data)));
end;

procedure NoteFailure(const Path: string; FailedAt: Integer);
begin
  if FailedAt < 0 then
  begin
    Note('error: ' + Path + ': already exists in index');
    Exit;
  end;
  Note('error: patch failed: ' + Path + ':' + FailedAt.ToString);
  Note('error: ' + Path + ': patch does not apply');
end;

// Tells about bad spaces in the lines that are added, as `git apply` does for the chosen hunks.
// Returns False when nothing is left to do: the patch is refused or, with ToFix, it was applied
// without them
function CheckSpaces(
  const Repo: TRepo;
  const Patch: TFilePatch;
  const Words: TPurposeWords;
  ToFix: Boolean
): Boolean;
begin
  var Options := TApplyOptions.Default;
  var Setting := Repo.Config.Get('apply.whitespace');
  if Setting <> '' then
    ParseWhitespaceAction(Setting, Options.Whitespace);
  if Options.Whitespace = TWhitespaceAction.Ignore then
    Exit(True);
  var Text := Patch.Header(Repo, False);
  var HasLines := False;
  var Last := 0;
  for var Choice in Patch.Choices do
    if (Choice.Decision = TDecision.Wanted) and not Choice.IsMode and
        (Length(Choice.Hunk.Lines) > 0) then
    begin
      // Parts of one hunk share lines, which is no patch as it is
      if Choice.Hunk.OldStart < Last then
        Exit(True);
      Last := Choice.Hunk.OldStart + Choice.Hunk.OldCount;
      Text := Text + Choice.Hunk.Text;
      HasLines := True;
    end;
  if not HasLines then
    Exit(True);
  Options.Source := '<stdin>';
  Options.Cached := Words.ToIndex;
  Options.Reversed := Words.Reversed;
  Options.CheckOnly := not ToFix;
  if ToFix <> (Options.Whitespace = TWhitespaceAction.Fix) then
    if ToFix then
      Exit(True)
    else
      Options.Whitespace := TWhitespaceAction.Warn;
  try
    var Code := ApplyPatchText(Repo, FromLossless(Text, Patch.Utf8), Options);
    Result := Options.CheckOnly or (Code <> 0);
  except
    on E: EPit do
    begin
      Note(E.Prefix + E.Message);
      Note('error: ''git apply'' failed');
      Result := False;
    end;
  end;
end;

procedure ApplyChoices(
  const Repo: TRepo;
  Purpose: TPatchPurpose;
  const Patch: TFilePatch;
  const Chosen: TIndex
);
begin
  var IsWanted := False;
  for var Choice in Patch.Choices do
    IsWanted := IsWanted or (Choice.Decision = TDecision.Wanted);
  if not IsWanted then
    Exit;
  var Words := WordsOf(Purpose);
  // Only what goes to the index of the repository can be changed on the way
  if Words.ToIndex and not Words.ToFiles and (Chosen = nil) and
      not CheckSpaces(Repo, Patch, Words, True) then
    Exit;
  var FailedAt: Integer;
  var Index := Chosen;
  if Words.ToIndex and (Index = nil) then
    Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
  var Staged := Default(TFileSide);
  var Entry: TIndexEntry;
  if Words.ToIndex and Index.TryGet(Patch.Path, Entry) and not Entry.IntentToAdd then
  begin
    Staged.Mode := Entry.Mode;
    Staged.Data := Repo.Objects.ReadBlob(Entry.Id);
  end;
  if Words.ToIndex then
  begin
    Staged := TargetOf(Patch, Words, Staged, FailedAt);
    if FailedAt <> 0 then
    begin
      NoteFailure(Patch.Path, FailedAt);
      if not Words.ToFiles then
      begin
        Note('error: ''git apply'' failed');
        Exit;
      end;
      Index := nil;
      Note('The selected hunks do not apply to the index!');
      while True do
      begin
        Emit('Apply them to the worktree anyway? ');
        var Answer: string;
        if not ReadKey(Repo, Answer) then
          Answer := 'n';
        Answer := Answer.ToLower;
        if Answer.StartsWith('y') then
          Break;
        if Answer.StartsWith('n') then
        begin
          Note('Nothing was applied.'#10);
          Exit;
        end;
      end;
    end;
  end;
  // A temporary index is not the one that it looks at
  if (Chosen = nil) and ((Index <> nil) or not Words.ToIndex) and
      not CheckSpaces(Repo, Patch, Words, False) then
    Exit;
  if Words.ToFiles then
  begin
    var Files := TWorkTree.Create(Repo);
    var OnDisk := Default(TFileSide);
    var State := StateOf(Repo.FullPath(Patch.Path));
    if State.Exists and (State.Kind <> TFileKind.fkDirectory) then
    begin
      OnDisk.Mode := Files.ModeOf(State, Patch.New.Mode);
      OnDisk.Data := Files.ReadContents(Patch.Path, State);
    end;
    var Wanted := TargetOf(Patch, Words, OnDisk, FailedAt);
    if FailedAt <> 0 then
    begin
      NoteFailure(Patch.Path, FailedAt);
      Exit;
    end;
    if Wanted.Mode = 0 then
      Files.Remove(Patch.Path)
    else
    begin
      // What is there instead is not ours to delete
      var Reason := '';
      if Files.FileAbove(Patch.Path) <> '' then
        Reason := 'Not a directory'
      else if (Files.KindOf(Patch.Path) = TFileKind.fkDirectory) and
          (Length(Files.FilesBelow(Patch.Path)) > 0) then
        Reason := 'Directory not empty';
      if Reason <> '' then
      begin
        Note(
          'error: unable to write file ''' + Patch.Path + ''' mode ' + IntToOctal(Wanted.Mode) +
              ': ' + Reason + #10'error: ''git apply'' failed'
        );
        Exit;
      end;
      Files.ClearWay(Patch.Path);
      Files.WriteStored(Patch.Path, Wanted.Mode, Wanted.Data);
    end;
  end;
  if Words.ToIndex and (Index <> nil) then
  begin
    PutSide(Repo, Index, Patch.Path, Staged);
    if Chosen = nil then
      Index.Save;
  end;
end;

{ Asking }

// Lets the user change a hunk. Returns False when it is left as it was
function EditHunk(
  const Repo: TRepo;
  const Patch: TFilePatch;
  At: Integer;
  const Words: TPurposeWords
): Boolean;
begin
  var Hunk := Patch.Choices[At].Hunk;
  var Gone := '-';
  var Added := '+';
  if Words.Reversed then
  begin
    Gone := '+';
    Added := '-';
  end;
  var Text := '# Manual hunk edit mode -- see bottom for a quick guide.'#10 + Hunk.Text +
      '# ---'#10'# To remove ''' + Gone + ''' lines, make them '' '' lines (context).'#10 +
      '# To remove ''' + Added + ''' lines, delete them.'#10 +
      '# Lines starting with # will be removed.'#10 +
      '# If the patch applies cleanly, the edited hunk will immediately be marked for ' +
      Words.Marked + '.'#10 +
      '# If it does not apply cleanly, you will be given an opportunity to'#10 +
      '# edit again.  If all lines of the hunk are removed, then the edit is'#10 +
      '# aborted and the hunk is left unchanged.'#10;
  var From := Patch.Old;
  if Words.Reversed then
    From := Patch.New;
  while True do
  begin
    var Edited := '';
    var IsValid := True;
    try
      Edited := ToLossless(
        BytesOf(EditText(Repo, Repo.GitPath('addp-hunk-edit.diff'), Text)),
        Patch.Utf8
      );
    except
      on E: EPit do
      begin
        Note(E.Prefix + E.Message);
        IsValid := False;
      end;
    end;
    if IsValid and (Edited = '') then
      Exit(False);
    var NewHunk := Hunk;
    NewHunk.Lines := [];
    for var Item in Edited.Split([NewLine]) do
    begin
      var Line := Item;
      if Line.StartsWith('#') then
        Continue;
      if Line.StartsWith('@@') then
      begin
        if not Line.StartsWith('@@ -') then
        begin
          Note('error: could not parse hunk header ''' + Line + '''');
          Note('error: could not parse hunk header');
          IsValid := False;
        end;
        Continue;
      end;
      if Line = '' then
        Line := ' ';
      NewHunk.Lines := NewHunk.Lines + [Line];
    end;
    // The last line break starts no line
    if (Length(NewHunk.Lines) > 0) and Edited.EndsWith(NewLine) then
      SetLength(NewHunk.Lines, High(NewHunk.Lines));
    if IsValid and (Length(NewHunk.Lines) = 0) then
      Exit(False);
    for var Line in NewHunk.Lines do
      IsValid := IsValid and (Pos(Line[1], ' +-\') > 0);
    NewHunk.Recount;
    var Unused: TBytes;
    if IsValid and
        ApplyHunks(From.Data, [NewHunk], Patch.Utf8, Words.Reversed, Unused) then
    begin
      Patch.Choices[At].Hunk := NewHunk;
      Patch.Choices[At].Parts := NewHunk.PartCount;
      Patch.Choices[At].Shown := [];
      Exit(True);
    end;
    if IsValid then
    begin
      NoteFailure(Patch.Path, Hunk.OldStart);
      Note('error: ''git apply --cached'' failed');
    end;
    while True do
    begin
      Emit('Your edited hunk does not apply. Edit again (saying "no" discards!) [y/n]? ');
      var Answer: string;
      if not ReadKey(Repo, Answer) then
        Exit(False);
      Answer := Answer.ToLower;
      if Answer.StartsWith('n') then
        Exit(False);
      if Answer.StartsWith('y') then
        Break;
    end;
  end;
  Result := False;
end;

function SummaryOf(const Choice: TChoice): string;
begin
  Result := ' -' + Choice.Hunk.OldStart.ToString + ',' + Choice.Hunk.OldCount.ToString + ' +' +
      Choice.Hunk.NewStart.ToString + ',' + Choice.Hunk.NewCount.ToString;
  Result := Result.PadRight(20);
  if Choice.IsMode then
    Exit;
  for var Line in Choice.Hunk.Lines do
    if Line[1] <> ' ' then
    begin
      Result := Result + Line;
      Break;
    end;
  Result := Result.Substring(0, 80);
end;

procedure ListHunks(const Patch: TFilePatch; First, Last: Integer);
begin
  for var I := First to Last do
  begin
    var Mark := ' ';
    case Patch.Choices[I].Decision of
      TDecision.Wanted: Mark := '+';
      TDecision.Unwanted: Mark := '-';
    end;
    EmitBytes(
      FromLossless(
        Mark + (I + 1).ToString.PadLeft(2) + ': ' + SummaryOf(Patch.Choices[I]) + NewLine,
        Patch.Utf8
      )
    );
  end;
end;

// The keys that depend on where the hunk is and what it is
function KeysFor(At, Before, After, Count, Parts: Integer): string;
begin
  Result := '';
  if Before >= 0 then
    Result := Result + 'k';
  if At > 0 then
    Result := Result + 'K';
  if After >= 0 then
    Result := Result + 'j';
  if At < Count - 1 then
    Result := Result + 'J';
  if Parts > 1 then
    Result := Result + 's';
end;

// The lines of a change as they are shown
function ShownLines(const Choice: TChoice; const Painter: TPainter): TArray<string>;
begin
  if Length(Choice.Shown) > 0 then
    Exit(Choice.Shown);
  Result := [];
  for var Line in Chomp(Choice.Hunk.Text).Split([NewLine]) do
    Result := Result + [Painter.PatchLine(Line)];
end;

function HeadLines(
  const Repo: TRepo;
  const Patch: TFilePatch;
  Swapped: Boolean;
  const Painter: TPainter
): TArray<string>;
begin
  if Length(Patch.HeadShown) > 0 then
    Exit(Patch.HeadShown);
  Result := [];
  for var Line in Chomp(Patch.Header(Repo, Swapped)).Split([NewLine]) do
    if Painter.IsPatchOn then
      Result := Result +
          [ParseColor(Repo.Config.Get('color.diff.meta', 'bold')) + Line + ColorReset]
    else
      Result := Result + [Line];
end;

procedure EmitLines(const Lines: TArray<string>; Utf8: Boolean);
begin
  if Length(Lines) > 0 then
    EmitBytes(FromLossless(string.Join(NewLine, Lines) + NewLine, Utf8));
end;

// Lets the program of interactive.diffFilter change how the patches look. Each line stays a line
procedure FilterPatches(
  const Repo: TRepo;
  const Patches: TArray<TFilePatch>;
  Swapped: Boolean;
  const Painter: TPainter
);
begin
  var Filter := Repo.Config.Get('interactive.difffilter');
  if (Filter = '') or not Painter.IsPatchOn or (Length(Patches) = 0) then
    Exit;
  var Text := TByteBuilder.Create;
  for var Patch in Patches do
  begin
    Text.Add(
      FromLossless(
        string.Join(NewLine, HeadLines(Repo, Patch, Swapped, Painter)) + NewLine,
        Patch.Utf8
      )
    );
    for var Choice in Patch.Choices do
      if not Choice.IsMode and (Length(Choice.Hunk.Lines) > 0) then
        Text.Add(
          FromLossless(
            string.Join(NewLine, ShownLines(Choice, Painter)) + NewLine,
            Patch.Utf8
          )
        );
  end;
  var Given := Text.ToBytes;
  FlushOutput;
  var Output := ShellCommand(Filter, [])
      .Dir(Repo.WorkTree)
      .Input(Given)
      .Stderr(TStdio.Inherit)
      .Output(False);
  var Before := Length(ToLossless(Given, False).Split([NewLine]));
  if Length(ToLossless(Output.Stdout, False).Split([NewLine])) <> Before then
  begin
    Note('error: mismatched output from interactive.diffFilter');
    Note(Painter.Hint('hint: Your filter must maintain a one-to-one correspondence'));
    Note(Painter.Hint('hint: between its input and output lines.'));
    raise EPit.CreateSilent(1);
  end;
  // Each patch has its own coding
  var At := 0;
  var Lines: TArray<TBytes> := [];
  var Start := 0;
  for var I := 0 to High(Output.Stdout) do
    if Output.Stdout[I] = 10 then
    begin
      Lines := Lines + [Copy(Output.Stdout, Start, I - Start)];
      Start := I + 1;
    end;
  for var Patch in Patches do
  begin
    var Take: TFunc<Integer, TArray<string>> :=
        function(Count: Integer): TArray<string>
        begin
          Result := [];
          for var I := 1 to Count do
          begin
            Result := Result + [ToLossless(Lines[At], Patch.Utf8)];
            Inc(At);
          end;
        end;
    Patch.HeadShown := Take(Length(HeadLines(Repo, Patch, Swapped, Painter)));
    for var I := 0 to High(Patch.Choices) do
      if not Patch.Choices[I].IsMode and (Length(Patch.Choices[I].Hunk.Lines) > 0) then
        Patch.Choices[I].Shown := Take(Length(ShownLines(Patch.Choices[I], Painter)));
  end;
end;

// Asks about the changes of a file and applies what was chosen. Returns False to end it all
// The lines of a part of a split hunk out of the filtered lines of the whole one
function PartOf(
  const Choice: TChoice;
  const Part: TPatchHunk;
  const Painter: TPainter
): TArray<string>;
begin
  Result := [];
  if Length(Choice.Shown) = 0 then
    Exit;
  var Old := Choice.Hunk.OldStart;
  var New := Choice.Hunk.NewStart;
  for var I := 0 to High(Choice.Hunk.Lines) do
  begin
    if (Old = Part.OldStart) and (New = Part.NewStart) then
    begin
      var Head := Painter.PatchLine(Part.Header.TrimRight([#10]));
      if I = 0 then
      begin
        // What the filter has put after the numbers stays
        var Close := Choice.Shown[0].IndexOf(' @@', Choice.Shown[0].IndexOf('@@') + 2);
        if Close > 0 then
          Head := Head.Substring(0, Head.IndexOf(' @@', Head.IndexOf('@@') + 2)) +
              Choice.Shown[0].Substring(Close);
      end;
      Exit([Head] + Copy(Choice.Shown, I + 1, Length(Part.Lines)));
    end;
    var Mark := Choice.Hunk.Lines[I][1];
    if (Mark = ' ') or (Mark = '-') then
      Inc(Old);
    if (Mark = ' ') or (Mark = '+') then
      Inc(New);
  end;
end;

function AskAbout(
  const Repo: TRepo;
  Purpose: TPatchPurpose;
  const Patch: TFilePatch;
  const Painter: TPainter;
  const Chosen: TIndex
): Boolean;
begin
  var Words := WordsOf(Purpose);
  var Swapped := Purpose in
      [TPatchPurpose.ApplyToIndex, TPatchPurpose.ApplyToFiles, TPatchPurpose.ApplyToBoth];
  var Head := HeadLines(Repo, Patch, Swapped, Painter);
  // The lines that belong to what is asked about first
  var Next: TFunc<Integer, Integer, Integer> :=
      function(Start, Step: Integer): Integer
      begin
        Result := Start + Step;
        while (Result >= 0) and (Result < Length(Patch.Choices)) and
            (Patch.Choices[Result].Decision <> TDecision.Undecided) do
          Inc(Result, Step);
        if Result >= Length(Patch.Choices) then
          Result := -1;
      end;
  Result := True;
  var At := 0;
  var IsFirst := True;
  // Like git, a key that could be used before in this file is not refused later
  var Allowed := '';
  EmitLines(Head, Patch.Utf8);
  while True do
  begin
    var Before := Next(At, -1);
    var After := Next(At, 1);
    var Choice := Patch.Choices[At];
    var Count := Length(Patch.Choices);
    var Kind := 'this hunk';
    if Choice.IsMode then
      Kind := 'mode change'
    else if Choice.IsWhole then
      if Patch.Old.Mode = 0 then
        Kind := 'addition'
      else
        Kind := 'deletion';
    if Choice.IsMode then
    begin
      // The lines `old mode` and `new mode`
      if not IsFirst then
        EmitLines(Copy(Head, 1, 2), Patch.Utf8);
    end
    else if Length(Choice.Hunk.Lines) > 0 then
    begin
      // A whole file is shown again with its header, but not with the names in it
      if Choice.IsWhole and not IsFirst then
        EmitLines(Copy(Head, 1, Length(Head)), Patch.Utf8);
      EmitLines(ShownLines(Choice, Painter), Patch.Utf8);
    end;
    IsFirst := False;
    var Keys := 'y,n,q,a,d';
    Allowed := Allowed + KeysFor(At, Before, After, Count, Choice.Parts);
    if Before >= 0 then
      Keys := Keys + ',k';
    if At > 0 then
      Keys := Keys + ',K';
    if After >= 0 then
      Keys := Keys + ',j';
    if At < Count - 1 then
      Keys := Keys + ',J';
    if Count > 1 then
      Keys := Keys + ',g,/';
    if Choice.Parts > 1 then
      Keys := Keys + ',s';
    var CanEdit := not Choice.IsMode and
        (not Choice.IsWhole or (Patch.Old.Mode = 0) and (Length(Choice.Hunk.Lines) > 0));
    if CanEdit then
      Keys := Keys + ',e';
    Emit(
      Painter.Paint(
        'prompt',
        '(' + (At + 1).ToString + '/' + Count.ToString + ') ' + Words.Verb + ' ' + Kind +
            Words.Where + ' [' + Keys + ',?]? '
      )
    );
    var Line: string;
    if not ReadKey(Repo, Line) then
      Break;
    if Line = '' then
      Continue;
    var Key := Line[1];
    var IsDecided := False;
    case Key of
      'y', 'Y':
      begin
        Patch.Choices[At].Decision := TDecision.Wanted;
        IsDecided := True;
      end;
      'n', 'N':
      begin
        Patch.Choices[At].Decision := TDecision.Unwanted;
        IsDecided := True;
      end;
      'a', 'A', 'd', 'D', 'q', 'Q':
      begin
        var Decision := TDecision.Unwanted;
        if (Key = 'a') or (Key = 'A') then
          Decision := TDecision.Wanted;
        var First := At;
        for var I := First to Count - 1 do
          if Patch.Choices[I].Decision = TDecision.Undecided then
            Patch.Choices[I].Decision := Decision;
        if (Key = 'q') or (Key = 'Q') then
        begin
          Result := False;
          Break;
        end;
        IsDecided := True;
      end;
      // Past the last one is the first one
      'K', 'k':
      begin
        if Pos(Key, Allowed) = 0 then
        begin
          Painter.Error('No previous hunk');
          Continue;
        end;
        if Key = 'K' then
          Before := At - 1;
        At := Max(Before, 0);
      end;
      'J', 'j':
      begin
        if Pos(Key, Allowed) = 0 then
        begin
          Painter.Error('No next hunk');
          Continue;
        end;
        if Key = 'J' then
          After := (At + 1) mod Count;
        At := Max(After, 0);
      end;
      'g':
      begin
        if Count < 2 then
        begin
          Painter.Error('No other hunks to goto');
          Continue;
        end;
        var Answer := Line.Substring(1).Trim;
        var First := 0;
        if At > 10 then
          First := At - 10;
        while Answer = '' do
        begin
          var Last := First + 19;
          if Last > Count - 1 then
            Last := Count - 1;
          ListHunks(Patch, First, Last);
          if Last < Count - 1 then
            Emit('go to which hunk (<ret> to see more)? ')
          else
            Emit('go to which hunk? ');
          if not ReadAnswer(Answer) then
            Break;
          Answer := Answer.Trim;
          First := Last + 1;
        end;
        var Number: Integer;
        if not TryStrToInt(Answer, Number) then
          Painter.Error('Invalid number: ''' + Answer + '''')
        else if (Number < 1) or (Number > Count) then
          if Count = 1 then
            Painter.Error('Sorry, only 1 hunk available.')
          else
            Painter.Error('Sorry, only ' + Count.ToString + ' hunks available.')
        else
          At := Number - 1;
      end;
      '/':
      begin
        if Count < 2 then
        begin
          Painter.Error('No other hunks to search');
          Continue;
        end;
        var Answer := Line.Substring(1);
        if Answer = '' then
        begin
          Emit('search for regex? ');
          if not ReadAnswer(Answer) or (Answer = '') then
            Continue;
        end;
        try
          var Regex := TRegEx.Create(Answer, [TRegExOption.roMultiLine]);
          var Found := -1;
          for var I := 0 to Count - 1 do
          begin
            var Probe := (At + I) mod Count;
            var Text := '';
            if Patch.Choices[Probe].IsMode then
              Text := 'old mode ' + IntToOctal(Patch.Old.Mode) + #10'new mode ' +
                  IntToOctal(Patch.New.Mode) + #10
            else
              Text := Patch.Choices[Probe].Hunk.Text;
            if (Found < 0) and Regex.IsMatch(Text) then
              Found := Probe;
          end;
          if Found >= 0 then
            At := Found
          else
            Painter.Error('No hunk matches the given pattern');
        except
          on E: ERegularExpressionError do
            Painter.Error('Malformed search regexp ' + Answer + ': Invalid regular expression');
        end;
      end;
      's':
      begin
        if Choice.IsMode or Choice.IsWhole or (Pos(Key, Allowed) = 0) then
        begin
          Painter.Error('Sorry, cannot split this hunk');
          Continue;
        end;
        var Parts: TArray<TChoice> := [];
        for var Hunk in Choice.Hunk.Split do
        begin
          var Part := Default(TChoice);
          Part.Hunk := Hunk;
          Part.Parts := 1;
          Part.Shown := PartOf(Choice, Hunk, Painter);
          Parts := Parts + [Part];
        end;
        EmitLine(Painter.Paint('header', 'Split into ' + Length(Parts).ToString + ' hunks.'));
        if Length(Parts) > 1 then
          Patch.Choices := Copy(Patch.Choices, 0, At) + Parts +
              Copy(Patch.Choices, At + 1, Count);
      end;
      'e':
      begin
        if not CanEdit then
          Painter.Error('Sorry, cannot edit this hunk')
        else if EditHunk(Repo, Patch, At, Words) then
        begin
          Patch.Choices[At].Decision := TDecision.Wanted;
          IsDecided := True;
        end;
      end;
    else
      var Where := Words.Where;
      var Verb := Words.Verb.ToLower;
      var Help := 'y - ' + Verb + ' this hunk' + Where + NewLine +
          'n - do not ' + Verb + ' this hunk' + Where + NewLine +
          'q - quit; do not ' + Verb + ' this hunk or any of the remaining ones'#10 +
          'a - ' + Verb + ' this hunk and all later hunks in the file'#10 +
          'd - do not ' + Verb + ' this hunk or any of the later hunks in the file'#10;
      Emit(Painter.Paint('help', Help));
      Help := '';
      if After >= 0 then
        Help := Help + 'j - leave this hunk undecided, see next undecided hunk'#10;
      if At < Count - 1 then
        Help := Help + 'J - leave this hunk undecided, see next hunk'#10;
      if Before >= 0 then
        Help := Help + 'k - leave this hunk undecided, see previous undecided hunk'#10;
      if At > 0 then
        Help := Help + 'K - leave this hunk undecided, see previous hunk'#10;
      if Count > 1 then
        Help := Help + 'g - select a hunk to go to'#10 +
            '/ - search for a hunk matching the given regex'#10;
      if Choice.Parts > 1 then
        Help := Help + 's - split the current hunk into smaller hunks'#10;
      if CanEdit then
        Help := Help + 'e - manually edit the current hunk'#10;
      for var Item in (Help + '? - print help').Split([NewLine]) do
        EmitLine(Painter.Paint('help', Item));
    end;
    if IsDecided then
    begin
      At := Next(At, 1);
      // Then those that were left out, from the first one on
      if At < 0 then
        At := Next(-1, 1);
      if At < 0 then
        Break;
    end;
  end;
  ApplyChoices(Repo, Purpose, Patch, Chosen);
  EmitLine('');
end;

function ChooseHunks(
  const Repo: TRepo;
  Purpose: TPatchPurpose;
  const Tree: TOid;
  const Paths: TArray<string>;
  const Chosen: TIndex
): Boolean;
begin
  Repo.NeedWorkTree;
  var Patches := LoadPatches(Repo, Purpose, Tree, TPathSpec.Create(Repo, Paths), Chosen);
  Result := False;
  var Painter := TPainter.Create(Repo, Purpose = TPatchPurpose.Stage);
  FilterPatches(
    Repo,
    Patches,
    Purpose in [TPatchPurpose.ApplyToIndex, TPatchPurpose.ApplyToFiles, TPatchPurpose.ApplyToBoth],
    Painter
  );
  for var Patch in Patches do
  begin
    if Length(Patch.Choices) = 0 then
      Continue;
    Result := True;
    if not AskAbout(Repo, Purpose, Patch, Painter, Chosen) then
      Break;
  end;
  if not Result then
    if Length(Patches) > 0 then
      Note('Only binary files changed.')
    else
      Note('No changes.');
end;

function RunAddPatch(const Context: TContext; const Paths: TArray<string>): Integer;
begin
  ChooseHunks(Context.Repo, TPatchPurpose.Stage, TOid.Zero, Paths);
  Result := 0;
end;

function IsHeadName(const Name: string): Boolean;
begin
  Result := (Name = '') or (Name = 'HEAD') or (Name = '@');
end;

function TreeOf(const Repo: TRepo; const Name: string): TOid;
begin
  if IsHeadName(Name) then
    Result := Repo.HeadTree
  else
    Result := ResolveKind(Repo, Name, TObjectKind.Tree);
end;

function RunCheckoutPatch(
  const Repo: TRepo;
  const TreeName: string;
  const Paths: TArray<string>
): Integer;
begin
  Result := RunRestorePatch(Repo, TreeName, TreeName <> '', True, Paths);
end;

function RunRestorePatch(
  const Repo: TRepo;
  const TreeName: string;
  Staged, Files: Boolean;
  const Paths: TArray<string>
): Integer;
begin
  if Staged and not Files then
    Exit(RunResetPatch(Repo, TreeName, Paths));
  var Purpose := TPatchPurpose.Discard;
  if Staged then
  begin
    Purpose := TPatchPurpose.ApplyToBoth;
    if IsHeadName(TreeName) then
      Purpose := TPatchPurpose.DiscardBoth;
  end
  else if TreeName <> '' then
  begin
    Purpose := TPatchPurpose.ApplyToFiles;
    if IsHeadName(TreeName) then
      Purpose := TPatchPurpose.DiscardToTree;
  end;
  var Tree := TOid.Zero;
  if Purpose <> TPatchPurpose.Discard then
    Tree := TreeOf(Repo, TreeName);
  ChooseHunks(Repo, Purpose, Tree, Paths);
  Result := 0;
end;

function RunResetPatch(
  const Repo: TRepo;
  const TreeName: string;
  const Paths: TArray<string>
): Integer;
begin
  var Purpose := TPatchPurpose.ApplyToIndex;
  if IsHeadName(TreeName) then
    Purpose := TPatchPurpose.Unstage;
  ChooseHunks(Repo, Purpose, TreeOf(Repo, TreeName), Paths);
  Result := 0;
end;

{ The menu of `add -i` }

type
  TMenuItem = record
    Path: string;
    // `+1/-2`, or an empty string when there is no change
    Staged, Unstaged: string;
    IsBinary: Boolean;
  end;

  TMenu = class(TRefObject)
  private
    FContext: TContext;
    FRepo: TRepo;
    FPaths: TArray<string>;
    FPainter: TPainter;
    // The tracked files with changes. OnlyStaged and OnlyUnstaged leave the others out
    function Load(OnlyStaged, OnlyUnstaged: Boolean): TArray<TMenuItem>;
    procedure Show(
      const Items: TArray<TMenuItem>;
      const Chosen: TArray<Boolean>;
      WithCounts, WithKeys: Boolean
    );
    // Lets the user choose from a list. AtOnce ends it with the first answer
    function Choose(
      const Items: TArray<TMenuItem>;
      const Prompt: string;
      WithCounts, AtOnce: Boolean
    ): TArray<string>;
    procedure Status;
    procedure Update;
    procedure Revert;
    procedure AddUntracked;
    procedure Patch;
    procedure Diff;
    procedure TellCount(const Verb: string; Count: Integer);
  public
    constructor Create(const AContext: TContext; const Paths: TArray<string>);
    procedure Run;
  end;

constructor TMenu.Create(const AContext: TContext; const Paths: TArray<string>);
begin
  inherited Create;
  FContext := AContext;
  FRepo := AContext.Repo;
  FPaths := Paths;
  FPainter := TPainter.Create(FRepo);
end;

function CountText(const Old, New: TBytes; out IsBinaryFile: Boolean): string;
begin
  IsBinaryFile := IsBinary(Old) or IsBinary(New);
  if IsBinaryFile then
    Exit('binary');
  var Difference := CompareTexts(Old, New);
  Result := '+' + Difference.Added.ToString + '/-' + Difference.Deleted.ToString;
end;

function TMenu.Load(OnlyStaged, OnlyUnstaged: Boolean): TArray<TMenuItem>;
begin
  var Index := TIndex.Create(FRepo.IndexPath, FRepo.WorkTree);
  var Files := TWorkTree.Create(FRepo);
  var Spec := TPathSpec.Create(FRepo, FPaths);
  var Items := TDictionary<string, TMenuItem>.Create;
  try
    var ReadSide: TFunc<Integer, TOid, TBytes> :=
        function(Mode: Integer; Id: TOid): TBytes
        begin
          Result := [];
          if (Mode <> 0) and (Mode <> ModeSubmodule) then
            Result := FRepo.Objects.ReadBlob(Id);
        end;
    if not OnlyUnstaged then
      for var Change in DiffTreeIndex(FRepo.Objects, FRepo.HeadTree, Index) do
        if Spec.Matches(Change.Path) then
        begin
          var Item := Default(TMenuItem);
          Item.Path := Change.Path;
          Item.Staged := CountText(
            ReadSide(Change.OldMode, Change.OldId),
            ReadSide(Change.NewMode, Change.NewId),
            Item.IsBinary
          );
          Items.AddOrSetValue(Change.Path, Item);
        end;
    // An entry of `add -N` counts as an empty file that is staged
    if not OnlyUnstaged then
      for var Entry in Index.Entries do
        if Entry.IntentToAdd and Spec.Matches(Entry.Path) then
        begin
          var Item := Default(TMenuItem);
          Item.Path := Entry.Path;
          Item.Staged := '+0/-0';
          Items.AddOrSetValue(Entry.Path, Item);
        end;
    for var Change in Files.Changes(Index, Spec, False) do
    begin
      var Item: TMenuItem;
      if not Items.TryGetValue(Change.Path, Item) then
      begin
        if OnlyStaged then
          Continue;
        Item := Default(TMenuItem);
        Item.Path := Change.Path;
        var Entry: TIndexEntry;
        if Index.TryGet(Change.Path, Entry) and Entry.IntentToAdd then
          Item.Staged := '+0/-0';
      end;
      var New: TBytes := [];
      if (Change.NewMode <> 0) and (Change.NewMode <> ModeSubmodule) then
        New := Files.ReadContents(Change.Path, StateOf(FRepo.FullPath(Change.Path)));
      Item.Unstaged := CountText(
        ReadSide(Change.OldMode, Change.OldId),
        New,
        Item.IsBinary
      );
      Items.AddOrSetValue(Change.Path, Item);
    end;
    var Paths := Items.Keys.ToArray;
    TArray.Sort<string>(Paths);
    Result := [];
    for var Path in Paths do
      Result := Result + [Items[Path]];
  finally
    Items.Free;
  end;
end;

// How many characters of a name are enough to choose it, or 0
function KeyLength(const Names: TArray<string>; At: Integer): Integer;
begin
  var Name := Names[At];
  if (Name = '') or (Pos(Name[1], '0123456789-*?, ') > 0) then
    Exit(0);
  for var Size := 1 to Length(Name) do
  begin
    var IsUnique := Name[Size] <> ' ';
    for var I := 0 to High(Names) do
      if (I <> At) and Names[I].StartsWith(Name.Substring(0, Size)) then
        IsUnique := False;
    if IsUnique then
      Exit(Size);
  end;
  Result := 0;
end;

function WithKey(
  const Names: TArray<string>;
  At: Integer;
  const Painter: TPainter
): string;
begin
  var Size := KeyLength(Names, At);
  Result := Names[At];
  if (Size > 0) and Painter.IsOn then
    Result := Painter.Paint('prompt', Result.Substring(0, Size)) + Result.Substring(Size)
  else if Size > 0 then
    Result := '[' + Result.Substring(0, Size) + ']' + Result.Substring(Size);
end;

procedure TMenu.Show(
  const Items: TArray<TMenuItem>;
  const Chosen: TArray<Boolean>;
  WithCounts, WithKeys: Boolean
);
begin
  if Length(Items) = 0 then
    Exit;
  EmitLine(
    FPainter.Paint(
      'header',
      '     ' + 'staged'.PadLeft(12) + ' ' + 'unstaged'.PadLeft(12) + ' path'
    )
  );
  var Names: TArray<string> := [];
  for var Item in Items do
    Names := Names + [RelativeTo(FRepo.Prefix, Item.Path)];
  for var I := 0 to High(Items) do
  begin
    var Mark := ' ';
    if Chosen[I] then
      Mark := '*';
    var Line := Mark + (I + 1).ToString.PadLeft(2) + ': ';
    if WithCounts then
    begin
      var Staged := Items[I].Staged;
      if Staged = '' then
        Staged := 'unchanged';
      var Unstaged := Items[I].Unstaged;
      if Unstaged = '' then
        Unstaged := 'nothing';
      Line := Line + Staged.PadLeft(12) + ' ' + Unstaged.PadLeft(12) + ' ';
    end;
    if WithKeys then
      EmitLine(Line + WithKey(Names, I, FPainter))
    else
      EmitLine(Line + Names[I]);
  end;
end;

function MarkChosen(
  const Line: string;
  const Names: TArray<string>;
  var Chosen: TArray<Boolean>;
  const Refuse: TProc<string>
): Boolean;
begin
  Result := False;
  for var Item in Line.Split([' ', ',', #9]) do
  begin
    var Word := Item;
    if Word = '' then
      Continue;
    var Wanted := not Word.StartsWith('-');
    if not Wanted then
      Word := Word.Substring(1);
    var First := -1;
    var Last := -1;
    if Word = '*' then
    begin
      First := 0;
      Last := High(Names);
      Result := Wanted;
    end
    else
    begin
      var Ends := Word.Split(['-']);
      if IsDigits(Ends[0]) and (Ends[0] <> '') and
          ((Length(Ends) = 1) or
          (Length(Ends) = 2) and ((Ends[1] = '') or IsDigits(Ends[1]))) then
      begin
        First := StrToIntDef(Ends[0], 0) - 1;
        Last := First;
        if Length(Ends) = 2 then
          Last := StrToIntDef(Ends[1], Length(Names)) - 1;
        if Last > High(Names) then
          Last := High(Names);
      end
      else
        for var I := 0 to High(Names) do
          if (KeyLength(Names, I) > 0) and (Length(Word) >= KeyLength(Names, I)) and
              Names[I].StartsWith(Word) then
          begin
            First := I;
            Last := I;
          end;
    end;
    if (First < 0) or (First > High(Names)) or (Last < First) then
    begin
      Refuse(Word);
      Continue;
    end;
    for var I := First to Last do
      Chosen[I] := Wanted;
  end;
end;

function TMenu.Choose(
  const Items: TArray<TMenuItem>;
  const Prompt: string;
  WithCounts, AtOnce: Boolean
): TArray<string>;
begin
  Result := [];
  var Chosen: TArray<Boolean>;
  SetLength(Chosen, Length(Items));
  var Names: TArray<string> := [];
  for var Item in Items do
    Names := Names + [RelativeTo(FRepo.Prefix, Item.Path)];
  while True do
  begin
    Show(Items, Chosen, WithCounts, True);
    Emit(FPainter.Paint('prompt', Prompt) + '>> ');
    var Line: string;
    if not ReadAnswer(Line) then
    begin
      EmitLine('');
      Break;
    end;
    Line := Line.Trim;
    if Line = '' then
      Break;
    if Line = '?' then
    begin
      for var Item in Chomp(ChoiceHelp).Split([NewLine]) do
        EmitLine(FPainter.Paint('help', Item));
      Continue;
    end;
    var IsAll := MarkChosen(
      Line,
      Names,
      Chosen,
      procedure(Word: string)
      begin
        FPainter.Error('Huh (' + Word + ')?');
      end
    );
    if IsAll or AtOnce then
      Break;
  end;
  for var I := 0 to High(Items) do
    if Chosen[I] then
      Result := Result + [Items[I].Path];
end;

procedure TMenu.TellCount(const Verb: string; Count: Integer);
begin
  if Count = 1 then
    EmitLine(Verb + ' 1 path')
  else if Count > 0 then
    EmitLine(Verb + ' ' + Count.ToString + ' paths');
end;

procedure TMenu.Status;
begin
  var Items := Load(False, False);
  var None: TArray<Boolean>;
  SetLength(None, Length(Items));
  Show(Items, None, True, False);
  EmitLine('');
end;

procedure TMenu.Update;
begin
  var Items := Load(False, True);
  if Length(Items) > 0 then
  begin
    var Paths := Choose(Items, 'Update', True, False);
    if Length(Paths) > 0 then
    begin
      var Index := TIndex.Create(FRepo.IndexPath, FRepo.WorkTree, True);
      var Files := TWorkTree.Create(FRepo);
      for var Path in Paths do
      begin
        var State := StateOf(FRepo.FullPath(Path));
        if State.Exists and (State.Kind <> TFileKind.fkDirectory) then
          Index.Put(Files.StoreFile(Path))
        else
          Index.Remove(Path);
      end;
      Index.Save;
      TellCount('updated', Length(Paths));
    end;
  end;
  EmitLine('');
end;

procedure TMenu.Revert;
begin
  var Items := Load(True, False);
  if Length(Items) > 0 then
  begin
    var Paths := Choose(Items, 'Revert', True, False);
    if Length(Paths) > 0 then
    begin
      var Index := TIndex.Create(FRepo.IndexPath, FRepo.WorkTree, True);
      var Known := TDictionary<string, TFileEntry>.Create;
      try
        for var Item in FlattenTree(FRepo.Objects, FRepo.HeadTree) do
          Known.Add(Item.Path, Item);
        for var Path in Paths do
        begin
          var Entry: TFileEntry;
          if Known.TryGetValue(Path, Entry) then
            Index.Put(MakeEntry(Path, Entry.Mode, Entry.Id))
          else
          begin
            Index.Remove(Path);
            EmitLine('note: ' + Path + ' is untracked now.');
          end;
        end;
      finally
        Known.Free;
      end;
      Index.Save;
      TellCount('reverted', Length(Paths));
    end;
  end;
  EmitLine('');
end;

procedure TMenu.AddUntracked;
begin
  var Items: TArray<TMenuItem> := [];
  var Files := TWorkTree.Create(FRepo);
  for var Path in Files.Untracked(
    TIndex.Create(FRepo.IndexPath, FRepo.WorkTree),
    TPathSpec.Create(FRepo, FPaths),
    TUntrackedMode.All
  ) do
    if not Path.EndsWith('/') then
    begin
      var Item := Default(TMenuItem);
      Item.Path := Path;
      Items := Items + [Item];
    end;
  if Length(Items) = 0 then
    EmitLine('No untracked files.')
  else
  begin
    var Paths := Choose(Items, 'Add untracked', False, False);
    if Length(Paths) > 0 then
    begin
      var Index := TIndex.Create(FRepo.IndexPath, FRepo.WorkTree, True);
      for var Path in Paths do
        Index.Put(Files.StoreFile(Path));
      Index.Save;
      TellCount('added', Length(Paths));
    end;
  end;
  EmitLine('');
end;

procedure TMenu.Patch;
begin
  var All := Load(False, True);
  var Items: TArray<TMenuItem> := [];
  for var Item in All do
    if not Item.IsBinary then
      Items := Items + [Item];
  if Length(Items) = 0 then
  begin
    if Length(All) > 0 then
      Note('Only binary files changed.')
    else
      Note('No changes.');
    Exit;
  end;
  var Paths := Choose(Items, 'Patch update', True, False);
  if Length(Paths) = 0 then
    Exit;
  for var I := 0 to High(Paths) do
    // From the top of the work tree
    Paths[I] := ':/' + Paths[I];
  ChooseHunks(FRepo, TPatchPurpose.Stage, TOid.Zero, Paths);
end;

procedure TMenu.Diff;
begin
  var Items := Load(True, False);
  if Length(Items) > 0 then
  begin
    var Paths := Choose(Items, 'Review diff', True, True);
    if Length(Paths) > 0 then
    begin
      for var I := 0 to High(Paths) do
        Paths[I] := ':/' + Paths[I];
      var Proc: TCommandProc;
      FindCommand('diff', Proc);
      FContext.Arguments := ['-p', '--cached', '--'] + Paths;
      Proc(FContext);
    end;
  end;
  EmitLine('');
end;

procedure TMenu.Run;
const
  Commands: array[0..7] of string = (
    'status',
    'update',
    'revert',
    'add untracked',
    'patch',
    'diff',
    'quit',
    'help'
  );
begin
  Status;
  while True do
  begin
    EmitLine(FPainter.Paint('header', '*** Commands ***'));
    var Names: TArray<string> := [];
    for var Name in Commands do
      Names := Names + [Name];
    for var I := 0 to High(Names) do
    begin
      Emit('  ' + (I + 1).ToString + ': ' + WithKey(Names, I, FPainter));
      if I mod 4 = 3 then
        EmitLine('')
      else
        Emit(#9);
    end;
    Emit(FPainter.Paint('prompt', 'What now') + '> ');
    var Line: string;
    if not ReadAnswer(Line) then
    begin
      EmitLine('');
      Break;
    end;
    Line := Line.Trim;
    if Line = '' then
      Continue;
    if Line = '?' then
    begin
      Emit(
        'Prompt help:'#10'1          - select a numbered item'#10 +
            'foo        - select item based on unique prefix'#10 +
            '           - (empty) select nothing'#10
      );
      Continue;
    end;
    var Choice := StrToIntDef(Line, 0) - 1;
    if not IsDigits(Line) then
      for var I := 0 to High(Names) do
        if Names[I].StartsWith(Line) then
          Choice := I;
    case Choice of
      0: Status;
      1: Update;
      2: Revert;
      3: AddUntracked;
      4: Patch;
      5: Diff;
      6: Break;
      7:
        Emit(
          'status        - show paths with changes'#10 +
              'update        - add working tree state to the staged set of changes'#10 +
              'revert        - revert staged set of changes back to the HEAD version'#10 +
              'patch         - pick hunks and update selectively'#10 +
              'diff          - view diff between HEAD and index'#10 +
              'add untracked - add contents of untracked files to the staged set of changes'#10
        );
    else
      FPainter.Error('Huh (' + Line + ')?');
    end;
  end;
  EmitLine('Bye.');
end;

function RunAddInteractive(const Context: TContext; const Paths: TArray<string>): Integer;
begin
  Context.Repo.NeedWorkTree;
  TMenu.Create(Context, Paths).Run;
  Result := 0;
end;

end.
