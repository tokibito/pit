unit Pit.App;

// Runs the command of a command line.

interface

const
  PitVersion = '0.1.0';

// Returns the exit code
function RunPit(const Arguments: TArray<string>): Integer;

implementation

uses
  Pit.Base,
  Pit.Basic,
  Pit.Branches,
  Pit.Bundles,
  Pit.Command,
  Pit.Credentials,
  Pit.Files,
  Pit.GraphWriter,
  Pit.Maintenance,
  Pit.Merging,
  Pit.MultiPackWriter,
  Pit.Output,
  Pit.Platform,
  Pit.Plumbing,
  Pit.Promisors,
  Pit.RefCommands,
  Pit.RemoteCommands,
  Pit.Remotes,
  Pit.Repacking,
  Pit.Serving,
  Pit.SparseCheckout,
  Pit.SubmoduleCommands,
  Pit.WorktreeCommands,
  Puy.OS,
  System.SysUtils;

procedure RegisterAll;
begin
  RegisterBasic;
  RegisterBranches;
  RegisterMerging;
  RegisterRemotes;
  RegisterRemoteCommands;
  RegisterPromisors;
  RegisterCredentials;
  RegisterServing;
  RegisterBundles;
  RegisterMaintenance;
  RegisterPlumbing;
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

function RunCommand(const Arguments: TArray<string>): Integer;
begin
  var Context := TContext.Create;
  Context.Directory := CurrentDirectory;
  KnowSubmodules(Context);
  var I := 0;
  while (I < Length(Arguments)) and Arguments[I].StartsWith('-') do
  begin
    case Arguments[I] of
      '-C':
      begin
        Inc(I);
        if I < Length(Arguments) then
        begin
          Context.Directory := AbsolutePath(Context.FullPath(Arguments[I]));
          if not IsDirectory(Context.Directory) then
            raise EPit.CreateFmt(
              'cannot change to ''%s'': No such file or directory',
              [Arguments[I]]
            );
        end;
      end;
      '-c':
      begin
        Inc(I);
        if I < Length(Arguments) then
          Context.Overrides := Context.Overrides + [Arguments[I]];
      end;
      '--no-pager': ;
      '--no-replace-objects': SetEnvironmentVariable('GIT_NO_REPLACE_OBJECTS', '1');
      '--version', '-v':
      begin
        EmitLine('pit version ' + PitVersion);
        Exit(0);
      end;
      '--help', '-h':
      begin
        Emit(UsageText);
        Exit(0);
      end;
    else
      raise EPit.CreateError('unknown option: ' + Arguments[I], 129);
    end;
    Inc(I);
  end;
  if I >= Length(Arguments) then
  begin
    Emit(UsageText);
    Exit(1);
  end;
  if Arguments[I] = 'help' then
  begin
    Emit(UsageText);
    Exit(0);
  end;
  var Proc: TCommandProc;
  if not FindCommand(Arguments[I], Proc) then
    raise EPit.CreateError(
      Format('pit: ''%s'' is not a pit command. See ''pit --help''.', [Arguments[I]])
    );
  Context.Arguments := Copy(Arguments, I + 1, Length(Arguments));
  Result := Proc(Context);
end;

function RunPit(const Arguments: TArray<string>): Integer;
begin
  RegisterAll;
  try
    Result := RunCommand(Arguments);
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

end.
