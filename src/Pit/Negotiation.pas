unit Pit.Negotiation;

// Which commits to tell the other side about in a fetch: the newest first, and none below one that
// both sides have.

interface

uses
  Pit.Base,
  Pit.History,
  Pit.Objects,
  Pit.Oid,
  System.Generics.Collections;

type
  TNegotiator = class(TRefObject)
  private
    FObjects: TObjectStore;
    FQueue: TCommitQueue;
    FSeen, FCommon: THashSet<TOid>;
    // Said before all others, although it is known already that the other side has them
    FFirst: TVec<TOid>;
    procedure MarkCommon(const Id: TOid);
  public
    // Those that the other side has confirmed
    Confirmed: TVec<TOid>;
    constructor Create(const AObjects: TObjectStore);
    destructor Destroy; override;
    procedure AddTip(const Id: TOid);
    // A tip of the other side that is also one here
    procedure AddKnown(const Id: TOid);
    // Fewer than Count when there are no more
    function Next(Count: Integer): TArray<TOid>;
    procedure Acknowledge(const Id: TOid);
  end;

implementation

constructor TNegotiator.Create(const AObjects: TObjectStore);
begin
  inherited Create;
  FObjects := AObjects;
  FQueue := TCommitQueue.Create;
  FSeen := THashSet<TOid>.Create;
  FCommon := THashSet<TOid>.Create;
  FFirst := TVec<TOid>.Create;
  Confirmed := TVec<TOid>.Create;
end;

destructor TNegotiator.Destroy;
begin
  FSeen.Free;
  FCommon.Free;
  inherited Destroy;
end;

procedure TNegotiator.AddTip(const Id: TOid);
begin
  if FSeen.Add(Id) then
    FQueue.Push(FObjects.ReadCommit(Id));
end;

procedure TNegotiator.AddKnown(const Id: TOid);
begin
  if FCommon.Contains(Id) then
    Exit;
  FFirst.Add(Id);
  MarkCommon(Id);
end;

// Goes down as far as commits were taken from the queue. Those below follow when they are.
procedure TNegotiator.MarkCommon(const Id: TOid);
begin
  var Pending := TVec<TOid>.Create;
  Pending.Add(Id);
  while Pending.Count > 0 do
  begin
    var Current := Pending.Pop;
    if FCommon.Add(Current) and FSeen.Contains(Current) then
      Pending.AddRange(FObjects.ReadCommit(Current).Parents);
  end;
end;

function TNegotiator.Next(Count: Integer): TArray<TOid>;
begin
  var Found := TVec<TOid>.Create;
  Found.AddRange(FFirst.ToArray);
  FFirst.Clear;
  while (Found.Count < Count) and (FQueue.Count > 0) do
  begin
    var Commit := FQueue.Pop;
    var IsCommon := FCommon.Contains(Commit.Id);
    if not IsCommon then
      Found.Add(Commit.Id);
    for var Parent in Commit.Parents do
    begin
      if IsCommon then
        FCommon.Add(Parent);
      if FSeen.Add(Parent) and FObjects.Exists(Parent) then
        FQueue.Push(FObjects.ReadCommit(Parent));
    end;
  end;
  Result := Found.ToArray;
end;

procedure TNegotiator.Acknowledge(const Id: TOid);
begin
  if TArray.Contains<TOid>(Confirmed.ToArray, Id) then
    Exit;
  Confirmed.Add(Id);
  MarkCommon(Id);
end;

end.
