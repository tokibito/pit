program DiffCheck;

// Compares the hunks of Pit.Diff with those of `git diff` for random texts:
// puy run tests/diffcheck.pas -- COUNT SEED KIND [histogram]

uses
  Pit.Diff,
  Puy.CommandLine,
  Puy.Process,
  Puy.Random,
  System.Generics.Collections,
  System.IOUtils,
  System.SysUtils;

function MakeLine(const Random: TRandom; Kind: Integer): string;
begin
  case Kind of
    0: Result := Chr(Ord('a') + Random.Next(4));
    1: Result := Chr(Ord('a') + Random.Next(20));
    2:
      case Random.Next(9) of
        0: Result := '';
        1: Result := '{';
        2: Result := '}';
        3: Result := '  x;';
        4: Result := '  y;';
        5: Result := '    if (x) {';
        6: Result := '    }';
        7: Result := 'end';
      else
        Result := 'int f()';
      end;
  else
    Result := 'line ' + Random.Next(100000).ToString;
    if Random.Next(8) = 0 then
      Result := '';
  end;
end;

// Replaces Count items at the index. Delete and Insert are not used: FRICTION.md F-17
function Splice(
  const Items: TArray<string>;
  At, Count: Integer;
  const New: TArray<string>
): TArray<string>;
begin
  Result := Copy(Items, 0, At) + New + Copy(Items, At + Count, Length(Items));
end;

function Edit(const Random: TRandom; const Source: TArray<string>; Kind: Integer): TArray<string>;
begin
  Result := Copy(Source, 0, Length(Source));
  for var I := 1 to Random.Next(1, 5) do
  begin
    var At := Random.Next(Length(Result) + 1);
    case Random.Next(4) of
      0: Result := Splice(Result, At, 0, [MakeLine(Random, Kind)]);
      1: Result := Splice(Result, At, Random.Next(1, 4), []);
      2:
        if At < Length(Result) then
          Result[At] := MakeLine(Random, Kind);
    else
      Result := Copy(Result, 0, At) + Copy(Result, Random.Next(Length(Result) + 1), 3) +
          Copy(Result, At, Length(Result));
    end;
  end;
end;

function Join(const Lines: TArray<string>): string;
begin
  Result := '';
  for var Line in Lines do
    Result := Result + Line + #10;
end;

function RangeOf(Start, Count: Integer): string;
begin
  if Count > 0 then
    Inc(Start);
  Result := Start.ToString;
  if Count <> 1 then
    Result := Result + ',' + Count.ToString;
end;

begin
  var Args := TCommandLine.Arguments;
  var Random := TRandom.Create(StrToInt64(Args[1]));
  var Kind := StrToInt(Args[2]);
  var Algorithm := TDiffAlgorithm.Myers;
  var Name := 'myers';
  if Length(Args) > 3 then
  begin
    Algorithm := TDiffAlgorithm.Histogram;
    Name := 'histogram';
  end;
  var Folder := TPath.Combine(TPath.GetTempPath, 'pit-diff-' + Args[1] + '-' + Args[2] + Name);
  TDirectory.CreateDirectory(Folder);
  var Wrong := 0;
  var Longer := 0;
  for var I := 1 to StrToInt(Args[0]) do
  begin
    var A: TArray<string> := [];
    for var J := 1 to Random.Next(3, 30) do
      A := A + [MakeLine(Random, Kind)];
    var B := Edit(Random, A, Kind);
    TFile.WriteAllText(Folder + '/a', Join(A));
    TFile.WriteAllText(Folder + '/b', Join(B));
    var Output := TCommand.Create('git').Args(
      ['diff', '--no-index', '--diff-algorithm=' + Name, '-U0', 'a', 'b']
    ).Dir(Folder).Output(False).StdoutText;
    var Expected := '';
    var Size := 0;
    for var Line in Output.Split([#10]) do
      if Line.StartsWith('@@') then
        Expected := Expected + Line.Substring(0, Line.IndexOf('@@', 2) + 2) + #10
      else if (Line.StartsWith('+') or Line.StartsWith('-')) and not Line.StartsWith('+++ b') and
          not Line.StartsWith('--- a') then
        Inc(Size);
    var Diff := CompareTexts(
      TEncoding.UTF8.GetBytes(Join(A)),
      TEncoding.UTF8.GetBytes(Join(B)),
      Algorithm
    );
    var Actual := '';
    var MySize := 0;
    for var Hunk in Diff.Hunks do
    begin
      Actual := Actual + '@@ -' + RangeOf(Hunk.OldStart, Hunk.OldCount) + ' +' +
          RangeOf(Hunk.NewStart, Hunk.NewCount) + ' @@'#10;
      Inc(MySize, Hunk.OldCount + Hunk.NewCount);
    end;
    if MySize <> Size then
      Inc(Longer);
    if Actual <> Expected then
    begin
      Inc(Wrong);
      if Wrong <= 3 then
        WriteLn('size ', Size, ' and ', MySize, #10, Output, 'pit:'#10, Actual);
    end;
  end;
  WriteLn('kind ', Kind, ' ', Name, ': ', Wrong, ' of ', Args[0], ' differ, ', Longer, ' in size');
  TDirectory.Delete(Folder, True);
end.
