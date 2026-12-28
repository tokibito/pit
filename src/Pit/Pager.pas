unit Pit.Pager;

// Long output goes through a program such as `less` when the output is a terminal.

interface

uses
  Pit.Config;

// Whether the output is a terminal, without a pager yet
function CanPage: Boolean;
// Starts the pager for a command, unless `pager.COMMAND` is off. Does nothing when CanPage is false.
procedure StartPager(const Config: TConfig; const Command: string);
// Waits until the user leaves the pager
procedure FinishPager;

var
  // `--paginate` and `--no-pager`
  ForcePager: Boolean;
  NoPager: Boolean;

implementation

uses
  Pit.Base,
  Pit.Color,
  Pit.Output,
  Pit.Platform,
  Puy.Console,
  Puy.Process;

var
  Child: TChildProcess;

function CanPage: Boolean;
begin
  Result := not PagerRuns and not NoPager and TConsole.IsTerminal(TStandardStream.Output);
end;

procedure StartPager(const Config: TConfig; const Command: string);
begin
  if not CanPage then
    Exit;
  var IsWanted := True;
  var Text := '';
  var Setting := Config.Get('pager.' + Command.ToLower);
  if Setting <> '' then
    if not ParseConfigBool(Setting, IsWanted) then
    begin
      // The value is the program
      IsWanted := True;
      Text := Setting;
    end;
  if not IsWanted and not ForcePager then
    Exit;
  // This one goes before the program of the setting
  if HasEnvVar('GIT_PAGER') then
    Text := EnvVar('GIT_PAGER')
  else if (Text = '') and not Config.TryGet('core.pager', Text) then
  begin
    Text := EnvVar('PAGER');
    if (Text = '') and not HasEnvVar('PAGER') then
    begin
      if FindProgram('less') = '' then
        Exit;
      Text := 'less';
    end;
  end;
  if (Text = '') or (Text = 'cat') then
    Exit;
  var Pager := ShellCommand(Text, []);
  if not HasEnvVar('LESS') then
    Pager.Env('LESS', 'FRX');
  if not HasEnvVar('LV') then
    Pager.Env('LV', '-c');
  Pager.Env('GIT_PAGER_IN_USE', 'true');
  Pager.Stdin(TStdio.Pipe);
  try
    Child := Pager.Spawn;
  except
    // Without the program the output comes as it is
    on Exception do
      Exit;
  end;
  PagerRuns := True;
  RedirectOutput(Child.Stdin, TConsole.IsTerminal(TStandardStream.Error));
end;

procedure FinishPager;
begin
  if Child = nil then
    Exit;
  try
    FlushOutput;
    Child.Stdin.Close;
  except
    // The user has left the pager before the end
    on Exception do
    begin
    end;
  end;
  RedirectOutput(nil, False);
  Child.Wait;
  Child := nil;
end;

end.
