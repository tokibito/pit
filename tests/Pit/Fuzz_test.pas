unit Pit.Fuzz_test;

interface

implementation

uses
  Pit.Generator,
  Puy.Testing;

function OptionsOf(Seed: Int64): TFuzzOptions;
begin
  Result := Default(TFuzzOptions);
  Result.Seed := Seed;
  Result.Steps := 40;
end;

// Seeds that have failed once
[TestCase(1)]
[TestCase(3)]
[TestCase(8)]
[TestCase(13)]
[TestCase(15)]
[TestCase(18)]
[TestCase(21)]
[TestCase(31)]
[TestCase(41)]
[TestCase(47)]
procedure AgreesOnChanges(Seed: Integer);
begin
  RunFuzz(OptionsOf(Seed));
end;

[TestCase(5)]
[TestCase(7)]
[TestCase(8)]
[TestCase(18)]
[TestCase(22)]
[TestCase(23)]
[TestCase(103)]
[TestCase(119)]
[TestCase(123)]
[TestCase(201)]
procedure AgreesOnMerges(Seed: Integer);
begin
  var Options := OptionsOf(Seed);
  Options.Merges := True;
  RunFuzz(Options);
end;

[TestCase(301)]
[TestCase(305)]
[TestCase(312)]
procedure AgreesWithPacks(Seed: Integer);
begin
  var Options := OptionsOf(Seed);
  Options.Merges := True;
  Options.Packs := True;
  RunFuzz(Options);
end;

[TestCase(212)]
[TestCase(1005)]
[TestCase(1009)]
[TestCase(1010)]
[TestCase(1018)]
[TestCase(1109)]
[TestCase(1120)]
[TestCase(1139)]
[TestCase(1210)]
[TestCase(1226)]
[TestCase(1249)]
[TestCase(2120)]
[TestCase(2132)]
procedure AgreesOnRarerForms(Seed: Integer);
begin
  var Options := OptionsOf(Seed);
  Options.Merges := True;
  Options.Packs := True;
  Options.More := True;
  RunFuzz(Options);
end;

[TestCase(3001)]
[TestCase(3006)]
[TestCase(3008)]
[TestCase(3016)]
[TestCase(3018)]
[TestCase(3023)]
[TestCase(3110)]
[TestCase(3129)]
[TestCase(3133)]
[TestCase(3207)]
[TestCase(3210)]
[TestCase(3418)]
[TestCase(3426)]
[TestCase(3439)]
[TestCase(3442)]
[TestCase(3448)]
[TestCase(3452)]
[TestCase(3502)]
[TestCase(3539)]
[TestCase(3734)]
[TestCase(4011)]
[TestCase(4023)]
[TestCase(4042)]
[TestCase(4053)]
[TestCase(4155)]
[TestCase(4210)]
[TestCase(6129)]
[TestCase(6216)]
[TestCase(6315)]
[TestCase(7024)]
[TestCase(8043)]
[TestCase(8110)]
[TestCase(9030)]
[TestCase(9043)]
[TestCase(10246)]
[TestCase(10322)]
procedure AgreesOnFurtherOptions(Seed: Integer);
begin
  var Options := OptionsOf(Seed);
  Options.Merges := True;
  Options.Packs := True;
  Options.More := True;
  Options.Wider := True;
  RunFuzz(Options);
end;

// Stashes, lists for a rebase, mails, sparse checkouts and the like, with files in the way
[TestCase(103)]
[TestCase(125)]
[TestCase(126)]
[TestCase(139)]
procedure AgreesOnNewerCommands(Seed: Integer);
begin
  var Options := OptionsOf(Seed);
  Options.Merges := True;
  Options.Newer := True;
  RunFuzz(Options);
end;

end.
