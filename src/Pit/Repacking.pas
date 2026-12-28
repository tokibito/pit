unit Pit.Repacking;

// The commands that make new packs of the objects and remove what is not needed: gc, repack,
// prune, prune-packed and pack-objects.

interface

uses
  Pit.PackWriter,
  Pit.Repo;

// Puts all reachable objects into one pack and removes the old ones. Unreachable objects are kept
// as loose ones when KeepUnreachable is set. What alternates have is left there unless
// WithAlternates is set.
procedure Repack(
  const Repo: TRepo;
  const Settings: TPackSettings;
  KeepUnreachable: Boolean;
  WithAlternates: Boolean = False
);

procedure RegisterRepacking;

implementation

uses
  Pit.Base,
  Pit.Command,
  Pit.Dates,
  Pit.Files,
  Pit.Filters,
  Pit.GraphWriter,
  Pit.Hooks,
  Pit.Input,
  Pit.Maintenance,
  Pit.MultiPackWriter,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.Promisors,
  Pit.Revisions,
  Pit.Worktrees,
  Puy.Console,
  Puy.Time,
  System.Classes,
  System.Generics.Collections,
  System.SysUtils;

{ Helpers }

// The time before which something is old, for a text such as `2.weeks.ago`, `now` or `never`
function ExpiryOf(const Text: string): Int64;
const
  Units: array[0..6] of string = ('second', 'minute', 'hour', 'day', 'week', 'month', 'year');
  Lengths: array[0..6] of Integer = (1, 60, 3600, 86400, 604800, 2629746, 31556952);
begin
  var Now := TInstant.Now.ToUnixSeconds;
  case Text.ToLower of
    'now', 'all': Exit(High(Int64));
    'never', 'false': Exit(-1);
  end;
  var Words := Text.ToLower.Replace('.', ' ').Split([' ']);
  if (Length(Words) = 3) and (Words[2] = 'ago') and IsDigits(Words[0]) then
    for var I := 0 to High(Units) do
      if (Words[1] = Units[I]) or (Words[1] = Units[I] + 's') then
        Exit(Now - Int64.Parse(Words[0]) * Lengths[I]);
  try
    Result := Int64.Parse(ParseDate(Text).Split([' '])[0]);
  except
    on EPit do
      raise EPit.CreateFmt('failed to parse prune expiry value %s', [Text]);
  end;
end;

procedure DeletePack(const Path: string);
const
  // The index first, so that nobody looks for a pack that is gone
  Extensions: array[0..6] of string = (
    '.idx',
    '.pack',
    '.rev',
    '.bitmap',
    '.mtimes',
    '.keep',
    '.promisor'
  );
begin
  for var Extension in Extensions do
    RemoveFile(Path + Extension);
end;

procedure DeleteLoose(const Repo: TRepo; const Id: TOid);
begin
  var Path := Repo.Objects.PathOfLoose(Id);
  RemoveFile(Path);
  RemoveDir(ParentOf(Path));
end;

function IsPacked(const Repo: TRepo; const Id: TOid): Boolean;
begin
  var Pack: TPack;
  Result := Repo.Objects.FindPacked(Id, Pack) >= 0;
end;

// All objects that have to be kept. In a partial clone some of them are not here
function KeptObjects(const Repo: TRepo): TArray<TPackItem>;
begin
  var Options := Default(TCollectOptions);
  Options.SkipMissing := IsPartial(Repo);
  Result := CollectObjects(Repo.Objects, RootsOf(Repo, True), [], Options);
end;

procedure PrunePacked(const Repo: TRepo);
begin
  if Length(Repo.Objects.Packs) = 0 then
    Exit;
  for var Id in Repo.Objects.LooseIds do
    if IsPacked(Repo, Id) then
      DeleteLoose(Repo, Id);
  // Folders that others have left empty
  for var Entry in TFileSystem.Host.ListDirectory(Repo.Objects.Directory) do
    if (Length(Entry.Name) = 2) and IsHex(Entry.Name) then
      RemoveDir(Repo.Objects.Directory + '/' + Entry.Name);
end;

// The list of the packs for servers that only hand out files, when there is one
procedure RefreshPackList(const Repo: TRepo);
begin
  var Path := Repo.Objects.Directory + '/info/packs';
  if not IsFile(Path) then
    Exit;
  var Text := '';
  for var Pack in Repo.Objects.Packs do
    Text := Text + 'P ' + NameOf(Pack.Path) + '.pack'#10;
  WriteText(Path, Text + #10);
end;

// When each object that is not in Known was last written: of the file, or of the pack
function TimesOfOthers(const Repo: TRepo; const Known: THashSet<TOid>): TDictionary<TOid, Int64>;
const
  Second = 1000000000;
begin
  Result := TDictionary<TOid, Int64>.Create;
  var Times := Result;
  var Add: TProc<TOid, Int64> :=
      procedure(Id: TOid; Time: Int64)
      begin
        if Known.Contains(Id) then
          Exit;
        var Old: Int64;
        if not Times.TryGetValue(Id, Old) or (Old < Time) then
          Times.AddOrSetValue(Id, Time);
      end;
  for var Id in Repo.Objects.LooseIds do
    if not Known.Contains(Id) then
      Add(Id, StateOf(Repo.Objects.PathOfLoose(Id)).Modified div Second);
  for var Pack in Repo.Objects.Packs do
  begin
    var Time := StateOf(Pack.Path + '.pack').Modified div Second;
    // A cruft pack knows them for each object
    var Table: TBytes := nil;
    if IsFile(Pack.Path + '.mtimes') then
    begin
      Table := ReadFile(Pack.Path + '.mtimes');
      if Length(Table) <> 12 + 4 * Pack.Count + 2 * OidSize then
        Table := nil;
    end;
    for var I := 0 to Pack.Count - 1 do
      if Table = nil then
        Add(Pack.IdAt(I), Time)
      else
        Add(Pack.IdAt(I), BE32(Table, 12 + 4 * I));
  end;
end;

// Adds what the objects refer to as far as it is there. What is missing does not matter: these
// are objects that nothing else needs.
procedure AddBelow(const Repo: TRepo; const Tips: TArray<TOid>; const Known: THashSet<TOid>);
begin
  var Pending := TVec<TOid>.Create;
  Pending.AddRange(Tips);
  while Pending.Count > 0 do
  begin
    var Id := Pending.Pop;
    if not Known.Add(Id) then
      Continue;
    var Kind: TObjectKind;
    var Size: Integer;
    // Without asking the remote of a partial clone for it
    if not Repo.Objects.Exists(Id) or not Repo.Objects.TryHead(Id, Kind, Size) then
      Continue;
    case Kind of
      TObjectKind.Commit:
      begin
        var Commit := Repo.Objects.ReadCommit(Id);
        Pending.Add(Commit.Tree);
        Pending.AddRange(Commit.Parents);
      end;
      TObjectKind.Tree:
        for var Entry in Repo.Objects.ReadTree(Id) do
          if Entry.IsTree then
            Pending.Add(Entry.Id)
          else if Entry.Mode <> ModeSubmodule then
            Known.Add(Entry.Id);
      TObjectKind.Tag: Pending.Add(Repo.Objects.ReadTag(Id).Target);
    end;
  end;
end;

// Of the objects nothing refers to, the ones that are not old, and what these refer to
function RecentOthers(
  const Repo: TRepo;
  const Times: TDictionary<TOid, Int64>;
  const Known: THashSet<TOid>;
  const Before: Int64
): TArray<TOid>;
begin
  var Recent: TArray<TOid> := [];
  for var Pair in Times do
    if Pair.Value > Before then
      Recent := Recent + [Pair.Key];
  var Kept := THashSet<TOid>.Create;
  try
    AddBelow(Repo, Recent, Kept);
    var Found := TVec<TOid>.Create;
    for var Id in Times.Keys do
      if Kept.Contains(Id) and not Known.Contains(Id) then
        Found.Add(Id);
    Result := Found.ToArray;
  finally
    Kept.Free;
  end;
end;

// Deletes loose objects that nothing refers to and that are older than the limit
procedure PruneLoose(const Repo: TRepo; const Before: Int64; Show, DryRun: Boolean);
begin
  if Length(Repo.Objects.LooseIds) = 0 then
    Exit;
  Repo.Objects.IgnoresReplacements := True;
  var HasDeleted := False;
  var Known := THashSet<TOid>.Create;
  var Times: TDictionary<TOid, Int64> := nil;
  try
    for var Item in KeptObjects(Repo) do
      Known.Add(Item.Id);
    Times := TimesOfOthers(Repo, Known);
    // Something that was written lately may be about to be used, with all it refers to
    if Before < High(Int64) then
      for var Id in RecentOthers(Repo, Times, Known, Before) do
        Known.Add(Id);
    for var Id in Repo.Objects.LooseIds do
    begin
      if Known.Contains(Id) then
        Continue;
      if Show then
      begin
        var Kind: TObjectKind;
        var Size: Integer;
        Repo.Objects.TryHead(Id, Kind, Size);
        EmitLine(Id.ToHex + ' ' + KindNames[Kind]);
      end;
      if not DryRun then
      begin
        DeleteLoose(Repo, Id);
        HasDeleted := True;
      end;
    end;
  finally
    Known.Free;
    if Times <> nil then
      Times.Free;
  end;
  if not HasDeleted then
    Exit;
  DropStaleGraph(Repo);
  // The boundary of a shallow history only has commits that are here
  var Gone: TArray<TOid> := [];
  for var Id in Repo.Objects.ShallowIds do
    if not Repo.Objects.Exists(Id) then
      Gone := Gone + [Id];
  Repo.Objects.UpdateShallow([], Gone);
end;

{ repack }

type
  TUnreachable = (
    // They go away with their pack
    Drop,
    // They become loose objects
    Loosen,
    // They stay in the pack
    Keep,
    // They get a pack of their own that has their times
    Cruft
  );

  TRepackOptions = record
    Pack: TPackSettings;
    // Everything into one pack, not only what is loose
    All: Boolean;
    Unreachable: TUnreachable;
    // Unreachable objects from before this time are dropped anyway
    Expiry: Int64;
    // Remove packs and objects that are not needed any more
    Delete: Boolean;
    // 0, or how many times as many objects each pack has as the next smaller one
    Geometric: Integer;
    // Also the objects of packs with a .keep file
    PackKept: Boolean;
    // Names of packs that stay as they are
    KeptPacks: TArray<string>;
    WriteMulti: Boolean;
    Quiet: Boolean;
    // What alternates have is not packed again
    IsLocal: Boolean;
    // What it leaves out goes into a pack of its own, at FilterTo when that is given
    Filter: TObjectFilter;
    FilterTo: string;
  end;

  TRepacker = class(TRefObject)
  private
    FRepo: TRepo;
    FOptions: TRepackOptions;
    // The packs there were, and those of them that stay
    FOld, FKept: TArray<TPack>;
    function IsKept(const Pack: TPack): Boolean;
    function InKeptPack(const Id: TOid): Boolean;
    function IsBorrowed(const Id: TOid): Boolean;
    // Returns the paths of the packs
    function Write(
      const Items: TArray<TPackItem>;
      const Times: TDictionary<TOid, Int64> = nil;
      IsPromised: Boolean = False;
      const Prefix: string = ''
    ): TArray<string>;
    // Takes what the filter leaves out from the items
    function TakeFiltered(const Items: TVec<TPackItem>): TArray<TPackItem>;
    // The packs that together are too small for the progression
    function SmallPacks: TArray<TPack>;
    procedure MakePacks;
    procedure HandleUnreachable(const Reachable: TArray<TPackItem>; const Written: TVec<string>);
  public
    constructor Create(const ARepo: TRepo; const AOptions: TRepackOptions);
    procedure Run;
  end;

constructor TRepacker.Create(const ARepo: TRepo; const AOptions: TRepackOptions);
begin
  inherited Create;
  FRepo := ARepo;
  FOptions := AOptions;
  FOld := ARepo.Objects.Packs;
  for var Pack in FOld do
    if IsKept(Pack) then
      FKept := FKept + [Pack];
end;

function TRepacker.IsKept(const Pack: TPack): Boolean;
begin
  Result := IsFile(Pack.Path + '.keep') and not FOptions.PackKept or
      TArray.Contains<string>(FOptions.KeptPacks, NameOf(Pack.Path));
end;

function TRepacker.InKeptPack(const Id: TOid): Boolean;
begin
  for var Pack in FKept do
    if Pack.Find(Id) >= 0 then
      Exit(True);
  Result := False;
end;

function TRepacker.IsBorrowed(const Id: TOid): Boolean;
begin
  for var Store in FRepo.Objects.Alternates do
    if Store.Exists(Id) then
      Exit(True);
  Result := False;
end;

function TRepacker.Write(
  const Items: TArray<TPackItem>;
  const Times: TDictionary<TOid, Int64>;
  IsPromised: Boolean;
  const Prefix: string
): TArray<string>;
begin
  var Settings := FOptions.Pack;
  Settings.IsPromised := IsPromised;
  var Start := Prefix;
  if Start = '' then
    Start := FRepo.Objects.Directory + '/pack/pack';
  Result := [];
  for var Pack in WritePackFiles(FRepo.Objects, Items, Settings, Start, Times) do
    Result := Result + [Pack.Path];
end;

function TRepacker.TakeFiltered(const Items: TVec<TPackItem>): TArray<TPackItem>;
begin
  var Options := Default(TCollectOptions);
  Options.Filter := FOptions.Filter;
  Options.SkipMissing := IsPartial(FRepo);
  var Wanted := THashSet<TOid>.Create;
  try
    for var Item in CollectObjects(FRepo.Objects, RootsOf(FRepo, True), [], Options) do
      Wanted.Add(Item.Id);
    var Kept := TVec<TPackItem>.Create;
    var Others := TVec<TPackItem>.Create;
    for var Item in Items.ToArray do
      if Wanted.Contains(Item.Id) then
        Kept.Add(Item)
      else if IsPacked(FRepo, Item.Id) then
        // Loose ones stay loose
        Others.Add(Item);
    Items.Clear;
    Items.AddRange(Kept.ToArray);
    Result := Others.ToArray;
  finally
    Wanted.Free;
  end;
end;

function TRepacker.SmallPacks: TArray<TPack>;
begin
  // The packs from the smallest to the largest
  var Packs: TArray<TPack> := [];
  for var Pack in FOld do
  begin
    if IsKept(Pack) or IsFile(Pack.Path + '.mtimes') or IsPromisorPack(Pack.Path) then
      Continue;
    Packs := Packs + [Pack];
    var At := High(Packs);
    while (At > 0) and (Packs[At - 1].Count > Pack.Count) do
    begin
      Exchange(Packs, At - 1, At);
      Dec(At);
    end;
  end;
  if Length(Packs) = 0 then
    Exit([]);
  var Factor := Int64(FOptions.Geometric);
  // From the largest down as long as each is large enough beside the next
  var Split := High(Packs);
  while (Split > 0) and (Packs[Split].Count >= Factor * Packs[Split - 1].Count) do
    Dec(Split);
  if Split = 0 then
    Exit([]);
  Inc(Split);
  // What becomes one pack must not be too large beside the ones above
  var Total: Int64 := 0;
  for var I := 0 to Split - 1 do
    Inc(Total, Packs[I].Count);
  while (Split < Length(Packs)) and (Packs[Split].Count < Factor * Total) do
  begin
    Inc(Total, Packs[Split].Count);
    Inc(Split);
  end;
  Result := Copy(Packs, 0, Split);
end;

procedure TRepacker.HandleUnreachable(
  const Reachable: TArray<TPackItem>;
  const Written: TVec<string>
);
begin
  if FOptions.Unreachable = TUnreachable.Drop then
    Exit;
  var Known := THashSet<TOid>.Create;
  var Times: TDictionary<TOid, Int64> := nil;
  try
    for var Item in Reachable do
      Known.Add(Item.Id);
    Times := TimesOfOthers(FRepo, Known);
    var Others := Times.Keys.ToArray;
    if FOptions.Expiry >= 0 then
      Others := RecentOthers(FRepo, Times, Known, FOptions.Expiry);
    var Items := TVec<TPackItem>.Create;
    for var Id in Others do
    begin
      if InKeptPack(Id) then
        Continue;
      if FOptions.Unreachable = TUnreachable.Loosen then
      begin
        if IsFile(FRepo.Objects.PathOfLoose(Id)) then
          Continue;
        var Object_ := FRepo.Objects.Read(Id);
        FRepo.Objects.WriteLoose(Object_.Kind, Object_.Data);
        // It does not become younger
        TFileSystem.Host.SetTime(
          FRepo.Objects.PathOfLoose(Id),
          TFileTimeKind.ftLastWrite,
          Times[Id] * 1000000000
        );
        Continue;
      end;
      var Item := Default(TPackItem);
      Item.Id := Id;
      Items.Add(Item);
    end;
    if Items.Count > 0 then
      Written.AddRange(Write(Items.ToArray, Times));
  finally
    Known.Free;
    if Times <> nil then
      Times.Free;
  end;
end;

procedure TRepacker.Run;
begin
  // Both an object and what replaces it are kept
  var Old := FRepo.Objects.IgnoresReplacements;
  FRepo.Objects.IgnoresReplacements := True;
  try
    MakePacks;
  finally
    FRepo.Objects.IgnoresReplacements := Old;
  end;
end;

procedure TRepacker.MakePacks;
begin
  var Written := TVec<string>.Create;
  var Items := TVec<TPackItem>.Create;
  // The packs whose objects all are in the new ones
  var Replaced: TArray<TPack> := [];
  var Reachable: TArray<TPackItem> := [];
  // What came from the remote of a partial clone stays in a pack of its own, whose mark allows gaps
  var Promised := TVec<TPackItem>.Create;
  if FOptions.All then
  begin
    var Ids := PromisedObjects(FRepo, False);
    try
      for var Id in Ids do
      begin
        var Item := Default(TPackItem);
        Item.Id := Id;
        Promised.Add(Item);
      end;
    finally
      Ids.Free;
    end;
  end;
  if FOptions.Geometric > 0 then
  begin
    var Seen := THashSet<TOid>.Create;
    try
      var Add: TProc<TOid> :=
          procedure(Id: TOid)
          begin
            if not Seen.Add(Id) then
              Exit;
            var Item := Default(TPackItem);
            Item.Id := Id;
            Items.Add(Item);
          end;
      Replaced := SmallPacks;
      // Objects of the larger packs are there already
      for var Pack in FOld do
        if not TArray.Contains<TPack>(Replaced, Pack) and
            not IsFile(Pack.Path + '.mtimes') then
          for var I := 0 to Pack.Count - 1 do
            Seen.Add(Pack.IdAt(I));
      for var Pack in Replaced do
        for var Position in Pack.Order do
          Add(Pack.IdAt(Position));
      for var Id in FRepo.Objects.LooseIds do
        Add(Id);
    finally
      Seen.Free;
    end;
  end
  else
  begin
    Reachable := KeptObjects(FRepo);
    var Elsewhere := THashSet<TOid>.Create;
    try
      for var Item in Promised.ToArray do
        Elsewhere.Add(Item.Id);
      for var Item in Reachable do
      begin
        if Elsewhere.Contains(Item.Id) or FOptions.IsLocal and IsBorrowed(Item.Id) then
          Continue;
        if FOptions.All and not InKeptPack(Item.Id) or
            not FOptions.All and not IsPacked(FRepo, Item.Id) then
          Items.Add(Item);
      end;
    finally
      Elsewhere.Free;
    end;
    Reachable := Reachable + Promised.ToArray;
    if FOptions.All then
      for var Pack in FOld do
        // The file says that the pack stays, also when its objects are packed again
        if not IsKept(Pack) and not IsFile(Pack.Path + '.keep') then
          Replaced := Replaced + [Pack];
    if FOptions.All and (FOptions.Unreachable = TUnreachable.Keep) then
    begin
      var Seen := THashSet<TOid>.Create;
      try
        for var Item in Reachable do
          Seen.Add(Item.Id);
        for var Id in TimesOfOthers(FRepo, Seen).Keys do
          if not InKeptPack(Id) then
          begin
            var Item := Default(TPackItem);
            Item.Id := Id;
            Items.Add(Item);
          end;
      finally
        Seen.Free;
      end;
    end;
  end;
  var Filtered: TArray<TPackItem> := [];
  if not FOptions.Filter.IsEmpty then
    Filtered := TakeFiltered(Items);
  if Promised.Count > 0 then
    Written.AddRange(Write(Promised.ToArray, nil, True));
  if Length(Filtered) > 0 then
    Written.AddRange(Write(Filtered, nil, False, FOptions.FilterTo));
  if Items.Count > 0 then
    Written.AddRange(Write(Items.ToArray))
  else if not FOptions.Quiet and (Written.Count = 0) then
    EmitLine('Nothing new to pack.');
  if FOptions.All and (FOptions.Unreachable <> TUnreachable.Keep) and
      (FOptions.Geometric = 0) and FOptions.Delete then
    HandleUnreachable(Reachable, Written);

  if FOptions.Delete then
  begin
    var Gone: TArray<string> := [];
    for var Pack in Replaced do
      if not TArray.Contains<string>(Written.ToArray, Pack.Path) then
        Gone := Gone + [Pack.Path];
    // An index of packs that go away is of no use
    if (Length(Gone) > 0) and not FOptions.WriteMulti and (FRepo.Objects.Multi <> nil) then
      for var Path in Gone do
        if TArray.Contains<string>(FRepo.Objects.Multi.PackNames, NameOf(Path)) then
        begin
          RemoveFile(MultiPackPath(FRepo));
          Break;
        end;
    // Closes their files
    FRepo.Objects.Reload;
    if FOptions.WriteMulti then
    begin
      var Names: TArray<string> := [];
      for var Pack in FRepo.Objects.Packs do
        if not TArray.Contains<string>(Gone, Pack.Path) then
          Names := Names + [NameOf(Pack.Path)];
      if Length(Names) > 0 then
        WriteMultiPack(FRepo, Names);
    end;
    for var Path in Gone do
      DeletePack(Path);
    FRepo.Objects.Reload;
    PrunePacked(FRepo);
    if Length(Gone) > 0 then
      DropStaleGraph(FRepo);
  end
  else
  begin
    FRepo.Objects.Reload;
    if FOptions.WriteMulti then
      WriteMultiPack(FRepo);
  end;
  RefreshPackList(FRepo);
end;

procedure Repack(
  const Repo: TRepo;
  const Settings: TPackSettings;
  KeepUnreachable: Boolean;
  WithAlternates: Boolean
);
begin
  var Options := Default(TRepackOptions);
  Options.Pack := Settings;
  Options.All := True;
  Options.Delete := True;
  Options.Quiet := True;
  Options.Expiry := -1;
  Options.IsLocal := not WithAlternates;
  if KeepUnreachable then
    Options.Unreachable := TUnreachable.Loosen;
  TRepacker.Create(Repo, Options).Run;
end;

// The value of --max-pack-size or pack.packSizeLimit: bytes, or with k, m or g
function PackLimit(const Repo: TRepo; const Args: TArgs): Int64;
const
  Smallest = 1024 * 1024;
begin
  Result := 0;
  var Text := Args.Get('max-pack-size', Repo.Config.Get('pack.packsizelimit', '0')).ToLower;
  if (Text = '') or (Text = '0') then
    Exit;
  var Factor: Int64 := 1;
  if Text.EndsWith('k') then
    Factor := 1024
  else if Text.EndsWith('m') then
    Factor := 1024 * 1024
  else if Text.EndsWith('g') then
    Factor := 1024 * 1024 * 1024;
  if Factor > 1 then
    Text := Text.Substring(0, Length(Text) - 1);
  if not Int64.TryParse(Text, Result) or (Result < 0) then
    raise EPit.CreateError(
      'option `max-pack-size'' expects a non-negative integer value with an optional k/m/g suffix',
      129
    );
  Result := Result * Factor;
  if (Result > 0) and (Result < Smallest) then
  begin
    Note('warning: minimum pack size limit is 1 MiB');
    Result := Smallest;
  end;
end;

function PackSettings(const Args: TArgs): TPackSettings;
begin
  Result := TPackSettings.Default;
  Result.Window := Args.GetInt('window', Result.Window);
  Result.Depth := Args.GetInt('depth', Result.Depth);
end;

function RunRepack(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'a A d f F q|quiet l|local n window= depth= threads= window-memory= cruft cruft-expiration= ' +
        'k|keep-unreachable unpack-unreachable= g|geometric= m|write-midx pack-kept-objects ' +
        'keep-pack= write-bitmap-index progress max-pack-size= filter= filter-to='
  );
  var Refuse: TProc<string, string> :=
      procedure(Left, Right: string)
      begin
        raise EPit.CreateFmt(
          'options ''%s'' and ''%s'' cannot be used together',
          [Left, Right]
        );
      end;
  if Args.Has('write-bitmap-index') then
    raise EPit.CreateError('unknown option `write-bitmap-index''', 129);
  var IsAll := Args.Has('a') or Args.Has('A');
  if Args.Has('cruft') and Args.Has('A') then
    Refuse('--cruft', '-A');
  if Args.Has('cruft') and Args.Has('keep-unreachable') then
    Refuse('--cruft', '-k');
  if Args.Has('A') and Args.Has('keep-unreachable') then
    Refuse('--keep-unreachable', '-A');
  if Args.Has('filter-to') and not Args.Has('filter') then
    raise EPit.Create('option ''--filter-to'' can only be used along with ''--filter''');
  if Args.Has('geometric') and (IsAll or Args.Has('cruft')) then
    Refuse('--geometric', '-A/-a');
  var Repo := Context.Repo;
  var Options := Default(TRepackOptions);
  Options.Pack := PackSettings(Args);
  Options.Pack.Reuse := not (Args.Has('f') or Args.Has('F'));
  Options.Pack.ReuseObjects := not Args.Has('F');
  Options.All := IsAll or Args.Has('cruft');
  Options.Delete := Args.Has('d');
  Options.Expiry := -1;
  if Args.Has('A') then
    Options.Unreachable := TUnreachable.Loosen;
  if Args.Has('keep-unreachable') then
    Options.Unreachable := TUnreachable.Keep;
  if Args.Has('cruft') then
    Options.Unreachable := TUnreachable.Cruft;
  if Args.Has('unpack-unreachable') then
    Options.Expiry := ExpiryOf(Args.Get('unpack-unreachable'));
  if Args.Has('cruft-expiration') then
    Options.Expiry := ExpiryOf(Args.Get('cruft-expiration'));
  Options.Geometric := Args.GetInt('geometric', 0);
  Options.IsLocal := Args.Has('local');
  Options.Pack.MaxSize := PackLimit(Repo, Args);
  Options.Filter := TObjectFilter.Parse(Args.Get('filter'));
  if Args.Has('filter-to') then
    Options.FilterTo := Context.FullPath(Args.Get('filter-to'));
  Options.WriteMulti := Args.Has('write-midx');
  Options.PackKept := Args.Has('pack-kept-objects') or
      Repo.Config.GetBool('repack.packkeptobjects', False);
  for var Name in Args.GetAll('keep-pack') do
    Options.KeptPacks := Options.KeptPacks + [NameOf(Name).Replace('.pack', '')];
  Options.Quiet := Args.Has('quiet');
  TRepacker.Create(Repo, Options).Run;
  Result := 0;
end;

{ gc }

// The names of the packs that count for gc, without those with a .keep file
function LoosePacks(const Repo: TRepo): TArray<TPack>;
begin
  Result := [];
  for var Pack in Repo.Objects.Packs do
    if not IsFile(Pack.Path + '.keep') then
      Result := Result + [Pack];
end;

// Tells others that gc runs. nil when another one does
function LockGc(const Repo: TRepo): TLockFile;
const
  // One that was left behind does not count for ever
  MaxSeconds = 12 * 3600;
begin
  var Path := Repo.GitPath('gc.pid');
  var State := StateOf(Path + '.lock');
  if State.Exists and
      (TInstant.Now.ToUnixSeconds - State.Modified div 1000000000 > MaxSeconds) then
    RemoveFile(Path + '.lock');
  try
    Result := TLockFile.Create(Path);
  except
    on EPit do
      Result := nil;
  end;
end;

function RunGc(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'prune=? no-prune cruft no-cruft q|quiet aggressive auto force keep-largest-pack'
  );
  if Length(Args.All) > 0 then
    raise EPit.CreateError('usage: pit gc [<options>]', 129);
  var Repo := Context.Repo;
  Result := 0;
  // Checked before anything changes
  var Expiry := Repo.Config.Get('gc.pruneexpire', '2.weeks.ago');
  if Args.Has('prune') and (Args.Get('prune') <> '') then
    Expiry := Args.Get('prune');
  if Args.Has('no-prune') then
    Expiry := 'never';
  var Limit := ExpiryOf(Expiry);

  var Options := Default(TRepackOptions);
  Options.Pack := TPackSettings.Default;
  Options.Pack.MaxSize := PackLimit(Repo, Args);
  Options.Delete := True;
  Options.All := True;
  Options.Quiet := True;
  Options.IsLocal := True;
  Options.Expiry := Limit;
  if Args.Has('no-cruft') or
      not Args.Has('cruft') and not Repo.Config.GetBool('gc.cruftpacks', True) then
    Options.Unreachable := TUnreachable.Loosen
  else
    Options.Unreachable := TUnreachable.Cruft;
  if Args.Has('auto') then
  begin
    var MaxLoose := Repo.Config.GetInt('gc.auto', 6700);
    if MaxLoose <= 0 then
      Exit;
    var MaxPacks := Repo.Config.GetInt('gc.autopacklimit', 50);
    var HasManyPacks := (MaxPacks > 0) and (Length(LoosePacks(Repo)) > MaxPacks);
    if not HasManyPacks and (Length(Repo.Objects.LooseIds) <= MaxLoose) then
      Exit;
    if not RunPreAutoGc(Repo) then
      Exit;
    if not Args.Has('quiet') then
      Note(
        'Auto packing the repository for optimum performance.'#10 +
            'See "git help gc" for manual housekeeping.'
      );
    // A few loose objects are not worth writing all packs again
    Options.All := HasManyPacks;
  end;
  if Args.Has('aggressive') then
  begin
    Options.Pack.Reuse := False;
    Options.Pack.Window := Repo.Config.GetInt('gc.aggressivewindow', 250);
    Options.Pack.Depth := Repo.Config.GetInt('gc.aggressivedepth', 50);
  end;
  if Args.Has('keep-largest-pack') then
  begin
    var Largest: TPack := nil;
    for var Pack in LoosePacks(Repo) do
      if (Largest = nil) or (Pack.Size > Largest.Size) then
        Largest := Pack;
    if Largest <> nil then
      Options.KeptPacks := [NameOf(Largest.Path)];
  end;

  // Only one at a time
  var Lock := LockGc(Repo);
  if (Lock = nil) and not Args.Has('force') then
    if Args.Has('auto') then
      Exit
    else
      raise EPit.Create('gc is already running (use --force if not)');
  try
    if Repo.Config.GetBool('gc.packrefs', True) then
      PackRefs(Repo);
    ExpireLogs(Repo);
    PruneWorktrees(
      Repo,
      ExpiryTime(Repo.Config.Get('gc.worktreepruneexpire', '3.months.ago')),
      False,
      False
    );
    TRepacker.Create(Repo, Options).Run;
    if Limit >= 0 then
      PruneLoose(Repo, Limit, False, False);
    UpdateCommitGraph(Repo, 'gc.writecommitgraph', True, False);
  finally
    if Lock <> nil then
      Lock.Release;
  end;
end;

function RunPrune(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'n|dry-run v|verbose progress expire=');
  var Limit := High(Int64);
  if Args.Has('expire') then
    Limit := ExpiryOf(Args.Get('expire'));
  PruneLoose(Context.Repo, Limit, Args.Has('dry-run') or Args.Has('verbose'), Args.Has('dry-run'));
  if not Args.Has('dry-run') then
    PrunePacked(Context.Repo);
  Result := 0;
end;

function RunPrunePacked(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'n|dry-run q|quiet');
  if Args.Has('dry-run') then
  begin
    var Ids := Context.Repo.Objects.LooseIds;
    SortOids(Ids);
    for var Id in Ids do
      if IsPacked(Context.Repo, Id) then
        EmitLine('rm -f ' + Context.Repo.Objects.PathOfLoose(Id));
  end
  else
    PrunePacked(Context.Repo);
  Result := 0;
end;

{ pack-objects }

function RunPackObjects(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'stdout revs all reflog indexed-objects unpacked incremental local non-empty q|quiet progress ' +
        'all-progress all-progress-implied window= depth= threads= window-memory= f ' +
        'delta-base-offset thin reuse-delta reuse-object stdin-packs honor-pack-keep sparse ' +
        'keep-true-parents include-tag max-pack-size='
  );
  var Repo := Context.Repo;
  var Settings := PackSettings(Args);
  if Args.Has('f') then
    Settings.Reuse := False;
  for var Text in Context.Arguments do
    if Text = '--no-reuse-delta' then
      Settings.Reuse := False
    else if Text = '--no-reuse-object' then
    begin
      Settings.Reuse := False;
      Settings.ReuseObjects := False;
    end;
  if not Args.Has('stdout') and (Length(Args.All) <> 1) then
    raise EPit.CreateError(
      'usage: pit pack-objects --stdout [<options>] [< <ref-list> | < <object-list>]'#10 +
          '   or: pit pack-objects [<options>] <base-name> [< <ref-list> | < <object-list>]',
      129
    );
  var Items: TArray<TPackItem> := [];
  var Input := TextOf(ReadInput).Split([NewLine]);
  if Args.Has('stdin-packs') then
  begin
    // The objects of packs, but not those of packs with ^
    var Seen := THashSet<TOid>.Create;
    var Found := TVec<TPackItem>.Create;
    try
      for var IsHidden := True downto False do
        for var Line in Input do
        begin
          if (Line = '') or (Line.StartsWith('^') <> IsHidden) then
            Continue;
          var Name := Line.TrimLeft(['^']).Replace('.pack', '').Replace('.idx', '');
          var IsFound := False;
          for var Pack in Repo.Objects.Packs do
          begin
            if NameOf(Pack.Path) <> Name then
              Continue;
            IsFound := True;
            for var Position in Pack.Order do
            begin
              var Item := Default(TPackItem);
              Item.Id := Pack.IdAt(Position);
              if Seen.Add(Item.Id) and not IsHidden then
                Found.Add(Item);
            end;
          end;
          if not IsFound then
            raise EPit.CreateFmt('could not find pack ''%s''', [Line.TrimLeft(['^'])]);
        end;
      if Args.Has('unpacked') then
        for var Id in Repo.Objects.LooseIds do
        begin
          var Item := Default(TPackItem);
          Item.Id := Id;
          if Seen.Add(Id) then
            Found.Add(Item);
        end;
    finally
      Seen.Free;
    end;
    Items := Found.ToArray;
  end
  else if Args.Has('revs') or Args.Has('all') or Args.Has('unpacked') then
  begin
    var Tips: TArray<TOid> := [];
    var Hidden: TArray<TOid> := [];
    if Args.Has('all') then
      Tips := RootsOf(Repo, Args.Has('reflog'));
    var IsHidden := False;
    for var Line in Input do
      if Line = '--not' then
        IsHidden := not IsHidden
      else if Line.StartsWith('^') then
        Hidden := Hidden + [Resolve(Repo, Line.Substring(1))]
      else if Line <> '' then
        if IsHidden then
          Hidden := Hidden + [Resolve(Repo, Line)]
        else
          Tips := Tips + [Resolve(Repo, Line)];
    Items := CollectObjects(Repo.Objects, Tips, Hidden);
  end
  else
  begin
    var Found := TVec<TPackItem>.Create;
    for var Line in Input do
      if Line <> '' then
      begin
        var Item := Default(TPackItem);
        if not TOid.TryParse(Copy(Line, 1, HexSize), Item.Id) then
          raise EPit.CreateFmt('expected object ID, got garbage:'#10' %s', [Line]);
        Item.Name := Copy(Line, HexSize + 2, Length(Line));
        Found.Add(Item);
      end;
    Items := Found.ToArray;
  end;
  if Args.Has('incremental') or Args.Has('unpacked') and not Args.Has('stdin-packs') then
  begin
    var Found := TVec<TPackItem>.Create;
    for var Item in Items do
      if not IsPacked(Repo, Item.Id) then
        Found.Add(Item);
    Items := Found.ToArray;
  end;
  Result := 0;
  if Args.Has('non-empty') and (Length(Items) = 0) then
    Exit;
  if Args.Has('stdout') and Args.Has('max-pack-size') then
    raise EPit.Create('--max-pack-size cannot be used to build a pack for transfer');
  if Args.Has('stdout') then
    EmitBytes(WritePack(Repo.Objects, Items, Settings).Pack)
  else
  begin
    Settings.MaxSize := PackLimit(Repo, Args);
    for var Pack in WritePackFiles(
      Repo.Objects,
      Items,
      Settings,
      Context.FullPath(Args.All[0])
    ) do
      EmitLine(Pack.Name);
  end;
end;

procedure RegisterRepacking;
begin
  RegisterCommand('gc', 'Pack everything and remove what is not needed', RunGc);
  RegisterCommand('repack', 'Put objects into one pack', RunRepack);
  RegisterCommand('prune', 'Remove objects nothing refers to', RunPrune);
  RegisterCommand('prune-packed', 'Remove loose objects that are in packs', RunPrunePacked);
  RegisterCommand('pack-objects', 'Make a pack of some objects', RunPackObjects);
end;

end.
