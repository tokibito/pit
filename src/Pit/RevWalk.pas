unit Pit.RevWalk;

// The commits git log shows, with all its ways to leave commits out and to simplify the history
// (git-rev-list, "Commit Limiting", "History Simplification" and "Commit Ordering").

interface

uses
  Pit.Base,
  Pit.Objects,
  Pit.Oid,
  Pit.PathSpec,
  Pit.Repo,
  System.Generics.Collections;

type
  TRevItem = class(TRefObject)
  public
    Commit: TCommit;
    // Those that also are in the graph
    Drawn: TArray<TOid>;
    Children: TArray<TOid>;
    // Reachable from the left side of `A...B`
    IsLeft: Boolean;
    // The other side has a commit with the same changes
    IsCopy: Boolean;
    IsBoundary: Boolean;
    // The name of the reference it was reached from
    Source: string;
  private
    FParents: TArray<TOid>;
    // They are the ones of the commit, which are only looked up when they are asked for
    FIsPlain: Boolean;
    FFirstOnly: Boolean;
    // As they count for the order
    FOrderParents: TArray<TOid>;
    // Does not change the paths
    FSame: Boolean;
    // The parents that have the same files in the paths
    FSameParents: TArray<TOid>;
    FIsKept: Boolean;
    FIsChecked: Boolean;
    FIsVisited: Boolean;
    // Before other parents took the place of those that are left out
    FOldParents: TArray<TOid>;
    // On the way to one of the commits that are left out
    FOnPath: Boolean;
    function GetParents: TArray<TOid>;
    procedure SetParents(const Value: TArray<TOid>);
  public
    // As the history has them after it was simplified
    property Parents: TArray<TOid> read GetParents write SetParents;
  end;

  TWalkTip = record
    Id: TOid;
    IsLeft: Boolean;
    Source: string;
  end;

  TRevOrder = (ByDate, Topological, TopologicalByDate, TopologicalByAuthorDate, AsGiven);

  TRevOptions = record
    Tips: TArray<TWalkTip>;
    Hidden: TArray<TOid>;
    // Of `A...B`, for which the common commits were read already
    IsSymmetric: Boolean;
    Order: TRevOrder;
    // Only the tips themselves
    NoWalk: Boolean;
    Reversed: Boolean;
    FirstParent: Boolean;
    // Less than 0 for no limit
    MaxCount: Integer;
    Skip: Integer;
    MinParents, MaxParents: Integer;
    Since, Until_: Int64;
    // Commits before Since do not end the walk
    SinceFilters: Boolean;
    Boundary: Boolean;
    LeftOnly, RightOnly: Boolean;
    // Leave out, or only mark, commits the other side has too
    CherryPick, CherryMark: Boolean;
    // Only commits between the hidden ones, or PathThrough, and the tips
    AncestryPath: Boolean;
    PathThrough: TArray<TOid>;
    // nil for all paths
    Spec: TPathSpec;
    FullHistory: Boolean;
    SimplifyMerges: Boolean;
    // Only commits that references name are of interest
    ByDecoration: Boolean;
    // Also commits that do not change the paths
    Sparse: Boolean;
    // Also merges that brought the changes to the first parent
    ShowPulls: Boolean;
    // Parents that are left out are replaced
    Rewrite: Boolean;
    // Find the children
    Children: Boolean;
    // Find the parents to draw
    Graph: Boolean;
    // Tells the parents to go on with, and whether the commit is passed over, in place of Spec
    Follow: function(const Commit: TCommit; out Same: Boolean): TArray<TOid> of object;
    // More conditions, or nil
    Filter: TFunc<TCommit, Boolean>;
    // Told about the hidden commits next to those that were looked at, and about others that git
    // comes across, for which Passed is set. Can be nil
    OnEdge: TProc<TOid, Boolean>;
    class function Default: TRevOptions; static;
    procedure AddTip(const Id: TOid; IsLeft: Boolean = False; const Source: string = '');
  end;

// Calls Visit for each commit. It returns whether the commit was shown: only those are counted.
procedure WalkRevisions(
  const Repo: TRepo;
  const Options: TRevOptions;
  const Visit: TFunc<TRevItem, Boolean>
);

// Whether the files that match are the same in both trees. A zero name is an empty tree
function SameIn(const Repo: TRepo; const OldTree, NewTree: TOid; const Spec: TPathSpec): Boolean;

implementation

uses
  Pit.Changes,
  Pit.CommitGraph,
  Pit.CommitPatch,
  Pit.History,
  Pit.Pack;

function TRevItem.GetParents: TArray<TOid>;
begin
  if FIsPlain then
  begin
    FIsPlain := False;
    FParents := Commit.Parents;
    if FFirstOnly and (Length(FParents) > 1) then
      FParents := [FParents[0]];
  end;
  Result := FParents;
end;

procedure TRevItem.SetParents(const Value: TArray<TOid>);
begin
  FIsPlain := False;
  FParents := Value;
end;

class function TRevOptions.Default: TRevOptions;
begin
  Result := System.Default(TRevOptions);
  Result.MaxCount := -1;
  Result.MaxParents := MaxInt;
  Result.Since := Low(Int64);
  Result.Until_ := High(Int64);
end;

procedure TRevOptions.AddTip(const Id: TOid; IsLeft: Boolean; const Source: string);
begin
  var Tip := System.Default(TWalkTip);
  Tip.Id := Id;
  Tip.IsLeft := IsLeft;
  Tip.Source := Source;
  Tips := Tips + [Tip];
end;

// Whether the path is the same in both trees
function SameEntry(
  const Objects: TObjectStore;
  const OldTree, NewTree: TOid;
  const Path: string
): Boolean;
begin
  Result := False;
  var OldTop := OldTree;
  var NewTop := NewTree;
  var Rest := Path;
  while True do
  begin
    var Slash := Rest.IndexOf('/');
    var Name := Rest;
    if Slash >= 0 then
      Name := Rest.Substring(0, Slash);
    var Old: TTreeEntry;
    var New: TTreeEntry;
    var HasOld := Objects.FindInTree(OldTop, Name, Old);
    var HasNew := Objects.FindInTree(NewTop, Name, New);
    if not HasOld and not HasNew or (Old.Id = New.Id) and (Old.Mode = New.Mode) then
      Exit(True);
    if Slash < 0 then
      Exit(False);
    Rest := Rest.Substring(Slash + 1);
    // A file has nothing below it
    if not Old.IsTree or not New.IsTree then
    begin
      var Found: TTreeEntry;
      Exit(
        not (Old.IsTree and Objects.FindInTree(Old.Id, Rest, Found)) and
            not (New.IsTree and Objects.FindInTree(New.Id, Rest, Found))
      );
    end;
    OldTop := Old.Id;
    NewTop := New.Id;
  end;
end;

function SameIn(const Repo: TRepo; const OldTree, NewTree: TOid; const Spec: TPathSpec): Boolean;
begin
  if OldTree = NewTree then
    Exit(True);
  // Plain paths are looked up in both trees
  var IsPlain := not OldTree.IsZero and not NewTree.IsZero;
  for var Item in Spec.Items do
    IsPlain := IsPlain and not Item.Wild and not Item.Excluded and not Item.IgnoresCase and
        (Item.Attributes = '') and (Item.Path <> '');
  if IsPlain then
  begin
    for var Item in Spec.Items do
      if not SameEntry(Repo.Objects, OldTree, NewTree, Item.Path) then
        Exit(False);
    Exit(True);
  end;
  // Only the directories that lead to the paths are read
  var Filter: TPathFilter :=
      function(const Path: string; IsDirectory: Boolean): Boolean
      begin
        if IsDirectory then
          Result := Spec.CanMatchBelow(Path)
        else
          Result := Spec.Matches(Path);
      end;
  for var Change in DiffTrees(Repo.Objects, OldTree, NewTree, Filter) do
    if Spec.Matches(Change.Path) then
      Exit(False);
  Result := True;
end;

// Tells from the filters of the commit graph that a commit is like its first parent. Nil when the
// paths are patterns, which the filters do not know.
function FilterTest(const Repo: TRepo; const Spec: TPathSpec): TFunc<TCommit, Boolean>;
begin
  var Hashes: TArray<TPathHash> := [];
  for var Item in Spec.Items do
  begin
    if Item.Wild or Item.Excluded or Item.IgnoresCase or (Item.Attributes <> '') or
        (Item.Path = '') then
      Exit(nil);
    Hashes := Hashes + [TPathHash.Create(Item.Path)];
  end;
  if (Length(Hashes) = 0) or (Repo.Objects.Graph = nil) or
      not Repo.Config.GetBool('commitgraph.readchangedpaths', True) then
    Exit(nil);
  Result :=
      function(Commit: TCommit): Boolean
      begin
        if Commit.Position < 0 then
          Exit(False);
        var Filter := Repo.Objects.Graph.FilterAt(Commit.Position);
        for var Hash in Hashes do
          if FilterMayHave(Filter, Hash) then
            Exit(False);
        Result := True;
      end;
end;

type
  TWalker = class(TRefObject)
  private
    FRepo: TRepo;
    FOptions: TRevOptions;
    FVisit: TFunc<TRevItem, Boolean>;
    FItems: TDictionary<TOid, TRevItem>;
    FHidden: THashSet<TOid>;
    // The ones of them that a walk by time knows about so far. git looks at a merge with what it
    // knows when it comes to it.
    FKnown: THashSet<TOid>;
    // Commits in the queue that are not known to be hidden
    FOpen: THashSet<TOid>;
    // Read already
    FSeen: THashSet<TOid>;
    FNamed: THashSet<TOid>;
    // In the order in which they were reached
    FFound: TVec<TRevItem>;
    // The commits do not all count, and the history is made simpler
    FLimits: Boolean;
    // Nothing asks for a part of the commits only
    FTakesAll: Boolean;
    // Tells quickly that a commit is like its first parent, or nil
    FUnchanged: TFunc<TCommit, Boolean>;
    FSkipped: Integer;
    FShown: Integer;
    function IsLike(const Commit: TCommit; const Parent: TOid): Boolean;
    function Counts(const Parent: TOid): Boolean;
    function CountedParents(const Item: TRevItem): TArray<TOid>;
    procedure Simplify(const Item: TRevItem);
    // Whether the commit itself is shown
    function IsWanted(const Item: TRevItem): Boolean;
    procedure Hide(const Id: TOid);
    function TipIds: TArray<TOid>;
    procedure Stream;
    procedure Collect(Stream: Boolean);
    procedure SpreadSides;
    procedure FindCopies;
    procedure KeepPaths;
    procedure SimplifyMerges;
    procedure RewriteParents;
    procedure RewriteParentsOf(const Item: TRevItem);
    procedure FindChildren;
    function WithoutAncestors(const Item: TRevItem; const Parents: TArray<TOid>): TArray<TOid>;
    function Sort(const Items: TArray<TRevItem>; Order: TRevOrder): TArray<TRevItem>;
    function Show(const Item: TRevItem): Boolean;
    procedure FindBoundary(const Shown: TArray<TRevItem>; out Border: TArray<TRevItem>);
    procedure Run;
  public
    constructor Create(const ARepo: TRepo; const AOptions: TRevOptions);
    destructor Destroy; override;
  end;

constructor TWalker.Create(const ARepo: TRepo; const AOptions: TRevOptions);
begin
  inherited Create;
  FRepo := ARepo;
  FOptions := AOptions;
  FItems := TDictionary<TOid, TRevItem>.Create;
  FFound := TVec<TRevItem>.Create;
  if (FOptions.Spec <> nil) and FOptions.Spec.IsEmpty then
    FOptions.Spec := nil;
  if FOptions.ByDecoration then
  begin
    FNamed := THashSet<TOid>.Create;
    var Id: TOid;
    for var Item in FRepo.Refs.List do
      if FRepo.Objects.TryPeel(Item.Id, TObjectKind.Commit, Id) then
        FNamed.Add(Id);
    FNamed.Add(FRepo.HeadCommit);
    FOptions.SimplifyMerges := True;
  end;
  if FOptions.SimplifyMerges then
  begin
    FOptions.FullHistory := True;
    FOptions.Rewrite := True;
    if FOptions.Order = TRevOrder.ByDate then
      FOptions.Order := TRevOrder.Topological;
  end;
  FOptions.FullHistory := FOptions.FullHistory or FOptions.AncestryPath;
  FLimits := (FOptions.Spec <> nil) or FOptions.ByDecoration or Assigned(FOptions.Follow);
  FOptions.SimplifyMerges := FOptions.SimplifyMerges and FLimits;
  if FOptions.Spec <> nil then
    FUnchanged := FilterTest(FRepo, FOptions.Spec);
  // Without a common commit git does not look at the sides
  if (Length(FOptions.Hidden) = 0) and not FOptions.CherryPick and not FOptions.CherryMark then
  begin
    FOptions.LeftOnly := False;
    FOptions.RightOnly := False;
  end;
  FTakesAll := not FLimits and (FOptions.MinParents <= 0) and (FOptions.MaxParents = MaxInt) and
      (FOptions.Since = Low(Int64)) and (FOptions.Until_ = High(Int64)) and
      not FOptions.LeftOnly and not FOptions.RightOnly and not FOptions.CherryPick and
      not Assigned(FOptions.Filter);
end;

destructor TWalker.Destroy;
begin
  FItems.Free;
  FHidden.Free;
  FKnown.Free;
  FOpen.Free;
  FSeen.Free;
  FNamed.Free;
  inherited Destroy;
end;

function TWalker.IsLike(const Commit: TCommit; const Parent: TOid): Boolean;
begin
  if FOptions.ByDecoration then
    Exit(not FNamed.Contains(Commit.Id));
  if Assigned(FUnchanged) and (Parent = Commit.FirstParent) and not Parent.IsZero and
      FUnchanged(Commit) then
    Exit(True);
  var OldTree := TOid.Zero;
  if not Parent.IsZero then
    OldTree := FRepo.Objects.ReadCommit(Parent).Tree;
  Result := SameIn(FRepo, OldTree, Commit.Tree, FOptions.Spec);
end;

// The parents before any were replaced
function Before(const Item: TRevItem): TArray<TOid>;
begin
  Result := Item.FOldParents;
  if Length(Result) = 0 then
    Result := Item.Parents;
end;

// Hidden commits only count for a merge when they were named
function TWalker.Counts(const Parent: TOid): Boolean;
begin
  if FHidden.Count = 0 then
    Exit(True);
  // With the full history the merges are looked at again in the end
  var Known := FKnown;
  if FOptions.FullHistory then
    Known := FHidden;
  Result := not Known.Contains(Parent) or TArray.Contains<TOid>(FOptions.Hidden, Parent);
end;

// The parents that make a commit a merge when parents are rewritten
function TWalker.CountedParents(const Item: TRevItem): TArray<TOid>;
begin
  if FHidden.Count = 0 then
    Exit(Before(Item));
  Result := [];
  for var Parent in Before(Item) do
    if not FHidden.Contains(Parent) or TArray.Contains<TOid>(FOptions.Hidden, Parent) then
      Result := Result + [Parent];
end;

procedure TWalker.Simplify(const Item: TRevItem);
begin
  var Commit := Item.Commit;
  Item.Parents := Commit.Parents;
  Item.FOrderParents := Commit.Parents;
  if FOptions.FirstParent and (Length(Item.Parents) > 1) then
    Item.Parents := [Item.Parents[0]];
  if not FLimits then
    Exit;
  if Assigned(FOptions.Follow) then
  begin
    Item.Parents := FOptions.Follow(Commit, Item.FSame);
    Item.FOrderParents := Item.Parents;
    Exit;
  end;
  if Length(Item.Parents) = 0 then
  begin
    if FOptions.ByDecoration then
      Item.FSame := Commit.Tree = EmptyTree
    else
      Item.FSame := IsLike(Commit, TOid.Zero);
    Exit;
  end;
  var Same := 0;
  var Changes := False;
  for var I := 0 to High(Item.Parents) do
  begin
    var IsCounted := Counts(Item.Parents[I]);
    if not IsLike(Commit, Item.Parents[I]) then
    begin
      Changes := Changes or IsCounted;
      Continue;
    end;
    Inc(Same);
    Item.FSameParents := Item.FSameParents + [Item.Parents[I]];
    if not FOptions.FullHistory and IsCounted then
    begin
      // The history of a merge that took over one side is the history of that side
      if not (FOptions.ShowPulls and (I > 0)) then
        Item.FSame := True;
      Item.Parents := [Item.Parents[I]];
      Item.FOrderParents := Item.Parents;
      Exit;
    end;
    if FOptions.ShowPulls and (I > 0) and (Same = 1) then
      Item.FIsKept := True;
  end;
  var HasCounted := FHidden.Count = 0;
  if not HasCounted then
    for var Parent in Commit.Parents do
      HasCounted := HasCounted or Counts(Parent);
  if HasCounted then
    Item.FSame := not Changes
  else
    Item.FSame := Same = Length(Item.Parents);
end;

function TWalker.IsWanted(const Item: TRevItem): Boolean;
begin
  if Item.FIsChecked then
    Exit(Item.FIsKept);
  Item.FIsChecked := True;
  var Commit := Item.Commit;
  var Pull := Item.FIsKept;
  Item.FIsKept := False;
  if (FOptions.MinParents > 0) or (FOptions.MaxParents < MaxInt) then
  begin
    var Count := Commit.ParentCount;
    if (Count < FOptions.MinParents) or (Count > FOptions.MaxParents) then
      Exit(False);
  end;
  if (Commit.Time < FOptions.Since) or (Commit.Time > FOptions.Until_) then
    Exit(False);
  if FOptions.LeftOnly and not Item.IsLeft or FOptions.RightOnly and Item.IsLeft then
    Exit(False);
  if FOptions.CherryPick and Item.IsCopy then
    Exit(False);
  if Item.FSame and not FOptions.Sparse and not Pull then
    // With its parents rewritten a merge shows how the lines are connected
    if not (FOptions.Rewrite and (Length(CountedParents(Item)) > 1)) then
      Exit(False);
  if Assigned(FOptions.Filter) and not FOptions.Filter(Commit) then
    Exit(False);
  Item.FIsKept := True;
  Result := True;
end;

// Marks the parents of a commit, and what is below them as far as it was read
procedure TWalker.Hide(const Id: TOid);
begin
  var Pending := TVec<TOid>.Create;
  Pending.Add(Id);
  while Pending.Count > 0 do
    for var Parent in FRepo.Objects.ReadCommit(Pending.Pop).Parents do
    begin
      FOpen.Remove(Parent);
      if FKnown.Add(Parent) and FSeen.Contains(Parent) then
        Pending.Add(Parent);
    end;
end;

function TWalker.TipIds: TArray<TOid>;
begin
  Result := [];
  for var Tip in FOptions.Tips do
    Result := Result + [Tip.Id];
end;

// Collect for the usual case, where every commit that is reached is shown at once
procedure TWalker.Stream;
begin
  var Hidden := MarkHidden(FRepo.Objects, TipIds, FOptions.Hidden);
  // What is waiting, by the numbers of the commits
  var Items: TArray<TRevItem> := [];
  var Queue := TCommitQueue.Create;
  var Add: TProc<TCommit, Boolean, string> :=
      procedure(Commit: TCommit; IsLeft: Boolean; Source: string)
      begin
        if Hidden[Commit] <> 0 then
          Exit;
        Hidden[Commit] := 1;
        var Item := TRevItem.Create;
        Item.Commit := Commit;
        Item.IsLeft := IsLeft;
        Item.Source := Source;
        if Commit.Number >= Length(Items) then
          SetLength(Items, 2 * Commit.Number + 64);
        Items[Commit.Number] := Item;
        Queue.Push(Commit);
      end;
  for var Tip in FOptions.Tips do
    Add(FRepo.Objects.ReadCommit(Tip.Id), Tip.IsLeft, Tip.Source);
  while Queue.Count > 0 do
  begin
    var Commit := Queue.Pop;
    var Item := Items[Commit.Number];
    Items[Commit.Number] := nil;
    if not FOptions.SinceFilters and (Commit.Time < FOptions.Since) then
      Continue;
    Item.FIsPlain := True;
    Item.FFirstOnly := FOptions.FirstParent;
    for var Parent in FRepo.Objects.ReadParents(Commit) do
    begin
      Add(Parent, Item.IsLeft, Item.Source);
      if FOptions.FirstParent then
        Break;
    end;
    if (FTakesAll or IsWanted(Item)) and not Show(Item) then
      Exit;
  end;
end;

procedure TWalker.Collect(Stream: Boolean);
begin
  if FHidden = nil then
    FHidden := Reachable(FRepo.Objects, FOptions.Hidden);
  FKnown := THashSet<TOid>.Create;
  FOpen := THashSet<TOid>.Create;
  FSeen := THashSet<TOid>.Create;
  var Rewrites := Stream and FOptions.Rewrite and FLimits;
  var Queue := TCommitQueue.Create;
  // Hidden commits only matter for what is known when
  var Follows := (Length(FOptions.Hidden) > 0) and not FOptions.NoWalk and
      (FLimits or Assigned(FOptions.OnEdge));
  var Push: TProc<TOid> :=
      procedure(Id: TOid)
      begin
        if not Follows or not FHidden.Contains(Id) or not FSeen.Add(Id) then
          Exit;
        Queue.Push(FRepo.Objects.ReadCommit(Id));
        if not FKnown.Contains(Id) then
          FOpen.Add(Id);
      end;
  var Add: TProc<TOid, TRevItem, Boolean, string> :=
      procedure(Id: TOid; Child: TRevItem; IsLeft: Boolean; Source: string)
      begin
        var Item: TRevItem;
        if FHidden.Contains(Id) then
        begin
          if (Child <> nil) and Assigned(FOptions.OnEdge) then
            FOptions.OnEdge(Id, False);
          Push(Id);
          Exit;
        end;
        if FItems.TryGetValue(Id, Item) then
          Exit;
        Item := TRevItem.Create;
        Item.Commit := FRepo.Objects.ReadCommit(Id);
        Item.IsLeft := IsLeft;
        Item.Source := Source;
        FItems.Add(Id, Item);
        if FOptions.Order = TRevOrder.AsGiven then
          FFound.Add(Item)
        else
        begin
          Queue.Push(Item.Commit);
          if Follows then
            FOpen.Add(Id);
        end;
      end;
  var Visit: TProc<TRevItem> :=
      procedure(Item: TRevItem)
      begin
        if Item.FIsVisited then
          Exit;
        Item.FIsVisited := True;
        Simplify(Item);
        for var Parent in Item.Parents do
          Add(Parent, Item, Item.IsLeft, Item.Source);
      end;
  if Follows then
    for var Id in FOptions.Hidden do
    begin
      FKnown.Add(Id);
      Push(Id);
    end;
  if Follows then
    for var Id in FOptions.Hidden do
      Hide(Id);
  if Follows and FOptions.IsSymmetric then
    for var Id in FHidden do
    begin
      FKnown.Add(Id);
      FOpen.Remove(Id);
    end;
  for var Tip in FOptions.Tips do
    Add(Tip.Id, nil, Tip.IsLeft, Tip.Source);
  while (Queue.Count > 0) and (not Follows or (FOpen.Count > 0)) do
  begin
    var Commit := Queue.Pop;
    FOpen.Remove(Commit.Id);
    if FHidden.Contains(Commit.Id) then
    begin
      var Parents := Commit.Parents;
      if FKnown.Contains(Commit.Id) then
      begin
        Hide(Commit.Id);
        // The parents are read now, so that theirs are known too
        for var Parent in Parents do
          Hide(Parent);
      end
      else
      begin
        // It looks like the others until its child is reached
        var Early := TRevItem.Create;
        Early.Commit := Commit;
        Simplify(Early);
        Parents := Early.Parents;
        if Assigned(FOptions.OnEdge) then
          FOptions.OnEdge(Commit.Id, True);
      end;
      for var Parent in Parents do
        Push(Parent);
      Continue;
    end;
    var Item := FItems[Commit.Id];
    if FOptions.NoWalk then
      Item.Parents := Item.Commit.Parents
    else
    begin
      if not FOptions.SinceFilters and (Item.Commit.Time < FOptions.Since) then
      begin
        FHidden.Add(Item.Commit.Id);
        Continue;
      end;
      Visit(Item);
    end;
    if not Stream then
      FFound.Add(Item)
    else if IsWanted(Item) then
    begin
      if Rewrites then
        for var Parent in Item.Parents do
        begin
          // The commits that are passed over are looked at now, not when their time comes
          var Id := Parent;
          var Other: TRevItem;
          while FItems.TryGetValue(Id, Other) do
          begin
            Visit(Other);
            if not Other.FSame or FOptions.Sparse or (Length(Other.Parents) <> 1) then
              Break;
            Id := Other.Parents[0];
          end;
        end;
      if Rewrites then
        RewriteParentsOf(Item);
      if not Show(Item) then
        Exit;
    end;
  end;
end;

// Everything below the left side is left
procedure TWalker.SpreadSides;
begin
  var Pending := TVec<TRevItem>.Create;
  for var Item in FFound.ToArray do
    if Item.IsLeft then
      Pending.Add(Item);
  while Pending.Count > 0 do
    for var Parent in Pending.Pop.Parents do
    begin
      var Other: TRevItem;
      if FItems.TryGetValue(Parent, Other) and not Other.IsLeft then
      begin
        Other.IsLeft := True;
        Pending.Add(Other);
      end;
    end;
end;

procedure TWalker.FindCopies;
begin
  // The commits of both sides by their changes
  var Known := TDictionary<TOid, TArray<TRevItem>>.Create;
  try
    var Lefts := 0;
    var Rights := 0;
    for var Item in FFound.ToArray do
      if Item.IsLeft then
        Inc(Lefts)
      else
        Inc(Rights);
    if (Lefts = 0) or (Rights = 0) then
      Exit;
    for var Item in FFound.ToArray do
    begin
      if Length(Item.Commit.Parents) > 1 then
        Continue;
      var Name := PatchIdOf(FRepo, Item.Commit, FOptions.Spec);
      var Old: TArray<TRevItem>;
      if not Known.TryGetValue(Name, Old) then
        Old := [];
      for var Other in Old do
        if Other.IsLeft <> Item.IsLeft then
        begin
          Other.IsCopy := True;
          Item.IsCopy := True;
        end;
      Known.AddOrSetValue(Name, Old + [Item]);
    end;
  finally
    Known.Free;
  end;
end;

procedure TWalker.KeepPaths;
begin
  var Bottoms := THashSet<TOid>.Create;
  var Above := THashSet<TOid>.Create;
  try
    var Ends := FOptions.PathThrough;
    if Length(Ends) = 0 then
      Ends := FOptions.Hidden;
    for var Id in Ends do
    begin
      Bottoms.Add(Id);
      Above.Add(Id);
    end;
    var HasNew := True;
    while HasNew do
    begin
      HasNew := False;
      for var I := FFound.Count - 1 downto 0 do
        if not Above.Contains(FFound[I].Commit.Id) then
          for var Parent in FFound[I].Commit.Parents do
            if Above.Contains(Parent) then
            begin
              HasNew := Above.Add(FFound[I].Commit.Id);
              Break;
            end;
    end;
    var Below: THashSet<TOid> := nil;
    var Middle: TArray<TOid> := [];
    for var Id in FOptions.PathThrough do
      if FItems.ContainsKey(Id) then
        Middle := Middle + [Id];
    if Length(Middle) > 0 then
      Below := Reachable(FRepo.Objects, Middle);
    try
      var Kept := TVec<TRevItem>.Create;
      for var Item in FFound.ToArray do
        if Above.Contains(Item.Commit.Id) or (Below <> nil) and Below.Contains(Item.Commit.Id) then
          Kept.Add(Item)
        else
        begin
          FHidden.Add(Item.Commit.Id);
          FItems.Remove(Item.Commit.Id);
        end;
      FFound := Kept;
    finally
      Below.Free;
    end;
  finally
    Bottoms.Free;
    Above.Free;
  end;
end;

// The parents that are not reachable from the others. One that has the same files is always kept.
function TWalker.WithoutAncestors(
  const Item: TRevItem;
  const Parents: TArray<TOid>
): TArray<TOid>;
begin
  Result := [];
  for var I := 0 to High(Parents) do
  begin
    var IsNeeded := True;
    for var J := 0 to High(Parents) do
      if (I <> J) and IsAncestor(FRepo.Objects, Parents[I], Parents[J]) then
        IsNeeded := False;
    var Other: TRevItem;
    if IsNeeded and FItems.TryGetValue(Parents[I], Other) and Other.FSame and
        (Length(Other.Parents) = 0) then
      IsNeeded := False;
    if IsNeeded then
      Result := Result + [Parents[I]];
  end;
  for var Parent in Result do
    if TArray.Contains<TOid>(Item.FSameParents, Parent) then
      Exit;
  for var Same in Parents do
    if TArray.Contains<TOid>(Item.FSameParents, Same) then
    begin
      var Kept := Result;
      Result := [];
      for var Parent in Parents do
        if (Parent = Same) or TArray.Contains<TOid>(Kept, Parent) then
          Result := Result + [Parent];
      Exit;
    end;
end;

// Replaces each commit by what it is simplified to (`--simplify-merges`)
procedure TWalker.SimplifyMerges;
begin
  var Simple := TDictionary<TOid, TOid>.Create;
  try
    // The parents come before the children
    for var I := FFound.Count - 1 downto 0 do
    begin
      var Item := FFound[I];
      var SameParents: TArray<TOid> := [];
      var Parents: TArray<TOid> := [];
      for var Parent in Item.Parents do
      begin
        var Id := Parent;
        if not Simple.TryGetValue(Parent, Id) then
          Id := Parent;
        if not TArray.Contains<TOid>(Parents, Id) then
          Parents := Parents + [Id];
        if TArray.Contains<TOid>(Item.FSameParents, Parent) then
          SameParents := SameParents + [Id];
      end;
      Item.FSameParents := SameParents;
      if Length(Parents) > 1 then
        Parents := WithoutAncestors(Item, Parents);
      Item.FOldParents := Item.Parents;
      Item.Parents := Parents;
      // Hidden parents do not count here either
      var Counted: TArray<TOid> := [];
      for var Parent in Parents do
        if Counts(Parent) then
          Counted := Counted + [Parent];
      if Length(Counted) = 0 then
        Counted := Parents;
      // It is only compared again when it has lost some
      if (Length(Parents) > 0) and (Length(Parents) < Length(Item.FOldParents)) then
      begin
        Item.FSame := True;
        for var Parent in Counted do
          Item.FSame := Item.FSame and TArray.Contains<TOid>(SameParents, Parent);
      end;
      var Target := Item.Commit.Id;
      if Item.FSame and (Length(Counted) = 1) then
        Target := Counted[0];
      Simple.Add(Item.Commit.Id, Target);
    end;
    var Kept := TVec<TRevItem>.Create;
    for var Item in FFound.ToArray do
      if Simple[Item.Commit.Id] = Item.Commit.Id then
        Kept.Add(Item);
    FFound := Kept;
  finally
    Simple.Free;
  end;
end;

procedure TWalker.FindChildren;
begin
  for var Item in FFound.ToArray do
    for var Parent in Item.Parents do
    begin
      var Other: TRevItem;
      if FItems.TryGetValue(Parent, Other) then
        Other.Children := [Item.Commit.Id] + Other.Children;
    end;
end;

// Passes over the parents that are left out because they do not change the paths
procedure TWalker.RewriteParents;
begin
  for var Item in FFound.ToArray do
    Item.FOldParents := Item.Parents;
  for var Item in FFound.ToArray do
    RewriteParentsOf(Item);
end;

procedure TWalker.RewriteParentsOf(const Item: TRevItem);
begin
  if Length(Item.FOldParents) = 0 then
    Item.FOldParents := Item.Parents;
  var Parents: TArray<TOid> := [];
  for var Parent in Item.FOldParents do
  begin
    var Id := Parent;
    var Other: TRevItem;
    while FItems.TryGetValue(Id, Other) and Other.FSame and not FOptions.Sparse do
    begin
      var Next := Before(Other);
      if Length(Next) > 1 then
        Next := CountedParents(Other);
      if Length(Next) = 1 then
        Id := Next[0]
      else
      begin
        // The history ends there, or it is a merge
        if Length(Before(Other)) = 0 then
          Id := TOid.Zero;
        Break;
      end;
    end;
    if not Id.IsZero and not TArray.Contains<TOid>(Parents, Id) then
      Parents := Parents + [Id];
  end;
  Item.Parents := Parents;
end;

// Puts every commit after all of its children
function TWalker.Sort(const Items: TArray<TRevItem>; Order: TRevOrder): TArray<TRevItem>;
begin
  if Order in [TRevOrder.ByDate, TRevOrder.AsGiven] then
    Exit(Items);
  var Children := TDictionary<TOid, Integer>.Create;
  var ByAuthor := TDictionary<TOid, TCommit>.Create;
  try
    for var Item in Items do
      Children.Add(Item.Commit.Id, 0);
    for var Item in Items do
      for var Parent in Item.FOrderParents do
        if Children.ContainsKey(Parent) then
          Children[Parent] := Children[Parent] + 1;
    var Sorted := TVec<TRevItem>.Create;
    // Either the last one comes next, or the newest one
    var Stack := TVec<TRevItem>.Create;
    var Queue := TCommitQueue.Create;
    var Ready: TProc<TRevItem> :=
        procedure(Item: TRevItem)
        begin
          if Order = TRevOrder.Topological then
            Stack.Add(Item)
          else if Order = TRevOrder.TopologicalByDate then
            Queue.Push(Item.Commit)
          else
          begin
            // The queue looks at the time of a copy
            var Name: string;
            var Email: string;
            var Zone: string;
            var Copy_ := TCommit.Create;
            Copy_.Id := Item.Commit.Id;
            SplitIdent(Item.Commit.Author, Name, Email, Copy_.Time, Zone);
            Queue.Push(Copy_);
          end;
        end;
    if Order = TRevOrder.Topological then
    begin
      for var I := High(Items) downto 0 do
        if Children[Items[I].Commit.Id] = 0 then
          Ready(Items[I]);
    end
    else
      for var Item in Items do
        if Children[Item.Commit.Id] = 0 then
          Ready(Item);
    while (Stack.Count > 0) or (Queue.Count > 0) do
    begin
      var Item: TRevItem;
      if Stack.Count > 0 then
        Item := Stack.Pop
      else
        Item := FItems[Queue.Pop.Id];
      Sorted.Add(Item);
      for var Parent in Item.FOrderParents do
        if Children.ContainsKey(Parent) then
        begin
          Children[Parent] := Children[Parent] - 1;
          if Children[Parent] = 0 then
            Ready(FItems[Parent]);
        end;
    end;
    Result := Sorted.ToArray;
  finally
    Children.Free;
    ByAuthor.Free;
  end;
end;

// Returns False when no more commits are to be shown
function TWalker.Show(const Item: TRevItem): Boolean;
begin
  if FSkipped < FOptions.Skip then
  begin
    Inc(FSkipped);
    Exit(True);
  end;
  if (FOptions.MaxCount >= 0) and (FShown >= FOptions.MaxCount) then
    Exit(False);
  if FVisit(Item) then
    Inc(FShown);
  Result := (FOptions.MaxCount < 0) or (FShown < FOptions.MaxCount);
end;

procedure TWalker.FindBoundary(const Shown: TArray<TRevItem>; out Border: TArray<TRevItem>);
begin
  var Known := THashSet<TOid>.Create;
  Border := [];
  try
    for var Item in Shown do
      Known.Add(Item.Commit.Id);
    for var Item in Shown do
      for var Parent in Item.Parents do
        if Known.Add(Parent) then
        begin
          var Other: TRevItem;
          if not FItems.TryGetValue(Parent, Other) then
          begin
            Other := TRevItem.Create;
            Other.Commit := FRepo.Objects.ReadCommit(Parent);
            Other.Parents := Other.Commit.Parents;
            Other.FOrderParents := Other.Parents;
            FItems.Add(Parent, Other);
          end;
          Other.IsBoundary := True;
          // The last one that was found comes first, as far as the order allows
          Border := [Other] + Border;
        end;
  finally
    Known.Free;
  end;
  if FOptions.Order in [TRevOrder.ByDate, TRevOrder.AsGiven] then
    Border := Sort(Border, TRevOrder.Topological)
  else
    Border := Sort(Border, FOptions.Order);
end;

procedure TWalker.Run;
begin
  if (FOptions.Order in [TRevOrder.ByDate, TRevOrder.AsGiven]) and not FOptions.Reversed and
      not FOptions.Boundary and not FOptions.CherryPick and not FOptions.CherryMark and
      not FOptions.AncestryPath and not FOptions.Children and not FOptions.Graph and
      (not FOptions.Rewrite or not FOptions.SimplifyMerges and (Length(FOptions.Hidden) = 0)) and
      not FOptions.LeftOnly and not FOptions.RightOnly and
      (FOptions.Order <> TRevOrder.AsGiven) then
  begin
    if FOptions.MaxCount = 0 then
      Exit;
    if FLimits or FOptions.NoWalk or Assigned(FOptions.OnEdge) then
      Collect(True)
    else
      Stream;
    Exit;
  end;
  if FOptions.AncestryPath and FLimits then
  begin
    // What is not on the path is hidden before the history is made simpler
    FLimits := False;
    Collect(False);
    KeepPaths;
    FLimits := True;
    FItems.Clear;
    FFound := TVec<TRevItem>.Create;
  end;
  Collect(False);
  if FOptions.NoWalk then
    for var Item in FFound.ToArray do
      Item.Parents := Item.Commit.Parents;
  SpreadSides;
  if FOptions.CherryPick or FOptions.CherryMark then
    FindCopies;
  if FOptions.AncestryPath and not FLimits then
    KeepPaths;
  var Sorted := TVec<TRevItem>.Create;
  Sorted.AddRange(Sort(FFound.ToArray, FOptions.Order));
  FFound := Sorted;
  if FOptions.SimplifyMerges then
    SimplifyMerges;
  var Items := FFound.ToArray;
  if FOptions.Children then
    FindChildren;
  if FOptions.Rewrite then
    RewriteParents;
  // What is going to be shown, for the border and for the order from the end
  var Shown := TVec<TRevItem>.Create;
  var Limit := High(Int64);
  if FOptions.MaxCount >= 0 then
    Limit := Int64(FOptions.Skip) + FOptions.MaxCount;
  for var Item in Items do
    if (Shown.Count < Limit) and IsWanted(Item) then
      Shown.Add(Item);
  var List := Shown.ToArray;
  var Border: TArray<TRevItem> := [];
  if FOptions.Boundary then
    FindBoundary(Copy(List, FOptions.Skip, Length(List)), Border);
  if FOptions.Graph then
    for var Item in List + Border do
    begin
      Item.Drawn := [];
      for var Parent in Item.Parents do
      begin
        var Other: TRevItem;
        if FItems.TryGetValue(Parent, Other) and
            (Other.IsBoundary or not FHidden.Contains(Parent) and IsWanted(Other)) then
          Item.Drawn := Item.Drawn + [Parent];
      end;
    end;
  if FOptions.Reversed then
  begin
    List := Copy(List, FOptions.Skip, Length(List));
    for var I := High(Border) downto 0 do
      FVisit(Border[I]);
    for var I := High(List) downto 0 do
      FVisit(List[I]);
    Exit;
  end;
  // Commits that Visit does not show do not count, so that more may follow
  for var Item in Items do
    if IsWanted(Item) and not Show(Item) then
      Break;
  for var Item in Border do
    FVisit(Item);
end;

procedure WalkRevisions(
  const Repo: TRepo;
  const Options: TRevOptions;
  const Visit: TFunc<TRevItem, Boolean>
);
begin
  var Walker := TWalker.Create(Repo, Options);
  Walker.FVisit := Visit;
  Walker.Run;
end;

end.
