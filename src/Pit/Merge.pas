unit Pit.Merge;

// Three-way merges of texts and of trees (git-merge, git-merge-file). Trees are merged with
// renames; the conflicts get the stages that git gives them.

interface

uses
  Pit.Base,
  Pit.Index,
  Pit.Objects,
  Pit.Oid,
  System.SysUtils;

type
  TConflictStyle = (Merge, Diff3, ZDiff3);

  // Which side a conflict in a text is resolved to
  TFavor = (None, Ours, Theirs, Union);

  // Which changes of spaces do not count in a merge
  TSpaceMode = (Exact, Change, All, AtEol, CrAtEol);

  // The choices of `-X` besides `ours` and `theirs`
  TStrategyChoices = record
    Space: TSpaceMode;
    // Myers in place of the usual one
    UsesMyers: Boolean;
    // Files are compared as they would be stored today
    Renormalize: Boolean;
    // From 1 to 100; 0 for the usual one
    RenameScore: Integer;
    // One history has the files of the other one in a directory. An empty path is looked for
    Subtree: Boolean;
    SubtreePath: string;
  end;

  TMergeLabels = record
    Base, Ours, Theirs: string;
  end;

  TTextMerge = record
    Contents: TBytes;
    Conflicts: Integer;
  end;

  TMergeOptions = record
    Labels: TMergeLabels;
    Style: TConflictStyle;
    Favor: TFavor;
    Choices: TStrategyChoices;
    // How deep in the merge of merge bases this is
    Depth: Integer;
    // Added to the length of the marks, for a result that is merged once more
    MoreMarks: Integer;
  end;

  TMergedFile = record
    Path: string;
    Mode: Integer;
    Id: TOid;
  end;

  TTreeMerge = class(TRefObject)
  public
    // The tree with the files as they go to the work tree, conflicts with their marks
    Tree: TOid;
    // The entries of the conflicts with their stages
    Stages: TArray<TIndexEntry>;
    // The paths in Tree that have conflicts, or that are only there because of one
    Conflicted: TArray<string>;
    Messages: TArray<string>;
    // The path each of them is about
    MessagePaths: TArray<string>;
    // A conflict that belongs to no path
    HasOther: Boolean;
    // The other side is as the base
    HasNoNews: Boolean;
    // Files that the strategy resolve leaves in the form in which they are stored
    AsStored: TArray<string>;
    function IsClean: Boolean;
  end;

function MergeTexts(const Base, Ours, Theirs: TBytes; const Options: TMergeOptions): TTextMerge;

type
  // Merges a file by its attributes. IsBinaryFile is set when nothing can be merged
  TMergeDriver = reference to function(
    const Path: string;
    const Base, Ours, Theirs: TBytes;
    const Given: TMergeOptions;
    out IsBinaryFile: Boolean
  ): TTextMerge;

var
  // nil to merge all files as text
  MergeDriver: TMergeDriver;
  // A blob as its file would be stored now, for the choice Renormalize
  StoreAgain: reference to function(const Path: string; const Data: TBytes): TBytes;

function MergeTrees(
  const Objects: TObjectStore;
  const Base, Ours, Theirs: TOid;
  const Options: TMergeOptions
): TTreeMerge;

// Merges two commits with the tree of their merge bases, which are merged first when there are
// more than one
function MergeCommits(
  const Objects: TObjectStore;
  const Ours, Theirs: TOid;
  const Options: TMergeOptions
): TTreeMerge;

type
  // Finds the commit of a submodule that has both sides, or returns False. Text is what to say
  TSubmoduleJoiner = function(
    const Path: string;
    const Base, Ours, Theirs: TOid;
    out Joined: TOid;
    out Text: string
  ): Boolean;

var
  // Set by the unit that knows submodules
  JoinSubmodules: TSubmoduleJoiner;

implementation

uses
  Pit.Changes,
  Pit.Diff,
  Pit.Files,
  Pit.History,
  Pit.Pack,
  System.Generics.Collections,
  System.Math;

{ Texts }

type
  // A part of the result: lines Start to Stop of one text, or a conflict
  TPart = record
    IsConflict: Boolean;
    // Of a part without a conflict: 0 base, 1 ours, 2 theirs, or CommonSide
    Side: Integer;
    BaseStart, BaseStop: Integer;
    OursStart, OursStop: Integer;
    TheirsStart, TheirsStop: Integer;
  end;

const
  MarkSize = 7;
  // Lines of ours that were in a conflict and are the same in theirs
  CommonSide = 3;

function MakePart(Side, Start, Stop: Integer): TPart;
begin
  Result := Default(TPart);
  Result.Side := Side;
  case Side of
    0:
    begin
      Result.BaseStart := Start;
      Result.BaseStop := Stop;
    end;
    1, CommonSide:
    begin
      Result.OursStart := Start;
      Result.OursStop := Stop;
    end;
  else
    Result.TheirsStart := Start;
    Result.TheirsStop := Stop;
  end;
end;

// Takes what both sides have in common out of a conflict
procedure SplitConflict(
  const Part: TPart;
  const Ours, Theirs: TArray<Integer>;
  const Parts: TVec<TPart>
);
begin
  if (Part.OursStart = Part.OursStop) or (Part.TheirsStart = Part.TheirsStop) then
  begin
    Parts.Add(Part);
    Exit;
  end;
  var Hunks := CompareNumbers(
    Copy(Ours, Part.OursStart, Part.OursStop - Part.OursStart),
    Copy(Theirs, Part.TheirsStart, Part.TheirsStop - Part.TheirsStart),
    nil,
    nil,
    TDiffAlgorithm.Histogram
  );
  var At := Part.OursStart;
  for var Hunk in Hunks do
  begin
    var Item := Part;
    Item.OursStart := Part.OursStart + Hunk.OldStart;
    Item.OursStop := Item.OursStart + Hunk.OldCount;
    Item.TheirsStart := Part.TheirsStart + Hunk.NewStart;
    Item.TheirsStop := Item.TheirsStart + Hunk.NewCount;
    if Item.OursStart > At then
      Parts.Add(MakePart(CommonSide, At, Item.OursStart));
    Parts.Add(Item);
    At := Item.OursStop;
  end;
  if At < Part.OursStop then
    Parts.Add(MakePart(CommonSide, At, Part.OursStop));
end;

// Makes one conflict of two that have only a few lines between them, which all texts share
function JoinConflicts(const Parts: TArray<TPart>): TArray<TPart>;
const
  MaxGap = 3;
begin
  var Joined := TVec<TPart>.Create;
  var I := 0;
  while I < Length(Parts) do
  begin
    var Item := Parts[I];
    Inc(I);
    if Item.IsConflict then
      while True do
      begin
        // What lies between can consist of lines of the base and of lines out of a conflict
        var Gap := 0;
        var Stop := I;
        while (Stop < Length(Parts)) and not Parts[Stop].IsConflict do
        begin
          if Parts[Stop].Side = CommonSide then
            Inc(Gap, Parts[Stop].OursStop - Parts[Stop].OursStart)
          else if Parts[Stop].Side = 0 then
            Inc(Gap, Parts[Stop].BaseStop - Parts[Stop].BaseStart)
          else
            Gap := MaxGap + 1;
          Inc(Stop);
        end;
        if (Gap > MaxGap) or (Stop = Length(Parts)) then
          Break;
        Item.BaseStop := Parts[Stop].BaseStop;
        Item.OursStop := Parts[Stop].OursStop;
        Item.TheirsStop := Parts[Stop].TheirsStop;
        I := Stop + 1;
      end;
    Joined.Add(Item);
  end;
  Result := Joined.ToArray;
end;

// The parts of the result, from the changes of both sides
function MergeParts(
  const Base, Ours, Theirs: TArray<Integer>;
  Style: TConflictStyle;
  Algorithm: TDiffAlgorithm
): TArray<TPart>;
begin
  var Refine := Style = TConflictStyle.Merge;
  // Without the text of the lines runs always go as far down as they can: the indentation only
  // matters for what is shown to people
  var Parts := TVec<TPart>.Create;
  var A := CompareNumbers(Base, Ours, nil, nil, Algorithm);
  var B := CompareNumbers(Base, Theirs, nil, nil, Algorithm);
  // Lines that nobody has changed are taken from ours: with a TSpaceMode they can differ
  var AddCommon: TProc<Integer, Integer, Integer> :=
      procedure(First, Start, Stop: Integer)
      begin
        var Shift := 0;
        if First > 0 then
          Shift := A[First - 1].NewStart + A[First - 1].NewCount - A[First - 1].OldStart -
              A[First - 1].OldCount;
        var Part := MakePart(0, Start, Stop);
        Part.OursStart := Start + Shift;
        Part.OursStop := Stop + Shift;
        Parts.Add(Part);
      end;
  var I := 0;
  var J := 0;
  var At := 0;
  while (I < Length(A)) or (J < Length(B)) do
  begin
    // The changes that touch each other
    var Start := MaxInt;
    if I < Length(A) then
      Start := A[I].OldStart;
    if J < Length(B) then
      Start := Min(Start, B[J].OldStart);
    var Stop := Start;
    var FirstA := I;
    var FirstB := J;
    var Grown := True;
    while Grown do
    begin
      Grown := False;
      if (I < Length(A)) and (A[I].OldStart <= Stop) then
      begin
        Stop := Max(Stop, A[I].OldStart + A[I].OldCount);
        Inc(I);
        Grown := True;
      end;
      if (J < Length(B)) and (B[J].OldStart <= Stop) then
      begin
        Stop := Max(Stop, B[J].OldStart + B[J].OldCount);
        Inc(J);
        Grown := True;
      end;
    end;
    // Runs of one side only are next to each other in the base and stay separate
    if Start > At then
      AddCommon(FirstA, At, Start);
    var Part := Default(TPart);
    Part.BaseStart := Start;
    Part.BaseStop := Stop;
    // Where the range starts and stops in the other texts
    if I > FirstA then
    begin
      Part.OursStart := A[FirstA].NewStart - (A[FirstA].OldStart - Start);
      Part.OursStop := A[I - 1].NewStart + A[I - 1].NewCount +
          (Stop - A[I - 1].OldStart - A[I - 1].OldCount);
    end;
    if J > FirstB then
    begin
      Part.TheirsStart := B[FirstB].NewStart - (B[FirstB].OldStart - Start);
      Part.TheirsStop := B[J - 1].NewStart + B[J - 1].NewCount +
          (Stop - B[J - 1].OldStart - B[J - 1].OldCount);
    end;
    if J = FirstB then
      Parts.Add(MakePart(1, Part.OursStart, Part.OursStop))
    else if I = FirstA then
      Parts.Add(MakePart(2, Part.TheirsStart, Part.TheirsStop))
    else if KeyEquals(
      Copy(Ours, Part.OursStart, Part.OursStop - Part.OursStart),
      Copy(Theirs, Part.TheirsStart, Part.TheirsStop - Part.TheirsStart)
    ) then
      Parts.Add(MakePart(1, Part.OursStart, Part.OursStop))
    else
    begin
      Part.IsConflict := True;
      if Refine then
        SplitConflict(Part, Ours, Theirs, Parts)
      else if Style = TConflictStyle.ZDiff3 then
      begin
        // What both sides have in common at the start and at the end
        var Head := Part.OursStart;
        while (Part.OursStart < Part.OursStop) and (Part.TheirsStart < Part.TheirsStop) and
            (Ours[Part.OursStart] = Theirs[Part.TheirsStart]) do
        begin
          Inc(Part.OursStart);
          Inc(Part.TheirsStart);
        end;
        var Tail := Part.OursStop;
        while (Part.OursStart < Part.OursStop) and (Part.TheirsStart < Part.TheirsStop) and
            (Ours[Part.OursStop - 1] = Theirs[Part.TheirsStop - 1]) do
        begin
          Dec(Part.OursStop);
          Dec(Part.TheirsStop);
        end;
        if Part.OursStart > Head then
          Parts.Add(MakePart(CommonSide, Head, Part.OursStart));
        Parts.Add(Part);
        if Part.OursStop < Tail then
          Parts.Add(MakePart(CommonSide, Part.OursStop, Tail));
      end
      else
        Parts.Add(Part);
    end;
    At := Stop;
  end;
  if At < Length(Base) then
    AddCommon(Length(A), At, Length(Base));
  Result := Parts.ToArray;
  if Refine then
    Result := JoinConflicts(Result);
end;

// A line as it is compared
function WithoutSpaces(const Line: string; Mode: TSpaceMode): string;
begin
  if Mode = TSpaceMode.Exact then
    Exit(Line);
  // The mark for a last line without a line break stays
  var Text := Line;
  var Mark := '';
  var Break_ := Text.IndexOf(#10);
  if Break_ >= 0 then
  begin
    Mark := Text.Substring(Break_);
    Text := Text.Substring(0, Break_);
  end;
  case Mode of
    TSpaceMode.CrAtEol: Text := Text.TrimRight([#13]);
    TSpaceMode.AtEol: Text := Text.TrimRight([' ', #9, #13, #11, #12]);
    TSpaceMode.All:
      Text := Text.Replace(' ', '')
          .Replace(#9, '')
          .Replace(#13, '')
          .Replace(#11, '')
          .Replace(
            #12,
            ''
          );
    TSpaceMode.Change:
    begin
      Text := Text.TrimRight([' ', #9, #13, #11, #12]);
      var Joined := '';
      var InSpace := False;
      for var C in Text do
        if (C = ' ') or (C >= #9) and (C <= #13) then
          InSpace := True
        else
        begin
          if InSpace then
            Joined := Joined + ' ';
          InSpace := False;
          Joined := Joined + C;
        end;
      Text := Joined;
    end;
  end;
  Result := Text + Mark;
end;

function MergeTexts(const Base, Ours, Theirs: TBytes; const Options: TMergeOptions): TTextMerge;
begin
  Result := Default(TTextMerge);
  var Utf8 := IsUtf8(Base) and IsUtf8(Ours) and IsUtf8(Theirs);
  var Texts: TArray<TTextLines> := [
    TTextLines.Create(Base, Utf8),
    TTextLines.Create(Ours, Utf8),
    TTextLines.Create(Theirs, Utf8)
  ];
  var Numbers := NumberLines(
    Texts,
    function(Line: string): string
    begin
      Result := WithoutSpaces(Line, Options.Choices.Space);
    end
  );
  var Algorithm := TDiffAlgorithm.Histogram;
  if Options.Choices.UsesMyers then
    Algorithm := TDiffAlgorithm.Myers;
  var Parts := MergeParts(Numbers[0], Numbers[1], Numbers[2], Options.Style, Algorithm);
  var Target := TByteBuilder.Create;
  // Lines of a conflict always end with a line break
  var AddLines: TProc<Integer, Integer, Integer, Boolean> :=
      procedure(Side, Start, Stop: Integer; IsWhole: Boolean)
      begin
        for var I := Start to Stop - 1 do
        begin
          Target.Add(Texts[Side].LineBytes(I));
          if IsWhole and Texts[Side].NoNewLine and (I = Texts[Side].Count - 1) then
            Target.AddByte(10);
        end;
      end;
  var AddMark: TProc<Char, string> :=
      procedure(Mark: Char; Name: string)
      begin
        var Line := StringOfChar(Mark, MarkSize + 2 * Options.Depth + Options.MoreMarks);
        if Name <> '' then
          Line := Line + ' ' + Name;
        Target.AddLine(Line);
      end;
  for var Part in Parts do
  begin
    if not Part.IsConflict then
    begin
      case Part.Side of
        0:
          if Options.Choices.Space = TSpaceMode.Exact then
            AddLines(0, Part.BaseStart, Part.BaseStop, False)
          else
            AddLines(1, Part.OursStart, Part.OursStop, False);
        1, CommonSide: AddLines(1, Part.OursStart, Part.OursStop, False);
      else
        AddLines(2, Part.TheirsStart, Part.TheirsStop, False);
      end;
      Continue;
    end;
    case Options.Favor of
      TFavor.Ours:
      begin
        AddLines(1, Part.OursStart, Part.OursStop, False);
        Continue;
      end;
      TFavor.Theirs:
      begin
        AddLines(2, Part.TheirsStart, Part.TheirsStop, False);
        Continue;
      end;
      TFavor.Union:
      begin
        AddLines(1, Part.OursStart, Part.OursStop, True);
        AddLines(2, Part.TheirsStart, Part.TheirsStop, True);
        Continue;
      end;
    end;
    Inc(Result.Conflicts);
    AddMark('<', Options.Labels.Ours);
    AddLines(1, Part.OursStart, Part.OursStop, True);
    if Options.Style <> TConflictStyle.Merge then
    begin
      AddMark('|', Options.Labels.Base);
      AddLines(0, Part.BaseStart, Part.BaseStop, True);
    end;
    AddMark('=', '');
    AddLines(2, Part.TheirsStart, Part.TheirsStop, True);
    AddMark('>', Options.Labels.Theirs);
  end;
  Result.Contents := Target.ToBytes;
end;

{ Trees }

type
  // One version of a file; Mode is 0 when there is none
  TVersion = record
    Mode: Integer;
    Id: TOid;
    function Exists: Boolean;
    function IsText: Boolean;
    function Same(const Other: TVersion): Boolean;
  end;

  // The versions of a file that belong together. The paths differ when a side has renamed it
  TTriple = class(TRefObject)
  public
    Path: string;
    Base, Ours, Theirs: TVersion;
    BasePath, OursPath, TheirsPath: string;
    // A conflict that is already known, for the message and the result
    Handled: Boolean;
    // Stays a conflict also when the contents can be merged
    IsConflict: Boolean;
  end;

  // The directories one side has renamed
  TDirectoryRenames = class(TRefObject)
  public
    Targets: TDictionary<string, string>;
    // Directories without a target that most of their files went to
    Split: THashSet<string>;
    constructor Create;
    destructor Destroy; override;
  end;

  TTreeMerger = class(TRefObject)
  private
    FObjects: TObjectStore;
    FOptions: TMergeOptions;
    FTriples: TDictionary<string, TTriple>;
    // The result by path
    FFiles: TDictionary<string, TVersion>;
    // Which side a file of the result comes from, when it is not a merged one: 1 or 2
    FSides: TDictionary<string, Integer>;
    FStages: TDictionary<string, TArray<TIndexEntry>>;
    FMessages: TDictionary<string, string>;
    // What to do about submodules in conflict
    FSubmoduleAdvice: TArray<string>;
    FSubmodulePaths: TArray<string>;
    // The directories of all files of both sides
    FFolders: THashSet<string>;
    // Files that were moved because their directory was renamed, with the side they are from
    FMoved: TDictionary<string, Integer>;
    // Where these files were
    FMovedFrom: TDictionary<string, string>;
    FMoreMarks: Integer;
    FHasOther: Boolean;
    function TripleOf(const Path: string): TTriple;
    procedure Say(const Path, Text: string);
    procedure AddStage(const Path: string; Stage: Integer; const Version: TVersion);
    procedure Put(const Path: string; const Version: TVersion; Side: Integer);
    procedure LoadChanges(const Changes: TArray<TChange>; IsOurs: Boolean);
    procedure JoinRenames(const OurChanges, TheirChanges: TArray<TChange>);
    function MergeContents(
      const Path: string;
      const Base, Ours, Theirs: TVersion;
      const BasePath, OursPath, TheirsPath: string;
      out IsClean: Boolean
    ): TVersion;
    procedure Resolve(const Triple: TTriple);
    function FindDirectoryRenames(
      const Renames: TArray<TChange>;
      const Files: TArray<TFileEntry>
    ): TDirectoryRenames;
    procedure FollowDirectories(
      var Changes, Renames: TArray<TChange>;
      const Files: TArray<TFileEntry>;
      const OtherChanges: TArray<TChange>;
      const Directories: TDirectoryRenames;
      Side: Integer
    );
    procedure ResolveBesideDirectory(const Triple: TTriple);
    function FreeName(const Path: string; Side: Integer): string;
    function MayBeDirectory(const Path: string): Boolean;
    function LabelOf(Side: Integer): string;
  public
    constructor Create(const AObjects: TObjectStore; const AOptions: TMergeOptions);
    destructor Destroy; override;
    function Run(const Base, Ours, Theirs: TOid): TTreeMerge;
  end;

function TTreeMerge.IsClean: Boolean;
begin
  Result := (Length(Conflicted) = 0) and not HasOther;
end;

function TVersion.Exists: Boolean;
begin
  Result := Mode <> 0;
end;

function TVersion.IsText: Boolean;
begin
  Result := (Mode and $F000) = $8000;
end;

function TVersion.Same(const Other: TVersion): Boolean;
begin
  Result := (Mode = Other.Mode) and (Id = Other.Id);
end;

function VersionOf(Mode: Integer; const Id: TOid): TVersion;
begin
  Result := Default(TVersion);
  Result.Mode := Mode;
  Result.Id := Id;
end;

constructor TTreeMerger.Create(const AObjects: TObjectStore; const AOptions: TMergeOptions);
begin
  inherited Create;
  FObjects := AObjects;
  FOptions := AOptions;
  FTriples := TDictionary<string, TTriple>.Create;
  FFiles := TDictionary<string, TVersion>.Create;
  FSides := TDictionary<string, Integer>.Create;
  FStages := TDictionary<string, TArray<TIndexEntry>>.Create;
  FMessages := TDictionary<string, string>.Create;
  FSubmoduleAdvice := [];
  FSubmodulePaths := [];
  FFolders := THashSet<string>.Create;
  FMoved := TDictionary<string, Integer>.Create;
  FMovedFrom := TDictionary<string, string>.Create;
end;

destructor TTreeMerger.Destroy;
begin
  FTriples.Free;
  FFiles.Free;
  FSides.Free;
  FStages.Free;
  FMessages.Free;
  FFolders.Free;
  FMoved.Free;
  FMovedFrom.Free;
  inherited Destroy;
end;

function TTreeMerger.LabelOf(Side: Integer): string;
begin
  if Side = 1 then
    Result := FOptions.Labels.Ours
  else
    Result := FOptions.Labels.Theirs;
end;

procedure TTreeMerger.Say(const Path, Text: string);
begin
  var Old: string;
  if FMessages.TryGetValue(Path, Old) then
    FMessages[Path] := Old + Text + NewLine
  else
    FMessages.Add(Path, Text + NewLine);
end;

procedure TTreeMerger.AddStage(const Path: string; Stage: Integer; const Version: TVersion);
begin
  if not Version.Exists then
    Exit;
  var Old: TArray<TIndexEntry>;
  if not FStages.TryGetValue(Path, Old) then
    Old := [];
  FStages.AddOrSetValue(Path, Old + [MakeEntry(Path, Version.Mode, Version.Id, Stage)]);
end;

procedure TTreeMerger.Put(const Path: string; const Version: TVersion; Side: Integer);
begin
  if Version.Exists then
  begin
    FFiles.AddOrSetValue(Path, Version);
    FSides.AddOrSetValue(Path, Side);
  end
  else if FFiles.ContainsKey(Path) then
    FFiles.Remove(Path);
end;

function TTreeMerger.TripleOf(const Path: string): TTriple;
begin
  if FTriples.TryGetValue(Path, Result) then
    Exit;
  Result := TTriple.Create;
  Result.Path := Path;
  Result.BasePath := Path;
  Result.OursPath := Path;
  Result.TheirsPath := Path;
  FTriples.Add(Path, Result);
end;

// A path that only one side has changed has the version of the base on the other side
procedure TTreeMerger.LoadChanges(const Changes: TArray<TChange>; IsOurs: Boolean);
begin
  for var Change in Changes do
  begin
    var IsNew := not FTriples.ContainsKey(Change.Path);
    var Triple := TripleOf(Change.Path);
    if IsNew then
    begin
      Triple.Base := VersionOf(Change.OldMode, Change.OldId);
      Triple.Ours := Triple.Base;
      Triple.Theirs := Triple.Base;
    end;
    if IsOurs then
      Triple.Ours := VersionOf(Change.NewMode, Change.NewId)
    else
      Triple.Theirs := VersionOf(Change.NewMode, Change.NewId);
  end;
end;

// Merges three versions of one file, of which none is like another
function TTreeMerger.MergeContents(
  const Path: string;
  const Base, Ours, Theirs: TVersion;
  const BasePath, OursPath, TheirsPath: string;
  out IsClean: Boolean
): TVersion;
begin
  IsClean := True;
  Result := Ours;
  // The mode of the side that has changed it
  if Base.Exists and (Ours.Mode = Base.Mode) or (Ours.Mode = Theirs.Mode) then
    Result.Mode := Theirs.Mode
  else if Base.Exists and (Theirs.Mode <> Base.Mode) or not Base.Exists then
    IsClean := False;
  if Ours.Id = Theirs.Id then
    Exit;
  if Base.Exists and (Base.Id = Ours.Id) then
  begin
    Result.Id := Theirs.Id;
    Exit;
  end;
  if Base.Exists and (Base.Id = Theirs.Id) then
    Exit;
  if (Ours.Mode = ModeSubmodule) and (Theirs.Mode = ModeSubmodule) and (FOptions.Depth = 0) then
  begin
    var Joined: TOid;
    var Text: string;
    var BaseId := TOid.Zero;
    if Base.Exists then
      BaseId := Base.Id;
    if Assigned(JoinSubmodules) and
        JoinSubmodules(Path, BaseId, Ours.Id, Theirs.Id, Joined, Text) then
    begin
      Say(Path, Text);
      Result.Id := Joined;
      Exit;
    end;
    IsClean := False;
    Say(Path, 'Failed to merge submodule ' + Path);
    FSubmodulePaths := FSubmodulePaths + [Path];
    FSubmoduleAdvice := FSubmoduleAdvice +
        [
          ' - go to submodule (' + Path + '), and either merge commit ' +
              Theirs.Id.ToHex.Substring(0, 7) +
              #10'   or update to an existing commit which has merged those changes'#10
        ];
    Exit;
  end;
  if not Ours.IsText then
  begin
    // Links are not merged
    IsClean := False;
    if FOptions.Depth > 0 then
      if Base.Exists then
        Result.Id := Base.Id
      else
        Result.Id := HashObject(TObjectKind.Blob, []);
    if FOptions.Favor = TFavor.Theirs then
    begin
      Result.Id := Theirs.Id;
      IsClean := True;
    end
    else if FOptions.Favor = TFavor.Ours then
      IsClean := True;
    Exit;
  end;
  if Base.Exists then
    FObjects.Prefetch([Base.Id, Ours.Id, Theirs.Id])
  else
    FObjects.Prefetch([Ours.Id, Theirs.Id]);
  var BaseData: TBytes := [];
  if Base.Exists and Base.IsText then
    BaseData := FObjects.ReadBlob(Base.Id);
  var OurData := FObjects.ReadBlob(Ours.Id);
  var TheirData := FObjects.ReadBlob(Theirs.Id);
  if FOptions.Choices.Renormalize and Assigned(StoreAgain) then
  begin
    BaseData := StoreAgain(Path, BaseData);
    OurData := StoreAgain(Path, OurData);
    TheirData := StoreAgain(Path, TheirData);
  end;
  var Options := FOptions;
  Options.MoreMarks := FMoreMarks;
  // The names of the file when they are not the same
  var OurName := OursPath;
  var TheirName := TheirsPath;
  var Side: Integer;
  if FMoved.TryGetValue(Path, Side) then
    if (Side = 1) and (OurName = Path) then
      OurName := FMovedFrom[Path]
    else if (Side = 2) and (TheirName = Path) then
      TheirName := FMovedFrom[Path];
  if OurName <> TheirName then
  begin
    Options.Labels.Ours := Options.Labels.Ours + ':' + OurName;
    Options.Labels.Theirs := Options.Labels.Theirs + ':' + TheirName;
    Options.Labels.Base := Options.Labels.Base + ':' + BasePath;
  end;
  var Merged := Default(TTextMerge);
  var IsBinaryFile := False;
  if Assigned(MergeDriver) then
    Merged := MergeDriver(Path, BaseData, OurData, TheirData, Options, IsBinaryFile)
  else
  begin
    IsBinaryFile := IsBinary(BaseData) or IsBinary(OurData) or IsBinary(TheirData);
    if not IsBinaryFile then
      Merged := MergeTexts(BaseData, OurData, TheirData, Options);
  end;
  if IsBinaryFile then
  begin
    case FOptions.Favor of
      TFavor.Theirs: Result.Id := Theirs.Id;
      TFavor.None:
      begin
        if FOptions.Depth = 0 then
        begin
          // Before the line that tells about the merge
          var Told: string;
          if not FMessages.TryGetValue(Path, Told) then
            Told := '';
          FMessages.AddOrSetValue(
            Path,
            'warning: Cannot merge binary files: ' + Path + ' (' + FOptions.Labels.Ours +
                ' vs. ' + FOptions.Labels.Theirs + ')' + NewLine + Told
          );
        end
        else if Base.Exists then
          Result.Id := Base.Id;
        IsClean := False;
      end;
    end;
    Exit;
  end;
  Result.Id := FObjects.Write(TObjectKind.Blob, Merged.Contents);
  if Merged.Conflicts > 0 then
    IsClean := False;
end;

procedure TTreeMerger.JoinRenames(const OurChanges, TheirChanges: TArray<TChange>);
begin
  var OurRenames := TDictionary<string, string>.Create;
  var TheirRenames := TDictionary<string, string>.Create;
  try
    for var Change in OurChanges do
      if Change.Status = 'R' then
        OurRenames.Add(Change.OldPath, Change.Path);
    for var Change in TheirChanges do
      if Change.Status = 'R' then
        TheirRenames.Add(Change.OldPath, Change.Path);

    var SayMerging: TProc<string, TVersion, TVersion, TVersion> :=
        procedure(Path: string; Base, Ours, Theirs: TVersion)
        begin
          if Ours.IsText and not Ours.Same(Theirs) and (Base.Id <> Ours.Id) and
              (Base.Id <> Theirs.Id) then
            Say(Path, 'Auto-merging ' + Path);
        end;
    var Handle: TProc<string, string, Boolean> :=
        procedure(OldPath, NewPath: string; IsOurs: Boolean)
        begin
          var Old := TripleOf(OldPath);
          var New := TripleOf(NewPath);
          var OtherPath: string;
          var OtherRenamed := TheirRenames.TryGetValue(OldPath, OtherPath);
          if not IsOurs then
            OtherRenamed := OurRenames.TryGetValue(OldPath, OtherPath);
          // A new name under which both sides have the same file is settled, and with it the old
          // name (DECISIONS.md D-15)
          var IsSettled := New.Ours.Exists and New.Ours.Same(New.Theirs);
          if OtherRenamed and not IsSettled then
          begin
            var Target := TripleOf(OtherPath);
            IsSettled := Target.Ours.Exists and Target.Ours.Same(Target.Theirs);
          end;
          if IsSettled then
          begin
            Old.Handled := True;
            Put(OldPath, Default(TVersion), 0);
            Exit;
          end;
          if OtherRenamed then
          begin
            // Each pair is handled once, with ours
            if not IsOurs then
              Exit;
            if OtherPath = NewPath then
            begin
              New.Base := Old.Base;
              New.BasePath := OldPath;
              Old.Base := Default(TVersion);
              Exit;
            end;
            // Two different names
            var Other := TripleOf(OtherPath);
            var Merged := New.Ours;
            if not New.Ours.Same(Other.Theirs) then
            begin
              var IsClean: Boolean;
              SayMerging(OldPath, Old.Base, New.Ours, Other.Theirs);
              Merged := MergeContents(
                OldPath,
                Old.Base,
                New.Ours,
                Other.Theirs,
                OldPath,
                NewPath,
                OtherPath,
                IsClean
              );
            end;
            Say(
              OldPath,
              'CONFLICT (rename/rename): ' + OldPath + ' renamed to ' + NewPath + ' in ' +
                  LabelOf(1) + ' and to ' + OtherPath + ' in ' + LabelOf(2) + '.'
            );
            AddStage(OldPath, 1, Old.Base);
            Put(OldPath, Default(TVersion), 0);
            Old.Handled := True;
            New.Ours := Merged;
            Other.Theirs := Merged;
            if not New.Theirs.Exists then
            begin
              AddStage(NewPath, 2, Merged);
              Put(NewPath, Merged, 1);
              New.Handled := True;
            end;
            if not Other.Ours.Exists then
            begin
              AddStage(OtherPath, 3, Merged);
              Put(OtherPath, Merged, 2);
              Other.Handled := True;
            end;
            Exit;
          end;
          var Kept := Old.Theirs;
          if not IsOurs then
            Kept := Old.Ours;
          var Taken := New.Theirs;
          if not IsOurs then
            Taken := New.Ours;
          // A file that has become a link, or the other way round, counts as deleted, with a new one
          // in its place
          var IsReplaced := Kept.Exists and Old.Base.Exists and (Kept.IsText <> Old.Base.IsText);
          if not Kept.Exists or IsReplaced then
          begin
            var Side := 1;
            if not IsOurs then
              Side := 2;
            if IsReplaced then
              Put(OldPath, Kept, 3 - Side);
            if IsReplaced then
              Say(
                NewPath,
                'CONFLICT (modify/delete): ' + NewPath + ' deleted in ' + LabelOf(3 - Side) +
                    ' and modified in ' + LabelOf(Side) + '.  Version ' + LabelOf(Side) + ' of ' +
                    NewPath + ' left in tree.'
              )
            else
              Say(
                NewPath,
                'CONFLICT (rename/delete): ' + OldPath + ' renamed to ' + NewPath + ' in ' +
                    LabelOf(Side) + ', but deleted in ' + LabelOf(3 - Side) + '.'
              );
            var Mine := New.Ours;
            if not IsOurs then
              Mine := New.Theirs;
            if Taken.Exists then
            begin
              Old.Handled := True;
              if not IsReplaced then
                Put(OldPath, Default(TVersion), 0);
              New.IsConflict := True;
              Exit;
            end;
            if Mine.Same(Old.Base) then
            begin
              AddStage(NewPath, 1, Old.Base);
              AddStage(NewPath, Side + 1, Mine);
              Put(NewPath, Mine, Side);
              New.Handled := True;
            end
            else
            begin
              New.Base := Old.Base;
              New.BasePath := OldPath;
            end;
            Old.Handled := True;
            Exit;
          end;
          if Taken.Exists then
          begin
            // The other side has another file with the new name
            var Mine := New.Ours;
            if not IsOurs then
              Mine := New.Theirs;
            var IsClean := True;
            var Merged := Mine;
            if not Kept.Same(Old.Base) and not Kept.Same(Mine) then
            begin
              SayMerging(OldPath, Old.Base, Mine, Kept);
              if IsOurs then
                Merged := MergeContents(
                  NewPath,
                  Old.Base,
                  Mine,
                  Kept,
                  OldPath,
                  NewPath,
                  OldPath,
                  IsClean
                )
              else
                Merged := MergeContents(
                  NewPath,
                  Old.Base,
                  Kept,
                  Mine,
                  OldPath,
                  OldPath,
                  NewPath,
                  IsClean
                );
            end;
            if not IsClean then
              Say(
                OldPath,
                'CONFLICT (rename involved in collision): rename of ' + OldPath + ' -> ' + NewPath +
                    ' has content conflicts AND collides with another path; this may result in ' +
                    'nested conflict markers.'
              );
            if IsOurs then
              New.Ours := Merged
            else
              New.Theirs := Merged;
            Old.Handled := True;
            Put(OldPath, Default(TVersion), 0);
            Exit;
          end;
          New.Base := Old.Base;
          New.BasePath := OldPath;
          if IsOurs then
          begin
            New.Theirs := Kept;
            New.TheirsPath := OldPath;
          end
          else
          begin
            New.Ours := Kept;
            New.OursPath := OldPath;
          end;
          Old.Handled := True;
          Put(OldPath, Default(TVersion), 0);
        end;

    FMoreMarks := 1;
    for var Change in OurChanges do
      if Change.Status = 'R' then
        Handle(Change.OldPath, Change.Path, True);
    for var Change in TheirChanges do
      if Change.Status = 'R' then
        Handle(Change.OldPath, Change.Path, False);
  finally
    FMoreMarks := 0;
    OurRenames.Free;
    TheirRenames.Free;
  end;
end;

procedure TTreeMerger.Resolve(const Triple: TTriple);
begin
  var Path := Triple.Path;
  var Base := Triple.Base;
  var Ours := Triple.Ours;
  var Theirs := Triple.Theirs;
  if Ours.Same(Theirs) then
  begin
    Put(Path, Ours, 0);
    Exit;
  end;
  if Base.Same(Ours) then
  begin
    Put(Path, Theirs, 2);
    Exit;
  end;
  if Base.Same(Theirs) then
  begin
    Put(Path, Ours, 1);
    Exit;
  end;
  if not Ours.Exists or not Theirs.Exists then
  begin
    // One side has deleted what the other one has changed
    var Side := 1;
    var Kept := Ours;
    if not Ours.Exists then
    begin
      Side := 2;
      Kept := Theirs;
    end;
    Say(
      Path,
      'CONFLICT (modify/delete): ' + Path + ' deleted in ' + LabelOf(3 - Side) +
          ' and modified in ' + LabelOf(Side) + '.  Version ' + LabelOf(Side) + ' of ' + Path +
          ' left in tree.'
    );
    AddStage(Path, 1, Base);
    AddStage(Path, Side + 1, Kept);
    if FOptions.Depth > 0 then
      Put(Path, Base, 0)
    else
      Put(Path, Kept, Side);
    Exit;
  end;
  if (Ours.Mode and $F000) <> (Theirs.Mode and $F000) then
  begin
    // A file and a link: the file gets another name
    var OursName := Path;
    var TheirsName := Path;
    if Ours.IsText then
      OursName := FreeName(Path, 1)
    else
      TheirsName := FreeName(Path, 2);
    Say(
      Path,
      'CONFLICT (distinct types): ' + Path +
          ' had different types on each side; renamed one of them so each can be recorded somewhere.'
    );
    Put(Path, Default(TVersion), 0);
    Put(OursName, Ours, 1);
    Put(TheirsName, Theirs, 2);
    var BaseName := Path;
    if Base.Exists then
      if (Base.Mode and $F000) = (Ours.Mode and $F000) then
        BaseName := OursName
      else
        BaseName := TheirsName;
    AddStage(BaseName, 1, Base);
    AddStage(OursName, 2, Ours);
    AddStage(TheirsName, 3, Theirs);
    Exit;
  end;
  var IsClean: Boolean;
  var UsedBase := Base;
  // A base of another type is no base
  if Base.Exists and ((Base.Mode and $F000) <> (Ours.Mode and $F000)) then
    UsedBase := Default(TVersion);
  var NeedsMerge := (Ours.Id <> Theirs.Id) and
      not (UsedBase.Exists and ((UsedBase.Id = Ours.Id) or (UsedBase.Id = Theirs.Id)));
  if NeedsMerge and Ours.IsText then
    Say(Path, 'Auto-merging ' + Path);
  var Merged := MergeContents(
    Path,
    UsedBase,
    Ours,
    Theirs,
    Triple.BasePath,
    Triple.OursPath,
    Triple.TheirsPath,
    IsClean
  );
  Put(Path, Merged, 0);
  if IsClean then
    Exit;
  var Reason := 'content';
  if not UsedBase.Exists then
    Reason := 'add/add';
  if Ours.Mode = ModeSubmodule then
    Reason := 'submodule';
  Say(Path, 'CONFLICT (' + Reason + '): Merge conflict in ' + Path);
  AddStage(Path, 1, Base);
  AddStage(Path, 2, Ours);
  AddStage(Path, 3, Theirs);
end;

// Whether something is or may come below a path
function TTreeMerger.MayBeDirectory(const Path: string): Boolean;
begin
  Result := FFolders.Contains(Path);
end;

// PATH~LABEL, or with a number when that is taken
function TTreeMerger.FreeName(const Path: string; Side: Integer): string;
begin
  var Base := Path + '~' + LabelOf(Side).Replace('/', '_');
  Result := Base;
  var Number := 0;
  while FFiles.ContainsKey(Result) or MayBeDirectory(Result) do
  begin
    Result := Base + '_' + Number.ToString;
    Inc(Number);
  end;
end;

// A file and a directory cannot have the same name: the file gets another one
procedure TTreeMerger.ResolveBesideDirectory(const Triple: TTriple);
begin
  var Path := Triple.Path;
  var Ours := Triple.Ours;
  var Theirs := Triple.Theirs;
  var Kept := Ours;
  var Side := 1;
  if not Ours.Exists or (Theirs.Exists and Ours.Same(Triple.Base)) then
  begin
    Kept := Theirs;
    Side := 2;
  end;
  var IsDeleted := not Kept.Exists or
      (Ours.Same(Triple.Base) and not Theirs.Exists) or
      (Theirs.Same(Triple.Base) and not Ours.Exists);
  if FFiles.ContainsKey(Path) then
    FFiles.Remove(Path);
  if IsDeleted then
    Exit;
  var IsFolder := False;
  for var Name in FFiles.Keys do
    if Name.StartsWith(Path + '/') then
    begin
      IsFolder := True;
      Break;
    end;
  if not IsFolder then
  begin
    Resolve(Triple);
    Exit;
  end;
  var NewPath := FreeName(Path, Side);
  Say(
    Path,
    'CONFLICT (file/directory): directory in the way of ' + Path + ' from ' + LabelOf(Side) +
        '; moving it to ' + NewPath + ' instead.'
  );
  Triple.Path := NewPath;
  if Ours.Same(Theirs) or Triple.Base.Same(Ours) or Triple.Base.Same(Theirs) then
  begin
    Put(NewPath, Kept, Side);
    AddStage(NewPath, 1, Triple.Base);
    AddStage(NewPath, Side + 1, Kept);
  end
  else
    Resolve(Triple);
end;

// Where a deleted file went matters when the other side has changed or deleted it, or has added
// files to its directory, which may have been renamed
function RelevantFor(const Others: TArray<TChange>): TSourceFilter;
begin
  var Paths: TArray<string> := [];
  var Folders: TArray<string> := [];
  for var Change in Others do
    if Change.Status <> 'A' then
      Paths := Paths + [Change.Path]
    else
    begin
      var Parent := ParentOf(Change.Path);
      while Parent <> '' do
      begin
        Folders := Folders + [Parent];
        Parent := ParentOf(Parent);
      end;
    end;
  Result :=
      function(const Path: string): Boolean
      begin
        for var Item in Paths do
          if Item = Path then
            Exit(True);
        for var Folder in Folders do
          if Path.StartsWith(Folder + '/') then
            Exit(True);
        Result := False;
      end;
end;

constructor TDirectoryRenames.Create;
begin
  inherited Create;
  Targets := TDictionary<string, string>.Create;
  Split := THashSet<string>.Create;
end;

destructor TDirectoryRenames.Destroy;
begin
  Targets.Free;
  Split.Free;
  inherited Destroy;
end;

// A directory counts as renamed when nothing is left in it and most of its files went to one
// other directory
function TTreeMerger.FindDirectoryRenames(
  const Renames: TArray<TChange>;
  const Files: TArray<TFileEntry>
): TDirectoryRenames;
begin
  Result := TDirectoryRenames.Create;
  // By old directory, zero and new directory
  var Counts := TDictionary<string, Integer>.Create;
  var Left := THashSet<string>.Create;
  try
    for var Change in Renames do
    begin
      if Change.Status <> 'R' then
        Continue;
      var Old := ParentOf(Change.OldPath);
      var New := ParentOf(Change.Path);
      // Also the directories above, as long as the names below them are the same
      while (Old <> '') and (Old <> New) do
      begin
        var Key := Old + #0 + New;
        var Count: Integer;
        if not Counts.TryGetValue(Key, Count) then
          Count := 0;
        Counts.AddOrSetValue(Key, Count + 1);
        if (New = '') or (NameOf(Old) <> NameOf(New)) then
          Break;
        Old := ParentOf(Old);
        New := ParentOf(New);
      end;
    end;
    if Counts.Count = 0 then
      Exit;
    for var Item in Files do
    begin
      var Parent := ParentOf(Item.Path);
      while (Parent <> '') and Left.Add(Parent) do
        Parent := ParentOf(Parent);
    end;
    var Best := TDictionary<string, Integer>.Create;
    try
      for var Pair in Counts do
      begin
        var Zero := Pair.Key.IndexOf(#0);
        var Old := Pair.Key.Substring(0, Zero);
        if Left.Contains(Old) then
          Continue;
        var Highest: Integer;
        if not Best.TryGetValue(Old, Highest) then
          Highest := 0;
        if Pair.Value > Highest then
        begin
          Best.AddOrSetValue(Old, Pair.Value);
          Result.Targets.AddOrSetValue(Old, Pair.Key.Substring(Zero + 1));
          Result.Split.Remove(Old);
        end
        else if Pair.Value = Highest then
          Result.Split.Add(Old);
      end;
    finally
      Best.Free;
    end;
    for var Name in Result.Split do
      Result.Targets.Remove(Name);
  finally
    Counts.Free;
    Left.Free;
  end;
end;

// Moves files that one side has added to a directory which the other side has renamed. Files are
// all files of the side that has added them.
procedure TTreeMerger.FollowDirectories(
  var Changes, Renames: TArray<TChange>;
  const Files: TArray<TFileEntry>;
  const OtherChanges: TArray<TChange>;
  const Directories: TDirectoryRenames;
  Side: Integer
);
begin
  if (Directories.Targets.Count = 0) and (Directories.Split.Count = 0) then
    Exit;
  var Known := THashSet<string>.Create;
  var Touched := THashSet<string>.Create;
  // The old path of what one side has renamed
  var Origins := TDictionary<string, string>.Create;
  var Moves := TDictionary<string, string>.Create;
  try
    for var Item in Files do
      Known.Add(Item.Path);
    for var Change in OtherChanges do
      Touched.Add(Change.Path);
    // A rename only matters when the other side has changed the file
    for var Change in Renames do
      if (Change.Status = 'R') and Touched.Contains(Change.OldPath) then
        Origins.Add(Change.Path, Change.OldPath);
    for var I := 0 to High(Changes) do
    begin
      if Changes[I].Status <> 'A' then
        Continue;
      var Path := Changes[I].Path;
      var Folder := ParentOf(Path);
      while (Folder <> '') and not Directories.Targets.ContainsKey(Folder) and
          not Directories.Split.Contains(Folder) do
        Folder := ParentOf(Folder);
      if Folder = '' then
        Continue;
      if Directories.Split.Contains(Folder) then
      begin
        FHasOther := True;
        if not FMessages.ContainsKey(Folder) then
          Say(
            Folder,
            'CONFLICT (directory rename split): Unclear where to rename ' + Folder +
                ' to; it was renamed to multiple other directories, with no destination getting a ' +
                'majority of the files.'
          );
        Continue;
      end;
      var NewPath := JoinPath(Directories.Targets[Folder], Path.Substring(Length(Folder) + 1));
      if Known.Contains(NewPath) then
      begin
        FHasOther := True;
        Say(
          NewPath,
          'CONFLICT (implicit dir rename): Existing file/dir at ' + NewPath +
              ' in the way of implicit directory rename(s) putting the following path(s) there: ' +
              Path + '.'
        );
        Continue;
      end;
      var Origin: string;
      if Origins.TryGetValue(Path, Origin) then
        Say(
          NewPath,
          'CONFLICT (file location): ' + Origin + ' renamed to ' + Path + ' in ' + LabelOf(Side) +
              ', inside a directory that was renamed in ' + LabelOf(3 - Side) +
              ', suggesting it should perhaps be moved to ' + NewPath + '.'
        )
      else
        Say(
          NewPath,
          'CONFLICT (file location): ' + Path + ' added in ' + LabelOf(Side) +
              ' inside a directory that was renamed in ' + LabelOf(3 - Side) +
              ', suggesting it should perhaps be moved to ' + NewPath + '.'
        );
      Changes[I].Path := NewPath;
      Changes[I].OldPath := NewPath;
      Moves.Add(Path, NewPath);
      FMoved.AddOrSetValue(NewPath, Side);
      FMovedFrom.AddOrSetValue(NewPath, Path);
      Put(Path, Default(TVersion), 0);
      if Side = 1 then
        Put(NewPath, VersionOf(Changes[I].NewMode, Changes[I].NewId), 1);
    end;
    for var I := 0 to High(Renames) do
    begin
      var NewPath: string;
      if not Moves.TryGetValue(Renames[I].Path, NewPath) then
        Continue;
      if (Renames[I].Status = 'R') and not Origins.ContainsKey(Renames[I].Path) then
      begin
        Renames[I].Status := 'A';
        Renames[I].OldPath := NewPath;
      end;
      Renames[I].Path := NewPath;
    end;
  finally
    Known.Free;
    Touched.Free;
    Origins.Free;
    Moves.Free;
  end;
end;

function TTreeMerger.Run(const Base, Ours, Theirs: TOid): TTreeMerge;
begin
  Result := TTreeMerge.Create;
  var OurChanges := DiffTrees(FObjects, Base, Ours);
  var TheirChanges := DiffTrees(FObjects, Base, Theirs);
  var OurFiles := FlattenTree(FObjects, Ours);
  for var Item in OurFiles do
  begin
    FFiles.Add(Item.Path, VersionOf(Item.Mode, Item.Id));
    FSides.Add(Item.Path, 1);
  end;
  var Score := FOptions.Choices.RenameScore;
  if Score = 0 then
    Score := DefaultRenameScore;
  var OurRenames := DetectRenames(
    FObjects,
    OurChanges,
    Score,
    False,
    RelevantFor(TheirChanges),
    nil,
    False
  );
  var TheirRenames := DetectRenames(
    FObjects,
    TheirChanges,
    Score,
    False,
    RelevantFor(OurChanges),
    nil,
    False
  );
  if FOptions.Depth = 0 then
  begin
    var TheirFiles := FlattenTree(FObjects, Theirs);
    var OurDirectories := FindDirectoryRenames(OurRenames, OurFiles);
    var TheirDirectories := FindDirectoryRenames(TheirRenames, TheirFiles);
    // What both sides have renamed says nothing about new files
    for var Name in OurDirectories.Targets.Keys.ToArray do
      if TheirDirectories.Targets.ContainsKey(Name) then
      begin
        OurDirectories.Targets.Remove(Name);
        TheirDirectories.Targets.Remove(Name);
      end;
    var OldChanges := Copy(OurChanges, 0, Length(OurChanges));
    FollowDirectories(OurChanges, OurRenames, OurFiles, TheirChanges, TheirDirectories, 1);
    FollowDirectories(TheirChanges, TheirRenames, TheirFiles, OldChanges, OurDirectories, 2);
  end;
  LoadChanges(OurChanges, True);
  LoadChanges(TheirChanges, False);
  JoinRenames(OurRenames, TheirRenames);
  var Paths := FTriples.Keys.ToArray;
  TArray.Sort<string>(Paths);
  var AddFolders: TProc<string> :=
      procedure(Path: string)
      begin
        var Parent := ParentOf(Path);
        while (Parent <> '') and FFolders.Add(Parent) do
          Parent := ParentOf(Parent);
      end;
  for var Path in FFiles.Keys do
    AddFolders(Path);
  for var Path in Paths do
    if FTriples[Path].Theirs.Exists then
      AddFolders(Path);
  for var Path in Paths do
    if not FTriples[Path].Handled and not MayBeDirectory(Path) then
      Resolve(FTriples[Path]);
  // From the deepest one on: what is below a path has to be known
  for var I := High(Paths) downto 0 do
    if not FTriples[Paths[I]].Handled and MayBeDirectory(Paths[I]) then
      ResolveBesideDirectory(FTriples[Paths[I]]);

  for var Pair in FTriples do
    if Pair.Value.IsConflict and not FStages.ContainsKey(Pair.Key) then
    begin
      AddStage(Pair.Key, 2, Pair.Value.Ours);
      AddStage(Pair.Key, 3, Pair.Value.Theirs);
    end;
  // The user has to confirm where a file was moved to
  for var Pair in FMoved do
    if FFiles.ContainsKey(Pair.Key) and not FStages.ContainsKey(Pair.Key) then
    begin
      var Triple := FTriples[Pair.Key];
      AddStage(Pair.Key, 1, Triple.Base);
      AddStage(Pair.Key, 2, Triple.Ours);
      AddStage(Pair.Key, 3, Triple.Theirs);
    end;
  Result.HasOther := FHasOther;

  var Index := TIndex.Create('', '');
  for var Pair in FFiles do
    Index.Put(MakeEntry(Pair.Key, Pair.Value.Mode, Pair.Value.Id));
  Result.Tree := WriteTreeOf(Index, FObjects);
  var Conflicted := FStages.Keys.ToArray;
  TArray.Sort<string>(Conflicted);
  Result.Conflicted := Conflicted;
  for var Path in Conflicted do
    Result.Stages := Result.Stages + FStages[Path];
  var Spoken := FMessages.Keys.ToArray;
  TArray.Sort<string>(Spoken);
  for var Path in Spoken do
    Result.Messages := Result.Messages + [FMessages[Path]];
  Result.MessagePaths := Spoken;
  if Length(FSubmodulePaths) > 0 then
    Result.Messages := Result.Messages +
        [
          'Recursive merging with submodules currently only supports trivial cases.'#10 +
              'Please manually handle the merging of each conflicted submodule.'#10 +
              'This can be accomplished with the following steps:'#10 +
              string.Join('', FSubmoduleAdvice) +
              ' - come back to superproject and run:'#10#10'      git add ' +
              string.Join(' ', FSubmodulePaths) +
              #10#10'   to record the above merge or update'#10 +
              ' - resolve any other conflicts in the superproject'#10 +
              ' - commit the resulting index in the superproject'#10
        ];
end;

{ Subtrees }

// The entry of a tree at a path, or zero
function TreeAt(const Objects: TObjectStore; const Tree: TOid; const Path: string): TOid;
begin
  Result := Tree;
  for var Part in Path.Split(['/']) do
  begin
    if Part = '' then
      Continue;
    var Next := TOid.Zero;
    for var Entry in Objects.ReadTree(Result) do
      if (Entry.Name = Part) and Entry.IsTree then
        Next := Entry.Id;
    if Next.IsZero then
      Exit(Next);
    Result := Next;
  end;
end;

// The tree with another one in place of a directory
function Splice(const Objects: TObjectStore; const Tree, New: TOid; const Path: string): TOid;
begin
  if Path = '' then
    Exit(New);
  var Name := Path;
  var Rest := '';
  if Path.Contains('/') then
  begin
    Name := Path.Substring(0, Path.IndexOf('/'));
    Rest := Path.Substring(Path.IndexOf('/') + 1);
  end;
  var Entries: TArray<TTreeEntry> := [];
  var Old := EmptyTree;
  for var Entry in Objects.ReadTree(Tree) do
    if Entry.Name <> Name then
      Entries := Entries + [Entry]
    else if Entry.IsTree then
      Old := Entry.Id;
  var Item := Default(TTreeEntry);
  Item.Mode := ModeTree;
  Item.Name := Name;
  Item.Id := Splice(Objects, Old, New, Rest);
  Entries := Entries + [Item];
  SortTree(Entries);
  Result := Objects.Write(TObjectKind.Tree, BuildTree(Entries));
end;

// How much two directories look like the same one
function Likeness(const Objects: TObjectStore; const A, B: TOid): Integer;
begin
  Result := 0;
  var Others := TDictionary<string, TTreeEntry>.Create;
  try
    for var Entry in Objects.ReadTree(A) do
      Others.Add(Entry.Name, Entry);
    Dec(Result, Others.Count);
    for var Entry in Objects.ReadTree(B) do
    begin
      var Other: TTreeEntry;
      if not Others.TryGetValue(Entry.Name, Other) or (Other.IsTree <> Entry.IsTree) then
        Dec(Result)
      else if Other.Id = Entry.Id then
        Inc(Result, 6)
      else
        Inc(Result, 3);
    end;
  finally
    Others.Free;
  end;
end;

// The directory of a tree that is most like the other tree, when it is more so than the top
function FindLikeness(
  const Objects: TObjectStore;
  const Tree, Other: TOid;
  out Path: string
): Integer;
const
  MaxDepth = 4;
begin
  var Best := Likeness(Objects, Tree, Other);
  var Found := '';
  var Look: TProc<TOid, string, Integer> := nil;
  Look :=
      procedure(Id: TOid; Folder: string; Depth: Integer)
      begin
        for var Entry in Objects.ReadTree(Id) do
        begin
          if not Entry.IsTree then
            Continue;
          var Name := JoinPath(Folder, Entry.Name);
          var Score := Likeness(Objects, Entry.Id, Other);
          if Score > Best then
          begin
            Best := Score;
            Found := Name;
          end;
          if Depth < MaxDepth then
            Look(Entry.Id, Name, Depth + 1);
        end;
      end;
  Look(Tree, '', 1);
  Path := Found;
  Result := Best;
end;

// The other tree in the shape of ours: moved into a directory, or taken out of one
function ShiftTree(
  const Objects: TObjectStore;
  const Ours, Other: TOid;
  const Path: string
): TOid;
begin
  if Path <> '' then
  begin
    var Name := Path.TrimRight(['/']);
    var Mine := TreeAt(Objects, Ours, Name);
    var Yours := TreeAt(Objects, Other, Name);
    var Best := -MaxInt;
    if not Mine.IsZero and not Yours.IsZero then
      // Both have it: they may be of the same shape already
      Best := Likeness(Objects, Ours, Other);
    Result := Other;
    if not Mine.IsZero and (Likeness(Objects, Mine, Other) > Best) then
    begin
      Best := Likeness(Objects, Mine, Other);
      Result := Splice(Objects, Ours, Other, Name);
    end;
    if not Yours.IsZero and (Likeness(Objects, Ours, Yours) > Best) then
      Result := Yours;
    Exit;
  end;
  var Inside: string;
  var Outside: string;
  var InScore := FindLikeness(Objects, Ours, Other, Inside);
  var OutScore := FindLikeness(Objects, Other, Ours, Outside);
  if (Inside <> '') and (InScore >= OutScore) then
    Exit(Splice(Objects, Ours, Other, Inside));
  if Outside <> '' then
    Exit(TreeAt(Objects, Other, Outside));
  Result := Other;
end;

function MergeTrees(
  const Objects: TObjectStore;
  const Base, Ours, Theirs: TOid;
  const Options: TMergeOptions
): TTreeMerge;
begin
  var OldTree := Base;
  var TheirTree := Theirs;
  if Options.Choices.Subtree then
  begin
    OldTree := ShiftTree(Objects, Ours, Base, Options.Choices.SubtreePath);
    TheirTree := ShiftTree(Objects, Ours, Theirs, Options.Choices.SubtreePath);
  end;
  Result := TTreeMerger.Create(Objects, Options).Run(OldTree, Ours, TheirTree);
  Result.HasNoNews := OldTree = TheirTree;
end;

type
  // A commit, or the result of merging merge bases, with what it comes from
  TVirtualCommit = class(TRefObject)
  public
    Tree: TOid;
    Commits: TArray<TOid>;
  end;

function MergeVirtual(
  const Objects: TObjectStore;
  const Bases: TArray<TOid>;
  Depth: Integer
): TOid; forward;

function BaseTree(
  const Objects: TObjectStore;
  const Ours, Theirs: TArray<TOid>;
  Depth: Integer
): TOid;
begin
  // The best common ancestors of the groups
  var Found := TVec<TOid>.Create;
  var Seen := THashSet<TOid>.Create;
  try
    for var A in Ours do
      for var B in Theirs do
        for var Id in MergeBases(Objects, A, B) do
          if Seen.Add(Id) then
            Found.Add(Id);
  finally
    Seen.Free;
  end;
  var Bases: TArray<TOid> := [];
  for var Id in Found.ToArray do
  begin
    var IsBest := True;
    for var Other in Found.ToArray do
      if (Other <> Id) and IsAncestor(Objects, Id, Other) then
        IsBest := False;
    if IsBest then
      Bases := Bases + [Id];
  end;
  if Length(Bases) = 0 then
    Exit(EmptyTree);
  if Length(Bases) = 1 then
    Exit(Objects.ReadCommit(Bases[0]).Tree);
  Result := MergeVirtual(Objects, Bases, Depth + 1);
end;

function MergeVirtual(const Objects: TObjectStore; const Bases: TArray<TOid>; Depth: Integer): TOid;
begin
  // The oldest first
  var Sorted := Copy(Bases, 0, Length(Bases));
  for var I := 0 to High(Sorted) div 2 do
    Exchange(Sorted, I, High(Sorted) - I);
  var Current := TVirtualCommit.Create;
  Current.Tree := Objects.ReadCommit(Sorted[0]).Tree;
  Current.Commits := [Sorted[0]];
  for var I := 1 to High(Sorted) do
  begin
    var Options := Default(TMergeOptions);
    Options.Depth := Depth;
    Options.Labels.Ours := 'Temporary merge branch 1';
    Options.Labels.Theirs := 'Temporary merge branch 2';
    Options.Labels.Base := 'merged common ancestors';
    var Base := BaseTree(Objects, Current.Commits, [Sorted[I]], Depth);
    var Merged := MergeTrees(
      Objects,
      Base,
      Current.Tree,
      Objects.ReadCommit(Sorted[I]).Tree,
      Options
    );
    Current.Tree := Merged.Tree;
    Current.Commits := Current.Commits + [Sorted[I]];
  end;
  Result := Current.Tree;
end;

function MergeCommits(
  const Objects: TObjectStore;
  const Ours, Theirs: TOid;
  const Options: TMergeOptions
): TTreeMerge;
begin
  Result := MergeTrees(
    Objects,
    BaseTree(Objects, [Ours], [Theirs], 0),
    Objects.ReadCommit(Ours).Tree,
    Objects.ReadCommit(Theirs).Tree,
    Options
  );
end;

end.
