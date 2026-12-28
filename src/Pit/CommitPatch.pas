unit Pit.CommitPatch;

// Commits as patches: which ones a command means, their changes as text, and patch IDs
// (git-patch-id).

interface

uses
  Pit.Base,
  Pit.Changes,
  Pit.History,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Patch,
  Pit.PathSpec,
  Pit.Repo,
  Pit.Revisions,
  System.SysUtils;

// Splits the free arguments into names of commits and paths. Raises for one that is neither
procedure SplitRevisions(const Repo: TRepo; const Args: TArgs; out Names, Paths: TArray<string>);
function RevisionsOf(const Repo: TRepo; const Names: TArray<string>): TRevisionSet;

// The changes against the first parent, with renames unless RenameScore is 0
function ChangesOf(
  const Repo: TRepo;
  const Commit: TCommit;
  const Spec: TPathSpec = nil;
  RenameScore: Integer = 0
): TArray<TChange>;
// Leaves out commits that change nothing at the paths
function TouchesPaths(const Repo: TRepo; const Spec: TPathSpec): TFunc<TCommit, Boolean>;

// For DiffTrees; nil when there are no paths
function PathFilterOf(const Spec: TPathSpec): TPathFilter;
// Whether two trees have the same files at the paths
function SameAtPaths(
  const Repo: TRepo;
  const OldTree, NewTree: TOid;
  const Spec: TPathSpec
): Boolean;

// The lines ShowChanges writes; with Binary also patches of binary files
function ChangesText(
  const Repo: TRepo;
  const Changes: TArray<TChange>;
  const Options: TShowOptions;
  Binary: Boolean = False
): TBytes;

type
  TPatchIdMode = (Stable, Unstable, Verbatim);

  TPatchId = record
    Id: TOid;
    // Of the line `commit ID` or `From ID` before the patch, or zero
    Commit: TOid;
  end;

// The IDs of the patches in a text
function PatchIds(const Data: TBytes; Mode: TPatchIdMode): TArray<TPatchId>;
// Zero for a commit without changes
function PatchIdOf(const Repo: TRepo; const Commit: TCommit): TOid;

implementation

uses
  Pit.Diff,
  Pit.Files,
  Pit.PatchText;

procedure SplitRevisions(const Repo: TRepo; const Args: TArgs; out Names, Paths: TArray<string>);
begin
  Names := [];
  Paths := Args.AfterDashes;
  for var I := 0 to High(Args.Free) do
  begin
    var Text := Args.Free[I];
    var Probe := Default(TRevisionSet);
    if TryAddRevision(Repo, Text, Probe) then
    begin
      Names := Names + [Text];
      Continue;
    end;
    if Args.HasDashes then
      raise EPit.CreateFmt('bad revision ''%s''', [Text]);
    for var Path in Copy(Args.Free, I, Length(Args.Free)) do
    begin
      if (Repo.WorkTree = '') or
          not StateOf(Repo.FullPath(RepoPath(Repo, Path))).Exists and (Path.IndexOf('*') < 0) then
        raise UnknownRevision(Path);
      Paths := Paths + [Path];
    end;
    Exit;
  end;
end;

function RevisionsOf(const Repo: TRepo; const Names: TArray<string>): TRevisionSet;
begin
  Result := Default(TRevisionSet);
  for var Name in Names do
    if not TryAddRevision(Repo, Name, Result) then
      raise UnknownRevision(Name);
end;

function PathFilterOf(const Spec: TPathSpec): TPathFilter;
begin
  if (Spec = nil) or Spec.IsEmpty then
    Exit(nil);
  Result :=
      function(const Path: string; IsDirectory: Boolean): Boolean
      begin
        if IsDirectory then
          Result := Spec.CanMatchBelow(Path)
        else
          Result := Spec.Matches(Path);
      end;
end;

function ChangesOf(
  const Repo: TRepo;
  const Commit: TCommit;
  const Spec: TPathSpec;
  RenameScore: Integer
): TArray<TChange>;
begin
  var OldTree := TOid.Zero;
  if Length(Commit.Parents) > 0 then
    OldTree := Repo.Objects.ReadCommit(Commit.Parents[0]).Tree;
  Result := DiffTrees(Repo.Objects, OldTree, Commit.Tree, PathFilterOf(Spec));
  if RenameScore > 0 then
    Result := DetectRenames(Repo.Objects, Result, RenameScore);
end;

function TouchesPaths(const Repo: TRepo; const Spec: TPathSpec): TFunc<TCommit, Boolean>;
begin
  if (Spec = nil) or Spec.IsEmpty then
    Exit(nil);
  Result :=
      function(Commit: TCommit): Boolean
      begin
        Result := Length(ChangesOf(Repo, Commit, Spec)) > 0;
      end;
end;

function SameAtPaths(
  const Repo: TRepo;
  const OldTree, NewTree: TOid;
  const Spec: TPathSpec
): Boolean;
begin
  Result := (OldTree = NewTree) or
      (Length(DiffTrees(Repo.Objects, OldTree, NewTree, PathFilterOf(Spec))) = 0);
end;

function SideData(const Repo: TRepo; Mode: Integer; const Id: TOid): TBytes;
begin
  Result := [];
  if (Mode <> 0) and (Mode <> ModeSubmodule) and not Id.IsZero then
    Result := Repo.Objects.ReadBlob(Id);
end;

function ChangesText(
  const Repo: TRepo;
  const Changes: TArray<TChange>;
  const Options: TShowOptions;
  Binary: Boolean
): TBytes;
begin
  if not Binary or not Options.Patch then
  begin
    BeginCapture;
    ShowChanges(Repo, Changes, Options);
    Exit(EndCapture);
  end;
  var Target := TByteBuilder.Create;
  var Rest := Options;
  Rest.Patch := False;
  if Rest.HasAny then
  begin
    Target.Add(ChangesText(Repo, Changes, Rest));
    if Target.Size > 0 then
      Target.AddText(NewLine);
  end;
  var OnlyPatch := TShowOptions.Default;
  OnlyPatch.Patch := True;
  OnlyPatch.Context := Options.Context;
  OnlyPatch.FullIndex := Options.FullIndex;
  for var Change in Changes do
  begin
    var Old := SideData(Repo, Change.OldMode, Change.OldId);
    var New := SideData(Repo, Change.NewMode, Change.NewId);
    if (Change.OldId = Change.NewId) or not IsBinary(Old) and not IsBinary(New) then
    begin
      Target.Add(ChangesText(Repo, [Change], OnlyPatch));
      Continue;
    end;
    var Full := OnlyPatch;
    Full.FullIndex := True;
    // The last line only says that the files differ
    var Lines := Chomp(TextOf(ChangesText(Repo, [Change], Full))).Split([NewLine]);
    if Lines[High(Lines)].StartsWith('Binary files ') then
      Target.AddText(
        string.Join(NewLine, Copy(Lines, 0, High(Lines))) + NewLine + BinaryPatchText(Old, New)
      )
    else
      Target.AddText(string.Join(NewLine, Lines) + NewLine);
  end;
  Result := Target.ToBytes;
end;

{ Patch IDs }

type
  // The ID of one patch: the hashes of its files, added up as numbers when it is stable
  TPatchSum = class(TRefObject)
  private
    FMode: TPatchIdMode;
    FSum: TBytes;
    FHasher: THasher;
    FHasFile: Boolean;
  public
    Commit: TOid;
    HasAny: Boolean;
    constructor Create(AMode: TPatchIdMode);
    procedure Add(const Line: string);
    procedure EndFile;
    function Id: TOid;
  end;

constructor TPatchSum.Create(AMode: TPatchIdMode);
begin
  inherited Create;
  FMode := AMode;
  SetLength(FSum, OidSize);
  FHasher := THasher.Create;
end;

procedure TPatchSum.Add(const Line: string);
begin
  var Text := Line;
  if FMode <> TPatchIdMode.Verbatim then
  begin
    Text := '';
    for var C in Line do
      if not CharInSet(C, [' ', #9, #10, #11, #12, #13]) then
        Text := Text + C;
  end;
  if Text <> '' then
    FHasher.Update(FromLossless(Text, False));
  HasAny := True;
  FHasFile := True;
end;

procedure TPatchSum.EndFile;
begin
  if not FHasFile or (FMode = TPatchIdMode.Unstable) then
    Exit;
  FHasFile := False;
  var Digest := FHasher.Bytes;
  FHasher := THasher.Create;
  var Carry := 0;
  for var I := 0 to High(FSum) do
  begin
    Carry := Carry + FSum[I] + Digest[I];
    FSum[I] := Carry and 255;
    Carry := Carry shr 8;
  end;
end;

function TPatchSum.Id: TOid;
begin
  if FMode = TPatchIdMode.Unstable then
    Exit(FHasher.Id);
  EndFile;
  Result := TOid.FromBytes(FSum, 0);
end;

function PatchIds(const Data: TBytes; Mode: TPatchIdMode): TArray<TPatchId>;
begin
  var Found := TVec<TPatchId>.Create;
  var Sum := TPatchSum.Create(Mode);
  var NextCommit := TOid.Zero;
  var Finish: TProc :=
      procedure
      begin
        if Sum.HasAny then
        begin
          var Item := Default(TPatchId);
          Item.Id := Sum.Id;
          Item.Commit := Sum.Commit;
          Found.Add(Item);
        end;
        Sum := TPatchSum.Create(Mode);
        Sum.Commit := NextCommit;
      end;
  var Text := ToLossless(Data, False);
  var InHeader := False;
  var OldLeft := 0;
  var NewLeft := 0;
  var OldId := '';
  var NewId := '';
  for var Item in Text.Split([NewLine]) do
  begin
    var Line := Item + NewLine;
    if (OldLeft > 0) or (NewLeft > 0) then
    begin
      if Line.StartsWith('\') then
      begin
        if Mode = TPatchIdMode.Verbatim then
          Sum.Add(Line);
        Continue;
      end;
      if Line.StartsWith(' ') or Line.StartsWith('-') or (Item = '') then
        Dec(OldLeft);
      if Line.StartsWith(' ') or Line.StartsWith('+') or (Item = '') then
        Dec(NewLeft);
      Sum.Add(Line);
      Continue;
    end;
    if Line.StartsWith('\') then
    begin
      if (Mode = TPatchIdMode.Verbatim) and Sum.HasAny and not InHeader then
        Sum.Add(Line);
      Continue;
    end;
    if Line.StartsWith('commit ') or Line.StartsWith('From ') then
    begin
      var Id: TOid;
      if TOid.TryParse(Line.Substring(Line.IndexOf(' ') + 1, HexSize), Id) then
      begin
        NextCommit := Id;
        Finish();
        InHeader := False;
        Continue;
      end;
    end;
    if Line.StartsWith('diff ') then
    begin
      Sum.EndFile;
      InHeader := True;
      OldId := '';
      NewId := '';
      Sum.Add(Line);
      Continue;
    end;
    if not Sum.HasAny then
      Continue;
    if Line.StartsWith('@@ -') then
    begin
      InHeader := False;
      var Words := Line.Split([' ']);
      var CountOf: TFunc<string, Integer> :=
          function(Range: string): Integer
          begin
            var Comma := Range.IndexOf(',');
            if Comma < 0 then
              Exit(1);
            Result := StrToIntDef(Range.Substring(Comma + 1), 0);
          end;
      OldLeft := CountOf(Words[1]);
      NewLeft := CountOf(Words[2]);
      Continue;
    end;
    if not InHeader then
      Continue;
    if Line.StartsWith('index ') then
    begin
      var Words := Item.Substring(6).Split([' ']);
      var Dots := Words[0].IndexOf('..');
      if Dots > 0 then
      begin
        OldId := Words[0].Substring(0, Dots);
        NewId := Words[0].Substring(Dots + 2);
      end;
      Continue;
    end;
    if Line.StartsWith('Binary files ') or Line.StartsWith('GIT binary patch') then
    begin
      // The names of the contents stand for them
      Sum.Add(OldId + NewId);
      InHeader := False;
      Continue;
    end;
    if (Item = '') or not CharInSet(Item[1], ['a'..'z', '-', '+']) then
      InHeader := False
    else
      Sum.Add(Line);
  end;
  Finish();
  Result := Found.ToArray;
end;

function PatchIdOf(const Repo: TRepo; const Commit: TCommit): TOid;
begin
  var Options := TShowOptions.Default;
  Options.Patch := True;
  Options.FullIndex := True;
  var Found := PatchIds(
    ChangesText(Repo, ChangesOf(Repo, Commit), Options),
    TPatchIdMode.Stable
  );
  if Length(Found) = 0 then
    Exit(TOid.Zero);
  Result := Found[0].Id;
end;

end.
