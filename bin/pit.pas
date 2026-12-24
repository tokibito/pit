program Main;

uses
  Pit.App,
  Puy.CommandLine;

begin
  ExitCode := RunPit(TCommandLine.Arguments);
end.
