unit Pit.MaintenanceCommand;

// Runs the tasks that keep a repository fast (git-maintenance).

interface

procedure RegisterMaintenanceCommand;

implementation

uses
  Pit.Base,
  Pit.Command,
  Pit.Config,
  Pit.Files,
  Pit.GraphWriter,
  Pit.History,
  Pit.MultiPack,
  Pit.MultiPackWriter,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.PackWriter,
  Pit.RefSpecs,
  Pit.Repo,
  Puy.Console,
  System.Generics.Collections,
  System.SysUtils;

type
  // One part of the work. Limit tells how much there has to be for `--auto`: less than 0 for any
  // amount and 0 for never.
  TTask = record
    Name: string;
    // How often it runs with the strategy `incremental`, or an empty string
    Schedule: string;
    IsDue: function(const Repo: TRepo; Limit: Integer): Boolean;
    Run: procedure(const Repo: TRepo; Auto, Quiet: Boolean);
  end;

procedure RunPart(const Name: string; const Arguments: TArray<string>);
begin
  if RunOther(Name, Arguments) <> 0 then
    raise EPit.CreateError('failed to run ' + Name);
end;

procedure CollectGarbage(const Repo: TRepo; Auto, Quiet: Boolean);
begin
  var Options: TArray<string> := [];
  if Auto then
    Options := Options + ['--auto'];
  if Quiet then
    Options := Options + ['--quiet'];
  RunPart('gc', Options);
end;

// `gc --auto` looks itself
function IsAlwaysDue(const Repo: TRepo; Limit: Integer): Boolean;
begin
  Result := True;
end;

function HasLoose(const Repo: TRepo; Limit: Integer): Boolean;
begin
  Result := Length(Repo.Objects.LooseIds) >= Limit;
end;

// Puts the loose objects into a pack of their own. They go the next time, when it is certain that
// nobody reads them any more.
procedure PackLoose(const Repo: TRepo; Auto, Quiet: Boolean);
begin
  RunPart('prune-packed', ['--quiet']);
  Repo.Objects.Reload;
  var Items: TArray<TPackItem> := [];
  for var Id in Repo.Objects.LooseIds do
  begin
    var Item := Default(TPackItem);
    Item.Id := Id;
    Items := Items + [Item];
  end;
  if Length(Items) = 0 then
    Exit;
  for var Pack in WritePackFiles(
    Repo.Objects,
    Items,
    TPackSettings.Default,
    Repo.Objects.Directory + '/pack/loose'
  ) do
    EmitLine(Pack.Name);
end;

procedure PackNames(const Repo: TRepo; Auto, Quiet: Boolean);
begin
  RunPart('pack-refs', ['--all', '--prune']);
end;

// Whether the graph lacks at least so many commits
function LacksCommits(const Repo: TRepo; Limit: Integer): Boolean;
begin
  var Count := 0;
  var Seen := TCommitNotes.Create;
  var Pending := TVec<TCommit>.Create;
  for var Id in GraphTips(Repo) do
    Pending.Add(Repo.Objects.ReadCommit(Id));
  while Pending.Count > 0 do
  begin
    var Commit := Pending.Pop;
    if (Commit.Position >= 0) or (Seen[Commit] <> 0) then
      Continue;
    Seen[Commit] := 1;
    Inc(Count);
    if Count >= Limit then
      Exit(True);
    for var Parent in Repo.Objects.ReadParents(Commit) do
      Pending.Add(Parent);
  end;
  Result := False;
end;

procedure WriteGraph(const Repo: TRepo; Auto, Quiet: Boolean);
begin
  if not Repo.Config.GetBool('core.commitgraph', True) then
    Exit;
  RunPart('commit-graph', ['write', '--split', '--reachable']);
end;

function HasManyPacks(const Repo: TRepo; Limit: Integer): Boolean;
begin
  var Known := THashSet<string>.Create;
  var Path := MultiPackPath(Repo);
  if IsFile(Path) then
    for var Name in TMultiPack.Create(Path).PackNames do
      Known.Add(Name.Replace('.idx', '').Replace('.pack', ''));
  var Count := 0;
  for var Pack in Repo.Objects.Packs do
    if not Known.Contains(NameOf(Pack.Path).Replace('.pack', '').Replace('.idx', '')) then
      Inc(Count);
  Result := Count >= Limit;
end;

// Joins packs so that their sizes stay different: all but the largest one, up to 2 GiB
procedure JoinSmallPacks(const Repo: TRepo; Auto, Quiet: Boolean);
begin
  if not Repo.Config.GetBool('core.multipackindex', True) then
  begin
    Note('warning: skipping incremental-repack task because core.multiPackIndex is disabled');
    Exit;
  end;
  RunPart('multi-pack-index', ['write']);
  RunPart('multi-pack-index', ['expire']);
  Repo.Objects.Reload;
  var Largest: Int64 := 0;
  var Second: Int64 := 0;
  for var Pack in Repo.Objects.Packs do
    if Pack.Size > Largest then
    begin
      Second := Largest;
      Largest := Pack.Size;
    end
    else if Pack.Size > Second then
      Second := Pack.Size;
  var BatchSize := Second + 1;
  if BatchSize > High(Integer) then
    BatchSize := High(Integer);
  RunPart('multi-pack-index', ['repack', '--batch-size=' + BatchSize.ToString]);
end;

// Gets what the remotes have, so that the next fetch has less to do
procedure Prefetch(const Repo: TRepo; Auto, Quiet: Boolean);
begin
  for var Name in RemoteNames(Repo.Config) do
  begin
    if Repo.Config.GetBool('remote.' + Name + '.skipfetchall', False) then
      Continue;
    var Options: TArray<string> := [
      Name,
      '--prefetch',
      '--prune',
      '--no-tags',
      '--no-write-fetch-head',
      '--recurse-submodules=no'
    ];
    if Quiet then
      Options := Options + ['--quiet'];
    RunPart('fetch', Options);
  end;
end;

// In the order in which they run
function AllTasks: TArray<TTask>;
begin
  Result := [];
  var Item := Default(TTask);
  Item.Name := 'prefetch';
  Item.Schedule := 'hourly';
  Item.Run := Prefetch;
  Result := Result + [Item];
  Item.Name := 'loose-objects';
  Item.Schedule := 'daily';
  Item.IsDue := HasLoose;
  Item.Run := PackLoose;
  Result := Result + [Item];
  Item.Name := 'incremental-repack';
  Item.IsDue := HasManyPacks;
  Item.Run := JoinSmallPacks;
  Result := Result + [Item];
  Item.Name := 'gc';
  Item.Schedule := '';
  Item.IsDue := IsAlwaysDue;
  Item.Run := CollectGarbage;
  Result := Result + [Item];
  Item.Name := 'commit-graph';
  Item.Schedule := 'hourly';
  Item.IsDue := LacksCommits;
  Item.Run := WriteGraph;
  Result := Result + [Item];
  Item.Name := 'pack-refs';
  Item.Schedule := 'weekly';
  Item.IsDue := nil;
  Item.Run := PackNames;
  Result := Result + [Item];
end;

// More for what happens more often, and 0 for none
function RankOf(const Schedule: string): Integer;
begin
  case Schedule.ToLower of
    'hourly': Result := 3;
    'daily': Result := 2;
    'weekly': Result := 1;
  else
    Result := 0;
  end;
end;

function RunTasks(const Repo: TRepo; const Arguments: TArray<string>): Integer;
begin
  Result := 0;
  var Args := TArgs.Create(Arguments, 'auto quiet no-quiet schedule= task=');
  if Args.Has('auto') and Args.Has('schedule') then
    raise EPit.Create('use at most one of --auto and --schedule=<frequency>');
  var Wanted := RankOf(Args.Get('schedule'));
  if Args.Has('schedule') and (Wanted = 0) then
    raise EPit.CreateFmt('unrecognized --schedule argument ''%s''', [Args.Get('schedule')]);
  var IsIncremental := Args.Has('schedule') and
      (Repo.Config.Get('maintenance.strategy').ToLower = 'incremental');
  var Known := AllTasks;
  var Tasks: TArray<TTask> := [];
  var Names := Args.GetAll('task');
  for var Name in Names do
  begin
    var Count := Length(Tasks);
    for var Task in Known do
      if Task.Name = Name then
        Tasks := Tasks + [Task];
    if Length(Tasks) = Count then
      raise EPit.CreateError('''' + Name + ''' is not a valid task', 129);
    for var I := 0 to Count - 1 do
      if Tasks[I].Name = Name then
        raise EPit.CreateError(
          'task ''' + Name + ''' cannot be selected multiple times',
          129
        );
  end;
  if Length(Names) = 0 then
    for var Task in Known do
    begin
      var IsOn := Task.Name = 'gc';
      if IsIncremental then
        IsOn := Task.Schedule <> '';
      if Repo.Config.GetBool('maintenance.' + Task.Name + '.enabled', IsOn) then
        Tasks := Tasks + [Task];
    end;
  var Quiet := Args.Has('quiet') or
      not Args.Has('no-quiet') and not TConsole.IsTerminal(TStandardStream.Error);
  for var Task in Tasks do
  begin
    var Key := 'maintenance.' + Task.Name;
    if Args.Has('auto') then
    begin
      var Limit := 100;
      if Task.Name = 'incremental-repack' then
        Limit := 10;
      Limit := Repo.Config.GetInt(Key + '.auto', Limit);
      if not Assigned(Task.IsDue) or (Limit = 0) and (Task.Name <> 'gc') or
          not Task.IsDue(Repo, Limit) then
        Continue;
    end;
    if Args.Has('schedule') then
    begin
      var Schedule := '';
      if IsIncremental then
        Schedule := Task.Schedule;
      if RankOf(Repo.Config.Get(Key + '.schedule', Schedule)) < Wanted then
        Continue;
    end;
    try
      Task.Run(Repo, Args.Has('auto'), Quiet);
      Repo.Objects.Reload;
    except
      // The other ones are still useful
      on E: EPit do
      begin
        if E.Message <> '' then
          Note(E.Prefix + E.Message);
        Note('error: task ''' + Task.Name + ''' failed');
        Result := 1;
      end;
    end;
  end;
end;

const
  MaintenanceUsage = 'usage: pit maintenance <subcommand> [<options>]'#10;

function RunMaintenance(const Context: TContext): Integer;
begin
  if Length(Context.Arguments) = 0 then
    raise EPit.CreateError('need a subcommand'#10 + MaintenanceUsage, 129);
  var Verb := Context.Arguments[0];
  var Rest := Copy(Context.Arguments, 1, Length(Context.Arguments));
  var Repo := Context.Repo;
  Result := 0;
  case Verb of
    'run': Result := RunTasks(Repo, Rest);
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
    raise EPit.CreateError('unknown subcommand: `' + Verb + ''''#10 + MaintenanceUsage, 129);
  end;
end;

procedure RegisterMaintenanceCommand;
begin
  RegisterCommand('maintenance', 'Keep the repository in shape', RunMaintenance);
end;

end.
