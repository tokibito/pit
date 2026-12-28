unit Pit.PatchId;

// Finds commits that make the same changes (git-patch-id).

interface

uses
  Pit.Objects,
  Pit.Repo;

// A name for the changes of a commit that does not depend on where they are in the files
function PatchId(const Repo: TRepo; const Commit: TCommit): string;

implementation

uses
  Pit.Base,
  Pit.Changes,
  Pit.Diff,
  Pit.Oid,
  System.Hash,
  System.SysUtils;

function PatchId(const Repo: TRepo; const Commit: TCommit): string;
begin
  var Hash := THashSHA1.Create;
  var OldTree := TOid.Zero;
  if Length(Commit.Parents) > 0 then
    OldTree := Repo.Objects.ReadCommit(Commit.Parents[0]).Tree;
  for var Change in DiffTrees(Repo.Objects, OldTree, Commit.Tree) do
  begin
    // The mode only counts for files that are new or gone
    var Modes := '';
    if (Change.OldMode = 0) or (Change.NewMode = 0) then
      Modes := Change.OldMode.ToString + ' ' + Change.NewMode.ToString;
    Hash.Update(BytesOf(Change.Path + #0 + Modes + #0));
    if (Change.OldMode = ModeSubmodule) or (Change.NewMode = ModeSubmodule) then
    begin
      Hash.Update(BytesOf(Change.OldId.ToHex + Change.NewId.ToHex));
      Continue;
    end;
    var Old: TBytes := [];
    if Change.OldMode <> 0 then
      Old := Repo.Objects.ReadBlob(Change.OldId);
    var New: TBytes := [];
    if Change.NewMode <> 0 then
      New := Repo.Objects.ReadBlob(Change.NewId);
    if IsBinary(Old) or IsBinary(New) then
    begin
      Hash.Update(BytesOf(Change.OldId.ToHex + Change.NewId.ToHex));
      Continue;
    end;
    var Target := TByteBuilder.Create;
    WriteUnified(Target, CompareTexts(Old, New), 3);
    for var Line in ToLossless(Target.ToBytes, False).Split([NewLine]) do
      if not Line.StartsWith('@@') then
        Hash.Update(BytesOf(Line.Replace(' ', '').Replace(#9, '') + NewLine));
  end;
  Result := Hash.HashAsString;
end;

end.
