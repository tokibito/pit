unit Pit.App;

// Runs the command of a command line.

interface

// Returns the exit code
function RunPit(const Arguments: TArray<string>): Integer;

implementation

uses
  Pit.Am,
  Pit.Apply,
  Pit.Archive,
  Pit.Attributes,
  Pit.Base,
  Pit.Basic,
  Pit.Bisect,
  Pit.Blame,
  Pit.Branches,
  Pit.Bundles,
  Pit.Clean,
  Pit.Command,
  Pit.CommitCommand,
  Pit.Config,
  Pit.ConfigCommand,
  Pit.Convert,
  Pit.Credentials,
  Pit.Describe,
  Pit.DiffCommands,
  Pit.Drivers,
  Pit.FastExport,
  Pit.Files,
  Pit.FormatPatch,
  Pit.GraphWriter,
  Pit.Grep,
  Pit.Hooks,
  Pit.IndexCommands,
  Pit.Log,
  Pit.Mail,
  Pit.MailMap,
  Pit.Maintenance,
  Pit.MaintenanceCommand,

  Pit.Merging,
  Pit.Misc,
  Pit.MultiPackWriter,
  Pit.Notes,
  Pit.ObjectCommands,
  Pit.Output,
  Pit.Pager,
  Pit.Platform,
  Pit.Plumbing,
  Pit.Promisors,
  Pit.RangeDiff,
  Pit.Rebase,
  Pit.RefCommands,
  Pit.RemoteCommands,
  Pit.Remotes,
  Pit.Repacking,
  Pit.Repo,
  Pit.Rerere,
  Pit.RevList,
  Pit.RevParse,
  Pit.Serving,
  Pit.ShortLog,
  Pit.ShowBranch,
  Pit.Signing,
  Pit.SparseCheckout,
  Pit.Stash,
  Pit.SubmoduleCommands,
  Pit.Trailers,
  Pit.WorktreeCommands,
  Puy.OS,
  Puy.Process,
  System.Generics.Collections,
  System.SysUtils;

procedure RegisterAll;
begin
  RegisterBasic;
  RegisterDiff;
  RegisterLog;
  RegisterBlame;
  RegisterGrep;
  RegisterCommit;
  RegisterBranches;
  RegisterMerging;
  RegisterRemotes;
  RegisterRemoteCommands;
  RegisterPromisors;
  RegisterCredentials;
  RegisterServing;
  RegisterBundles;
  RegisterMaintenance;
  RegisterMaintenanceCommand;

  RegisterPlumbing;
  RegisterAttributes;
  RegisterApply;
  RegisterMail;
  RegisterObjectCommands;
  RegisterIndexCommands;
  RegisterFastExport;
  RegisterShowBranch;
  RegisterRevList;
  RegisterRevParse;
  RegisterMisc;
  RegisterConfig;
  RegisterAm;
  RegisterRangeDiff;
  RegisterFormatPatch;
  RegisterMailMap;
  RegisterShortLog;
  RegisterDescribe;
  RegisterNotes;
  RegisterHooks;
  RegisterTrailers;
  RegisterSigning;
  RegisterArchive;
  RegisterRebase;
  RegisterStash;
  RegisterClean;
  RegisterBisect;
  RegisterRerere;
  RegisterGraph;
  RegisterMultiPack;
  RegisterRepacking;
  RegisterSparse;
  RegisterRefCommands;
  RegisterWorktreeCommands;
  RegisterSubmoduleCommands;
end;

function UsageText: string;
begin
  Result := 'usage: pit [-C <path>] [-c <name>=<value>] <command> [<args>]'#10#10 +
      'Git repositories in Puy. The commands take the arguments of git.'#10#10 + CommandList;
end;

function SettingsOf(const Context: TContext): TConfig; forward;

// Runs one command, or what an alias stands for. Seen are the aliases that led to it.
function RunNamed(
  const Context: TContext;
  const Arguments: TArray<string>;
  const Seen: TArray<string>
): Integer; forward;

// The options before the name of the command. Returns the position of the name, or -1 when there
// is nothing left to do.
function ReadGlobalOptions(
  const Context: TContext;
  const Arguments: TArray<string>;
  out ExitCode: Integer
): Integer;
begin
  ExitCode := 0;
  Result := 0;
  while (Result < Length(Arguments)) and Arguments[Result].StartsWith('-') do
  begin
    var Name := Arguments[Result];
    var Value := '';
    var HasValue := False;
    if Name.StartsWith('--') and Name.Contains('=') then
    begin
      HasValue := True;
      Value := Name.Substring(Name.IndexOf('=') + 1);
      Name := Name.Substring(0, Name.IndexOf('='));
    end;
    case Name of
      '-C', '-c', '--git-dir', '--work-tree', '--namespace', '--super-prefix', '--config-env', '--attr-source':
        if not HasValue then
        begin
          Inc(Result);
          if Result >= Length(Arguments) then
          begin
            case Name of
              '--git-dir': Note('no directory given for ''--git-dir'' option');
              '--work-tree': Note('no directory given for ''--work-tree'' option');
              '-C': Note('no directory given for ''-C'' option');
              '-c': Note('-c expects a configuration string');
            else
              Note('no value given for ''' + Name + ''' option');
            end;
            ExitCode := 129;
            Exit(-1);
          end;
          Value := Arguments[Result];
        end;
    end;
    case Name of
      '-C':
        if Value <> '' then
        begin
          Context.Directory := AbsolutePath(Context.FullPath(Value));
          if not IsDirectory(Context.Directory) then
            raise EPit.CreateFmt(
              'cannot change to ''%s'': No such file or directory',
              [Value]
            );
        end;
      // Also for the programs this one starts
      '-c': AddConfigParameter(Value);
      '--config-env':
      begin
        var Equal := Value.LastIndexOf('=');
        if Equal <= 0 then
          raise EPit.CreateFmt('invalid config format: %s', [Value]);
        var Variable := Value.Substring(Equal + 1);
        if not IsEnvSet(Variable) then
          raise EPit.CreateFmt(
            'missing environment variable ''%s'' for configuration ''%s''',
            [Variable, Value.Substring(0, Equal)]
          );
        AddConfigParameter(Value.Substring(0, Equal) + '=' + EnvVar(Variable));
      end;
      '--git-dir': SetEnvironmentVariable('GIT_DIR', Value);
      '--work-tree': SetEnvironmentVariable('GIT_WORK_TREE', Value);
      '--namespace': SetEnvironmentVariable('GIT_NAMESPACE', Value);
      '--bare':
      begin
        if EnvVar('GIT_DIR') = '' then
          SetEnvironmentVariable('GIT_DIR', Context.Directory);
        AddConfigParameter('core.bare=true');
      end;
      '--literal-pathspecs': SetEnvironmentVariable('GIT_LITERAL_PATHSPECS', '1');
      '--no-literal-pathspecs': SetEnvironmentVariable('GIT_LITERAL_PATHSPECS', '0');
      '--glob-pathspecs': SetEnvironmentVariable('GIT_GLOB_PATHSPECS', '1');
      '--noglob-pathspecs': SetEnvironmentVariable('GIT_NOGLOB_PATHSPECS', '1');
      '--icase-pathspecs': SetEnvironmentVariable('GIT_ICASE_PATHSPECS', '1');
      '--no-optional-locks': SetEnvironmentVariable('GIT_OPTIONAL_LOCKS', '0');
      '--no-pager', '-P':
      begin
        NoPager := True;
        ForcePager := False;
      end;
      '--paginate', '-p':
      begin
        ForcePager := True;
        NoPager := False;
      end;
      '--attr-source': SetAttributeSource(Value);
      '--no-replace-objects': SetEnvironmentVariable('GIT_NO_REPLACE_OBJECTS', '1');
      '--no-lazy-fetch': SetEnvironmentVariable('GIT_NO_LAZY_FETCH', '1');
      '--no-advice': ;
      '--exec-path':
        if HasValue then
          SetEnvironmentVariable('GIT_EXEC_PATH', Value)
        else
        begin
          EmitLine(ParentOf(SlashPath(GetExecutablePath)));
          Exit(-1);
        end;
      '--list-cmds':
      begin
        for var Item in CommandNames do
          EmitLine(Item);
        Exit(-1);
      end;
      '--version', '-v', '--help', '-h': Exit;
    else
      Note('unknown option: ' + Arguments[Result]);
      raise EPit.CreateSilent(129);
    end;
    Inc(Result);
  end;
end;

function ShowHelp(const Context: TContext; const Arguments: TArray<string>): Integer;
begin
  Result := 0;
  var Names: TArray<string> := [];
  for var Text in Arguments do
    case Text of
      '-a', '--all', '-m', '--man', '-w', '--web', '-i', '--info': ;
    else
      Names := Names + [Text];
    end;
  if Length(Names) = 0 then
  begin
    Emit(UsageText);
    Exit;
  end;
  var Proc: TCommandProc;
  if not FindCommand(Names[0], Proc) then
  begin
    var Alias: string;
    if Names[0].Contains('.') or not SettingsOf(Context).TryGet('alias.' + Names[0], Alias) then
    begin
      Note('No manual entry for git-' + Names[0]);
      Exit(16);
    end;
    EmitLine('''' + Names[0] + ''' is aliased to ''' + Alias + '''');
    Exit;
  end;
  TArgs.Command := Names[0];
  TArgs.Summary := CommandSummary(Names[0]);
  Context.Arguments := ['-h'];
  try
    Proc(Context);
  except
    // The options were shown, or the command reads its arguments in another way
    on E: EPit do
      if E.Message <> '' then
        EmitLine('usage: git ' + Names[0] + ' [<args>]'#10#10'    ' + TArgs.Summary);
  end;
end;

// The settings, also outside of a repository
function SettingsOf(const Context: TContext): TConfig;
begin
  try
    Result := Context.Repo.Config;
  except
    on EPit do
    begin
      Result := TConfig.Create;
      Result.LoadAll('');
    end;
  end;
end;

// `--paginate` and `pager.NAME`, which also can be the name of an alias
procedure UsePagerSetting(const Context: TContext; const Name: string);
begin
  // Those that make a repository do not look at the one that is here
  if (Name = 'init') or (Name = 'clone') then
    Exit;
  var Config := SettingsOf(Context);
  var Text: string;
  var IsOn := True;
  if ForcePager then
    StartPager(Config, Name)
  else if not Name.Contains('.') and Config.TryGet('pager.' + Name, Text) then
  begin
    // It depends on what these commands show
    if (Name = 'branch') or (Name = 'tag') or (Name = 'config') then
      Exit;
    if ParseConfigBool(Text, IsOn) and not IsOn then
      NoPager := True
    else
      StartPager(Config, Name);
  end;
end;

// `!` starts a command line of the shell, which runs at the top of the work tree
function RunShellAlias(
  const Context: TContext;
  const Line: string;
  const Arguments: TArray<string>
): Integer;
begin
  var Folder := Context.Directory;
  try
    if Context.Repo.WorkTree <> '' then
    begin
      Folder := Context.Repo.WorkTree;
      SetEnvironmentVariable('GIT_PREFIX', Context.Repo.Prefix);
    end;
  except
    on E: EPit do
      Folder := Context.Directory;
  end;
  // They can be relative to another directory
  for var Name in ['GIT_DIR', 'GIT_WORK_TREE'] do
    if EnvVar(Name) <> '' then
      SetEnvironmentVariable(Name, AbsolutePath(Context.FullPath(EnvVar(Name))));
  Result := RunShown(ShellCommand(Line, Arguments).Dir(Folder));
end;

function RunNamed(
  const Context: TContext;
  const Arguments: TArray<string>;
  const Seen: TArray<string>
): Integer;
begin
  var Name := Arguments[0];
  var Rest := Copy(Arguments, 1, Length(Arguments));
  if Name = 'help' then
    Exit(ShowHelp(Context, Rest));
  if CanPage then
    UsePagerSetting(Context, Name);
  var Proc: TCommandProc;
  if FindCommand(Name, Proc) then
  begin
    if (Length(Rest) > 0) and (Rest[0] = '--help') then
      Exit(ShowHelp(Context, [Name]));
    TArgs.Command := Name;
    TArgs.Summary := CommandSummary(Name);
    Context.Arguments := Rest;
    Exit(Proc(Context));
  end;
  var Alias: string;
  var Key := 'alias.' + Name;
  if Name.Contains('.') or (Name = '') or not SettingsOf(Context).TryGet(Key, Alias) then
  begin
    Note('git: ''' + Name + ''' is not a git command. See ''git --help''.');
    Exit(1);
  end;
  if TArray.Contains<string>(Seen, Name) then
  begin
    var Text := 'alias loop detected: expansion of ''' + Seen[0] + ''' does not terminate:';
    for var Item in Seen do
    begin
      Text := Text + #10'  ' + Item;
      if Item = Name then
        Text := Text + ' <=='
      else if Item = Seen[High(Seen)] then
        Text := Text + ' ==>';
    end;
    raise EPit.Create(Text);
  end;
  if Alias.StartsWith('!') then
    Exit(RunShellAlias(Context, Alias.Substring(1), Rest));
  var Words := SplitCommandLine(Alias);
  if Length(Words) = 0 then
  begin
    Note('expansion of alias ''' + Name + ''' failed; '''' is not a git command');
    Exit(1);
  end;
  var ExitCode: Integer;
  var At := ReadGlobalOptions(Context, Words, ExitCode);
  if At < 0 then
    Exit(ExitCode);
  if At > 0 then
    Context.Reopen;
  if At >= Length(Words) then
    raise EPit.CreateFmt('bad alias.%s string: %s', [Name, Alias]);
  Result := RunNamed(Context, Copy(Words, At, Length(Words)) + Rest, Seen + [Name]);
end;

function RunCommand(const Arguments: TArray<string>): Integer;
begin
  var Context := TContext.Create;
  Context.Directory := CurrentDirectory;
  MainContext := Context;
  KnowSubmodules(Context);
  var ExitCode: Integer;
  var At := ReadGlobalOptions(Context, Arguments, ExitCode);
  if At < 0 then
    Exit(ExitCode);
  if At >= Length(Arguments) then
  begin
    Emit(UsageText);
    Exit(1);
  end;
  var Rest := Copy(Arguments, At, Length(Arguments));
  case Rest[0] of
    '--version', '-v': Rest[0] := 'version';
    '--help', '-h': Rest[0] := 'help';
  end;
  Result := RunNamed(Context, Rest, []);
end;

function RunSafely(const Arguments: TArray<string>): Integer;
begin
  RegisterAll;
  RepoOpened :=
      procedure(const Repo: TRepo)
      begin
        AttachMergeDrivers(Repo);
        AttachReferenceHook(Repo);
        AttachIndexHook(Repo);
      end;
  try
    try
      Result := RunCommand(Arguments);
    finally
      CloseConverters;
    end;
    FlushOutput;
  except
    on E: EPit do
    begin
      if E.Message <> '' then
        Note(E.Prefix + E.Message)
      else
        FlushOutput;
      Result := E.ExitCode;
    end;
    on E: EInOutError do
    begin
      Note('fatal: ' + E.Message);
      Result := 128;
    end;
    on E: Exception do
    begin
      // Damaged data that no check has found, or an error in pit
      Note('fatal: ' + E.ClassName + ': ' + E.Message);
      Result := 128;
    end;
  end;
end;

function RunPit(const Arguments: TArray<string>): Integer;
begin
  Result := RunSafely(Arguments);
  FinishPager;
end;

end.
