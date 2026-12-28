unit Pit.App;

// Runs the command of a command line.

interface

const
  PitVersion = '0.1.0';

// Returns the exit code
function RunPit(const Arguments: TArray<string>): Integer;

implementation

uses
  Pit.Attributes,
  Pit.Base,
  Pit.Basic,
  Pit.Blame,
  Pit.Branches,
  Pit.Command,
  Pit.Config,
  Pit.Convert,
  Pit.DiffCommands,
  Pit.Files,
  Pit.Grep,
  Pit.Log,
  Pit.Maintenance,
  Pit.Merging,
  Pit.Output,
  Pit.Pager,
  Pit.Platform,
  Pit.Plumbing,
  Pit.Remotes,
  System.SysUtils;

procedure RegisterAll;
begin
  RegisterBasic;
  RegisterDiff;
  RegisterLog;
  RegisterBlame;
  RegisterGrep;
  RegisterBranches;
  RegisterMerging;
  RegisterRemotes;
  RegisterMaintenance;
  RegisterPlumbing;
  RegisterAttributes;
end;

function UsageText: string;
begin
  Result := 'usage: pit [-C <path>] [-c <name>=<value>] <command> [<args>]'#10#10 +
      'Git repositories in Puy. The commands take the arguments of git.'#10#10 + CommandList;
end;

// The configuration that says which pager to use: the one of the repository, if there is one
function PagerConfig(const Context: TContext): TConfig;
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

function RunCommand(const Arguments: TArray<string>): Integer;
begin
  var Context := TContext.Create;
  Context.Directory := CurrentDirectory;
  var I := 0;
  while (I < Length(Arguments)) and Arguments[I].StartsWith('-') do
  begin
    if Arguments[I].StartsWith('--attr-source=') then
    begin
      SetAttributeSource(Arguments[I].Substring(14));
      Inc(I);
      Continue;
    end;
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
      '--attr-source':
      begin
        Inc(I);
        if I < Length(Arguments) then
          SetAttributeSource(Arguments[I]);
      end;
      '--no-pager', '-P': NoPager := True;
      '--paginate', '-p': ForcePager := True;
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
  if ForcePager then
    StartPager(PagerConfig(Context), Arguments[I]);
  Result := Proc(Context);
end;

function RunSafely(const Arguments: TArray<string>): Integer;
begin
  RegisterAll;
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
