unit Pit.Connected;

// Whether everything that new references need is here, and what fetched objects are stored as.

interface

uses
  Pit.Objects,
  Pit.Oid,
  Pit.Repo,
  System.SysUtils;

type
  TConnection = record
    IsComplete: Boolean;
    // The first object that is not here
    Missing: TOid;
    // Commits whose parents are not here, and which the other side has named as shallow
    NewShallow: TArray<TOid>;
  end;

// Looks at what is reachable from Tips but not from Known. Only what differs from the parents of
// a commit is looked at, so that this takes no longer than there are changes. Without
// NeedsFiles, blobs and trees may be missing (partial clones).
function CheckConnected(
  const Objects: TObjectStore;
  const Tips, Known, Shallow: TArray<TOid>;
  NeedsFiles: Boolean = True
): TConnection;

type
  // A pack from another repository, whose objects can be read but may still be thrown away
  TIncoming = record
    // Without the extension. Empty when there is nothing to do
    Path: string;
    Count: Integer;
    // It was here before
    IsOld: Boolean;
  end;

function KeepIncoming(const Repo: TRepo; const Contents: TBytes): TIncoming;
// Removes it, or stores loose objects in place of it when it has fewer than NAME.unpackLimit or
// transfer.unpackLimit
procedure FinishIncoming(
  const Repo: TRepo;
  const Pack: TIncoming;
  IsNeeded: Boolean;
  const Name: string
);
// Both together
procedure StorePack(const Repo: TRepo; const Contents: TBytes; const Name: string);

implementation

uses
  Pit.Base,
  Pit.Files,
  Pit.History,
  Pit.Pack,
  Pit.PackWriter,
  System.Generics.Collections;

type
  TTreeChecker = class(TRefObject)
  private
    FObjects: TObjectStore;
    FSeen: THashSet<TOid>;
  public
    Missing: TOid;
    constructor Create(const AObjects: TObjectStore);
    destructor Destroy; override;
    // Bases are trees that are known to be complete
    function Check(const Id: TOid; const Bases: TArray<TOid>): Boolean;
  end;

constructor TTreeChecker.Create(const AObjects: TObjectStore);
begin
  inherited Create;
  FObjects := AObjects;
  FSeen := THashSet<TOid>.Create;
end;

destructor TTreeChecker.Destroy;
begin
  FSeen.Free;
  inherited Destroy;
end;

function TTreeChecker.Check(const Id: TOid; const Bases: TArray<TOid>): Boolean;
begin
  if (Id = EmptyTree) or TArray.Contains<TOid>(Bases, Id) or not FSeen.Add(Id) then
    Exit(True);
  if not FObjects.Exists(Id) then
  begin
    Missing := Id;
    Exit(False);
  end;
  var Known := TDictionary<string, TOid>.Create;
  try
    for var Base in Bases do
      if FObjects.Exists(Base) then
        for var Entry in FObjects.ReadTree(Base) do
          Known.AddOrSetValue(Entry.Name, Entry.Id);
    for var Entry in FObjects.ReadTree(Id) do
    begin
      var Old: TOid;
      if not Known.TryGetValue(Entry.Name, Old) then
        Old := TOid.Zero;
      if (Entry.Mode = ModeSubmodule) or (Old = Entry.Id) then
        Continue;
      if Entry.IsTree then
      begin
        var Kind: TObjectKind := TObjectKind.Unknown;
        var Size: Integer;
        var Below: TArray<TOid> := [];
        if not Old.IsZero and FObjects.TryHead(Old, Kind, Size) and
            (Kind = TObjectKind.Tree) then
          Below := [Old];
        if not Check(Entry.Id, Below) then
          Exit(False);
      end
      else if FSeen.Add(Entry.Id) and not FObjects.Exists(Entry.Id) then
      begin
        Missing := Entry.Id;
        Exit(False);
      end;
    end;
  finally
    Known.Free;
  end;
  Result := True;
end;

function CheckConnected(
  const Objects: TObjectStore;
  const Tips, Known, Shallow: TArray<TOid>;
  NeedsFiles: Boolean
): TConnection;
begin
  Result := Default(TConnection);
  var Old := Objects.IgnoresReplacements;
  Objects.IgnoresReplacements := True;
  var Hidden: TArray<TOid> := [];
  for var Id in Known do
  begin
    var Commit: TOid;
    if Objects.Exists(Id) and Objects.TryPeel(Id, TObjectKind.Commit, Commit) then
      Hidden := Hidden + [Commit];
  end;
  var Seen := Reachable(Objects, Hidden);
  var Checker := TTreeChecker.Create(Objects);
  try
    var Pending := TVec<TOid>.Create;
    for var Tip in Tips do
    begin
      var Current := Tip;
      while True do
      begin
        var Kind: TObjectKind;
        var Size: Integer;
        if not Objects.Exists(Current) or not Objects.TryHead(Current, Kind, Size) then
        begin
          Result.Missing := Current;
          Exit;
        end;
        if Kind = TObjectKind.Commit then
          Pending.Add(Current)
        else if Kind = TObjectKind.Tree then
        begin
          if NeedsFiles and not Checker.Check(Current, []) then
          begin
            Result.Missing := Checker.Missing;
            Exit;
          end;
        end
        else if Kind = TObjectKind.Tag then
        begin
          Current := Objects.ReadTag(Current).Target;
          Continue;
        end;
        Break;
      end;
    end;
    while Pending.Count > 0 do
    begin
      var Id := Pending.Pop;
      if not Seen.Add(Id) then
        Continue;
      var Commit := Objects.ReadCommit(Id);
      var Bases: TArray<TOid> := [];
      var IsCut := False;
      for var Parent in Commit.Parents do
      begin
        if not Objects.Exists(Parent) then
        begin
          if not TArray.Contains<TOid>(Shallow, Id) then
          begin
            Result.Missing := Parent;
            Exit;
          end;
          IsCut := True;
          Continue;
        end;
        Pending.Add(Parent);
        Bases := Bases + [Objects.ReadCommit(Parent).Tree];
      end;
      if IsCut then
        Result.NewShallow := Result.NewShallow + [Id];
      if NeedsFiles and not Checker.Check(Commit.Tree, Bases) then
      begin
        Result.Missing := Checker.Missing;
        Exit;
      end;
    end;
  finally
    Objects.IgnoresReplacements := Old;
    Seen.Free;
  end;
  Result.IsComplete := True;
end;

function KeepIncoming(const Repo: TRepo; const Contents: TBytes): TIncoming;
begin
  Result := Default(TIncoming);
  var Pack := IndexPack(Repo.Objects, Contents);
  // Without the bases that were added to a thin pack
  Result.Count := Integer(BE32(Contents, 8));
  Result.Path := Repo.Objects.Directory + '/pack/pack-' + Pack.Name;
  Result.IsOld := IsFile(Result.Path + '.idx');
  SavePack(Repo.Objects, Pack);
end;

procedure FinishIncoming(
  const Repo: TRepo;
  const Pack: TIncoming;
  IsNeeded: Boolean;
  const Name: string
);
const
  DefaultLimit = 100;
begin
  if (Pack.Path = '') or Pack.IsOld then
    Exit;
  if IsNeeded then
  begin
    var Limit := Repo.Config.GetInt(
      Name + '.unpacklimit',
      Repo.Config.GetInt('transfer.unpacklimit', DefaultLimit)
    );
    if Pack.Count >= Limit then
      Exit;
    var Source := TPack.Create(Pack.Path, Repo.Objects);
    for var I := 0 to Source.Count - 1 do
    begin
      var IsElsewhere := FileExists(Repo.Objects.PathOfLoose(Source.IdAt(I)));
      for var Other in Repo.Objects.Packs do
        IsElsewhere := IsElsewhere or
            (Other.Path <> Pack.Path) and (Other.Find(Source.IdAt(I)) >= 0);
      if IsElsewhere then
        Continue;
      var Item := Source.ReadAt(Source.OffsetAt(I));
      Repo.Objects.WriteLoose(Item.Kind, Item.Data);
    end;
    Source.Close;
  end;
  // Lets go of the files. The index first, so that no reader looks for a pack that is gone
  Repo.Objects.Reload;
  RemoveFile(Pack.Path + '.idx');
  RemoveFile(Pack.Path + '.pack');
  RemoveFile(Pack.Path + '.rev');
  Repo.Objects.Reload;
end;

procedure StorePack(const Repo: TRepo; const Contents: TBytes; const Name: string);
begin
  FinishIncoming(Repo, KeepIncoming(Repo, Contents), True, Name);
end;

end.
