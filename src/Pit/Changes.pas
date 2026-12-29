unit Pit.Changes;

// Lists of changed files: between trees, a tree and the index, and with renames.

interface

uses
  Pit.Base,
  Pit.Index,
  Pit.Objects,
  Pit.Oid,
  System.SysUtils;

type
  TFileEntry = record
    Path: string;
    Mode: Integer;
    Id: TOid;
  end;

  TChange = record
    // A, D, M, T, R, C or U
    Status: Char;
    Path: string;
    // Of a rename or a copy
    OldPath: string;
    OldMode, NewMode: Integer;
    OldId, NewId: TOid;
    // Percent of a rename. A change (`M`) with a score is a file that was written anew
    Score: Integer;
    // The contents were compared, so that NewId is the one of a file in the work tree
    IsKnown: Boolean;
    function IsRewrite: Boolean;
    // Of a submodule in the work tree: a sum of the constants below
    Dirt: Integer;
  end;

const
  DefaultRenameScore = 50;
  DirtCommits = 1;
  DirtModified = 2;
  DirtUntracked = 4;

// The files of a tree in the order of the index
function FlattenTree(const Objects: TObjectStore; const Tree: TOid): TArray<TFileEntry>;
function IndexFiles(const Index: TIndex): TArray<TFileEntry>;

type
  // Whether a file, or something below a directory, is of interest
  TPathFilter = reference to function(const Path: string; IsDirectory: Boolean): Boolean;

function DiffTrees(
  const Objects: TObjectStore;
  const OldTree, NewTree: TOid;
  const Filter: TPathFilter = nil
): TArray<TChange>;
function DiffFiles(const OldFiles, NewFiles: TArray<TFileEntry>): TArray<TChange>;
function DiffTreeIndex(const Objects: TObjectStore; const Tree: TOid; const Index: TIndex): TArray<
  TChange
>;
procedure SortChanges(var Changes: TArray<TChange>);

type
  // Whether it matters where a deleted file went
  // Gives the new contents of a change that is not in the object database
  TContentReader = reference to function(const Change: TChange): TBytes;
  TSourceFilter = reference to function(const Path: string): Boolean;

// Joins deleted and added files that are alike to renames. Empty files count only when
// RenameEmpty is set. Only the sources Relevant accepts are compared by contents; files that are
// exactly the same are always found. Submodules are only joined when they have the same commit.
function DetectRenames(
  const Objects: TObjectStore;
  const Changes: TArray<TChange>;
  MinScore: Integer = DefaultRenameScore;
  RenameEmpty: Boolean = True;
  const Relevant: TSourceFilter = nil;
  const ReadNew: TContentReader = nil;
  WithSubmodules: Boolean = True
): TArray<TChange>;

// As DetectRenames, but files that are still there can also be a source of others (`C`). More are
// sources besides those of the changes.
function DetectCopies(
  const Objects: TObjectStore;
  const Changes: TArray<TChange>;
  const More: TArray<TFileEntry>;
  MinScore: Integer;
  const ReadNew: TContentReader = nil
): TArray<TChange>;
// In a partial clone, gets the contents of all the files in one go
procedure PrefetchChanges(
  const Objects: TObjectStore;
  const Changes: TArray<TChange>;
  WithNew: Boolean
);

// M, or T when a file became a link or the other way round
function StatusOf(OldMode, NewMode: Integer): Char;

// How much of the contents is the same, from 0 to MaxSimilarity
function Similarity(const A, B: TBytes): Integer;

// The bytes that were removed from the old and added to the new contents
function DamageOf(const Old, New: TBytes): Int64;
type
  TExtent = record
    Removed, Added: Int64;
  end;
// Both numbers
function ExtentOf(const Old, New: TBytes): TExtent;

const
  MaxSimilarity = 60000;

// A score as `-M` takes it: `90%`, or `9`, the digits of a fraction
function TryParseScore(const Text: string; out Score: Integer): Boolean;

implementation

uses
  Pit.Files,
  Pit.Pack,
  System.Generics.Collections,
  System.Generics.Defaults,
  System.Math;

procedure AddTree(
  const Objects: TObjectStore;
  const Tree: TOid;
  const Prefix: string;
  const Files: TVec<TFileEntry>
);
begin
  for var Entry in Objects.ReadTree(Tree) do
    if Entry.IsTree then
      AddTree(Objects, Entry.Id, Prefix + Entry.Name + '/', Files)
    else
    begin
      var Item := Default(TFileEntry);
      Item.Path := Prefix + Entry.Name;
      Item.Mode := Entry.Mode;
      Item.Id := Entry.Id;
      Files.Add(Item);
    end;
end;

function FlattenTree(const Objects: TObjectStore; const Tree: TOid): TArray<TFileEntry>;
begin
  var Files := TVec<TFileEntry>.Create;
  AddTree(Objects, Tree, '', Files);
  Result := Files.ToArray;
end;

function IndexFiles(const Index: TIndex): TArray<TFileEntry>;
begin
  var Files := TVec<TFileEntry>.Create;
  for var Entry in Index.Entries do
    if (Entry.Stage = 0) and not Entry.IntentToAdd then
    begin
      var Item := Default(TFileEntry);
      Item.Path := Entry.Path;
      Item.Mode := Entry.Mode;
      Item.Id := Entry.Id;
      Files.Add(Item);
    end;
  Result := Files.ToArray;
end;

function MakeChange(
  Status: Char;
  const Path: string;
  OldMode, NewMode: Integer;
  const OldId, NewId: TOid
): TChange;
begin
  Result := Default(TChange);
  Result.Status := Status;
  Result.Path := Path;
  Result.OldPath := Path;
  Result.OldMode := OldMode;
  Result.NewMode := NewMode;
  Result.OldId := OldId;
  Result.NewId := NewId;
end;

procedure PrefetchChanges(
  const Objects: TObjectStore;
  const Changes: TArray<TChange>;
  WithNew: Boolean
);
begin
  if Objects.Promisor = nil then
    Exit;
  var Ids := TVec<TOid>.Create;
  for var Change in Changes do
  begin
    if (Change.OldMode <> 0) and (Change.OldMode <> ModeSubmodule) then
      Ids.Add(Change.OldId);
    if WithNew and (Change.NewMode <> 0) and (Change.NewMode <> ModeSubmodule) then
      Ids.Add(Change.NewId);
  end;
  Objects.Prefetch(Ids.ToArray);
end;

function StatusOf(OldMode, NewMode: Integer): Char;
begin
  Result := 'M';
  if (OldMode and $F000) <> (NewMode and $F000) then
    Result := 'T';
end;

procedure CompareTrees(
  const Objects: TObjectStore;
  const OldTree, NewTree: TOid;
  const Prefix: string;
  const Changes: TVec<TChange>;
  const Filter: TPathFilter
);
  procedure AddAll(const Entry: TTreeEntry; IsNew: Boolean);
  begin
    var Files := TVec<TFileEntry>.Create;
    if Entry.IsTree then
      AddTree(Objects, Entry.Id, Prefix + Entry.Name + '/', Files)
    else
    begin
      var Item := Default(TFileEntry);
      Item.Path := Prefix + Entry.Name;
      Item.Mode := Entry.Mode;
      Item.Id := Entry.Id;
      Files.Add(Item);
    end;
    for var Item in Files.ToArray do
      if IsNew then
        Changes.Add(MakeChange('A', Item.Path, 0, Item.Mode, TOid.Zero, Item.Id))
      else
        Changes.Add(MakeChange('D', Item.Path, Item.Mode, 0, Item.Id, TOid.Zero));
  end;

begin
  if OldTree = NewTree then
    Exit;
  var Old: TArray<TTreeEntry> := [];
  if not OldTree.IsZero then
    Old := Objects.ReadTree(OldTree);
  var New: TArray<TTreeEntry> := [];
  if not NewTree.IsZero then
    New := Objects.ReadTree(NewTree);
  var I := 0;
  var J := 0;
  while (I < Length(Old)) or (J < Length(New)) do
  begin
    var Order := 0;
    if (I < Length(Old)) and (J < Length(New)) and (Old[I].Id = New[J].Id) and
        (Old[I].Mode = New[J].Mode) and (Old[I].Name = New[J].Name) then
    begin
      Inc(I);
      Inc(J);
      Continue;
    end;
    if I = Length(Old) then
      Order := 1
    else if J = Length(New) then
      Order := -1
    else
    begin
      var X := Old[I].Name;
      if Old[I].IsTree then
        X := X + '/';
      var Y := New[J].Name;
      if New[J].IsTree then
        Y := Y + '/';
      if X < Y then
        Order := -1
      else if X > Y then
        Order := 1;
    end;
    if Assigned(Filter) then
    begin
      var IsWanted := False;
      if Order <= 0 then
        IsWanted := Filter(Prefix + Old[I].Name, Old[I].IsTree)
      else
        IsWanted := Filter(Prefix + New[J].Name, New[J].IsTree);
      if not IsWanted then
      begin
        if Order <= 0 then
          Inc(I);
        if Order >= 0 then
          Inc(J);
        Continue;
      end;
    end;
    if Order < 0 then
    begin
      AddAll(Old[I], False);
      Inc(I);
    end
    else if Order > 0 then
    begin
      AddAll(New[J], True);
      Inc(J);
    end
    else
    begin
      if Old[I].IsTree then
        CompareTrees(Objects, Old[I].Id, New[J].Id, Prefix + Old[I].Name + '/', Changes, Filter)
      else if (Old[I].Id <> New[J].Id) or (Old[I].Mode <> New[J].Mode) then
        Changes.Add(
          MakeChange(
            StatusOf(Old[I].Mode, New[J].Mode),
            Prefix + Old[I].Name,
            Old[I].Mode,
            New[J].Mode,
            Old[I].Id,
            New[J].Id
          )
        );
      Inc(I);
      Inc(J);
    end;
  end;
end;

procedure SortChanges(var Changes: TArray<TChange>);
begin
  var Sorted := True;
  for var I := 1 to High(Changes) do
    if Changes[I].Path < Changes[I - 1].Path then
      Sorted := False;
  if Sorted then
    Exit;
  TArray.Sort<TChange>(
    Changes,
    TComparer<TChange>.Construct(
      function(const X, Y: TChange): Integer
      begin
        if X.Path < Y.Path then
          Result := -1
        else if X.Path > Y.Path then
          Result := 1
        else
          Result := 0;
      end
    )
  );
end;

function DiffTrees(
  const Objects: TObjectStore;
  const OldTree, NewTree: TOid;
  const Filter: TPathFilter
): TArray<TChange>;
begin
  var Changes := TVec<TChange>.Create;
  CompareTrees(Objects, OldTree, NewTree, '', Changes, Filter);
  Result := Changes.ToArray;
  SortChanges(Result);
end;

function DiffFiles(const OldFiles, NewFiles: TArray<TFileEntry>): TArray<TChange>;
begin
  var Changes := TVec<TChange>.Create;
  var I := 0;
  var J := 0;
  while (I < Length(OldFiles)) or (J < Length(NewFiles)) do
    if (J = Length(NewFiles)) or
        (I < Length(OldFiles)) and (OldFiles[I].Path < NewFiles[J].Path) then
    begin
      Changes.Add(
        MakeChange('D', OldFiles[I].Path, OldFiles[I].Mode, 0, OldFiles[I].Id, TOid.Zero)
      );
      Inc(I);
    end
    else if (I = Length(OldFiles)) or (OldFiles[I].Path > NewFiles[J].Path) then
    begin
      Changes.Add(
        MakeChange('A', NewFiles[J].Path, 0, NewFiles[J].Mode, TOid.Zero, NewFiles[J].Id)
      );
      Inc(J);
    end
    else
    begin
      if (OldFiles[I].Id <> NewFiles[J].Id) or (OldFiles[I].Mode <> NewFiles[J].Mode) then
        Changes.Add(
          MakeChange(
            StatusOf(OldFiles[I].Mode, NewFiles[J].Mode),
            OldFiles[I].Path,
            OldFiles[I].Mode,
            NewFiles[J].Mode,
            OldFiles[I].Id,
            NewFiles[J].Id
          )
        );
      Inc(I);
      Inc(J);
    end;
  Result := Changes.ToArray;
end;

function DiffTreeIndex(const Objects: TObjectStore; const Tree: TOid; const Index: TIndex): TArray<
  TChange
>;
begin
  // Only what is not known to be the same: directories whose cached tree is the one of Tree are
  // left out on both sides
  var Items := Index.Entries;
  var At := 0;
  var Old := TVec<TFileEntry>.Create;
  var New := TVec<TFileEntry>.Create;
  var AddNew: TProc :=
      procedure
      begin
        var Item := Items[At];
        Inc(At);
        if (Item.Stage > 0) or Item.IntentToAdd then
          Exit;
        var Entry := Default(TFileEntry);
        Entry.Path := Item.Path;
        Entry.Mode := Item.Mode;
        Entry.Id := Item.Id;
        New.Add(Entry);
      end;
  var Compare: TProc<TCachedTree, TOid, string> := nil;
  Compare :=
      procedure(Node: TCachedTree; Id: TOid; Prefix: string)
      begin
        if (Node <> nil) and (Node.Count >= 0) and (Node.Id = Id) then
        begin
          Inc(At, Node.Count);
          Exit;
        end;
        for var Entry in Objects.ReadTree(Id) do
        begin
          var Path := Prefix + Entry.Name;
          if Entry.IsTree then
            Path := Path + '/';
          while (At < Length(Items)) and (Items[At].Path < Path) do
            AddNew();
          if Entry.IsTree then
          begin
            var Child: TCachedTree := nil;
            if Node <> nil then
              Child := Node.Find(Entry.Name);
            Compare(Child, Entry.Id, Path);
            Continue;
          end;
          if (At < Length(Items)) and (Items[At].Path = Path) and (Items[At].Stage = 0) and
              (Items[At].Id = Entry.Id) and (Items[At].Mode = Entry.Mode) and
              not Items[At].IntentToAdd then
          begin
            Inc(At);
            Continue;
          end;
          var Item := Default(TFileEntry);
          Item.Path := Path;
          Item.Mode := Entry.Mode;
          Item.Id := Entry.Id;
          Old.Add(Item);
        end;
      end;
  Compare(Index.Trees, Tree, '');
  Compare := nil;
  while At < Length(Items) do
    AddNew();
  // Unmerged paths are not in the result: the caller shows them in its own way
  var Changes := TVec<TChange>.Create;
  for var Change in DiffFiles(Old.ToArray, New.ToArray) do
    if not Index.IsUnmerged(Change.Path) then
      Changes.Add(Change);
  Result := Changes.ToArray;
end;

{ Renames }

const
  ChunkSize = 64;

type
  // The bytes of the contents by line, or by 64 bytes of longer lines
  TChunks = class(TRefObject)
  public
    Size: Integer;
    Bytes: TDictionary<string, Integer>;
    destructor Destroy; override;
  end;

destructor TChunks.Destroy;
begin
  Bytes.Free;
  inherited Destroy;
end;

function MakeChunks(const Data: TBytes): TChunks;
begin
  Result := TChunks.Create;
  Result.Size := Length(Data);
  Result.Bytes := TDictionary<string, Integer>.Create;
  var Text := TextOf(Data);
  // One character has to stand for one byte
  if Length(Text) <> Length(Data) then
    Text := ToLossless(Data, False);
  var IsText := IndexOfByte(Data, 0, 0) < 0;
  var Lines := Text.Split([NewLine]);
  for var I := 0 to High(Lines) do
  begin
    var Line := Lines[I];
    if I < High(Lines) then
    begin
      // The two characters of a line break count as one
      if IsText and Line.EndsWith(#13) then
        Line := Copy(Line, 1, Length(Line) - 1);
      Line := Line + NewLine;
    end
    else
      // git does not count what is left after the last full part
      Line := Copy(Line, 1, Length(Line) div ChunkSize * ChunkSize);
    while Line <> '' do
    begin
      var Part := Line;
      if Length(Line) > ChunkSize then
      begin
        Part := Copy(Line, 1, ChunkSize);
        Line := Copy(Line, ChunkSize + 1, Length(Line));
      end
      else
        Line := '';
      var Old: Integer;
      if Result.Bytes.TryGetValue(Part, Old) then
        Result.Bytes[Part] := Old + Length(Part)
      else
        Result.Bytes.Add(Part, Length(Part));
    end;
  end;
end;

function CompareChunks(const A, B: TChunks): Integer;
begin
  if (A.Size = 0) or (B.Size = 0) then
    Exit(0);
  var Common: Int64 := 0;
  for var Pair in A.Bytes do
  begin
    var Other: Integer;
    if B.Bytes.TryGetValue(Pair.Key, Other) then
      Inc(Common, Min(Pair.Value, Other));
  end;
  Result := Integer(Common * MaxSimilarity div Max(A.Size, B.Size));
end;

function Similarity(const A, B: TBytes): Integer;
begin
  Result := CompareChunks(MakeChunks(A), MakeChunks(B));
end;

function TChange.IsRewrite: Boolean;
begin
  Result := (Status = 'M') and (Score > 0);
end;

function DamageOf(const Old, New: TBytes): Int64;
begin
  var Extent := ExtentOf(Old, New);
  Result := Extent.Removed + Extent.Added;
end;

function ExtentOf(const Old, New: TBytes): TExtent;
begin
  var A := MakeChunks(Old);
  var B := MakeChunks(New);
  Result := Default(TExtent);
  Result.Removed := Length(Old);
  for var Pair in B.Bytes do
  begin
    var Other: Integer;
    if not A.Bytes.TryGetValue(Pair.Key, Other) then
      Other := 0;
    Dec(Result.Removed, Min(Pair.Value, Other));
    Inc(Result.Added, Max(Pair.Value - Other, 0));
  end;
end;

type
  TPair = record
    Source, Target: Integer;
    Score: Integer;
    SameName: Boolean;
  end;

const
  // Above this many pairs only exact renames are found, as with diff.renameLimit
  RenameLimit = 1000;

function DetectRenames(
  const Objects: TObjectStore;
  const Changes: TArray<TChange>;
  MinScore: Integer;
  RenameEmpty: Boolean;
  const Relevant: TSourceFilter;
  const ReadNew: TContentReader;
  WithSubmodules: Boolean
): TArray<TChange>;
begin
  var Sources := TVec<Integer>.Create;
  var Targets := TVec<Integer>.Create;
  var EmptyBlob := HashObject(TObjectKind.Blob, []);
  for var I := 0 to High(Changes) do
  begin
    if (Changes[I].Status = 'D') and (WithSubmodules or (Changes[I].OldMode <> ModeSubmodule)) and
        (RenameEmpty or (Changes[I].OldId <> EmptyBlob)) then
      Sources.Add(I);
    if (Changes[I].Status = 'A') and (WithSubmodules or (Changes[I].NewMode <> ModeSubmodule)) and
        (RenameEmpty or (Changes[I].NewId <> EmptyBlob)) then
      Targets.Add(I);
  end;
  if (Sources.Count = 0) or (Targets.Count = 0) then
    Exit(Changes);

  // The source of each target, or -1
  var SourceOf: TArray<Integer>;
  SetLength(SourceOf, Length(Changes));
  var Used: TArray<Boolean>;
  SetLength(Used, Length(Changes));
  var Scores: TArray<Integer>;
  SetLength(Scores, Length(Changes));
  for var I := 0 to High(Changes) do
    SourceOf[I] := -1;

  var SameType: TFunc<Integer, Integer, Boolean> :=
      function(Source, Target: Integer): Boolean
      begin
        Result := (Changes[Source].OldMode and $F000) = (Changes[Target].NewMode and $F000);
      end;
  var Join: TProc<Integer, Integer, Integer> :=
      procedure(Source, Target, Score: Integer)
      begin
        SourceOf[Target] := Source;
        Used[Source] := True;
        Scores[Target] := Score;
      end;

  // The same contents, with the same name if there is one
  var ByContents := TDictionary<TOid, TVec<Integer>>.Create;
  try
    for var Source in Sources.ToArray do
    begin
      var Group: TVec<Integer>;
      if not ByContents.TryGetValue(Changes[Source].OldId, Group) then
      begin
        Group := TVec<Integer>.Create;
        ByContents.Add(Changes[Source].OldId, Group);
      end;
      Group.Add(Source);
    end;
    for var Target in Targets.ToArray do
    begin
      var Group: TVec<Integer>;
      if not ByContents.TryGetValue(Changes[Target].NewId, Group) then
        Continue;
      var Best := -1;
      for var Source in Group.ToArray do
        if not Used[Source] and SameType(Source, Target) then
          if (Best < 0) or
              (NameOf(Changes[Best].Path) <> NameOf(Changes[Target].Path)) and
              (NameOf(Changes[Source].Path) = NameOf(Changes[Target].Path)) then
            Best := Source;
      if Best >= 0 then
        Join(Best, Target, MaxSimilarity);
    end;
  finally
    ByContents.Free;
  end;

  if MinScore < 100 then
  begin
    var Doubtful: TArray<TChange> := [];
    if Objects.Promisor <> nil then
    begin
      for var Source in Sources.ToArray do
        if not Used[Source] then
          Doubtful := Doubtful + [Changes[Source]];
      if Length(Doubtful) > 0 then
        for var Target in Targets.ToArray do
          if SourceOf[Target] < 0 then
            Doubtful := Doubtful + [Changes[Target]];
    end;
    PrefetchChanges(Objects, Doubtful, not Assigned(ReadNew));
    if Assigned(Relevant) then
    begin
      var Wanted := TVec<Integer>.Create;
      for var Source in Sources.ToArray do
        if Relevant(Changes[Source].Path) then
          Wanted.Add(Source);
      Sources := Wanted;
    end;
    var Limit := MinScore * MaxSimilarity div 100;
    var Cache := TDictionary<TOid, TChunks>.Create;
    try
      var ChunksOf: TFunc<TOid, TChunks> :=
          function(Id: TOid): TChunks
          begin
            if not Cache.TryGetValue(Id, Result) then
            begin
              Result := MakeChunks(Objects.ReadBlob(Id));
              Cache.Add(Id, Result);
            end;
          end;
      var ScoreOf: TFunc<Integer, Integer, Integer> :=
          function(Source, Target: Integer): Integer
          begin
            // These have no contents here
            if Changes[Source].OldMode = ModeSubmodule then
              Exit(0);
            var A := ChunksOf(Changes[Source].OldId);
            var B: TChunks;
            if Assigned(ReadNew) and not Cache.TryGetValue(Changes[Target].NewId, B) then
              Cache.Add(Changes[Target].NewId, MakeChunks(ReadNew(Changes[Target])));
            B := ChunksOf(Changes[Target].NewId);
            // The sizes alone may say that there is too little in common
            if Int64(Min(A.Size, B.Size)) * MaxSimilarity < Int64(Max(A.Size, B.Size)) * Limit then
              Exit(0);
            Result := CompareChunks(A, B);
          end;

      // First files that only changed their directory, when the name is there once on each side
      var SourceNames := TDictionary<string, Integer>.Create;
      var TargetNames := TDictionary<string, Integer>.Create;
      try
        for var Source in Sources.ToArray do
          if not Used[Source] then
          begin
            var Name := NameOf(Changes[Source].Path);
            if SourceNames.ContainsKey(Name) then
              SourceNames[Name] := -1
            else
              SourceNames.Add(Name, Source);
          end;
        for var Target in Targets.ToArray do
          if SourceOf[Target] < 0 then
          begin
            var Name := NameOf(Changes[Target].Path);
            if TargetNames.ContainsKey(Name) then
              TargetNames[Name] := -1
            else
              TargetNames.Add(Name, Target);
          end;
        for var Pair in TargetNames do
        begin
          var Source: Integer;
          if (Pair.Value < 0) or not SourceNames.TryGetValue(Pair.Key, Source) or (Source < 0) then
            Continue;
          if not SameType(Source, Pair.Value) then
            Continue;
          var Score := ScoreOf(Source, Pair.Value);
          if Score >= Limit + (MaxSimilarity - Limit) div 2 then
            Join(Source, Pair.Value, Score);
        end;
      finally
        SourceNames.Free;
        TargetNames.Free;
      end;

      var FreeSources := TVec<Integer>.Create;
      for var Source in Sources.ToArray do
        if not Used[Source] then
          FreeSources.Add(Source);
      var FreeTargets := TVec<Integer>.Create;
      for var Target in Targets.ToArray do
        if SourceOf[Target] < 0 then
          FreeTargets.Add(Target);
      if Int64(FreeSources.Count) * FreeTargets.Count <= Int64(RenameLimit) * RenameLimit then
      begin
        var Pairs := TVec<TPair>.Create;
        for var Target in FreeTargets.ToArray do
          for var Source in FreeSources.ToArray do
          begin
            if not SameType(Source, Target) then
              Continue;
            var Pair := Default(TPair);
            Pair.Source := Source;
            Pair.Target := Target;
            Pair.Score := ScoreOf(Source, Target);
            Pair.SameName := NameOf(Changes[Source].Path) = NameOf(Changes[Target].Path);
            if Pair.Score >= Limit then
              Pairs.Add(Pair);
          end;
        var Sorted := Pairs.ToArray;
        // Stable: equal pairs keep the order of the targets
        TArray.Sort<TPair>(
          Sorted,
          TComparer<TPair>.Construct(
            function(const X, Y: TPair): Integer
            begin
              if X.Score <> Y.Score then
                Result := Y.Score - X.Score
              else
                Result := Ord(Y.SameName) - Ord(X.SameName);
            end
          )
        );
        for var Pair in Sorted do
          if not Used[Pair.Source] and (SourceOf[Pair.Target] < 0) then
            Join(Pair.Source, Pair.Target, Pair.Score);
      end;
    finally
      Cache.Free;
    end;
  end;

  var Joined := TVec<TChange>.Create;
  for var I := 0 to High(Changes) do
  begin
    if Used[I] then
      Continue;
    var Change := Changes[I];
    if SourceOf[I] >= 0 then
    begin
      var Source := Changes[SourceOf[I]];
      Change.Status := 'R';
      Change.OldPath := Source.Path;
      Change.OldMode := Source.OldMode;
      Change.OldId := Source.OldId;
      Change.Score := Scores[I] * 100 div MaxSimilarity;
    end;
    Joined.Add(Change);
  end;
  Result := Joined.ToArray;
end;

function DetectCopies(
  const Objects: TObjectStore;
  const Changes: TArray<TChange>;
  const More: TArray<TFileEntry>;
  MinScore: Integer;
  const ReadNew: TContentReader
): TArray<TChange>;
type
  TSource = record
    Item: TFileEntry;
    // The change that deletes it, or -1
    Deleted: Integer;
  end;
begin
  var Sources: TArray<TSource> := [];
  var Known := THashSet<string>.Create;
  try
    for var I := 0 to High(Changes) do
      if (Changes[I].OldMode <> 0) and (Changes[I].OldMode <> ModeSubmodule) and
          (Changes[I].Status <> 'U') then
      begin
        var Source := Default(TSource);
        Source.Item.Path := Changes[I].OldPath;
        Source.Item.Mode := Changes[I].OldMode;
        Source.Item.Id := Changes[I].OldId;
        Source.Deleted := -1;
        if Changes[I].Status = 'D' then
          Source.Deleted := I;
        Sources := Sources + [Source];
        Known.Add(Source.Item.Path);
      end;
    for var Item in More do
      if (Item.Mode <> ModeSubmodule) and Known.Add(Item.Path) then
      begin
        var Source := Default(TSource);
        Source.Item := Item;
        Source.Deleted := -1;
        Sources := Sources + [Source];
      end;
  finally
    Known.Free;
  end;
  var SourceOf: TArray<Integer>;
  SetLength(SourceOf, Length(Changes));
  var Scores: TArray<Integer>;
  SetLength(Scores, Length(Changes));
  var Limit := MinScore * MaxSimilarity div 100;
  var Cache := TDictionary<TOid, TChunks>.Create;
  try
    for var T := 0 to High(Changes) do
    begin
      SourceOf[T] := -1;
      if (Changes[T].Status <> 'A') or (Changes[T].NewMode = ModeSubmodule) then
        Continue;
      var IsNamed := False;
      var Target: TChunks := nil;
      for var IsExact := True downto False do
      begin
        if not IsExact and ((SourceOf[T] >= 0) or (MinScore >= 100)) then
          Break;
        for var S := 0 to High(Sources) do
        begin
          if (Sources[S].Item.Mode and $F000) <> (Changes[T].NewMode and $F000) then
            Continue;
          var Score := 0;
          if IsExact then
          begin
            if Sources[S].Item.Id <> Changes[T].NewId then
              Continue;
            Score := MaxSimilarity;
          end
          else
          begin
            if Target = nil then
              if Assigned(ReadNew) then
                Target := MakeChunks(ReadNew(Changes[T]))
              else
                Target := MakeChunks(Objects.ReadBlob(Changes[T].NewId));
            var Chunks: TChunks;
            if not Cache.TryGetValue(Sources[S].Item.Id, Chunks) then
            begin
              Chunks := MakeChunks(Objects.ReadBlob(Sources[S].Item.Id));
              Cache.Add(Sources[S].Item.Id, Chunks);
            end;
            Score := CompareChunks(Chunks, Target);
            if Score < Limit then
              Continue;
          end;
          var SameName := NameOf(Sources[S].Item.Path) = NameOf(Changes[T].Path);
          if (SourceOf[T] < 0) or (Score > Scores[T]) or
              (Score = Scores[T]) and SameName and not IsNamed then
          begin
            SourceOf[T] := S;
            Scores[T] := Score;
            IsNamed := SameName;
          end;
        end;
      end;
    end;
  finally
    Cache.Free;
  end;
  // A deleted file is renamed to the last of its copies
  var Last: TArray<Integer>;
  SetLength(Last, Length(Sources));
  for var S := 0 to High(Last) do
    Last[S] := -1;
  for var T := 0 to High(Changes) do
    if SourceOf[T] >= 0 then
      Last[SourceOf[T]] := T;
  var Gone: TArray<Boolean>;
  SetLength(Gone, Length(Changes));
  for var S := 0 to High(Sources) do
    if (Last[S] >= 0) and (Sources[S].Deleted >= 0) then
      Gone[Sources[S].Deleted] := True;
  var Joined := TVec<TChange>.Create;
  for var T := 0 to High(Changes) do
  begin
    if Gone[T] then
      Continue;
    var Change := Changes[T];
    if SourceOf[T] >= 0 then
    begin
      var Source := Sources[SourceOf[T]];
      Change.Status := 'C';
      if (Source.Deleted >= 0) and (Last[SourceOf[T]] = T) then
        Change.Status := 'R';
      Change.OldPath := Source.Item.Path;
      Change.OldMode := Source.Item.Mode;
      Change.OldId := Source.Item.Id;
      Change.Score := Integer(Int64(Scores[T]) * 100 div MaxSimilarity);
    end;
    Joined.Add(Change);
  end;
  Result := Joined.ToArray;
end;

function TryParseScore(const Text: string; out Score: Integer): Boolean;
begin
  Score := 0;
  var Number: Integer;
  if Text.EndsWith('%') then
    Result := TryStrToInt(Text.Substring(0, Length(Text) - 1), Number)
  else
  begin
    Result := (Length(Text) < 9) and TryStrToInt(Text, Number);
    if Result and (Number > 0) then
      Number := Round(100 * Double.Parse('0.' + Text));
  end;
  Result := Result and (Number >= 0);
  if Result then
    Score := Min(Number, 100);
end;

end.
