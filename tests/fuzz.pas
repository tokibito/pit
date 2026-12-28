program Fuzz;

// Runs random operations with git and pit: puy run tests/fuzz.pas -- [options] FIRST [LAST]

uses
  Pit.Generator,
  Pit.Harness,
  Puy.CommandLine,
  System.SysUtils;

type
  [Help('Compare git and pit after random operations.')]
  TFuzzArguments = record
    [Help('Operations for each seed (default: 40).')]
    Steps: Nullable<Integer>;
    [Help('Also merge, cherry-pick and rebase.')]
    Merges: Boolean;
    [Help('Also pack, fetch and push.')]
    Packs: Boolean;
    [Help('Also use rarer forms of the commands.')]
    More: Boolean;
    [Help('Also use further options and commands that only print.')]
    Wider: Boolean;
    [Help('Use texts with many equal lines.')]
    Ambiguous: Boolean;
    [Help('Also stash, rebase by a list, apply patches and so on, with files in the way.')]
    Newer: Boolean;
    [Positional, Required]
    First: Int64;
    [Positional]
    Last: Nullable<Int64>;
  end;

begin
  var Arguments := TCommandLine.Parse<TFuzzArguments>;
  var Last := Arguments.First;
  if Arguments.Last.HasValue then
    Last := Arguments.Last.Value;
  var Failed := 0;
  for var Seed := Arguments.First to Last do
  begin
    var Options := Default(TFuzzOptions);
    Options.Seed := Seed;
    Options.Steps := 40;
    if Arguments.Steps.HasValue then
      Options.Steps := Arguments.Steps.Value;
    Options.Merges := Arguments.Merges;
    Options.Packs := Arguments.Packs;
    Options.More := Arguments.More;
    Options.Wider := Arguments.Wider;
    Options.Ambiguous := Arguments.Ambiguous;
    Options.Newer := Arguments.Newer;
    try
      RunFuzz(Options);
    except
      on E: EMismatch do
      begin
        Inc(Failed);
        WriteLn(E.Message);
        WriteLn('=====');
      end;
    end;
  end;
  WriteLn('seeds ', Arguments.First, ' to ', Last, ': ', Failed, ' failed');
  if Failed > 0 then
    ExitCode := 1;
end.
