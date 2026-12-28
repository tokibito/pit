unit Pit.History;

// Walks commits: in the order of git log, merge bases and reachability.

interface

uses
  Pit.Base,
  Pit.Objects,
  Pit.Oid,
  System.Generics.Collections;

type
  // Commits by a number, mostly their time: the largest first. Equal ones keep the order of
  // insertion.
  TCommitQueue = class(TRefObject)
  private
    FItems: TArray<TCommit>;
    FKeys: TArray<Int64>;
    FOrders: TArray<Integer>;
    FCount: Integer;
    FNext: Integer;
  public
    procedure Push(const Commit: TCommit); overload;
    procedure Push(const Commit: TCommit; const Key: Int64); overload;
    function Pop: TCommit;
    property Count: Integer read FCount;
  end;

  // Notes about the commits of a store, which are 0 at first
  TCommitNotes = class(TRefObject)
  private
    FValues: TArray<Integer>;
    function GetValue(const Commit: TCommit): Integer;
    procedure SetValue(const Commit: TCommit; Value: Integer);
  public
    property Values[const Commit: TCommit]: Integer read GetValue write SetValue; default;
  end;

  TWalkOrder = (ByDate, Topological);

  TWalkOptions = record
    Order: TWalkOrder;
    Reversed: Boolean;
    FirstParent: Boolean;
    // 0 or less for no limit
    MaxCount: Integer;
    Skip: Integer;
    // Called for each commit in order; False leaves the commit out
    Filter: TFunc<TCommit, Boolean>;
    // The parents to go on with, when not all of them
    Follow: TFunc<TCommit, TArray<TOid>>;
    // The same for the commits that are left out
    FollowHidden: TFunc<TCommit, TArray<TOid>>;
  end;

// The commits reachable from Tips but not from Hidden
function WalkCommits(
  const Objects: TObjectStore;
  const Tips, Hidden: TArray<TOid>;
  const Options: TWalkOptions
): TArray<TCommit>;

// All commits reachable from the tips. Follow gives the parents to go on with
function Reachable(
  const Objects: TObjectStore;
  const Tips: TArray<TOid>;
  const Follow: TFunc<TCommit, TArray<TOid>> = nil
): THashSet<TOid>;
// Notes with 1 for them
function MarkReachable(
  const Objects: TObjectStore;
  const Tips: TArray<TOid>;
  const Follow: TFunc<TCommit, TArray<TOid>> = nil
): TCommitNotes;
// Notes that are not 0 for the commits that Hidden reach, as far as Tips reach them too
function MarkHidden(const Objects: TObjectStore; const Tips, Hidden: TArray<TOid>): TCommitNotes;
// A number that is larger than the ones of all commits below. Reads all of them unless they are in
// the commit graph.
function GenerationOf(const Objects: TObjectStore; const Commit: TCommit): Int64;

// The best common ancestors, the newest first
function MergeBases(const Objects: TObjectStore; const A, B: TOid): TArray<TOid>;
function IsAncestor(const Objects: TObjectStore; const Ancestor, Descendant: TOid): Boolean;

// How many commits only A and only B can reach
procedure CountAheadBehind(
  const Objects: TObjectStore;
  const A, B: TOid;
  out Ahead, Behind: Integer
);

implementation

{ TCommitQueue }

procedure TCommitQueue.Push(const Commit: TCommit);
begin
  Push(Commit, Commit.Time);
end;

procedure TCommitQueue.Push(const Commit: TCommit; const Key: Int64);
begin
  if FCount = Length(FItems) then
  begin
    SetLength(FItems, FCount * 2 + 16);
    SetLength(FKeys, FCount * 2 + 16);
    SetLength(FOrders, FCount * 2 + 16);
  end;
  var At := FCount;
  Inc(FCount);
  // A new one comes after all with the same key
  while At > 0 do
  begin
    var Parent := (At - 1) shr 1;
    if FKeys[Parent] >= Key then
      Break;
    FItems[At] := FItems[Parent];
    FKeys[At] := FKeys[Parent];
    FOrders[At] := FOrders[Parent];
    At := Parent;
  end;
  FItems[At] := Commit;
  FKeys[At] := Key;
  FOrders[At] := FNext;
  Inc(FNext);
end;

function TCommitQueue.Pop: TCommit;
begin
  Result := FItems[0];
  Dec(FCount);
  // The last one finds its place from the top
  var Item := FItems[FCount];
  var Key := FKeys[FCount];
  var Order := FOrders[FCount];
  FItems[FCount] := nil;
  if FCount = 0 then
    Exit;
  var At := 0;
  while True do
  begin
    var Child := 2 * At + 1;
    if Child >= FCount then
      Break;
    if (Child + 1 < FCount) and
        ((FKeys[Child + 1] > FKeys[Child]) or
        (FKeys[Child + 1] = FKeys[Child]) and (FOrders[Child + 1] < FOrders[Child])) then
      Inc(Child);
    if (Key > FKeys[Child]) or (Key = FKeys[Child]) and (Order < FOrders[Child]) then
      Break;
    FItems[At] := FItems[Child];
    FKeys[At] := FKeys[Child];
    FOrders[At] := FOrders[Child];
    At := Child;
  end;
  FItems[At] := Item;
  FKeys[At] := Key;
  FOrders[At] := Order;
end;

{ TCommitNotes }

function TCommitNotes.GetValue(const Commit: TCommit): Integer;
begin
  Result := 0;
  if Commit.Number < Length(FValues) then
    Result := FValues[Commit.Number];
end;

procedure TCommitNotes.SetValue(const Commit: TCommit; Value: Integer);
begin
  if Commit.Number >= Length(FValues) then
    SetLength(FValues, 2 * Commit.Number + 64);
  FValues[Commit.Number] := Value;
end;

// The parents to go on with
function ParentsOf(
  const Objects: TObjectStore;
  const Commit: TCommit;
  const Follow: TFunc<TCommit, TArray<TOid>>
): TArray<TCommit>;
begin
  if not Assigned(Follow) then
    Exit(Objects.ReadParents(Commit));
  Result := [];
  for var Id in Follow(Commit) do
    Result := Result + [Objects.ReadCommit(Id)];
end;

function MarkReachable(
  const Objects: TObjectStore;
  const Tips: TArray<TOid>;
  const Follow: TFunc<TCommit, TArray<TOid>>
): TCommitNotes;
begin
  Result := TCommitNotes.Create;
  var Pending := TVec<TCommit>.Create;
  for var Id in Tips do
    Pending.Add(Objects.ReadCommit(Id));
  while Pending.Count > 0 do
  begin
    var Commit := Pending.Pop;
    if Result[Commit] <> 0 then
      Continue;
    Result[Commit] := 1;
    for var Parent in ParentsOf(Objects, Commit, Follow) do
      if Result[Parent] = 0 then
        Pending.Add(Parent);
  end;
end;

function Reachable(
  const Objects: TObjectStore;
  const Tips: TArray<TOid>;
  const Follow: TFunc<TCommit, TArray<TOid>>
): THashSet<TOid>;
begin
  Result := THashSet<TOid>.Create;
  var Notes := TCommitNotes.Create;
  var Pending := TVec<TCommit>.Create;
  for var Id in Tips do
    Pending.Add(Objects.ReadCommit(Id));
  while Pending.Count > 0 do
  begin
    var Commit := Pending.Pop;
    if Notes[Commit] <> 0 then
      Continue;
    Notes[Commit] := 1;
    Result.Add(Commit.Id);
    for var Parent in ParentsOf(Objects, Commit, Follow) do
      if Notes[Parent] = 0 then
        Pending.Add(Parent);
  end;
end;

// As in the commit graph (gitformat-commit-graph): the corrected date, which is at least the time
// of the commit, or the longest way to a commit without parents
function GenerationOf(const Objects: TObjectStore; const Commit: TCommit): Int64;
begin
  if Commit.Generation > 0 then
    Exit(Commit.Generation);
  var UsesDates := (Objects.Graph = nil) or Objects.Graph.HasDates;
  var Pending := TVec<TCommit>.Create;
  Pending.Add(Commit);
  while Pending.Count > 0 do
  begin
    var Current := Pending.Last;
    if Current.Generation > 0 then
    begin
      Pending.Pop;
      Continue;
    end;
    var Largest: Int64 := 0;
    var IsReady := True;
    for var Parent in Objects.ReadParents(Current) do
      if Parent.Generation = 0 then
      begin
        Pending.Add(Parent);
        IsReady := False;
      end
      else if Parent.Generation > Largest then
        Largest := Parent.Generation;
    if not IsReady then
      Continue;
    Current.Generation := Largest + 1;
    if UsesDates and (Current.Time > Largest) then
      Current.Generation := Current.Time;
    Pending.Pop;
  end;
  Result := Commit.Generation;
end;

const
  FromA = 1;
  FromB = 2;
  // Below a common ancestor
  Stale = 4;
  Queued = 8;

type
  // Walks from two sides by the generation, so that a commit comes after all of its children: what
  // is known about it is complete by then
  TPainter = class(TRefObject)
  private
    FObjects: TObjectStore;
    FQueue: TCommitQueue;
    FWanted: TArray<Boolean>;
    // How many queued commits have wanted notes
    FOpen: Integer;
  public
    Notes: TCommitNotes;
    // The walk ends when no commit with one of the Wanted notes is left
    constructor Create(const AObjects: TObjectStore; const Wanted: TArray<Integer>);
    procedure Add(const Commit: TCommit; Note: Integer);
    // The next commit, or nil. The caller adds its parents.
    function Next: TCommit;
  end;

constructor TPainter.Create(const AObjects: TObjectStore; const Wanted: TArray<Integer>);
begin
  inherited Create;
  FObjects := AObjects;
  FQueue := TCommitQueue.Create;
  Notes := TCommitNotes.Create;
  SetLength(FWanted, 8);
  for var Value in Wanted do
    FWanted[Value] := True;
end;

procedure TPainter.Add(const Commit: TCommit; Note: Integer);
begin
  var Old := Notes[Commit];
  var New := Old or Note;
  if New = Old then
    Exit;
  Notes[Commit] := New;
  if Old = 0 then
    FQueue.Push(Commit, GenerationOf(FObjects, Commit))
  else if FWanted[Old] then
    Dec(FOpen);
  if FWanted[New] then
    Inc(FOpen);
end;

function TPainter.Next: TCommit;
begin
  if FOpen = 0 then
    Exit(nil);
  Result := FQueue.Pop;
  if FWanted[Notes[Result]] then
    Dec(FOpen);
end;

function MarkHidden(const Objects: TObjectStore; const Tips, Hidden: TArray<TOid>): TCommitNotes;
begin
  if Length(Hidden) = 0 then
    Exit(TCommitNotes.Create);
  if Objects.Graph = nil then
    Exit(MarkReachable(Objects, Hidden));
  var Painter := TPainter.Create(Objects, [FromA]);
  for var Id in Hidden do
    Painter.Add(Objects.ReadCommit(Id), FromB);
  for var Id in Tips do
    Painter.Add(Objects.ReadCommit(Id), FromA);
  while True do
  begin
    var Commit := Painter.Next;
    if Commit = nil then
      Break;
    for var Parent in Objects.ReadParents(Commit) do
      Painter.Add(Parent, Painter.Notes[Commit]);
  end;
  for var I := 0 to High(Painter.Notes.FValues) do
    Painter.Notes.FValues[I] := Painter.Notes.FValues[I] and FromB;
  Result := Painter.Notes;
end;

// Puts every commit after all of its children, and else keeps lines of history together
function SortTopologically(
  const Objects: TObjectStore;
  const Commits: TArray<TCommit>;
  FirstParent: Boolean
): TArray<TCommit>;
begin
  // One more than the children that are still to come, or 0 for a commit that is not wanted
  var Children := TCommitNotes.Create;
  for var Commit in Commits do
    Children[Commit] := 1;
  for var Commit in Commits do
    for var Parent in Objects.ReadParents(Commit) do
    begin
      if Children[Parent] > 0 then
        Children[Parent] := Children[Parent] + 1;
      if FirstParent then
        Break;
    end;
  var Sorted := TVec<TCommit>.Create;
  var Ready := TVec<TCommit>.Create;
  for var I := High(Commits) downto 0 do
    if Children[Commits[I]] = 1 then
      Ready.Add(Commits[I]);
  while Ready.Count > 0 do
  begin
    var Commit := Ready.Pop;
    Sorted.Add(Commit);
    for var Parent in Objects.ReadParents(Commit) do
    begin
      if Children[Parent] > 0 then
      begin
        Children[Parent] := Children[Parent] - 1;
        if Children[Parent] = 1 then
          Ready.Add(Parent);
      end;
      if FirstParent then
        Break;
    end;
  end;
  Result := Sorted.ToArray;
end;

function WalkCommits(
  const Objects: TObjectStore;
  const Tips, Hidden: TArray<TOid>;
  const Options: TWalkOptions
): TArray<TCommit>;
begin
  var Found := TVec<TCommit>.Create;
  var Seen: TCommitNotes := nil;
  // The graph does not know of other ways to go on
  if Assigned(Options.FollowHidden) or Assigned(Options.Follow) then
    Seen := MarkReachable(Objects, Hidden, Options.FollowHidden)
  else
    Seen := MarkHidden(Objects, Tips, Hidden);
  var Queue := TCommitQueue.Create;
  for var Tip in Tips do
  begin
    var Commit := Objects.ReadCommit(Tip);
    if Seen[Commit] <> 0 then
      Continue;
    Seen[Commit] := 1;
    Queue.Push(Commit);
  end;
  // Only the simple order can stop early
  var Limit := 0;
  if (Options.Order = TWalkOrder.ByDate) and (Options.MaxCount > 0) then
    Limit := Options.Skip + Options.MaxCount;
  while (Queue.Count > 0) and ((Limit = 0) or (Found.Count < Limit)) do
  begin
    var Commit := Queue.Pop;
    if not Assigned(Options.Filter) or Options.Filter(Commit) then
      Found.Add(Commit);
    for var Parent in ParentsOf(Objects, Commit, Options.Follow) do
    begin
      if Seen[Parent] = 0 then
      begin
        Seen[Parent] := 1;
        Queue.Push(Parent);
      end;
      if Options.FirstParent then
        Break;
    end;
  end;
  Result := Found.ToArray;
  if Options.Order = TWalkOrder.Topological then
    Result := SortTopologically(Objects, Result, Options.FirstParent);
  if (Options.Skip > 0) or (Options.MaxCount > 0) then
  begin
    var Count := Length(Result);
    if Options.MaxCount > 0 then
      Count := Options.MaxCount;
    Result := Copy(Result, Options.Skip, Count);
  end;
  if Options.Reversed then
  begin
    var Count := Length(Result);
    for var I := 0 to Count div 2 - 1 do
      Exchange(Result, I, Count - 1 - I);
  end;
end;

// Common ancestors by the time, without reading the whole history. Some may be reachable from
// others.
function PaintDown(const Objects: TObjectStore; const A, B: TOid): TArray<TOid>;
begin
  var Notes := TCommitNotes.Create;
  var Found := TVec<TCommit>.Create;
  var Queue := TCommitQueue.Create;
  // The queued commits that can still give a result
  var Fresh := 0;
  var Paint: TProc<TCommit, Integer> :=
      procedure(Commit: TCommit; Flags: Integer)
      begin
        var Old := Notes[Commit];
        var New := Old or Flags;
        if New = Old then
          Exit;
        Notes[Commit] := New or Queued;
        if Old and Queued = 0 then
          Queue.Push(Commit)
        else if Old and Stale = 0 then
          Dec(Fresh);
        if New and Stale = 0 then
          Inc(Fresh);
      end;
  Paint(Objects.ReadCommit(A), FromA);
  Paint(Objects.ReadCommit(B), FromB);
  while (Queue.Count > 0) and (Fresh > 0) do
  begin
    var Commit := Queue.Pop;
    var Mine := Notes[Commit] and not Queued;
    Notes[Commit] := Mine;
    if Mine and Stale = 0 then
      Dec(Fresh);
    if Mine and (FromA or FromB) = (FromA or FromB) then
    begin
      if Mine and Stale = 0 then
        Found.Add(Commit);
      Mine := Mine or Stale;
    end;
    for var Parent in Objects.ReadParents(Commit) do
      Paint(Parent, Mine);
  end;
  // A result may be stale later
  Result := [];
  for var Commit in Found.ToArray do
    if Notes[Commit] and Stale = 0 then
    begin
      Notes[Commit] := Notes[Commit] or Stale;
      Result := Result + [Commit.Id];
    end;
end;

// The same by generations: what is found is not reachable from another common ancestor
function PaintByGeneration(const Objects: TObjectStore; const A, B: TOid): TArray<TOid>;
begin
  var Painter := TPainter.Create(Objects, [FromA, FromB, FromA or FromB]);
  Painter.Add(Objects.ReadCommit(A), FromA);
  Painter.Add(Objects.ReadCommit(B), FromB);
  var Found := TCommitQueue.Create;
  while True do
  begin
    var Commit := Painter.Next;
    if Commit = nil then
      Break;
    var Mine := Painter.Notes[Commit];
    if Mine = FromA or FromB then
    begin
      Found.Push(Commit);
      Mine := Mine or Stale;
    end;
    for var Parent in Objects.ReadParents(Commit) do
      Painter.Add(Parent, Mine);
  end;
  Result := [];
  while Found.Count > 0 do
    Result := Result + [Found.Pop.Id];
end;

function IsAncestor(const Objects: TObjectStore; const Ancestor, Descendant: TOid): Boolean;
begin
  if Ancestor = Descendant then
    Exit(True);
  if Objects.Graph = nil then
    Exit(TArray.Contains<TOid>(PaintDown(Objects, Ancestor, Descendant), Ancestor));
  // No commit with a lower generation can lead to it
  var Wanted := Objects.ReadCommit(Ancestor);
  var Lowest := GenerationOf(Objects, Wanted);
  var Notes := TCommitNotes.Create;
  var Pending := TVec<TCommit>.Create;
  Pending.Add(Objects.ReadCommit(Descendant));
  while Pending.Count > 0 do
    for var Parent in Objects.ReadParents(Pending.Pop) do
    begin
      if Parent.Id = Ancestor then
        Exit(True);
      if (Notes[Parent] = 0) and (GenerationOf(Objects, Parent) > Lowest) then
      begin
        Notes[Parent] := 1;
        Pending.Add(Parent);
      end;
    end;
  Result := False;
end;

function MergeBases(const Objects: TObjectStore; const A, B: TOid): TArray<TOid>;
begin
  if A = B then
    Exit([A]);
  if Objects.Graph <> nil then
    Exit(PaintByGeneration(Objects, A, B));
  var Found := PaintDown(Objects, A, B);
  if Length(Found) <= 1 then
    Exit(Found);
  Result := [];
  for var I := 0 to High(Found) do
  begin
    var Best := True;
    for var J := 0 to High(Found) do
      if (I <> J) and IsAncestor(Objects, Found[I], Found[J]) then
        Best := False;
    if Best then
      Result := Result + [Found[I]];
  end;
end;

procedure CountAheadBehind(
  const Objects: TObjectStore;
  const A, B: TOid;
  out Ahead, Behind: Integer
);
begin
  Ahead := 0;
  Behind := 0;
  if A = B then
    Exit;
  var Painter := TPainter.Create(Objects, [FromA, FromB]);
  Painter.Add(Objects.ReadCommit(A), FromA);
  Painter.Add(Objects.ReadCommit(B), FromB);
  while True do
  begin
    var Commit := Painter.Next;
    if Commit = nil then
      Break;
    var Mine := Painter.Notes[Commit];
    if Mine = FromA then
      Inc(Ahead)
    else if Mine = FromB then
      Inc(Behind);
    for var Parent in Objects.ReadParents(Commit) do
      Painter.Add(Parent, Mine);
  end;
end;

end.
