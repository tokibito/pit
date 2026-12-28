unit Pit.Maintenance;

// The commands for packs and for the health of a repository: gc, repack, prune, fsck and the
// plumbing around packs.

interface

procedure RegisterMaintenance;

implementation

uses
  Pit.Base,
  Pit.Command,
  Pit.Config,
  Pit.Files,
  Pit.History,
  Pit.Index,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.PackWriter,
  Pit.RefLogs,
  Pit.Refs,
  Pit.Repo,
  Pit.Revisions,
  Puy.Console,
  System.Classes,
  System.Generics.Collections,
  System.SysUtils,
  System.ZLib;

const
  RebaseFiles: array[0..3] of string = ('git-rebase-todo', 'done', 'orig-head', 'onto');
  PackExtensions: array[0..1] of string = ('.idx', '.pack');

// Every name from which objects have to be kept: references, their logs, the index, and what an
// operation in progress refers to
function RootsOf(const Repo: TRepo; WithLogs: Boolean): TArray<TOid>;
begin
  var Roots := TVec<TOid>.Create;
  var Seen := THashSet<TOid>.Create;
  try
    var Add: TProc<TOid> :=
        procedure(Id: TOid)
        begin
          if not Id.IsZero and Seen.Add(Id) and Repo.Objects.Exists(Id) then
            Roots.Add(Id);
        end;
    var Names: TArray<string> := ['HEAD'];
    for var Item in Repo.Refs.List do
    begin
      Add(Item.Id);
      Names := Names + [Item.Name];
    end;
    Add(Repo.HeadCommit);
    var Special: TArray<string> := [
      'ORIG_HEAD',
      'MERGE_HEAD',
      'CHERRY_PICK_HEAD',
      'REVERT_HEAD',
      'REBASE_HEAD',
      'FETCH_HEAD'
    ];
    for var Name in Special do
      if IsFile(Repo.GitPath(Name)) then
        for var Line in ReadText(Repo.GitPath(Name)).Split([NewLine]) do
        begin
          var Id: TOid;
          if TOid.TryParse(Copy(Line, 1, HexSize), Id) then
            Add(Id);
        end;
    if IsFile(Repo.GitPath('rebase-merge/git-rebase-todo')) then
      for var Name in RebaseFiles do
        for var Word in ReadText(Repo.GitPath('rebase-merge/' + Name))
            .Replace(NewLine, ' ')
            .Split([' ']) do
        begin
          var Id: TOid;
          if TOid.TryParse(Word, Id) then
            Add(Id);
        end;
    if WithLogs then
      for var Name in Names do
        for var Entry in Repo.Refs.ReadLog(Name) do
        begin
          Add(Entry.OldId);
          Add(Entry.NewId);
        end;
    if IsFile(Repo.IndexPath) then
      for var Entry in TIndex.Create(Repo.IndexPath, Repo.WorkTree).Entries do
        if Entry.Mode <> ModeSubmodule then
          Add(Entry.Id);
  finally
    Seen.Free;
  end;
  Result := Roots.ToArray;
end;

procedure DeletePack(const Path: string);
const
  Extensions: array[0..5] of string = ('.idx', '.pack', '.rev', '.bitmap', '.mtimes', '.keep');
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
  for var Pack in Repo.Objects.Packs do
    if Pack.Find(Id) >= 0 then
      Exit(True);
  Result := False;
end;

function PrunePacked(const Repo: TRepo): Integer;
begin
  Result := 0;
  if Length(Repo.Objects.Packs) = 0 then
    Exit;
  for var Id in Repo.Objects.LooseIds do
    if IsPacked(Repo, Id) then
    begin
      DeleteLoose(Repo, Id);
      Inc(Result);
    end;
end;

// Files of git that name objects or packs which go away now. git makes them again.
procedure DropCaches(const Repo: TRepo);
begin
  RemoveFile(Repo.GitPath('objects/info/commit-graph'));
  RemoveTree(Repo.GitPath('objects/info/commit-graphs'));
  RemoveFile(Repo.GitPath('objects/pack/multi-pack-index'));
end;

// Deletes loose objects that nothing refers to and that are older than the limit
procedure PruneLoose(const Repo: TRepo; const Before: Int64; Show, DryRun: Boolean);
begin
  var HasDeleted := False;
  var Kept := THashSet<TOid>.Create;
  try
    for var Item in CollectObjects(Repo.Objects, RootsOf(Repo, True), []) do
      Kept.Add(Item.Id);
    for var Id in Repo.Objects.LooseIds do
    begin
      if Kept.Contains(Id) or
          (StateOf(Repo.Objects.PathOfLoose(Id)).Modified div 1000000000 > Before) then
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
    Kept.Free;
  end;
  if HasDeleted then
    DropCaches(Repo);
end;

// Puts all reachable objects into one pack and removes the old ones. Unreachable objects of old
// packs become loose, so that they are pruned when they are old enough.
procedure Repack(const Repo: TRepo; const Settings: TPackSettings; KeepUnreachable: Boolean);
begin
  var Items := CollectObjects(Repo.Objects, RootsOf(Repo, True), []);
  if Length(Items) = 0 then
    Exit;
  var Old := Repo.Objects.Packs;
  var Pack := WritePack(Repo.Objects, Items, Settings);
  if KeepUnreachable then
  begin
    var Kept := THashSet<TOid>.Create;
    try
      for var Item in Items do
        Kept.Add(Item.Id);
      for var Source in Old do
        for var I := 0 to Source.Count - 1 do
        begin
          var Id := Source.IdAt(I);
          if not Kept.Contains(Id) then
          begin
            var Item := Repo.Objects.Read(Id);
            Repo.Objects.WriteLoose(Item.Kind, Item.Data);
          end;
        end;
    finally
      Kept.Free;
    end;
  end;
  var Path := SavePack(Repo.Objects, Pack);
  DropCaches(Repo);
  for var Source in Old do
    if (Source.Path <> Path) and not IsFile(Source.Path + '.keep') then
      DeletePack(Source.Path);
  Repo.Objects.Reload;
  PrunePacked(Repo);
end;

function PackSettings(const Args: TArgs): TPackSettings;
begin
  Result := TPackSettings.Default;
  Result.Window := Args.GetInt('window', Result.Window);
  Result.Depth := Args.GetInt('depth', Result.Depth);
  Result.Reuse := not (Args.Has('f') or Args.Has('F'));
end;

procedure PackRefs(const Repo: TRepo);
begin
  Repo.Refs.PackAll(
    function(Id: TOid): TOid
    begin
      Result := TOid.Zero;
      var Kind: TObjectKind;
      var Size: Integer;
      if Repo.Objects.TryHead(Id, Kind, Size) and (Kind = TObjectKind.Tag) then
        Result := Repo.Objects.Peel(Id, TObjectKind.Unknown);
    end
  );
end;

function PruneLimit(const Text: string): Int64;
begin
  if Text = '' then
    TryParseAge('2.weeks.ago', Result)
  else if not TryParseAge(Text, Result) then
    raise EPit.CreateFmt('malformed expiration date ''%s''', [Text]);
  // Nothing is older than that
  if Result = 0 then
    Result := -1;
end;

// Drops old entries of the logs
procedure ExpireLogs(const Repo: TRepo);
begin
  var Names: TArray<string> := ['HEAD'];
  for var Item in Repo.Refs.List do
    Names := Names + [Item.Name];
  for var Name in Names do
    if Repo.Refs.HasLog(Name) then
      ExpireLog(Repo, Name, DefaultExpiry(Repo, Name));
end;

// Whether there is so much to pack that it is worth it: more loose objects than gc.auto, or more
// packs than gc.autoPackLimit
function NeedsGc(const Repo: TRepo): Boolean;
begin
  var Limit := Repo.Config.GetInt('gc.auto', 6700);
  if Limit <= 0 then
    Exit(False);
  var PackLimit := Repo.Config.GetInt('gc.autopacklimit', 50);
  var Packs := 0;
  for var Pack in Repo.Objects.Packs do
    if not IsFile(Pack.Path + '.keep') then
      Inc(Packs);
  Result := (Length(Repo.Objects.LooseIds) > Limit) or (PackLimit > 0) and (Packs > PackLimit);
end;

function RunGc(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'prune=? no-prune q|quiet aggressive auto force window= depth= f cruft no-cruft ' +
        'keep-largest-pack'
  );
  if Args.Has('keep-largest-pack') then
    raise EPit.CreateError('unknown option `keep-largest-pack''', 129);
  var Repo := Context.Repo;
  Result := 0;
  if Args.Has('auto') then
  begin
    if not NeedsGc(Repo) then
      Exit;
    if not Args.Has('quiet') then
      Note(
        'Auto packing the repository for optimum performance.'#10 +
            'See "git help gc" for manual housekeeping.'
      );
  end;
  // Only one at a time
  var Lock: TLockFile := nil;
  try
    Lock := TLockFile.Create(Repo.GitPath('gc.pid'));
  except
    on EPit do
      if Args.Has('auto') then
        Exit
      else if not Args.Has('force') then
        raise EPit.Create('gc is already running (use --force if not)');
  end;
  ExpireLogs(Repo);
  if Repo.Config.Get('gc.packrefs', 'true').ToLower <> 'false' then
    PackRefs(Repo);
  var Settings := PackSettings(Args);
  if Args.Has('aggressive') then
  begin
    Settings.Reuse := False;
    Settings.Window := Repo.Config.GetInt('gc.aggressivewindow', 250);
    Settings.Depth := Repo.Config.GetInt('gc.aggressivedepth', 50);
  end;
  Repack(Repo, Settings, True);
  if not Args.Has('no-prune') then
  begin
    var Age := Args.Get('prune');
    if Age = '' then
      Age := Repo.Config.Get('gc.pruneexpire');
    PruneLoose(Repo, PruneLimit(Age), False, False);
  end;
  if Lock <> nil then
    Lock.Release;
end;

{ maintenance }

// Puts the loose objects into a pack of their own. They go the next time, when it is certain that
// nobody reads them any more.
procedure PackLoose(const Repo: TRepo);
begin
  PrunePacked(Repo);
  var Items: TArray<TPackItem> := [];
  for var Id in Repo.Objects.LooseIds do
  begin
    var Item := Default(TPackItem);
    Item.Id := Id;
    Items := Items + [Item];
  end;
  if Length(Items) = 0 then
    Exit;
  var Pack := WritePack(Repo.Objects, Items, TPackSettings.Default);
  SavePack(Repo.Objects, Pack);
  EmitLine(Pack.Name);
end;

function RunMaintenance(const Context: TContext): Integer;
begin
  if Length(Context.Arguments) = 0 then
    raise EPit.CreateError('need a subcommand', 129);
  var Verb := Context.Arguments[0];
  var Rest := Copy(Context.Arguments, 1, Length(Context.Arguments));
  var Repo := Context.Repo;
  Result := 0;
  case Verb of
    'run':
    begin
      var Args := TArgs.Create(Rest, 'auto quiet no-quiet schedule= task=');
      if Args.Has('auto') and Args.Has('schedule') then
        raise EPit.Create('use at most one of --auto and --schedule=<frequency>');
      case Args.Get('schedule') of
        '', 'hourly', 'daily', 'weekly': ;
      else
        raise EPit.CreateFmt('unrecognized --schedule argument ''%s''', [Args.Get('schedule')]);
      end;
      var Tasks := Args.GetAll('task');
      for var I := 0 to High(Tasks) do
      begin
        case Tasks[I] of
          'gc', 'loose-objects', 'pack-refs', 'incremental-repack', 'commit-graph': ;
          'prefetch': raise EPit.Create('the task ''prefetch'' is not supported');
        else
          raise EPit.CreateError('''' + Tasks[I] + ''' is not a valid task', 129);
        end;
        for var J := 0 to I - 1 do
          if Tasks[J] = Tasks[I] then
            raise EPit.CreateError(
              'task ''' + Tasks[I] + ''' cannot be selected multiple times',
              129
            );
      end;
      if Length(Tasks) = 0 then
      begin
        // The settings turn tasks on; without them it is gc
        for var Name in [
          'gc',
          'loose-objects',
          'pack-refs',
          'incremental-repack',
          'commit-graph'
        ] do
          if Repo.Config.GetBool('maintenance.' + Name + '.enabled', Name = 'gc') then
            Tasks := Tasks + [Name];
      end;
      for var Task in Tasks do
        case Task of
          'gc':
          begin
            var Options: TArray<string> := ['--quiet'];
            if Args.Has('auto') then
              Options := Options + ['--auto'];
            Context.Arguments := Options;
            RunGc(Context);
          end;
          'loose-objects':
            if not Args.Has('auto') or
                (Length(Repo.Objects.LooseIds) >=
                Repo.Config.GetInt('maintenance.loose-objects.auto', 100)) then
              PackLoose(Repo);
          'pack-refs': PackRefs(Repo);
          // The other two only make files that speed git up, which pit does not write
        end;
    end;
    'register', 'unregister':
    begin
      var Args := TArgs.Create(Rest, 'config-file= force');
      var Path := Args.Get('config-file', GlobalConfigPath);
      var Folder := Repo.WorkTree;
      if Folder = '' then
        Folder := Repo.GitDir;
      if Verb = 'register' then
      begin
        SetConfigValue(Repo.GitPath('config'), 'maintenance.auto', 'false');
        if Repo.Config.Get('maintenance.strategy') = '' then
          SetConfigValue(Repo.GitPath('config'), 'maintenance.strategy', 'incremental');
      end;
      var Global := TConfig.Create;
      Global.LoadFile(Path);
      var Known := TArray.Contains<string>(Global.GetAll('maintenance.repo'), Folder);
      if Verb = 'register' then
      begin
        if not Known then
          SetConfigValue(Path, 'maintenance.repo', Folder, True);
        Exit;
      end;
      if not Known then
      begin
        if Args.Has('force') then
          Exit;
        raise EPit.CreateFmt('repository ''%s'' is not registered', [Folder]);
      end;
      var Edit := Default(TConfigEdit);
      Edit.Unset := True;
      Edit.All := True;
      Edit.Filter :=
          function(const Value: string): Boolean
          begin
            Result := Value = Folder;
          end;
      EditConfigValues(Path, 'maintenance.repo', Edit);
    end;
    'start', 'stop':
      raise EPit.Create('scheduling by the system is not supported: use `maintenance run`');
  else
    raise EPit.CreateError('unknown subcommand: `' + Verb + '''', 129);
  end;
end;

function RunRepack(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'a A d f F q|quiet l window= depth= n');
  var Repo := Context.Repo;
  Result := 0;
  if Args.Has('a') or Args.Has('A') then
  begin
    if Args.Has('d') then
      Repack(Repo, PackSettings(Args), Args.Has('A'))
    else
      SavePack(
        Repo.Objects,
        WritePack(
          Repo.Objects,
          CollectObjects(Repo.Objects, RootsOf(Repo, True), []),
          PackSettings(Args)
        )
      );
    Exit;
  end;
  // Only what is not in a pack yet
  var Items: TArray<TPackItem> := [];
  var Found := TVec<TPackItem>.Create;
  for var Item in CollectObjects(Repo.Objects, RootsOf(Repo, True), []) do
    if not IsPacked(Repo, Item.Id) then
      Found.Add(Item);
  Items := Found.ToArray;
  if Length(Items) = 0 then
  begin
    if not Args.Has('quiet') then
      EmitLine('Nothing new to pack.');
    Exit;
  end;
  SavePack(Repo.Objects, WritePack(Repo.Objects, Items, PackSettings(Args)));
  if Args.Has('d') then
    PrunePacked(Repo);
end;

function RunPrune(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'n|dry-run v|verbose expire=');
  var Limit := High(Int64);
  if Args.Has('expire') then
    Limit := PruneLimit(Args.Get('expire'));
  PruneLoose(Context.Repo, Limit, Args.Has('dry-run') or Args.Has('verbose'), Args.Has('dry-run'));
  Result := 0;
end;

function RunPrunePacked(const Context: TContext): Integer;
begin
  PrunePacked(Context.Repo);
  Result := 0;
end;

function RunPackRefs(const Context: TContext): Integer;
begin
  PackRefs(Context.Repo);
  Result := 0;
end;

function RunCountObjects(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'v|verbose');
  var Repo := Context.Repo;
  var Loose := Repo.Objects.LooseIds;
  var Size: Int64 := 0;
  // Of disk blocks
  for var Id in Loose do
    Inc(Size, (StateOf(Repo.Objects.PathOfLoose(Id)).Size + 4095) div 4096 * 4);
  Result := 0;
  if not Args.Has('verbose') then
  begin
    EmitLine(Length(Loose).ToString + ' objects, ' + Size.ToString + ' kilobytes');
    Exit;
  end;
  var Packed_ := 0;
  var PackSize: Int64 := 0;
  for var Pack in Repo.Objects.Packs do
  begin
    Inc(Packed_, Pack.Count);
    Inc(PackSize, StateOf(Pack.Path + '.pack').Size + StateOf(Pack.Path + '.idx').Size);
  end;
  var Both := 0;
  for var Id in Loose do
    if IsPacked(Repo, Id) then
      Inc(Both);
  EmitLine('count: ' + Length(Loose).ToString);
  EmitLine('size: ' + Size.ToString);
  EmitLine('in-pack: ' + Packed_.ToString);
  EmitLine('packs: ' + Length(Repo.Objects.Packs).ToString);
  EmitLine('size-pack: ' + (PackSize div 1024).ToString);
  EmitLine('prune-packable: ' + Both.ToString);
  EmitLine('garbage: 0');
  EmitLine('size-garbage: 0');
end;

{ Plumbing for packs }

function ReadInput: TBytes;
begin
  var Data := TMemoryStream.Create;
  var Buffer: TBytes;
  SetLength(Buffer, 65536);
  while True do
  begin
    var Count := TConsole.Input.Read(Buffer, Length(Buffer));
    if Count <= 0 then
      Break;
    Data.WriteBuffer(Buffer, Count);
  end;
  Result := Data.ToBytes;
end;

function RunPackObjects(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'stdout revs all q|quiet window= depth= f delta-base-offset thin'
  );
  var Repo := Context.Repo;
  var Items: TArray<TPackItem> := [];
  var Input := TextOf(ReadInput).Split([NewLine]);
  if Args.Has('revs') or Args.Has('all') then
  begin
    var Tips: TArray<TOid> := [];
    var Hidden: TArray<TOid> := [];
    if Args.Has('all') then
      Tips := RootsOf(Repo, False);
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
        Item.Id := TOid.Parse(Copy(Line, 1, HexSize));
        Item.Name := Copy(Line, HexSize + 2, Length(Line));
        Found.Add(Item);
      end;
    Items := Found.ToArray;
  end;
  var Pack := WritePack(Repo.Objects, Items, PackSettings(Args));
  if Args.Has('stdout') then
  begin
    EmitBytes(Pack.Pack);
    Exit(0);
  end;
  if Length(Args.All) <> 1 then
    raise EPit.CreateError(
      'usage: pit pack-objects [--revs] [--all] (--stdout | <base-name>)',
      129
    );
  var Path := Context.FullPath(Args.All[0]) + '-' + Pack.Name;
  WriteFile(Path + '.pack', Pack.Pack);
  WriteFile(Path + '.idx', Pack.Index);
  EmitLine(Pack.Name);
  Result := 0;
end;

function RunIndexPack(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'stdin fix-thin o= v strict object-format=');
  Context.AdoptObjectFormat(Args.Get('object-format'));
  if Args.Has('stdin') then
  begin
    var Pack := IndexPack(Context.Repo.Objects, ReadInput);
    SavePack(Context.Repo.Objects, Pack);
    EmitLine('pack'#9 + Pack.Name);
    Exit(0);
  end;
  if Length(Args.All) <> 1 then
    raise EPit.CreateError('usage: pit index-pack [-o <index-file>] (<pack-file> | --stdin)', 129);
  var Path := Context.FullPath(Args.All[0]);
  var Pack := IndexPack(nil, ReadFile(Path));
  var Target := Args.Get('o');
  if Target = '' then
  begin
    if not Path.EndsWith('.pack') then
      raise EPit.CreateFmt('packfile name ''%s'' does not end with ''.pack''', [Args.All[0]]);
    Target := Path.Substring(0, Length(Path) - 5) + '.idx';
  end
  else
    Target := Context.FullPath(Target);
  WriteFile(Target, Pack.Index);
  EmitLine(Pack.Name);
  Result := 0;
end;

function RunUnpackObjects(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'n q strict');
  var Repo := Context.Repo;
  var Pack := IndexPack(Repo.Objects, ReadInput);
  Result := 0;
  if Args.Has('n') then
    Exit;
  // Read back through a temporary index
  var Folder := Repo.GitPath('objects/pack/tmp-unpack');
  WriteFile(Folder + '.pack', Pack.Pack);
  WriteFile(Folder + '.idx', Pack.Index);
  try
    var Source := TPack.Create(Folder, Repo.Objects);
    for var I := 0 to Source.Count - 1 do
    begin
      var Item := Source.ReadAt(Source.OffsetAt(I));
      Repo.Objects.Write(Item.Kind, Item.Data);
    end;
  finally
    RemoveFile(Folder + '.idx');
    RemoveFile(Folder + '.pack');
  end;
end;

function RunVerifyPack(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'v|verbose object-format=');
  Context.AdoptObjectFormat(Args.Get('object-format'));
  Result := 0;
  for var Name in Args.All do
  begin
    var Path := Context.FullPath(Name);
    for var Extension in PackExtensions do
      if Path.EndsWith(Extension) then
        Path := Path.Substring(0, Length(Path) - Length(Extension));
    try
      var Rebuilt := IndexPack(nil, ReadFile(Path + '.pack'));
      if not SameBytes(Rebuilt.Index, ReadFile(Path + '.idx')) then
        raise EPit.CreateError('index does not match the pack');
      if not Args.Has('verbose') then
        Continue;
      var Pack := TPack.Create(Path, nil);
      var Order: TArray<Integer>;
      SetLength(Order, Pack.Count + 1);
      for var I := 0 to Pack.Count - 1 do
        Order[I] := Pack.OffsetAt(I);
      Order[Pack.Count] := Length(Pack.Bytes) - OidSize;
      TArray.Sort<Integer>(Order);
      var Depths := TDictionary<Integer, Integer>.Create;
      try
        var Chains: TArray<Integer> := [0];
        for var I := 0 to Pack.Count - 1 do
        begin
          var Entry := Pack.ReadEntry(Order[I]);
          var Item := Pack.ReadAt(Order[I]);
          var Line := Pack.IdAtOffset(Order[I]).ToHex + ' ' + KindNames[Item.Kind].PadRight(6) +
              ' ' + Entry.Size.ToString + ' ' + (Order[I + 1] - Order[I]).ToString + ' ' +
              Order[I].ToString;
          var Depth := 0;
          if Entry.EntryKind <> TPackEntryKind.Whole then
          begin
            var BaseOffset := Entry.BaseOffset;
            if Entry.EntryKind = TPackEntryKind.RefDelta then
              BaseOffset := Pack.OffsetAt(Pack.Find(Entry.BaseId));
            if not Depths.TryGetValue(BaseOffset, Depth) then
              Depth := 0;
            Inc(Depth);
            Line := Line + ' ' + Depth.ToString + ' ' + Pack.IdAtOffset(BaseOffset).ToHex;
          end;
          Depths.Add(Order[I], Depth);
          while Length(Chains) <= Depth do
            Chains := Chains + [0];
          Chains[Depth] := Chains[Depth] + 1;
          EmitLine(Line);
        end;
        for var I := 0 to High(Chains) do
          if Chains[I] > 0 then
          begin
            var Noun := ' objects';
            if Chains[I] = 1 then
              Noun := ' object';
            if I = 0 then
              EmitLine('non delta: ' + Chains[I].ToString + Noun)
            else
              EmitLine('chain length = ' + I.ToString + ': ' + Chains[I].ToString + Noun);
          end;
      finally
        Depths.Free;
      end;
      EmitLine(Path + '.pack: ok');
    except
      on E: EPit do
      begin
        Note('error: ' + E.Message);
        EmitLine(Name + ': bad');
        Result := 1;
      end;
    end;
  end;
end;

{ fsck }

type
  TChecker = class(TRefObject)
  private
    FRepo: TRepo;
    FErrors: Integer;
    // What each object refers to
    FLinks: TDictionary<TOid, TArray<TOid>>;
    FKinds: TDictionary<TOid, TObjectKind>;
    procedure Report(const Severity, Id, Text: string);
    procedure CheckTree(const Id: TOid; const Data: TBytes);
    procedure CheckCommit(const Id: TOid; const Data: TBytes);
    procedure CheckTag(const Id: TOid; const Data: TBytes);
    procedure CheckIdent(const Id: TOid; const Kind, Line, Prefix: string);
    procedure CheckObject(const Id: TOid; const Item: TRawObject; IsHashed: Boolean);
  public
    Strict: Boolean;
    constructor Create(const ARepo: TRepo);
    destructor Destroy; override;
    function Run(ShowDangling, ShowUnreachable, WithLogs: Boolean): Integer;
  end;

constructor TChecker.Create(const ARepo: TRepo);
begin
  inherited Create;
  FRepo := ARepo;
  FLinks := TDictionary<TOid, TArray<TOid>>.Create;
  FKinds := TDictionary<TOid, TObjectKind>.Create;
end;

destructor TChecker.Destroy;
begin
  FLinks.Free;
  FKinds.Free;
  inherited Destroy;
end;

// Severity is error or warning, which --strict makes an error
procedure TChecker.Report(const Severity, Id, Text: string);
begin
  var Level := Severity;
  if Strict then
    Level := 'error';
  Note(Level + ' in ' + Id + ': ' + Text);
  if Level = 'error' then
    FErrors := FErrors or 1;
end;

procedure TChecker.CheckTree(const Id: TOid; const Data: TBytes);
begin
  var Links := TVec<TOid>.Create;
  var Seen := THashSet<string>.Create;
  var Name := 'tree ' + Id.ToHex;
  try
    var Last := '';
    var At := 0;
    for var Entry in ParseTree(Data) do
    begin
      if Data[At] = 48 then
        Report('warning', Name, 'zeroPaddedFilemode: contains zero-padded file modes');
      At := IndexOfByte(Data, 0, At) + 1 + OidSize;
      case Entry.Mode of
        ModeFile, ModeExecutable, ModeLink, ModeTree, ModeSubmodule, $81B4: ;
      else
        Report('warning', Name, 'badFilemode: contains bad file modes');
      end;
      if Entry.Name = '' then
        Report('warning', Name, 'emptyName: contains empty pathname')
      else if Entry.Name.Contains('/') then
        Report('warning', Name, 'fullPathname: contains full pathnames')
      else if Entry.Name = '.' then
        Report('warning', Name, 'hasDot: contains ''.''')
      else if Entry.Name = '..' then
        Report('warning', Name, 'hasDotdot: contains ''..''')
      else if Entry.Name.ToLower = '.git' then
        Report('warning', Name, 'hasDotgit: contains ''.git''');
      if Entry.Id.IsZero then
        Report('warning', Name, 'nullSha1: contains entries pointing to null sha1');
      if not Seen.Add(Entry.Name) then
        Report('error', Name, 'duplicateEntries: contains duplicate file entries');
      var Key := Entry.Name;
      if Entry.IsTree then
        Key := Key + '/';
      if Key < Last then
        Report('error', Name, 'treeNotSorted: not properly sorted');
      Last := Key;
      if Entry.Mode <> ModeSubmodule then
        Links.Add(Entry.Id);
    end;
  finally
    Seen.Free;
  end;
  FLinks.Add(Id, Links.ToArray);
end;

procedure TChecker.CheckIdent(const Id: TOid; const Kind, Line, Prefix: string);
begin
  var Name := Kind + ' ' + Id.ToHex;
  var Text := Line.Substring(Length(Prefix));
  var Open := Text.IndexOf('<');
  var Close := Text.IndexOf('>');
  if Open < 0 then
    Report('error', Name, 'missingEmail: invalid author/committer line - missing email')
  else if Close < Open then
    Report('error', Name, 'badEmail: invalid author/committer line - bad email')
  else if (Open > 0) and (Text[Open] <> ' ') then
    Report(
      'error',
      Name,
      'missingSpaceBeforeEmail: invalid author/committer line - missing space before email'
    )
  else
  begin
    var Rest := Text.Substring(Close + 1).Split([' ']);
    if (Length(Rest) <> 3) or (Rest[0] <> '') or not IsDigits(Rest[1]) then
      Report('error', Name, 'badDate: invalid author/committer line - bad date')
    else if (Length(Rest[2]) <> 5) or not IsDigits(Rest[2].Substring(1)) then
      Report('error', Name, 'badTimezone: invalid author/committer line - bad time zone');
  end;
end;

procedure TChecker.CheckCommit(const Id: TOid; const Data: TBytes);
begin
  var Name := 'commit ' + Id.ToHex;
  var Links: TArray<TOid> := [];
  var Lines := TextOf(Data).Split([NewLine]);
  var At := 0;
  var Target: TOid;
  if (Length(Lines) > 0) and Lines[0].StartsWith('tree ') and
      TOid.TryParse(Lines[0].Substring(5), Target) then
  begin
    Links := [Target];
    Inc(At);
  end
  else
    Report('error', Name, 'missingTree: invalid format - expected ''tree'' line');
  while (At < Length(Lines)) and Lines[At].StartsWith('parent ') do
  begin
    if TOid.TryParse(Lines[At].Substring(7), Target) then
      Links := Links + [Target]
    else
      Report('error', Name, 'badParentSha1: invalid ''parent'' line format - bad sha1');
    Inc(At);
  end;
  if (At < Length(Lines)) and Lines[At].StartsWith('author ') then
  begin
    CheckIdent(Id, 'commit', Lines[At], 'author ');
    Inc(At);
  end
  else
    Report('error', Name, 'missingAuthor: invalid format - expected ''author'' line');
  if (At < Length(Lines)) and Lines[At].StartsWith('committer ') then
    CheckIdent(Id, 'commit', Lines[At], 'committer ')
  else
    Report('error', Name, 'missingCommitter: invalid format - expected ''committer'' line');
  if IndexOfByte(Data, 0, 0) >= 0 then
    Report('warning', Name, 'nulInCommit: NUL byte in the commit object body');
  FLinks.Add(Id, Links);
end;

procedure TChecker.CheckTag(const Id: TOid; const Data: TBytes);
begin
  var Name := 'tag ' + Id.ToHex;
  var Tag := ParseTag(Data);
  if Tag.Target.IsZero then
    Report('error', Name, 'missingObject: invalid format - expected ''object'' line');
  if Tag.Kind = TObjectKind.Unknown then
    Report('error', Name, 'missingTypeEntry: invalid format - expected ''type'' line');
  if Tag.Name = '' then
    Report('error', Name, 'missingTagEntry: invalid format - expected ''tag'' line');
  if Tag.Tagger = '' then
    Report('warning', Name, 'missingTaggerEntry: invalid format - expected ''tagger'' line')
  else
    CheckIdent(Id, 'tag', 'tagger ' + Tag.Tagger, 'tagger ');
  FLinks.Add(Id, [Tag.Target]);
end;

procedure TChecker.CheckObject(const Id: TOid; const Item: TRawObject; IsHashed: Boolean);
begin
  if FKinds.ContainsKey(Id) then
    Exit;
  if not IsHashed and (HashObject(Item.Kind, Item.Data) <> Id) then
  begin
    Note('error: ' + Id.ToHex + ': hash-path mismatch, found contents of another object');
    FErrors := FErrors or 1;
    Exit;
  end;
  FKinds.Add(Id, Item.Kind);
  try
    case Item.Kind of
      TObjectKind.Tree: CheckTree(Id, Item.Data);
      TObjectKind.Commit: CheckCommit(Id, Item.Data);
      TObjectKind.Tag: CheckTag(Id, Item.Data);
    end;
  except
    on E: EPit do
    begin
      Report('error', KindNames[Item.Kind] + ' ' + Id.ToHex, E.Message);
      if not FLinks.ContainsKey(Id) then
        FLinks.Add(Id, []);
    end;
    on E: ERangeError do
    begin
      Report('error', KindNames[Item.Kind] + ' ' + Id.ToHex, 'badTree: cannot be parsed');
      if not FLinks.ContainsKey(Id) then
        FLinks.Add(Id, []);
    end;
  end;
end;

function TChecker.Run(ShowDangling, ShowUnreachable, WithLogs: Boolean): Integer;
begin
  for var Id in FRepo.Objects.LooseIds do
    try
      CheckObject(Id, FRepo.Objects.ReadLoose(Id), False);
    except
      on E: EPit do
      begin
        Note('error: ' + Id.ToHex + ': object corrupt or missing: ' + E.Message);
        FErrors := FErrors or 1;
      end;
    end;
  for var Pack in FRepo.Objects.Packs do
    try
      // One pass over the pack, in which every object is made once
      var Rebuilt := IndexPack(
        nil,
        Pack.Bytes,
        procedure(const Id: TOid; const Item: TRawObject)
        begin
          CheckObject(Id, Item, True);
        end
      );
      if not SameBytes(Rebuilt.Index, Pack.IndexBytes) then
        raise EPit.Create('the index does not match');
    except
      on E: EPit do
      begin
        Note('error: ' + Pack.Path + '.pack: ' + E.Message);
        FErrors := FErrors or 1;
      end;
    end;

  if FRepo.HeadCommit.IsZero then
    if FRepo.Refs.HeadBranch <> '' then
      Note(
        'notice: HEAD points to an unborn branch (' + ShortRefName(FRepo.Refs.HeadBranch) + ')'
      );
  var Pending := TVec<TOid>.Create;
  var Reached := THashSet<TOid>.Create;
  var Missing := THashSet<TOid>.Create;
  var Referred := THashSet<TOid>.Create;
  try
    var AddRoot: TProc<TOid, string> :=
        procedure(Id: TOid; Name: string)
        begin
          if FKinds.ContainsKey(Id) then
            Pending.Add(Id)
          else
          begin
            Note('error: ' + Name + ': invalid sha1 pointer ' + Id.ToHex);
            FErrors := FErrors or 2;
          end;
        end;
    var Names: TArray<string> := ['HEAD'];
    for var Item in FRepo.Refs.List do
    begin
      AddRoot(Item.Id, Item.Name);
      Names := Names + [Item.Name];
    end;
    if not FRepo.HeadCommit.IsZero then
      AddRoot(FRepo.HeadCommit, 'HEAD');
    if WithLogs then
      for var Name in Names do
        for var Entry in FRepo.Refs.ReadLog(Name) do
        begin
          if not Entry.OldId.IsZero then
            AddRoot(Entry.OldId, Name);
          if not Entry.NewId.IsZero then
            AddRoot(Entry.NewId, Name);
        end;
    if IsFile(FRepo.IndexPath) then
      for var Entry in TIndex.Create(FRepo.IndexPath, FRepo.WorkTree).Entries do
        if (Entry.Mode <> ModeSubmodule) and not Entry.IntentToAdd then
          if FKinds.ContainsKey(Entry.Id) then
            Pending.Add(Entry.Id)
          else
            Missing.Add(Entry.Id);
    while Pending.Count > 0 do
    begin
      var Id := Pending.Pop;
      if not Reached.Add(Id) then
        Continue;
      var Links: TArray<TOid>;
      if not FLinks.TryGetValue(Id, Links) then
        Continue;
      for var Link in Links do
        if FKinds.ContainsKey(Link) then
          Pending.Add(Link)
        else if (Link <> EmptyTree) and Missing.Add(Link) then
        begin
          EmitLine('broken link from ' + KindNames[FKinds[Id]].PadLeft(7) + ' ' + Id.ToHex);
          EmitLine('              to unknown ' + Link.ToHex);
        end;
    end;
    for var Id in Missing.ToArray do
    begin
      EmitLine('missing object ' + Id.ToHex);
      FErrors := FErrors or 2;
    end;
    if ShowDangling or ShowUnreachable then
    begin
      for var Links in FLinks.Values do
        for var Link in Links do
          Referred.Add(Link);
      for var Pair in FKinds do
        if not Reached.Contains(Pair.Key) then
          if ShowUnreachable then
            EmitLine('unreachable ' + KindNames[Pair.Value] + ' ' + Pair.Key.ToHex)
          else if not Referred.Contains(Pair.Key) then
            EmitLine('dangling ' + KindNames[Pair.Value] + ' ' + Pair.Key.ToHex);
    end;
  finally
    Reached.Free;
    Missing.Free;
    Referred.Free;
  end;
  Result := FErrors;
end;

function RunFsck(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'strict full dangling unreachable reflogs progress v|verbose'
  );
  var Checker := TChecker.Create(Context.Repo);
  Checker.Strict := Args.Has('strict');
  var NoDangling := False;
  var NoLogs := False;
  for var Text in Context.Arguments do
  begin
    NoDangling := NoDangling or (Text = '--no-dangling');
    NoLogs := NoLogs or (Text = '--no-reflogs');
  end;
  Result := Checker.Run(not NoDangling, Args.Has('unreachable'), not NoLogs);
end;

procedure RegisterMaintenance;
begin
  RegisterCommand('gc', 'Pack everything and remove what is not needed', RunGc);
  RegisterCommand('maintenance', 'Keep the repository in shape', RunMaintenance);
  RegisterCommand('fsck', 'Check the objects and what they refer to', RunFsck);
  RegisterCommand('repack', 'Put objects into one pack', RunRepack);
  RegisterCommand('prune', 'Remove objects nothing refers to', RunPrune);
  RegisterCommand('prune-packed', 'Remove loose objects that are in packs', RunPrunePacked);
  RegisterCommand('pack-refs', 'Put references into one file', RunPackRefs);
  RegisterCommand('count-objects', 'Count the loose and packed objects', RunCountObjects);
  RegisterCommand('pack-objects', 'Make a pack of some objects', RunPackObjects);
  RegisterCommand('index-pack', 'Make the index of a pack', RunIndexPack);
  RegisterCommand('unpack-objects', 'Store the objects of a pack one by one', RunUnpackObjects);
  RegisterCommand('verify-pack', 'Check a pack and its index', RunVerifyPack);
end;

end.
