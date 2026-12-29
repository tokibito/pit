unit Pit.Diff;

// The differences of two texts by line: the algorithm of Eugene W. Myers in linear space
// ("An O(ND) Difference Algorithm and Its Variations", 1986), and the unified format.

interface

uses
  Pit.Base,
  System.SysUtils;

type
  // The lines of a text. A last line without a line break differs from the same line with one.
  TTextLines = class(TRefObject)
  private
    FItems: TArray<string>;
    FUtf8: Boolean;
    FNoNewLine: Boolean;
  public
    constructor Create(const Data: TBytes; Utf8: Boolean);
    function Count: Integer;
    // A line with its line break
    function LineText(Index: Integer): string;
    function LineBytes(Index: Integer): TBytes;
    // Becomes a copy of some lines
    procedure Take(const Source: TTextLines; First, ACount: Integer);
    property Items: TArray<string> read FItems;
    property Utf8: Boolean read FUtf8;
    // The last line has no line break
    property NoNewLine: Boolean read FNoNewLine;
  end;

  // Count lines from Start (0-based) of the old text become others of the new one
  THunk = record
    OldStart, OldCount: Integer;
    NewStart, NewCount: Integer;
  end;

  TDiffAlgorithm = (Myers, Histogram, Patience, Minimal);

  // How lines are compared (git-diff, `-w` and so on)
  TDiffSettings = record
    Algorithm: TDiffAlgorithm;
    // Where a run of changed lines can be at several places, the last one is taken
    IgnoreIndent: Boolean;
    IgnoreAllSpace, IgnoreSpaceChange, IgnoreSpaceAtEnd, IgnoreCarriageReturn: Boolean;
    // Changes that only have such lines do not count
    IgnoreBlankLines: Boolean;
    IgnoreLines: TFunc<string, Boolean>;
    function IgnoresSpace: Boolean;
    function IgnoresAny: Boolean;
    function KeyOf(const Line: string): string;
  end;

  // Whether a line is the heading of what follows it, and what is shown of it
  THeadingFinder = reference to function(const Line: string; out Text: string): Boolean;

  TTextDiff = class(TRefObject)
  public
    // nil for the usual rule
    FindHeading: THeadingFinder;
    OldLines, NewLines: TTextLines;
    Hunks: TArray<THunk>;
    // The hunks that are only shown together with others; empty when there are none
    Minor: TArray<Boolean>;
    // Everything old goes, and everything new comes
    procedure ReplaceAll;
    function Added: Integer;
    function Deleted: Integer;
  end;

  // Hunks that are written as one, with the lines around them
  THunkGroup = record
    First, Last: Integer;
    OldStart, OldEnd, NewStart, NewEnd: Integer;
  end;

function IsBinary(const Data: TBytes): Boolean;

function CompareTexts(
  const OldData, NewData: TBytes;
  Algorithm: TDiffAlgorithm = TDiffAlgorithm.Myers
): TTextDiff; overload;
function CompareTexts(
  const OldData, NewData: TBytes;
  const Settings: TDiffSettings
): TTextDiff; overload;
function CompareTexts(
  const OldLines, NewLines: TTextLines;
  const Settings: TDiffSettings
): TTextDiff; overload;

// Joins hunks whose context touches, or has at most Between lines between. WholeFunctions shows
// all of the functions with changes.
function GroupHunks(
  const Diff: TTextDiff;
  Context: Integer;
  Between: Integer = 0;
  WholeFunctions: Boolean = False
): TArray<THunkGroup>;
// Whether the line is one that HeadingBefore looks for
function IsHeading(const Lines: TTextLines; At: Integer; const Finder: THeadingFinder): Boolean;
// `@@ -1,3 +1,4 @@`
function GroupHeader(const Group: THunkGroup): string;

// The changed parts of two texts given as numbers, where equal lines have equal numbers. Keys are
// the lines of the new and the old text for the choice between equally good places, or nil.
function CompareNumbers(
  const Old, New: TArray<Integer>;
  const OldKeys, NewKeys: TArray<string>;
  Algorithm: TDiffAlgorithm = TDiffAlgorithm.Myers
): TArray<THunk>;

// Gives the lines of several texts numbers that are equal for equal lines
function NumberLines(
  const Texts: array of TTextLines;
  // What counts of a line. nil for all of it
  const KeyOf: TFunc<string, string> = nil
): TArray<TArray<Integer>>;

// The heading after the second @@: the last line before the hunk that looks like the start of a
// function, that is with a letter, `_` or `$` in the first column
function HeadingBefore(
  const Lines: TTextLines;
  At: Integer;
  const Finder: THeadingFinder = nil
): string;

// Writes the hunks in the unified format
procedure WriteUnified(const Target: TByteBuilder; const Diff: TTextDiff; Context: Integer);

implementation

uses
  System.Generics.Collections,
  System.Math;

const
  // Ends the last line when it has no line break: no line of a text has it
  NoNewLineMark = #10'!';

function IsBinary(const Data: TBytes): Boolean;
begin
  for var I := 0 to Min(High(Data), 7999) do
    if Data[I] = 0 then
      Exit(True);
  Result := False;
end;

{ TTextLines }

constructor TTextLines.Create(const Data: TBytes; Utf8: Boolean);
begin
  inherited Create;
  FUtf8 := Utf8;
  if Length(Data) = 0 then
    Exit;
  FItems := ToLossless(Data, Utf8).Split([NewLine]);
  FNoNewLine := Data[High(Data)] <> 10;
  if FNoNewLine then
    FItems[High(FItems)] := FItems[High(FItems)] + NoNewLineMark
  else
    SetLength(FItems, Length(FItems) - 1);
end;

function TTextLines.Count: Integer;
begin
  Result := Length(FItems);
end;

function TTextLines.LineText(Index: Integer): string;
begin
  Result := FItems[Index];
  if FNoNewLine and (Index = High(FItems)) then
    Result := Copy(Result, 1, Length(Result) - Length(NoNewLineMark))
  else
    Result := Result + NewLine;
end;

function TTextLines.LineBytes(Index: Integer): TBytes;
begin
  Result := FromLossless(LineText(Index), FUtf8);
end;

procedure TTextLines.Take(const Source: TTextLines; First, ACount: Integer);
begin
  FItems := Copy(Source.FItems, First, ACount);
  FUtf8 := Source.FUtf8;
  FNoNewLine := Source.FNoNewLine and (First + ACount = Source.Count);
end;

{ TTextDiff }

procedure TTextDiff.ReplaceAll;
begin
  var Hunk := Default(THunk);
  Hunk.OldCount := OldLines.Count;
  Hunk.NewCount := NewLines.Count;
  Hunks := [Hunk];
  Minor := [];
end;

function TTextDiff.Added: Integer;
begin
  Result := 0;
  for var Hunk in Hunks do
    Inc(Result, Hunk.NewCount);
end;

function TTextDiff.Deleted: Integer;
begin
  Result := 0;
  for var Hunk in Hunks do
    Inc(Result, Hunk.OldCount);
end;

function NumberLines(
  const Texts: array of TTextLines;
  const KeyOf: TFunc<string, string>
): TArray<TArray<Integer>>;
begin
  SetLength(Result, Length(Texts));
  var Numbers := TDictionary<string, Integer>.Create;
  try
    for var T := 0 to High(Texts) do
    begin
      var Items := Texts[T].Items;
      var Line: TArray<Integer>;
      SetLength(Line, Length(Items));
      for var I := 0 to High(Items) do
      begin
        var Number: Integer;
        var Key := Items[I];
        if Assigned(KeyOf) then
          Key := KeyOf(Key);
        if not Numbers.TryGetValue(Key, Number) then
        begin
          Number := Numbers.Count;
          Numbers.Add(Key, Number);
        end;
        Line[I] := Number;
      end;
      Result[T] := Line;
    end;
  finally
    Numbers.Free;
  end;
end;

type
  // One comparison. Marks the lines that are not common.
  TComparison = class(TRefObject)
  private
    FOld, FNew: TArray<Integer>;
    FOldKeys, FNewKeys: TArray<string>;
    FOldChanged, FNewChanged: TArray<Boolean>;
    // The furthest points of the paths from the start and from the end by diagonal
    FForward, FBackward: TArray<Integer>;
    procedure MarkAll(OldLow, OldHigh, NewLow, NewHigh: Integer);
    // The lines that also are in the other text, without the common start and end
    procedure RunMyers;
    procedure Myers(
      const A, B, OldAt, NewAt: TArray<Integer>;
      ALow, AHigh, BLow, BHigh: Integer
    );
    procedure FindSplit(
      const A, B: TArray<Integer>;
      ALow, AHigh, BLow, BHigh: Integer;
      out ASplit, BSplit: Integer
    );
    procedure Histogram(OldLow, OldHigh, NewLow, NewHigh: Integer);
    procedure Patience(OldLow, OldHigh, NewLow, NewHigh: Integer);
    // Marks what the other algorithm finds in a part
    procedure CompareRest(OldLow, OldHigh, NewLow, NewHigh: Integer);
    procedure Slide(
      const Lines: TArray<Integer>;
      const Keys: TArray<string>;
      var Changed: TArray<Boolean>;
      const OtherChanged: TArray<Boolean>
    );
    function Hunks: TArray<THunk>;
  end;

procedure TComparison.MarkAll(OldLow, OldHigh, NewLow, NewHigh: Integer);
begin
  for var I := OldLow to OldHigh - 1 do
    FOldChanged[I] := True;
  for var I := NewLow to NewHigh - 1 do
    FNewChanged[I] := True;
end;

procedure TComparison.RunMyers;
begin
  var OldLow := 0;
  var OldHigh := Length(FOld);
  var NewLow := 0;
  var NewHigh := Length(FNew);
  while (OldLow < OldHigh) and (NewLow < NewHigh) and (FOld[OldLow] = FNew[NewLow]) do
  begin
    Inc(OldLow);
    Inc(NewLow);
  end;
  while (OldLow < OldHigh) and (NewLow < NewHigh) and (FOld[OldHigh - 1] = FNew[NewHigh - 1]) do
  begin
    Dec(OldHigh);
    Dec(NewHigh);
  end;
  if (OldLow = OldHigh) or (NewLow = NewHigh) then
  begin
    MarkAll(OldLow, OldHigh, NewLow, NewHigh);
    Exit;
  end;
  // A line that is only in one text is changed in every result
  var Highest := 0;
  for var I := OldLow to OldHigh - 1 do
    Highest := Max(Highest, FOld[I]);
  for var I := NewLow to NewHigh - 1 do
    Highest := Max(Highest, FNew[I]);
  var InOld: TArray<Boolean>;
  SetLength(InOld, Highest + 1);
  var InNew: TArray<Boolean>;
  SetLength(InNew, Highest + 1);
  for var I := OldLow to OldHigh - 1 do
    InOld[FOld[I]] := True;
  for var I := NewLow to NewHigh - 1 do
    InNew[FNew[I]] := True;
  var A := TVec<Integer>.Create;
  var OldAt := TVec<Integer>.Create;
  for var I := OldLow to OldHigh - 1 do
    if InNew[FOld[I]] then
    begin
      A.Add(FOld[I]);
      OldAt.Add(I);
    end
    else
      FOldChanged[I] := True;
  var B := TVec<Integer>.Create;
  var NewAt := TVec<Integer>.Create;
  for var I := NewLow to NewHigh - 1 do
    if InOld[FNew[I]] then
    begin
      B.Add(FNew[I]);
      NewAt.Add(I);
    end
    else
      FNewChanged[I] := True;
  SetLength(FForward, A.Count + B.Count + 3);
  SetLength(FBackward, A.Count + B.Count + 3);
  Myers(A.ToArray, B.ToArray, OldAt.ToArray, NewAt.ToArray, 0, A.Count, 0, B.Count);
end;

procedure TComparison.Myers(
  const A, B, OldAt, NewAt: TArray<Integer>;
  ALow, AHigh, BLow, BHigh: Integer
);
begin
  while True do
  begin
    while (ALow < AHigh) and (BLow < BHigh) and (A[ALow] = B[BLow]) do
    begin
      Inc(ALow);
      Inc(BLow);
    end;
    while (ALow < AHigh) and (BLow < BHigh) and (A[AHigh - 1] = B[BHigh - 1]) do
    begin
      Dec(AHigh);
      Dec(BHigh);
    end;
    if (ALow = AHigh) or (BLow = BHigh) then
    begin
      for var I := ALow to AHigh - 1 do
        FOldChanged[OldAt[I]] := True;
      for var I := BLow to BHigh - 1 do
        FNewChanged[NewAt[I]] := True;
      Exit;
    end;
    var ASplit: Integer;
    var BSplit: Integer;
    FindSplit(A, B, ALow, AHigh, BLow, BHigh, ASplit, BSplit);
    Myers(A, B, OldAt, NewAt, ALow, ASplit, BLow, BSplit);
    ALow := ASplit;
    BLow := BSplit;
  end;
end;

// A point on a shortest path, by growing paths from both ends until they meet
procedure TComparison.FindSplit(
  const A, B: TArray<Integer>;
  ALow, AHigh, BLow, BHigh: Integer;
  out ASplit, BSplit: Integer
);
begin
  ASplit := ALow;
  BSplit := BLow;
  // Diagonal K is X - Y. The index of K in the arrays is K - Base
  var Base := ALow - BHigh - 1;
  var Lowest := ALow - BHigh;
  var Highest := AHigh - BLow;
  var Start := ALow - BLow;
  var Stop := AHigh - BHigh;
  var IsOdd := Odd(Start - Stop);
  var FMin := Start;
  var FMax := Start;
  var BMin := Stop;
  var BMax := Stop;
  FForward[Start - Base] := ALow;
  FBackward[Stop - Base] := AHigh;
  while True do
  begin
    // One more step from the start. Diagonals out of the rectangle are left out
    if FMin > Lowest then
    begin
      Dec(FMin);
      FForward[FMin - 1 - Base] := -1;
    end
    else
      Inc(FMin);
    if FMax < Highest then
    begin
      Inc(FMax);
      FForward[FMax + 1 - Base] := -1;
    end
    else
      Dec(FMax);
    var K := FMax;
    while K >= FMin do
    begin
      var X := FForward[K + 1 - Base];
      if FForward[K - 1 - Base] >= X then
        X := FForward[K - 1 - Base] + 1;
      var Y := X - K;
      while (X < AHigh) and (Y < BHigh) and (A[X] = B[Y]) do
      begin
        Inc(X);
        Inc(Y);
      end;
      FForward[K - Base] := X;
      if IsOdd and (K >= BMin) and (K <= BMax) and (FBackward[K - Base] <= X) then
      begin
        ASplit := X;
        BSplit := X - K;
        Exit;
      end;
      Dec(K, 2);
    end;
    // And one from the end
    if BMin > Lowest then
    begin
      Dec(BMin);
      FBackward[BMin - 1 - Base] := MaxInt;
    end
    else
      Inc(BMin);
    if BMax < Highest then
    begin
      Inc(BMax);
      FBackward[BMax + 1 - Base] := MaxInt;
    end
    else
      Dec(BMax);
    K := BMax;
    while K >= BMin do
    begin
      var X := FBackward[K - 1 - Base];
      if FBackward[K + 1 - Base] <= X then
        X := FBackward[K + 1 - Base] - 1;
      var Y := X - K;
      while (X > ALow) and (Y > BLow) and (A[X - 1] = B[Y - 1]) do
      begin
        Dec(X);
        Dec(Y);
      end;
      FBackward[K - Base] := X;
      if not IsOdd and (K >= FMin) and (K <= FMax) and (X <= FForward[K - Base]) then
      begin
        ASplit := X;
        BSplit := X - K;
        Exit;
      end;
      Dec(K, 2);
    end;
  end;
end;

// Splits at the longest common run around the line that is the rarest in the old text, and goes
// on with both sides: an extension of patience diff to lines that are not unique
procedure TComparison.Histogram(OldLow, OldHigh, NewLow, NewHigh: Integer);
const
  // Lines that are more frequent do not start a run
  MaxOccurrences = 64;
begin
  while True do
  begin
    if (OldLow = OldHigh) or (NewLow = NewHigh) then
    begin
      MarkAll(OldLow, OldHigh, NewLow, NewHigh);
      Exit;
    end;
    var Places := TDictionary<Integer, TVec<Integer>>.Create;
    var BestOld := 0;
    var BestNew := 0;
    var BestSize := 0;
    var BestRarity := MaxOccurrences + 1;
    var HasCommon := False;
    try
      for var I := OldLow to OldHigh - 1 do
      begin
        var List: TVec<Integer>;
        if not Places.TryGetValue(FOld[I], List) then
        begin
          List := TVec<Integer>.Create;
          Places.Add(FOld[I], List);
        end;
        List.Add(I);
      end;
      var J := NewLow;
      while J < NewHigh do
      begin
        var Next := J + 1;
        var List: TVec<Integer>;
        if Places.TryGetValue(FNew[J], List) then
        begin
          HasCommon := True;
          if List.Count <= BestRarity then
          begin
            var Covered := -1;
            for var I in List.ToArray do
            begin
              if I < Covered then
                Continue;
              var OldStart := I;
              var NewStart := J;
              var Rarity := List.Count;
              while (OldStart > OldLow) and (NewStart > NewLow) and
                  (FOld[OldStart - 1] = FNew[NewStart - 1]) do
              begin
                Dec(OldStart);
                Dec(NewStart);
                if Rarity > 1 then
                  Rarity := Min(Rarity, Places[FOld[OldStart]].Count);
              end;
              var OldEnd := I + 1;
              var NewEnd := J + 1;
              while (OldEnd < OldHigh) and (NewEnd < NewHigh) and (FOld[OldEnd] = FNew[NewEnd]) do
              begin
                if Rarity > 1 then
                  Rarity := Min(Rarity, Places[FOld[OldEnd]].Count);
                Inc(OldEnd);
                Inc(NewEnd);
              end;
              Next := Max(Next, NewEnd);
              if (OldEnd - OldStart > BestSize) or (Rarity < BestRarity) then
              begin
                BestOld := OldStart;
                BestNew := NewStart;
                BestSize := OldEnd - OldStart;
                BestRarity := Rarity;
              end;
              Covered := OldEnd;
            end;
          end;
        end;
        J := Next;
      end;
    finally
      Places.Free;
    end;
    if BestSize = 0 then
    begin
      if not HasCommon then
        MarkAll(OldLow, OldHigh, NewLow, NewHigh)
      else
      begin
        // Only very frequent lines are common
        CompareRest(OldLow, OldHigh, NewLow, NewHigh);
      end;
      Exit;
    end;
    Histogram(OldLow, BestOld, NewLow, BestNew);
    OldLow := BestOld + BestSize;
    NewLow := BestNew + BestSize;
  end;
end;

procedure TComparison.CompareRest(OldLow, OldHigh, NewLow, NewHigh: Integer);
begin
  var OldPart := Copy(FOld, OldLow, OldHigh - OldLow);
  var NewPart := Copy(FNew, NewLow, NewHigh - NewLow);
  for var Hunk in CompareNumbers(OldPart, NewPart, nil, nil) do
    MarkAll(
      OldLow + Hunk.OldStart,
      OldLow + Hunk.OldStart + Hunk.OldCount,
      NewLow + Hunk.NewStart,
      NewLow + Hunk.NewStart + Hunk.NewCount
    );
end;

// Finds the lines that are there once on both sides, keeps the longest sequence of them that has
// the same order, and goes on between them
procedure TComparison.Patience(OldLow, OldHigh, NewLow, NewHigh: Integer);
begin
  while (OldLow < OldHigh) and (NewLow < NewHigh) and (FOld[OldLow] = FNew[NewLow]) do
  begin
    Inc(OldLow);
    Inc(NewLow);
  end;
  while (OldLow < OldHigh) and (NewLow < NewHigh) and (FOld[OldHigh - 1] = FNew[NewHigh - 1]) do
  begin
    Dec(OldHigh);
    Dec(NewHigh);
  end;
  if (OldLow = OldHigh) or (NewLow = NewHigh) then
  begin
    MarkAll(OldLow, OldHigh, NewLow, NewHigh);
    Exit;
  end;
  // The place of each line on both sides, or -1 when it is there more than once
  var InOld := TDictionary<Integer, Integer>.Create;
  var InNew := TDictionary<Integer, Integer>.Create;
  var Olds := TVec<Integer>.Create;
  var News := TVec<Integer>.Create;
  try
    for var I := OldLow to OldHigh - 1 do
      if InOld.ContainsKey(FOld[I]) then
        InOld[FOld[I]] := -1
      else
        InOld.Add(FOld[I], I);
    for var I := NewLow to NewHigh - 1 do
      if InNew.ContainsKey(FNew[I]) then
        InNew[FNew[I]] := -1
      else
        InNew.Add(FNew[I], I);
    for var I := OldLow to OldHigh - 1 do
    begin
      var Other: Integer;
      if (InOld[FOld[I]] >= 0) and InNew.TryGetValue(FOld[I], Other) and (Other >= 0) then
      begin
        Olds.Add(I);
        News.Add(Other);
      end;
    end;
  finally
    InOld.Free;
    InNew.Free;
  end;
  if Olds.Count = 0 then
  begin
    CompareRest(OldLow, OldHigh, NewLow, NewHigh);
    Exit;
  end;
  // The longest rising sequence of the places in the new text, by piles
  var Tops: TArray<Integer> := [];
  var Before: TArray<Integer>;
  SetLength(Before, Olds.Count);
  for var I := 0 to Olds.Count - 1 do
  begin
    var Low := 0;
    var High_ := Length(Tops);
    while Low < High_ do
    begin
      var Middle := (Low + High_) div 2;
      if News[Tops[Middle]] < News[I] then
        Low := Middle + 1
      else
        High_ := Middle;
    end;
    Before[I] := -1;
    if Low > 0 then
      Before[I] := Tops[Low - 1];
    if Low = Length(Tops) then
      Tops := Tops + [I]
    else
      Tops[Low] := I;
  end;
  var Chain: TArray<Integer> := [];
  var At := Tops[High(Tops)];
  while At >= 0 do
  begin
    Chain := [At] + Chain;
    At := Before[At];
  end;
  for var Item in Chain do
  begin
    Patience(OldLow, Olds[Item], NewLow, News[Item]);
    OldLow := Olds[Item] + 1;
    NewLow := News[Item] + 1;
  end;
  Patience(OldLow, OldHigh, NewLow, NewHigh);
end;

// The columns of white space before the text of a line, or -1 for a blank line
function IndentOf(const Line: string): Integer;
begin
  Result := 0;
  for var C in Line do
    if C = ' ' then
      Inc(Result)
    else if C = #9 then
      Inc(Result, 8 - Result mod 8)
    else if (C = #10) or (C = #13) then
      Exit(-1)
    else
      Exit;
  Result := -1;
end;

// How badly the text is cut before the line At: lower is better. A cut is good next to blank lines,
// and before a line with little indentation.
function CutCost(const Keys: TArray<string>; At: Integer): Integer;
begin
  var Before := At - 1;
  var BlanksBefore := 0;
  while (Before >= 0) and (IndentOf(Keys[Before]) < 0) do
  begin
    Inc(BlanksBefore);
    Dec(Before);
  end;
  var After := At;
  while (After < Length(Keys)) and (IndentOf(Keys[After]) < 0) do
    Inc(After);
  var BlanksAfter := After - At;
  var Indent := 0;
  if After < Length(Keys) then
    Indent := IndentOf(Keys[After]);
  // The weights fit what git shows for random texts (tests/diffcheck.pas)
  Result := Indent * 10 - (BlanksBefore + BlanksAfter) * 8;
  if Before >= 0 then
    if Indent > IndentOf(Keys[Before]) then
      Inc(Result, 5);
end;

// A run of changed lines can often move up or down over equal lines. Joins runs that meet, puts
// a run next to one of the other text when it can, and else where the text is cut best.
procedure TComparison.Slide(
  const Lines: TArray<Integer>;
  const Keys: TArray<string>;
  var Changed: TArray<Boolean>;
  const OtherChanged: TArray<Boolean>
);
begin
  var Count := Length(Lines);
  // The line of the other text after the last common line before the run. A run of the other
  // text at the same place starts there.
  var Other := 0;
  var Start := 0;
  while True do
  begin
    // The unchanged lines before the next run
    while (Start < Count) and not Changed[Start] do
    begin
      while OtherChanged[Other] do
        Inc(Other);
      Inc(Start);
      Inc(Other);
    end;
    if Start >= Count then
      Exit;
    var Stop := Start;
    while (Stop < Count) and Changed[Stop] do
      Inc(Stop);
    var Size := 0;
    // The end of the lowest position that touches a run of the other text, or -1
    var Matching := -1;
    var Highest := 0;
    repeat
      Size := Stop - Start;
      // Up as far as possible
      while (Start > 0) and (Lines[Start - 1] = Lines[Stop - 1]) do
      begin
        Dec(Start);
        Dec(Stop);
        Changed[Start] := True;
        Changed[Stop] := False;
        while (Start > 0) and Changed[Start - 1] do
          Dec(Start);
        // To before the common line that was passed
        Dec(Other);
        while (Other > 0) and OtherChanged[Other - 1] do
          Dec(Other);
      end;
      // Other is at the start of the run of the other text at this place, if there is one
      Highest := Stop;
      Matching := -1;
      if OtherChanged[Other] then
        Matching := Stop;
      // Down as far as possible
      while (Stop < Count) and (Lines[Start] = Lines[Stop]) do
      begin
        Changed[Start] := False;
        Changed[Stop] := True;
        Inc(Start);
        Inc(Stop);
        while (Stop < Count) and Changed[Stop] do
          Inc(Stop);
        while OtherChanged[Other] do
          Inc(Other);
        Inc(Other);
        if OtherChanged[Other] then
          Matching := Stop;
      end;
      // A run that grew may move further
    until Size = Stop - Start;

    var Target := Stop;
    if Highest < Stop then
      if Matching >= 0 then
        Target := Matching
      else if Length(Keys) > 0 then
      begin
        var BestCost := MaxInt;
        for var Shift := Highest to Stop do
        begin
          var Cost := CutCost(Keys, Shift) + CutCost(Keys, Shift - Size);
          if Cost <= BestCost then
          begin
            BestCost := Cost;
            Target := Shift;
          end;
        end;
      end;
    while Stop > Target do
    begin
      Dec(Start);
      Dec(Stop);
      Changed[Start] := True;
      Changed[Stop] := False;
      Dec(Other);
      while (Other > 0) and OtherChanged[Other - 1] do
        Dec(Other);
    end;
    Start := Stop;
  end;
end;

function TComparison.Hunks: TArray<THunk>;
begin
  var Found := TVec<THunk>.Create;
  var I := 0;
  var J := 0;
  while (I < Length(FOld)) or (J < Length(FNew)) do
  begin
    var Hunk := Default(THunk);
    Hunk.OldStart := I;
    Hunk.NewStart := J;
    while (I < Length(FOld)) and FOldChanged[I] do
      Inc(I);
    while (J < Length(FNew)) and FNewChanged[J] do
      Inc(J);
    Hunk.OldCount := I - Hunk.OldStart;
    Hunk.NewCount := J - Hunk.NewStart;
    if (Hunk.OldCount > 0) or (Hunk.NewCount > 0) then
      Found.Add(Hunk);
    if (I < Length(FOld)) and (J < Length(FNew)) then
    begin
      Inc(I);
      Inc(J);
    end;
  end;
  Result := Found.ToArray;
end;

function CompareNumbers(
  const Old, New: TArray<Integer>;
  const OldKeys, NewKeys: TArray<string>;
  Algorithm: TDiffAlgorithm
): TArray<THunk>;
begin
  var Comparison := TComparison.Create;
  Comparison.FOld := Old;
  Comparison.FNew := New;
  Comparison.FOldKeys := OldKeys;
  Comparison.FNewKeys := NewKeys;
  // One more at the end, which is never changed
  SetLength(Comparison.FOldChanged, Length(Old) + 1);
  SetLength(Comparison.FNewChanged, Length(New) + 1);
  case Algorithm of
    TDiffAlgorithm.Histogram: Comparison.Histogram(0, Length(Old), 0, Length(New));
    TDiffAlgorithm.Patience: Comparison.Patience(0, Length(Old), 0, Length(New));
  else
    Comparison.RunMyers;
  end;
  Comparison.Slide(Old, OldKeys, Comparison.FOldChanged, Comparison.FNewChanged);
  Comparison.Slide(New, NewKeys, Comparison.FNewChanged, Comparison.FOldChanged);
  Result := Comparison.Hunks;
end;

function TDiffSettings.IgnoresSpace: Boolean;
begin
  Result := IgnoreAllSpace or IgnoreSpaceChange or IgnoreSpaceAtEnd or IgnoreCarriageReturn;
end;

function TDiffSettings.IgnoresAny: Boolean;
begin
  Result := IgnoresSpace or IgnoreBlankLines or Assigned(IgnoreLines);
end;

function TDiffSettings.KeyOf(const Line: string): string;
const
  Spaces = [' ', #9, #13, #10];
begin
  Result := Line;
  var HasMark := Result.EndsWith(NoNewLineMark);
  if HasMark then
    Result := Copy(Result, 1, Length(Result) - Length(NoNewLineMark));
  if IgnoreAllSpace or IgnoreSpaceChange then
  begin
    var Text := '';
    var Pending := False;
    var From := 1;
    for var I := 1 to Length(Result) + 1 do
    begin
      var IsSpace := (I <= Length(Result)) and CharInSet(Result[I], Spaces);
      if not IsSpace and (I <= Length(Result)) then
        Continue;
      if I > From then
      begin
        if Pending then
          Text := Text + ' ';
        Text := Text + Copy(Result, From, I - From);
      end;
      Pending := IgnoreSpaceChange and not IgnoreAllSpace;
      From := I + 1;
    end;
    Exit(Text);
  end;
  if IgnoreSpaceAtEnd then
    Exit(Result.TrimRight([' ', #9, #13]));
  if not HasMark and Result.EndsWith(#13) then
    Result := Copy(Result, 1, Length(Result) - 1);
end;

function CompareTexts(
  const OldData, NewData: TBytes;
  const Settings: TDiffSettings
): TTextDiff;
begin
  var Utf8 := IsUtf8(OldData) and IsUtf8(NewData);
  Result := CompareTexts(
    TTextLines.Create(OldData, Utf8),
    TTextLines.Create(NewData, Utf8),
    Settings
  );
end;

function CompareTexts(
  const OldLines, NewLines: TTextLines;
  const Settings: TDiffSettings
): TTextDiff;
begin
  Result := TTextDiff.Create;
  var Utf8 := OldLines.Utf8;
  Result.OldLines := OldLines;
  Result.NewLines := NewLines;
  var Numbers: TArray<TArray<Integer>>;
  if Settings.IgnoresSpace then
  begin
    var Sides: TArray<TTextLines> := [Result.OldLines, Result.NewLines];
    var Keys: TArray<TTextLines> := [];
    for var Side in Sides do
    begin
      var Copy_ := TTextLines.Create([], Utf8);
      SetLength(Copy_.FItems, Side.Count);
      for var I := 0 to Side.Count - 1 do
        Copy_.FItems[I] := Settings.KeyOf(Side.Items[I]);
      Keys := Keys + [Copy_];
    end;
    Numbers := NumberLines(Keys);
  end
  else
    Numbers := NumberLines([Result.OldLines, Result.NewLines]);
  if Settings.IgnoreIndent then
    Result.Hunks := CompareNumbers(Numbers[0], Numbers[1], nil, nil, Settings.Algorithm)
  else
    Result.Hunks := CompareNumbers(
      Numbers[0],
      Numbers[1],
      Result.OldLines.Items,
      Result.NewLines.Items,
      Settings.Algorithm
    );
  if not Settings.IgnoreBlankLines and not Assigned(Settings.IgnoreLines) then
    Exit;
  SetLength(Result.Minor, Length(Result.Hunks));
  for var H := 0 to High(Result.Hunks) do
  begin
    var Hunk := Result.Hunks[H];
    var Lines := Copy(Result.OldLines.Items, Hunk.OldStart, Hunk.OldCount) +
        Copy(Result.NewLines.Items, Hunk.NewStart, Hunk.NewCount);
    var IsBlank := Settings.IgnoreBlankLines;
    var IsKnown := Assigned(Settings.IgnoreLines);
    for var Line in Lines do
    begin
      var Text := Line;
      if Text.EndsWith(NoNewLineMark) then
        Text := Copy(Text, 1, Length(Text) - Length(NoNewLineMark));
      if IsBlank then
        if Settings.IgnoresSpace then
          IsBlank := Text.Trim = ''
        else
          IsBlank := Text = '';
      // The line break belongs to the line here
      IsKnown := IsKnown and
          (Settings.IgnoreLines(Text) or (Text = Line) and Settings.IgnoreLines(Text + #10));
    end;
    Result.Minor[H] := IsBlank or IsKnown;
  end;
end;

function CompareTexts(const OldData, NewData: TBytes; Algorithm: TDiffAlgorithm): TTextDiff;
begin
  Result := TTextDiff.Create;
  var Utf8 := IsUtf8(OldData) and IsUtf8(NewData);
  Result.OldLines := TTextLines.Create(OldData, Utf8);
  Result.NewLines := TTextLines.Create(NewData, Utf8);
  var Numbers := NumberLines([Result.OldLines, Result.NewLines]);
  Result.Hunks := CompareNumbers(
    Numbers[0],
    Numbers[1],
    Result.OldLines.Items,
    Result.NewLines.Items,
    Algorithm
  );
end;

function HeadingBefore(
  const Lines: TTextLines;
  At: Integer;
  const Finder: THeadingFinder
): string;
begin
  for var I := At - 1 downto 0 do
  begin
    var Line := Lines.Items[I];
    if Assigned(Finder) then
    begin
      var Text: string;
      if not Finder(Line.TrimRight([#10, #13]), Text) then
        Continue;
      var Bytes := FromLossless(Text, Lines.Utf8);
      if Length(Bytes) > 80 then
        Text := ToLossless(Copy(Bytes, 0, 80), Lines.Utf8);
      Exit((' ' + Text).TrimRight);
    end;
    if Line = '' then
      Continue;
    var C := Line[1];
    if (C >= 'a') and (C <= 'z') or (C >= 'A') and (C <= 'Z') or (C = '_') or (C = '$') then
    begin
      var Bytes := FromLossless(Line, Lines.Utf8);
      if Length(Bytes) > 80 then
        Line := ToLossless(Copy(Bytes, 0, 80), Lines.Utf8);
      Exit(' ' + Line.TrimRight);
    end;
  end;
  Result := '';
end;

function RangeText(Start, Count: Integer): string;
begin
  // An empty range names the line before it
  if Count > 0 then
    Inc(Start);
  Result := Start.ToString;
  if Count <> 1 then
    Result := Result + ',' + Count.ToString;
end;

function GroupHeader(const Group: THunkGroup): string;
begin
  Result := '@@ -' + RangeText(Group.OldStart, Group.OldEnd - Group.OldStart) + ' +' +
      RangeText(Group.NewStart, Group.NewEnd - Group.NewStart) + ' @@';
end;

function IsHeading(const Lines: TTextLines; At: Integer; const Finder: THeadingFinder): Boolean;
begin
  var Line := Lines.Items[At];
  if Assigned(Finder) then
  begin
    var Text: string;
    Exit(Finder(Line.TrimRight([#10, #13]), Text));
  end;
  Result := (Line <> '') and
      CharInSet(Line[1], ['a'..'z', 'A'..'Z', '_', '$']);
end;

// The lines of the functions around the hunks from First to Last, and Last with more hunks when
// their functions meet
procedure FindFunctions(
  const Diff: TTextDiff;
  Context, First: Integer;
  var Last, Start, Stop: Integer
);
begin
  var Lines := Diff.OldLines;
  var IsBlank: TFunc<Integer, Boolean> :=
      function(At: Integer): Boolean
      begin
        Result := Lines.LineText(At).Trim = '';
      end;
  // Where the function with a hunk starts, with the comment before it
  var StartOf: TFunc<Integer, Integer> :=
      function(Index: Integer): Integer
      begin
        Result := Min(Diff.Hunks[Index].OldStart, Lines.Count - 1);
        while (Result >= 0) and not IsHeading(Lines, Result, Diff.FindHeading) do
          Dec(Result);
        Result := Max(Result, 0);
        while (Result > 0) and not IsBlank(Result - 1) and
            not IsHeading(Lines, Result - 1, Diff.FindHeading) do
          Dec(Result);
      end;
  Start := Min(Start, StartOf(First));
  while True do
  begin
    var After := Diff.Hunks[Last].OldStart + Diff.Hunks[Last].OldCount;
    Stop := Min(After + Context, Lines.Count);
    while (After < Lines.Count) and not IsHeading(Lines, After, Diff.FindHeading) do
      Inc(After);
    // Without the empty lines before the next function
    if After < Lines.Count then
      while (After > 0) and IsBlank(After - 1) do
        Dec(After);
    Stop := Max(Stop, After);
    if Last = High(Diff.Hunks) then
      Break;
    var Next := Diff.Hunks[Last + 1].OldStart;
    if Next - Context > Stop then
    begin
      // They still belong together when no function starts between
      var Between := Min(Next, Lines.Count - 1);
      while (Between > Stop) and not IsHeading(Lines, Between, Diff.FindHeading) do
        Dec(Between);
      if Between > Stop then
        Break;
    end;
    Inc(Last);
  end;
end;

function GroupHunks(
  const Diff: TTextDiff;
  Context: Integer;
  Between: Integer;
  WholeFunctions: Boolean
): TArray<THunkGroup>;
begin
  Result := [];
  var IsMinor: TFunc<Integer, Boolean> :=
      function(Index: Integer): Boolean
      begin
        Result := (Length(Diff.Minor) > 0) and Diff.Minor[Index];
      end;
  // The unchanged lines before a hunk
  var GapBefore: TFunc<Integer, Integer> :=
      function(Index: Integer): Integer
      begin
        Result := Diff.Hunks[Index].OldStart;
        if Index > 0 then
          Dec(Result, Diff.Hunks[Index - 1].OldStart + Diff.Hunks[Index - 1].OldCount);
      end;
  var I := 0;
  while I < Length(Diff.Hunks) do
  begin
    // Minor hunks count when they are in the context of others
    var First := I;
    while (I < Length(Diff.Hunks)) and IsMinor(I) do
    begin
      Inc(I);
      if (I < Length(Diff.Hunks)) and (GapBefore(I) >= Context) then
        First := I;
    end;
    if I = Length(Diff.Hunks) then
      Break;
    var Last := I;
    var Next := I + 1;
    // The lines that minor hunks since then have added
    var Skipped := 0;
    while (Next < Length(Diff.Hunks)) and (GapBefore(Next) <= 2 * Context + Between) do
    begin
      // The lines since the last hunk that counts
      var Distance := Diff.Hunks[Next].OldStart - Diff.Hunks[Last].OldStart -
          Diff.Hunks[Last].OldCount;
      var IsNear := GapBefore(Next) < Context;
      if not IsNear and (Next > Last + 1) and (Distance + Skipped > 2 * Context + Between) then
        Break;
      if IsMinor(Next) and not (IsNear and (Next = Last + 1)) then
        Inc(Skipped, Diff.Hunks[Next].NewCount)
      else
      begin
        Last := Next;
        Skipped := 0;
      end;
      Inc(Next);
    end;
    var Group := Default(THunkGroup);
    Group.First := First;
    Group.Last := Last;
    var Lead := Min(Context, Diff.Hunks[First].OldStart);
    if WholeFunctions and (Diff.OldLines.Count > 0) then
    begin
      Group.OldStart := Diff.Hunks[First].OldStart - Lead;
      FindFunctions(Diff, Context, First, Last, Group.OldStart, Group.OldEnd);
      Group.Last := Last;
      Group.NewStart := Diff.Hunks[First].NewStart - (Diff.Hunks[First].OldStart - Group.OldStart);
      Group.NewEnd := Group.OldEnd + Diff.Hunks[Last].NewStart + Diff.Hunks[Last].NewCount -
          (Diff.Hunks[Last].OldStart + Diff.Hunks[Last].OldCount);
      Result := Result + [Group];
      I := Last + 1;
      Continue;
    end;
    Group.OldStart := Diff.Hunks[First].OldStart - Lead;
    Group.NewStart := Diff.Hunks[First].NewStart - Lead;
    Group.OldEnd := Diff.Hunks[Last].OldStart + Diff.Hunks[Last].OldCount;
    Group.NewEnd := Diff.Hunks[Last].NewStart + Diff.Hunks[Last].NewCount;
    var Tail := Min(Context, Diff.OldLines.Count - Group.OldEnd);
    Inc(Group.OldEnd, Tail);
    Inc(Group.NewEnd, Tail);
    Result := Result + [Group];
    I := Last + 1;
  end;
end;

procedure WriteUnified(const Target: TByteBuilder; const Diff: TTextDiff; Context: Integer);
begin
  var WriteLines: TProc<Char, TTextLines, Integer, Integer> :=
      procedure(Mark: Char; Lines: TTextLines; First, Last: Integer)
      begin
        for var I := First to Last - 1 do
        begin
          Target.AddByte(Ord(Mark));
          Target.Add(Lines.LineBytes(I));
          if Lines.NoNewLine and (I = Lines.Count - 1) then
            Target.AddText(#10'\ No newline at end of file'#10);
        end;
      end;
  for var Group in GroupHunks(Diff, Context) do
  begin
    Target.AddText(GroupHeader(Group));
    var Heading := HeadingBefore(Diff.OldLines, Group.OldStart, Diff.FindHeading);
    if Heading <> '' then
      Target.Add(FromLossless(Heading, Diff.OldLines.Utf8));
    Target.AddByte(10);
    var At := Group.OldStart;
    for var H := Group.First to Group.Last do
    begin
      var Hunk := Diff.Hunks[H];
      WriteLines(' ', Diff.OldLines, At, Hunk.OldStart);
      WriteLines('-', Diff.OldLines, Hunk.OldStart, Hunk.OldStart + Hunk.OldCount);
      WriteLines('+', Diff.NewLines, Hunk.NewStart, Hunk.NewStart + Hunk.NewCount);
      At := Hunk.OldStart + Hunk.OldCount;
    end;
    WriteLines(' ', Diff.OldLines, At, Group.OldEnd);
  end;
end;

end.
