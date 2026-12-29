unit Pit.LineLog;

// `log -L`: the history of ranges of lines.

interface

uses
  Pit.Base,
  Pit.LineRange,
  Pit.Objects,
  Pit.Oid,
  Pit.Patch,
  Pit.Repo,
  System.Generics.Collections,
  System.SysUtils;

type
  TFileRanges = record
    Path: string;
    Ranges: TArray<TLineRange>;
  end;

  TLineLog = class(TRefObject)
  private
    FRepo: TRepo;
    // The lines to look at in each commit
    FRanges: TDictionary<TOid, TArray<TFileRanges>>;
    // The commits that change them
    FTouched: THashSet<TOid>;
    // The parents to go on with
    FFollowed: TDictionary<TOid, TArray<TOid>>;
    procedure Start(const Tip: TOid; const Texts: TArray<string>);
    procedure Trace(const Tip: TOid);
    procedure Add(const Id: TOid; const Files: TArray<TFileRanges>);
    // The ranges in the parent. Returns whether the commit changes them
    function MapTo(
      const Commit: TCommit;
      const Parent: TOid;
      out Files: TArray<TFileRanges>
    ): Boolean;
  public
    // Texts are `START,END:FILE` or `:FUNCTION:FILE`, with the lines as they are in Tip
    constructor Create(const ARepo: TRepo; const Tip: TOid; const Texts: TArray<string>);
    destructor Destroy; override;
    // For the walk: the parents to follow, and whether the commit leaves the lines as they are
    function Follow(const Commit: TCommit; out Same: Boolean): TArray<TOid>;
    // The changes of a commit in the lines, or nothing for a merge
    function Show(const Commit: TCommit; const Options: TShowOptions): TBytes;
  end;

implementation

uses
  Pit.Changes,
  Pit.Diff,
  Pit.Drivers,
  Pit.Output,
  Pit.PathSpec,
  Pit.RevWalk,
  System.Math;

constructor TLineLog.Create(const ARepo: TRepo; const Tip: TOid; const Texts: TArray<string>);
begin
  inherited Create;
  FRepo := ARepo;
  FRanges := TDictionary<TOid, TArray<TFileRanges>>.Create;
  FTouched := THashSet<TOid>.Create;
  FFollowed := TDictionary<TOid, TArray<TOid>>.Create;
  Start(Tip, Texts);
  Trace(Tip);
end;

destructor TLineLog.Destroy;
begin
  FRanges.Free;
  FTouched.Free;
  FFollowed.Free;
  inherited Destroy;
end;

function FileIn(
  const Repo: TRepo;
  const Tree: TOid;
  const Path: string;
  out Item: TFileEntry
): Boolean;
begin
  Item := Default(TFileEntry);
  Item.Path := Path;
  var Id := Tree;
  var Parts := Path.Split(['/']);
  for var I := 0 to High(Parts) do
  begin
    var Found := False;
    for var Entry in Repo.Objects.ReadTree(Id) do
      if (Entry.Name = Parts[I]) and (Entry.IsTree = (I < High(Parts))) then
      begin
        Id := Entry.Id;
        Item.Mode := Entry.Mode;
        Found := True;
        Break;
      end;
    if not Found then
      Exit(False);
  end;
  Item.Id := Id;
  Result := True;
end;

procedure TLineLog.Start(const Tip: TOid; const Texts: TArray<string>);
begin
  var Files: TArray<TFileRanges> := [];
  for var Text in Texts do
  begin
    // The last colon is before the name, unless the text starts with one
    var Colon := -1;
    if Text.StartsWith(':') then
      Colon := Text.IndexOf(':', 1)
    else if Text.StartsWith('/') or Text.StartsWith('^/') then
      Colon := Text.LastIndexOf(':')
    else
      Colon := Text.IndexOf(':');
    if (Colon < 0) or (Colon = Length(Text) - 1) then
      raise EPit.CreateFmt('-L argument not ''start,end:file'' or '':funcname:file'': %s', [Text]);
    var Path := RepoPath(FRepo, Text.Substring(Colon + 1));
    var Item: TFileEntry;
    if not FileIn(FRepo, FRepo.Objects.ReadCommit(Tip).Tree, Path, Item) then
      raise EPit.CreateFmt('There is no path %s in the commit', [Path]);
    var Data := FRepo.Objects.ReadBlob(Item.Id);
    var Lines := TTextLines.Create(Data, IsUtf8(Data));
    var At := -1;
    for var I := 0 to High(Files) do
      if Files[I].Path = Path then
        At := I;
    if At < 0 then
    begin
      var New := Default(TFileRanges);
      New.Path := Path;
      Files := Files + [New];
      At := High(Files);
    end;
    var After := 0;
    if Length(Files[At].Ranges) > 0 then
      After := Files[At].Ranges[High(Files[At].Ranges)].Stop;
    Files[At].Ranges := Files[At].Ranges +
        [
          ParseLineRange(
            Text.Substring(0, Colon),
            Lines,
            After,
            Path,
            DiffDriverOf(FRepo, Path).Heading
          )
        ];
  end;
  for var I := 0 to High(Files) do
    Files[I].Ranges := JoinRanges(Files[I].Ranges);
  Add(Tip, Files);
end;

procedure TLineLog.Add(const Id: TOid; const Files: TArray<TFileRanges>);
begin
  var Known: TArray<TFileRanges>;
  if not FRanges.TryGetValue(Id, Known) then
    Known := [];
  Known := Copy(Known);
  for var Item in Files do
  begin
    if Length(Item.Ranges) = 0 then
      Continue;
    var At := -1;
    for var I := 0 to High(Known) do
      if Known[I].Path = Item.Path then
        At := I;
    if At < 0 then
      Known := Known + [Item]
    else
      Known[At].Ranges := JoinRanges(Known[At].Ranges + Item.Ranges);
  end;
  FRanges.AddOrSetValue(Id, Known);
end;

// The same lines in the old text. Touched is set when a hunk is in the range
function MapRange(const Range: TLineRange; const Diff: TTextDiff; var Touched: Boolean): TLineRange;
begin
  Result := Range;
  var StartShift := 0;
  var StopShift := 0;
  var Start := -1;
  var Stop := -1;
  for var Hunk in Diff.Hunks do
  begin
    var NewEnd := Hunk.NewStart + Hunk.NewCount;
    var OldEnd := Hunk.OldStart + Hunk.OldCount;
    if (Hunk.NewStart < Range.Stop) and
        ((NewEnd > Range.Start) or (Hunk.NewCount = 0) and (Hunk.NewStart >= Range.Start)) then
    begin
      Touched := True;
      if Hunk.NewStart <= Range.Start then
        Start := Hunk.OldStart;
      if NewEnd >= Range.Stop then
        Stop := OldEnd;
    end;
    if NewEnd <= Range.Start then
      StartShift := OldEnd - NewEnd;
    // Lines that are gone right after the range do not belong to it
    if (NewEnd < Range.Stop) or (NewEnd = Range.Stop) and (Hunk.NewCount > 0) then
      StopShift := OldEnd - NewEnd;
  end;
  Result.Start := Range.Start + StartShift;
  if Start >= 0 then
    Result.Start := Start;
  Result.Stop := Range.Stop + StopShift;
  if Stop >= 0 then
    Result.Stop := Stop;
end;

function TLineLog.MapTo(
  const Commit: TCommit;
  const Parent: TOid;
  out Files: TArray<TFileRanges>
): Boolean;
begin
  Result := False;
  Files := [];
  var OldTree := FRepo.Objects.ReadCommit(Parent).Tree;
  var Renames: TArray<TChange> := [];
  var HasRenames := False;
  for var Item in FRanges[Commit.Id] do
  begin
    var New: TFileEntry;
    if not FileIn(FRepo, Commit.Tree, Item.Path, New) then
      Continue;
    var OldPath := Item.Path;
    var Old: TFileEntry;
    if not FileIn(FRepo, OldTree, OldPath, Old) then
    begin
      if not HasRenames then
        Renames := DetectRenames(FRepo.Objects, DiffTrees(FRepo.Objects, OldTree, Commit.Tree));
      HasRenames := True;
      OldPath := '';
      for var Change in Renames do
        if (Change.Path = Item.Path) and (Change.Status = 'R') then
          OldPath := Change.OldPath;
      if OldPath = '' then
      begin
        // The file is new here
        Result := True;
        Continue;
      end;
      FileIn(FRepo, OldTree, OldPath, Old);
    end;
    var Mapped := Default(TFileRanges);
    Mapped.Path := OldPath;
    if Old.Id = New.Id then
      Mapped.Ranges := Item.Ranges
    else
    begin
      var Diff := CompareTexts(FRepo.Objects.ReadBlob(Old.Id), FRepo.Objects.ReadBlob(New.Id));
      for var Range in Item.Ranges do
        Mapped.Ranges := Mapped.Ranges + [MapRange(Range, Diff, Result)];
      Mapped.Ranges := JoinRanges(Mapped.Ranges);
    end;
    Files := Files + [Mapped];
  end;
end;

procedure TLineLog.Trace(const Tip: TOid);
begin
  var Walk := TRevOptions.Default;
  Walk.AddTip(Tip);
  Walk.Order := TRevOrder.Topological;
  WalkRevisions(
    FRepo,
    Walk,
    function(Item: TRevItem): Boolean
    begin
      Result := True;
      var Commit := Item.Commit;
      if not FRanges.ContainsKey(Commit.Id) then
        Exit;
      if Length(FRanges[Commit.Id]) = 0 then
        Exit;
      if Length(Commit.Parents) = 0 then
      begin
        FTouched.Add(Commit.Id);
        Exit;
      end;
      var All: TArray<TArray<TFileRanges>> := [];
      for var Parent in Commit.Parents do
      begin
        var Files: TArray<TFileRanges>;
        if not MapTo(Commit, Parent, Files) then
        begin
          // The lines come from this parent as they are
          FFollowed.Add(Commit.Id, [Parent]);
          Add(Parent, Files);
          Exit;
        end;
        All := All + [Files];
      end;
      FTouched.Add(Commit.Id);
      FFollowed.Add(Commit.Id, Commit.Parents);
      for var I := 0 to High(All) do
        Add(Commit.Parents[I], All[I]);
    end
  );
end;

function TLineLog.Follow(const Commit: TCommit; out Same: Boolean): TArray<TOid>;
begin
  Same := not FTouched.Contains(Commit.Id);
  if not FFollowed.TryGetValue(Commit.Id, Result) then
    Result := [];
end;

function TLineLog.Show(const Commit: TCommit; const Options: TShowOptions): TBytes;
begin
  Result := [];
  if Length(Commit.Parents) > 1 then
    Exit;
  var OldTree := TOid.Zero;
  if Length(Commit.Parents) = 1 then
    OldTree := FRepo.Objects.ReadCommit(Commit.Parents[0]).Tree;
  var Changes := DetectRenames(FRepo.Objects, DiffTrees(FRepo.Objects, OldTree, Commit.Tree));
  Result := Capture(
    procedure
    begin
      for var Item in FRanges[Commit.Id] do
        for var Change in Changes do
        begin
          if Change.Path <> Item.Path then
            Continue;
          var Contents := LoadContents(FRepo, Change, nil, nil);
          var Diff := CompareTexts(Contents.Old, Contents.New, Options.Settings);
          var Groups: TArray<THunkGroup> := [];
          // git shows a hunk only with the first range it is in
          var Free := 0;
          for var Range in Item.Ranges do
          begin
            var Touched := False;
            var Old := MapRange(Range, Diff, Touched);
            if not Touched then
              Continue;
            var Group := Default(THunkGroup);
            Group.NewStart := Range.Start;
            Group.NewEnd := Range.Stop;
            Group.OldStart := Old.Start;
            Group.OldEnd := Old.Stop;
            Group.First := MaxInt;
            Group.Last := -1;
            for var H := Free to High(Diff.Hunks) do
            begin
              var Hunk := Diff.Hunks[H];
              if (Hunk.NewStart < Range.Stop) and
                  ((Hunk.NewStart + Hunk.NewCount > Range.Start) or
                  (Hunk.NewCount = 0) and (Hunk.NewStart >= Range.Start)) then
              begin
                Group.First := Min(Group.First, H);
                Group.Last := H;
              end;
            end;
            if Group.Last < 0 then
              Continue;
            Free := Group.Last + 1;
            Groups := Groups + [Group];
          end;
          if Length(Groups) > 0 then
            ShowLineChanges(FRepo, Change, Diff, Groups, Options);
        end;
    end
  );
end;

end.
