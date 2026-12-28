unit Pit.Hunks;

// The parts of a difference as things of their own, which can be split, edited, and applied
// one by one.

interface

uses
  System.SysUtils;

type
  TPatchHunk = record
    // As in the line with @@
    OldStart, OldCount, NewStart, NewCount: Integer;
    // What is after the second @@
    Heading: string;
    // Each with its mark, `\ No newline at end of file` included
    Lines: TArray<string>;
    function Header: string;
    function Text: string;
    // Sets the counts to those of the lines
    procedure Recount;
    // Into how many parts it can be split
    function PartCount: Integer;
    // One part for each run of changed lines, with the context before and after it
    function Split: TArray<TPatchHunk>;
  end;

// The difference of two texts. Utf8 tells how the lines were read (see ToLossless)
function HunksOf(
  const Old, New: TBytes;
  Utf8: Boolean;
  Context: Integer = 3
): TArray<TPatchHunk>;

// Applies hunks, which are in order, to the text they were made for: the old one, or the new one
// when Reversed is set. Returns False when a line is not as expected.
function ApplyHunks(
  const Data: TBytes;
  const Hunks: TArray<TPatchHunk>;
  Utf8, Reversed: Boolean;
  out Changed: TBytes
): Boolean;

// Makes the change from Old to New in another text, where the lines around it have to be the same
// but may be at another place. FailedAt is the first line of what does not fit.
function ApplyChange(
  const Target, Old, New: TBytes;
  out Changed: TBytes;
  out FailedAt: Integer
): Boolean;

implementation

uses
  Pit.Base,
  Pit.Diff,
  System.Math;

const
  NoNewLineText = '\ No newline at end of file';

function RangeOf(Start, Count: Integer): string;
begin
  Result := Start.ToString;
  if Count <> 1 then
    Result := Result + ',' + Count.ToString;
end;

function TPatchHunk.Header: string;
begin
  Result := '@@ -' + RangeOf(OldStart, OldCount) + ' +' + RangeOf(NewStart, NewCount) + ' @@' +
      Heading;
end;

function TPatchHunk.Text: string;
begin
  Result := Header + NewLine + string.Join(NewLine, Lines) + NewLine;
end;

procedure TPatchHunk.Recount;
begin
  OldCount := 0;
  NewCount := 0;
  for var Line in Lines do
    case Line[1] of
      ' ':
      begin
        Inc(OldCount);
        Inc(NewCount);
      end;
      '-': Inc(OldCount);
      '+': Inc(NewCount);
    end;
end;

function TPatchHunk.PartCount: Integer;
begin
  Result := 0;
  var InChange := False;
  for var Line in Lines do
  begin
    if Line[1] = '\' then
      Continue;
    if (Line[1] <> ' ') and not InChange then
      Inc(Result);
    InChange := Line[1] <> ' ';
  end;
end;

function TPatchHunk.Split: TArray<TPatchHunk>;
begin
  Result := [];
  var Old := OldStart;
  var New := NewStart;
  // Before the line that follows, also where nothing is
  if OldCount = 0 then
    Inc(Old);
  if NewCount = 0 then
    Inc(New);
  var Part := Default(TPatchHunk);
  Part.OldStart := Old;
  Part.NewStart := New;
  Part.Heading := Heading;
  var Lines_: TArray<string> := [];
  // The context since the last change, and where it starts
  var After := 0;
  var AfterOld := Old;
  var AfterNew := New;
  var HasChange := False;
  for var Line in Lines do
  begin
    if (Line[1] = ' ') and (After = 0) then
    begin
      AfterOld := Old;
      AfterNew := New;
    end;
    if (Line[1] = '-') or (Line[1] = '+') then
    begin
      if HasChange and (After > 0) then
      begin
        Part.Lines := Lines_;
        Result := Result + [Part];
        // The context belongs to both
        Lines_ := Copy(Lines_, Length(Lines_) - After, After);
        Part := Default(TPatchHunk);
        Part.OldStart := AfterOld;
        Part.NewStart := AfterNew;
      end;
      HasChange := True;
      After := 0;
    end;
    Lines_ := Lines_ + [Line];
    case Line[1] of
      ' ':
      begin
        Inc(After);
        Inc(Old);
        Inc(New);
      end;
      '-': Inc(Old);
      '+': Inc(New);
      '\':
        if After > 0 then
          Inc(After);
    end;
  end;
  Part.Lines := Lines_;
  Result := Result + [Part];
  for var I := 0 to High(Result) do
  begin
    Result[I].Recount;
    if Result[I].OldCount = 0 then
      Dec(Result[I].OldStart);
    if Result[I].NewCount = 0 then
      Dec(Result[I].NewStart);
  end;
end;

function ReadRange(const Text: string; out Start, Count: Integer): Boolean;
begin
  var Parts := Text.Substring(1).Split([',']);
  Count := 1;
  Result := TryStrToInt(Parts[0], Start) and
      ((Length(Parts) < 2) or TryStrToInt(Parts[1], Count));
end;

function HunksOf(
  const Old, New: TBytes;
  Utf8: Boolean;
  Context: Integer
): TArray<TPatchHunk>;
begin
  Result := [];
  var Target := TByteBuilder.Create;
  WriteUnified(Target, CompareTexts(Old, New), Context);
  var Lines := ToLossless(Target.ToBytes, Utf8).Split([NewLine]);
  var I := 0;
  while I < High(Lines) do
  begin
    var Hunk := Default(TPatchHunk);
    var Close := Lines[I].IndexOf(' @@', 3);
    var Ranges := Lines[I].Substring(3, Close - 3).Split([' ']);
    ReadRange(Ranges[0], Hunk.OldStart, Hunk.OldCount);
    ReadRange(Ranges[1], Hunk.NewStart, Hunk.NewCount);
    Hunk.Heading := Lines[I].Substring(Close + 3);
    Inc(I);
    var First := I;
    while (I < High(Lines)) and not Lines[I].StartsWith('@@') do
      Inc(I);
    Hunk.Lines := Copy(Lines, First, I - First);
    Result := Result + [Hunk];
  end;
end;

// The lines with their line breaks
function LinesOf(const Data: TBytes; Utf8: Boolean): TArray<string>;
begin
  Result := ToLossless(Data, Utf8).Split([NewLine]);
  for var I := 0 to High(Result) - 1 do
    Result[I] := Result[I] + NewLine;
  if (Length(Result) > 0) and (Result[High(Result)] = '') then
    SetLength(Result, High(Result));
end;

// A line of a hunk as it is in the text
function ContentOf(const Hunk: TPatchHunk; At: Integer): string;
begin
  Result := Hunk.Lines[At].Substring(1);
  if (At = High(Hunk.Lines)) or (Hunk.Lines[At + 1][1] <> '\') then
    Result := Result + NewLine;
end;

function ApplyHunks(
  const Data: TBytes;
  const Hunks: TArray<TPatchHunk>;
  Utf8, Reversed: Boolean;
  out Changed: TBytes
): Boolean;
begin
  Changed := [];
  var Lines := LinesOf(Data, Utf8);
  var Target := TVec<string>.Create;
  var Copied := 0;
  var Gone := '-';
  if Reversed then
    Gone := '+';
  for var Hunk in Hunks do
  begin
    var At := Hunk.OldStart;
    var Count := Hunk.OldCount;
    if Reversed then
    begin
      At := Hunk.NewStart;
      Count := Hunk.NewCount;
    end;
    if Count > 0 then
      Dec(At);
    if (At < 0) or (At + Count > Length(Lines)) then
      Exit(False);
    while Copied < At do
    begin
      Target.Add(Lines[Copied]);
      Inc(Copied);
    end;
    for var I := 0 to High(Hunk.Lines) do
    begin
      var Mark := Hunk.Lines[I][1];
      if Mark = '\' then
        Continue;
      if (Mark <> ' ') and (Mark <> Gone) then
      begin
        Target.Add(ContentOf(Hunk, I));
        Continue;
      end;
      if (At >= Length(Lines)) or (Lines[At] <> ContentOf(Hunk, I)) then
        Exit(False);
      // The context at the start can be the one at the end of the hunk before
      if At >= Copied then
      begin
        if Mark = ' ' then
          Target.Add(Lines[At]);
        Copied := At + 1;
      end;
      Inc(At);
    end;
  end;
  while Copied < Length(Lines) do
  begin
    Target.Add(Lines[Copied]);
    Inc(Copied);
  end;
  Changed := FromLossless(string.Join('', Target.ToArray), Utf8);
  Result := True;
end;

function ApplyChange(
  const Target, Old, New: TBytes;
  out Changed: TBytes;
  out FailedAt: Integer
): Boolean;
begin
  FailedAt := 0;
  Changed := Target;
  if SameBytes(Old, New) then
    Exit(True);
  if SameBytes(Target, Old) then
  begin
    Changed := New;
    Exit(True);
  end;
  FailedAt := 1;
  if IsBinary(Target) or IsBinary(Old) or IsBinary(New) then
    Exit(False);
  var Utf8 := IsUtf8(Target) and IsUtf8(Old) and IsUtf8(New);
  var Lines := LinesOf(Target, Utf8);
  var Total := LinesOf(Old, Utf8);
  var Parts := TVec<string>.Create;
  var Copied := 0;
  // How far the hunks before were from where they should be
  var Shift := 0;
  for var Hunk in HunksOf(Old, New, Utf8) do
  begin
    var Before: TArray<string> := [];
    var After: TArray<string> := [];
    for var I := 0 to High(Hunk.Lines) do
    begin
      var Mark := Hunk.Lines[I][1];
      if (Mark = ' ') or (Mark = '-') then
        Before := Before + [ContentOf(Hunk, I)];
      if (Mark = ' ') or (Mark = '+') then
        After := After + [ContentOf(Hunk, I)];
    end;
    var Start := Hunk.OldStart;
    if Hunk.OldCount > 0 then
      Dec(Start);
    // With less context than usual the hunk is at an end of the text
    var AtStart := (Start = 0) and (Hunk.OldCount > 0) and (Hunk.Lines[0][1] <> ' ') or
        (Start = 0) and ((Length(Hunk.Lines) < 3) or (Hunk.Lines[2][1] <> ' '));
    var AtEnd := (Start + Length(Before) = Length(Total)) and
        ((Length(Hunk.Lines) < 3) or (Hunk.Lines[High(Hunk.Lines) - 2][1] <> ' '));
    var Fits: TFunc<Integer, Boolean> :=
        function(At: Integer): Boolean
        begin
          if (At < Copied) or (At + Length(Before) > Length(Lines)) or
              AtStart and (At <> 0) or
              AtEnd and (At + Length(Before) <> Length(Lines)) then
            Exit(False);
          for var I := 0 to High(Before) do
            if Lines[At + I] <> Before[I] then
              Exit(False);
          Result := True;
        end;
    var Wanted := Start + Shift;
    var Found := -1;
    for var Distance := 0 to Max(Length(Lines), Wanted) + 1 do
    begin
      if Fits(Wanted - Distance) then
        Found := Wanted - Distance
      else if Fits(Wanted + Distance) then
        Found := Wanted + Distance;
      if Found >= 0 then
        Break;
    end;
    if Found < 0 then
    begin
      FailedAt := Hunk.OldStart;
      Changed := Target;
      Exit(False);
    end;
    Shift := Found - Start;
    Parts.AddRange(Copy(Lines, Copied, Found - Copied));
    Parts.AddRange(After);
    Copied := Found + Length(Before);
  end;
  Parts.AddRange(Copy(Lines, Copied, Length(Lines)));
  Changed := FromLossless(string.Join('', Parts.ToArray), Utf8);
  FailedAt := 0;
  Result := True;
end;

end.
