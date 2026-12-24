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

end.
