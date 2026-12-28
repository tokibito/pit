unit Pit.History;

// Walks commits: in the order of git log, merge bases and reachability.

interface

uses
  Pit.Base,
  Pit.Objects,
  Pit.Oid,
  System.Generics.Collections;

type
  // Commits by time, the newest first. Equal times keep the order of insertion.
  TCommitQueue = class(TRefObject)
  private
    FItems: TArray<TCommit>;
    FOrders: TArray<Integer>;
    FCount: Integer;
    FNext: Integer;
    function Before(X, Y: Integer): Boolean;
    procedure Swap(X, Y: Integer);
  public
    procedure Push(const Commit: TCommit);
    function Pop: TCommit;
    property Count: Integer read FCount;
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

function TCommitQueue.Before(X, Y: Integer): Boolean;
begin
  if FItems[X].Time <> FItems[Y].Time then
    Exit(FItems[X].Time > FItems[Y].Time);
  Result := FOrders[X] < FOrders[Y];
end;

procedure TCommitQueue.Swap(X, Y: Integer);
begin
  Exchange(FItems, X, Y);
  Exchange(FOrders, X, Y);
end;

procedure TCommitQueue.Push(const Commit: TCommit);
begin
  if FCount = Length(FItems) then
  begin
    SetLength(FItems, FCount * 2 + 16);
    SetLength(FOrders, FCount * 2 + 16);
  end;
  FItems[FCount] := Commit;
  FOrders[FCount] := FNext;
  Inc(FNext);
  var At := FCount;
  Inc(FCount);
  while (At > 0) and Before(At, (At - 1) div 2) do
  begin
    Swap(At, (At - 1) div 2);
    At := (At - 1) div 2;
  end;
end;

function TCommitQueue.Pop: TCommit;
begin
  Result := FItems[0];
  Dec(FCount);
  Swap(0, FCount);
  FItems[FCount] := nil;
  var At := 0;
  while True do
  begin
    var Best := At;
    for var Child := 2 * At + 1 to 2 * At + 2 do
      if (Child < FCount) and Before(Child, Best) then
        Best := Child;
    if Best = At then
      Break;
    Swap(At, Best);
    At := Best;
  end;
end;

function Reachable(
  const Objects: TObjectStore;
  const Tips: TArray<TOid>;
  const Follow: TFunc<TCommit, TArray<TOid>>
): THashSet<TOid>;
begin
  Result := THashSet<TOid>.Create;
  var Pending := TVec<TOid>.Create;
  Pending.AddRange(Tips);
  while Pending.Count > 0 do
  begin
    var Id := Pending.Pop;
    if not Result.Add(Id) then
      Continue;
    var Commit := Objects.ReadCommit(Id);
    var Parents := Commit.Parents;
    if Assigned(Follow) then
      Parents := Follow(Commit);
    for var Parent in Parents do
      if not Result.Contains(Parent) then
        Pending.Add(Parent);
  end;
end;

// Puts every commit after all of its children, and else keeps lines of history together
function SortTopologically(const Commits: TArray<TCommit>; FirstParent: Boolean): TArray<TCommit>;
begin
  var Children := TDictionary<TOid, Integer>.Create;
  var ById := TDictionary<TOid, TCommit>.Create;
  try
    for var Commit in Commits do
    begin
      Children.Add(Commit.Id, 0);
      ById.Add(Commit.Id, Commit);
    end;
    for var Commit in Commits do
      for var Parent in Commit.Parents do
      begin
        if Children.ContainsKey(Parent) then
          Children[Parent] := Children[Parent] + 1;
        if FirstParent then
          Break;
      end;
    var Sorted := TVec<TCommit>.Create;
    var Ready := TVec<TCommit>.Create;
    for var I := High(Commits) downto 0 do
      if Children[Commits[I].Id] = 0 then
        Ready.Add(Commits[I]);
    while Ready.Count > 0 do
    begin
      var Commit := Ready.Pop;
      Sorted.Add(Commit);
      for var Parent in Commit.Parents do
      begin
        if Children.ContainsKey(Parent) then
        begin
          Children[Parent] := Children[Parent] - 1;
          if Children[Parent] = 0 then
            Ready.Add(ById[Parent]);
        end;
        if FirstParent then
          Break;
      end;
    end;
    Result := Sorted.ToArray;
  finally
    Children.Free;
    ById.Free;
  end;
end;

function WalkCommits(
  const Objects: TObjectStore;
  const Tips, Hidden: TArray<TOid>;
  const Options: TWalkOptions
): TArray<TCommit>;
begin
  var Found := TVec<TCommit>.Create;
  var Seen := Reachable(Objects, Hidden, Options.FollowHidden);
  try
    var Queue := TCommitQueue.Create;
    for var Tip in Tips do
      if Seen.Add(Tip) then
        Queue.Push(Objects.ReadCommit(Tip));
    // Only the simple order can stop early
    var Limit := 0;
    if (Options.Order = TWalkOrder.ByDate) and (Options.MaxCount > 0) then
      Limit := Options.Skip + Options.MaxCount;
    while (Queue.Count > 0) and ((Limit = 0) or (Found.Count < Limit)) do
    begin
      var Commit := Queue.Pop;
      if not Assigned(Options.Filter) or Options.Filter(Commit) then
        Found.Add(Commit);
      var Parents := Commit.Parents;
      if Assigned(Options.Follow) then
        Parents := Options.Follow(Commit);
      for var Parent in Parents do
      begin
        if Seen.Add(Parent) then
          Queue.Push(Objects.ReadCommit(Parent));
        if Options.FirstParent then
          Break;
      end;
    end;
  finally
    Seen.Free;
  end;
  Result := Found.ToArray;
  if Options.Order = TWalkOrder.Topological then
    Result := SortTopologically(Result, Options.FirstParent);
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

const
  FromA = 1;
  FromB = 2;
  // Below a common ancestor
  Stale = 4;

// Common ancestors, some of which may be reachable from others
function PaintDown(const Objects: TObjectStore; const A: TOid; const Others: TArray<TOid>): TArray<
  TOid
>;
begin
  var Flags := TDictionary<TOid, Integer>.Create;
  var Found := TVec<TOid>.Create;
  try
    var Queue := TCommitQueue.Create;
    // The queued commits that can still give a result
    var Fresh := 0;
    Flags.Add(A, FromA);
    Queue.Push(Objects.ReadCommit(A));
    Inc(Fresh);
    for var Other in Others do
      if not Flags.ContainsKey(Other) then
      begin
        Flags.Add(Other, FromB);
        Queue.Push(Objects.ReadCommit(Other));
        Inc(Fresh);
      end
      else
        Flags[Other] := Flags[Other] or FromB;
    var Results := THashSet<TOid>.Create;
    try
      while (Queue.Count > 0) and (Fresh > 0) do
      begin
        var Commit := Queue.Pop;
        var Mine := Flags[Commit.Id];
        if Mine and Stale = 0 then
          Dec(Fresh);
        if (Mine and (FromA or FromB)) = (FromA or FromB) then
        begin
          if (Mine and Stale = 0) and Results.Add(Commit.Id) then
            Found.Add(Commit.Id);
          Mine := Mine or Stale;
        end;
        for var Parent in Commit.Parents do
        begin
          var Old: Integer;
          if not Flags.TryGetValue(Parent, Old) then
            Old := 0;
          if Old or Mine = Old then
            Continue;
          Flags.AddOrSetValue(Parent, Old or Mine);
          Queue.Push(Objects.ReadCommit(Parent));
          if (Old or Mine) and Stale = 0 then
            Inc(Fresh);
        end;
      end;
    finally
      Results.Free;
    end;
    // A result may have been found stale later
    var Kept := TVec<TOid>.Create;
    for var Id in Found.ToArray do
      if Flags[Id] and Stale = 0 then
        Kept.Add(Id);
    Result := Kept.ToArray;
  finally
    Flags.Free;
  end;
end;

function IsAncestor(const Objects: TObjectStore; const Ancestor, Descendant: TOid): Boolean;
begin
  if Ancestor = Descendant then
    Exit(True);
  // Commits older than the ancestor are not searched, unless the clocks were wrong
  var Oldest := Objects.ReadCommit(Ancestor).Time - 86400;
  var Seen := THashSet<TOid>.Create;
  try
    var Pending := TVec<TOid>.Create;
    Pending.Add(Descendant);
    while Pending.Count > 0 do
    begin
      var Id := Pending.Pop;
      if Id = Ancestor then
        Exit(True);
      if not Seen.Add(Id) then
        Continue;
      var Commit := Objects.ReadCommit(Id);
      if Commit.Time >= Oldest then
        Pending.AddRange(Commit.Parents);
    end;
    Result := False;
  finally
    Seen.Free;
  end;
end;

function MergeBases(const Objects: TObjectStore; const A, B: TOid): TArray<TOid>;
begin
  if A = B then
    Exit([A]);
  var Found := PaintDown(Objects, A, [B]);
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
  var Options := Default(TWalkOptions);
  Ahead := Length(WalkCommits(Objects, [A], [B], Options));
  Behind := Length(WalkCommits(Objects, [B], [A], Options));
end;

end.
