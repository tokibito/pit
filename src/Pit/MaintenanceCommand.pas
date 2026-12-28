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
  Pit.Maintenance,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.PackWriter,
  Pit.Repo;

{ maintenance }

type
  // One part of the work, which can look whether it is worth it (`--auto`)
  TTask = record
    Name: string;
    // How often it runs with the strategy `incremental`, or an empty string
    Schedule: string;
    IsDue: function(const Repo: TRepo): Boolean;
    Run: procedure(const Repo: TRepo; Auto: Boolean);
  end;

procedure RunPart(const Name: string; const Arguments: TArray<string>);
begin
  if RunOther(Name, Arguments) <> 0 then
    raise EPit.CreateError('failed to run ' + Name);
end;

// Puts the loose objects into a pack of their own. They go the next time, when it is certain that
// nobody reads them any more.
procedure PackLoose(const Repo: TRepo);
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

procedure RegisterMaintenanceCommand;
begin
  RegisterCommand('maintenance', 'Keep the repository in shape', RunMaintenance);
end;

end.
