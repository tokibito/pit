unit Pit.Rewrites;

// Changes that amount to a new file (git-diff, `--break-rewrites`; gitdiffcore, "diffcore-break").

interface

uses
  Pit.Base,
  Pit.Changes,
  Pit.Repo;

// Takes files of which more than Percent was changed apart: they are deleted and made again, so
// that the search for renames sees both sides. The old side of a file that has lost less than
// Needed percent only counts for copies
function BreakRewrites(
  const Repo: TRepo;
  const Changes: TArray<TChange>;
  Percent, Needed: Integer;
  ForCopies: Boolean;
  const ReadNew, ReadOld: TContentReader
): TArray<TChange>;
// Puts them together again after that search. Broken are the changes before BreakRewrites. Those
// that have lost at least Percent of the old contents get a score, which tells that they are to be
// shown as rewritten.
function JoinRewrites(
  const Repo: TRepo;
  const Broken, Changes: TArray<TChange>;
  Percent: Integer;
  const ReadNew, ReadOld: TContentReader
): TArray<TChange>;

implementation

uses
  Pit.Files,
  Pit.Objects,
  Pit.Oid,
  Pit.Patch,
  System.Generics.Collections,
  System.Math;

const
  // Smaller files are never broken
  LeastSize = 400;

function BreakRewrites(
  const Repo: TRepo;
  const Changes: TArray<TChange>;
  Percent, Needed: Integer;
  ForCopies: Boolean;
  const ReadNew, ReadOld: TContentReader
): TArray<TChange>;
begin
  Result := [];
  for var Change in Changes do
  begin
    var IsBroken := False;
    var IsSource := False;
    if (Change.Status = 'M') and (Change.OldId <> Change.NewId) and
        (Change.OldMode <> ModeSubmodule) and (Change.OldMode <> ModeLink) then
    begin
      var Contents := LoadContents(Repo, Change, ReadNew, ReadOld);
      var Size := Min(Length(Contents.Old), Length(Contents.New));
      if (Max(Length(Contents.Old), Length(Contents.New)) >= LeastSize) and (Size > 0) then
      begin
        var Extent := ExtentOf(Contents.Old, Contents.New);
        IsBroken := Int64(Extent.Removed + Extent.Added) * 100 >= Int64(Percent) * Size;
        IsSource := ForCopies or
            (Extent.Removed * 100 >= Int64(Needed) * Length(Contents.Old));
      end;
    end;
    if not IsBroken then
    begin
      Result := Result + [Change];
      Continue;
    end;
    var Old := Change;
    Old.Status := 'D';
    Old.NewMode := 0;
    Old.NewId := TOid.Zero;
    var New := Change;
    New.Status := 'A';
    New.OldMode := 0;
    New.OldId := TOid.Zero;
    if IsSource then
      Result := Result + [Old];
    Result := Result + [New];
  end;
end;

// Not used for a rename from another file
function IsNewHalf(const Change: TChange): Boolean;
begin
  Result := (Change.Status = 'A') or
      ((Change.Status = 'R') or (Change.Status = 'C')) and (Change.Path = Change.OldPath);
end;

function JoinRewrites(
  const Repo: TRepo;
  const Broken, Changes: TArray<TChange>;
  Percent: Integer;
  const ReadNew, ReadOld: TContentReader
): TArray<TChange>;
begin
  // The new halves that are left, by path
  var News := THashSet<string>.Create;
  var Whole := TDictionary<string, TChange>.Create;
  try
    for var Change in Broken do
      if Change.Status = 'M' then
        Whole.Add(Change.Path, Change);
    for var Change in Changes do
      if Whole.ContainsKey(Change.Path) then
        if IsNewHalf(Change) then
          News.Add(Change.Path);
    Result := [];
    for var Item in Changes do
    begin
      var Change := Item;
      // A file whose new half is left is still there: others are only copies of it
      if (Change.Status = 'R') and (Change.OldPath <> Change.Path) and
          News.Contains(Change.OldPath) then
        Change.Status := 'C';
      // What was there before is of no interest any more
      if (Change.Status = 'D') and Whole.ContainsKey(Change.Path) then
        Continue;
      if IsNewHalf(Change) and News.Contains(Change.Path) then
      begin
        Change := Whole[Change.Path];
        Change.IsKnown := True;
        var Contents := LoadContents(Repo, Change, ReadNew, ReadOld);
        var Extent := ExtentOf(Contents.Old, Contents.New);
        if Int64(Extent.Removed) * 100 >= Int64(Percent) * Length(Contents.Old) then
          Change.Score := Integer(Int64(Extent.Removed) * 100 div Length(Contents.Old));
      end;
      Result := Result + [Change];
    end;
    SortChanges(Result);
  finally
    News.Free;
    Whole.Free;
  end;
end;

end.
