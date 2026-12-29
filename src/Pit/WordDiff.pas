unit Pit.WordDiff;

// Differences by word (git-diff, `--word-diff`).

interface

uses
  Pit.Base,
  Pit.Color,
  Pit.Diff;

type
  TWordDiff = (None, Color, Plain, Porcelain);

// Writes the lines of a group of hunks. Pattern is what a word is, or empty for everything
// between white space.
procedure WriteWords(
  const Target: TByteBuilder;
  const Diff: TTextDiff;
  const Group: THunkGroup;
  Mode: TWordDiff;
  const Pattern: string;
  const Colors: TColors
);

implementation

uses
  Pit.Regex,
  System.Generics.Collections,
  System.SysUtils;

type
  TWord = record
    // From 1, the end is after the last character
    Start, Stop: Integer;
  end;

  TWordWriter = class(TRefObject)
  private
    FTarget: TByteBuilder;
    FMode: TWordDiff;
    FPattern: TPattern;
    FColors: TColors;
    FUtf8: Boolean;
    // The deleted and the added lines until something else comes
    FOld, FNew: TStringBuilder;
    // Something was written since the last line break
    FInLine: Boolean;
    function WordsOf(const Text: string): TArray<TWord>;
    // Kind is ` `, `-` or `+`
    procedure WritePart(Kind: Char; const Text: string);
    procedure FlushWords;
    procedure Flush;
  public
    destructor Destroy; override;
  end;

destructor TWordWriter.Destroy;
begin
  FOld.Free;
  FNew.Free;
  inherited Destroy;
end;

function TWordWriter.WordsOf(const Text: string): TArray<TWord>;
begin
  var Words := TVec<TWord>.Create;
  var At := 1;
  while At <= Length(Text) do
  begin
    var Word := Default(TWord);
    if FPattern <> nil then
    begin
      // Words do not go over the end of a line
      var LineEnd := Text.IndexOf(NewLine, At - 1) + 1;
      if LineEnd = 0 then
        LineEnd := Length(Text) + 1;
      var Place: Integer;
      var Size: Integer;
      if not FPattern.Find(Copy(Text, At, LineEnd - At), 1, Place, Size) then
      begin
        At := LineEnd + 1;
        Continue;
      end;
      if Size = 0 then
      begin
        Inc(At, Place);
        Continue;
      end;
      Word.Start := At + Place - 1;
      Word.Stop := Word.Start + Size;
    end
    else
    begin
      while (At <= Length(Text)) and CharInSet(Text[At], [' ', #9, #10, #13]) do
        Inc(At);
      if At > Length(Text) then
        Break;
      Word.Start := At;
      while (At <= Length(Text)) and not CharInSet(Text[At], [' ', #9, #10, #13]) do
        Inc(At);
      Word.Stop := At;
    end;
    At := Word.Stop;
    Words.Add(Word);
  end;
  Result := Words.ToArray;
end;

procedure TWordWriter.WritePart(Kind: Char; const Text: string);
begin
  var Lines := Text.Split([NewLine]);
  for var I := 0 to High(Lines) do
  begin
    if I > 0 then
    begin
      if FMode = TWordDiff.Porcelain then
        FTarget.AddText('~'#10)
      else
        FTarget.AddByte(10);
      FInLine := False;
    end;
    if Lines[I] = '' then
      Continue;
    FInLine := True;
    var Head := '';
    var Tail := '';
    if FMode = TWordDiff.Porcelain then
    begin
      Head := Kind;
      Tail := NewLine;
    end
    else if (FMode = TWordDiff.Plain) and (Kind = '-') then
    begin
      Head := '[-';
      Tail := '-]';
    end
    else if (FMode = TWordDiff.Plain) and (Kind = '+') then
    begin
      Head := '{+';
      Tail := '+}';
    end;
    var Color := '';
    if FColors <> nil then
      case Kind of
        '-': Color := FColors.Start('diff.old');
        '+': Color := FColors.Start('diff.new');
      else
        Color := FColors.Start('diff.context');
      end;
    var Stop := '';
    if Color <> '' then
      Stop := ColorReset;
    FTarget.AddText(Color + Head);
    FTarget.Add(FromLossless(Lines[I], FUtf8));
    if FMode = TWordDiff.Porcelain then
      FTarget.AddText(Stop + Tail)
    else
      FTarget.AddText(Tail + Stop);
  end;
end;

procedure TWordWriter.Flush;
begin
  if (FOld.Length = 0) and (FNew.Length = 0) then
    Exit;
  FInLine := False;
  FlushWords;
  // The last line of a file may have no end
  if FInLine then
    if FMode = TWordDiff.Porcelain then
      FTarget.AddText('~'#10)
    else
      FTarget.AddByte(10);
end;

procedure TWordWriter.FlushWords;
begin
  var Old := FOld.ToString;
  var New := FNew.ToString;
  FOld.Clear;
  FNew.Clear;
  if New = '' then
  begin
    WritePart('-', Old);
    Exit;
  end;
  var OldWords := WordsOf(Old);
  var NewWords := WordsOf(New);
  // Equal words have equal numbers
  var Numbers := TDictionary<string, Integer>.Create;
  var NumberWords: TFunc<string, TArray<TWord>, TArray<Integer>> :=
      function(Text: string; Words: TArray<TWord>): TArray<Integer>
      begin
        SetLength(Result, Length(Words));
        for var I := 0 to High(Words) do
        begin
          var Key := Copy(Text, Words[I].Start, Words[I].Stop - Words[I].Start);
          var Number: Integer;
          if not Numbers.TryGetValue(Key, Number) then
          begin
            Number := Numbers.Count;
            Numbers.Add(Key, Number);
          end;
          Result[I] := Number;
        end;
      end;
  var Hunks: TArray<THunk>;
  try
    Hunks := CompareNumbers(NumberWords(Old, OldWords), NumberWords(New, NewWords), nil, nil);
  finally
    Numbers.Free;
  end;
  // What is common is written as it is in the new text
  var Written := 1;
  for var Hunk in Hunks do
  begin
    var Start := 1;
    var Stop := 1;
    if Hunk.NewCount > 0 then
    begin
      Start := NewWords[Hunk.NewStart].Start;
      Stop := NewWords[Hunk.NewStart + Hunk.NewCount - 1].Stop;
    end
    else if Hunk.NewStart > 0 then
    begin
      Start := NewWords[Hunk.NewStart - 1].Stop;
      Stop := Start;
    end;
    WritePart(' ', Copy(New, Written, Start - Written));
    if Hunk.OldCount > 0 then
    begin
      var OldStart := OldWords[Hunk.OldStart].Start;
      WritePart(
        '-',
        Copy(Old, OldStart, OldWords[Hunk.OldStart + Hunk.OldCount - 1].Stop - OldStart)
      );
    end;
    WritePart('+', Copy(New, Start, Stop - Start));
    Written := Stop;
  end;
  WritePart(' ', Copy(New, Written, Length(New)));
end;

procedure WriteWords(
  const Target: TByteBuilder;
  const Diff: TTextDiff;
  const Group: THunkGroup;
  Mode: TWordDiff;
  const Pattern: string;
  const Colors: TColors
);
begin
  var Writer := TWordWriter.Create;
  Writer.FTarget := Target;
  Writer.FMode := Mode;
  Writer.FColors := Colors;
  Writer.FUtf8 := Diff.NewLines.Utf8;
  Writer.FOld := TStringBuilder.Create;
  Writer.FNew := TStringBuilder.Create;
  if Pattern <> '' then
    Writer.FPattern := TPattern.Create(Pattern, TPatternKind.Extended);
  var Context := '';
  var ContextEnd := '';
  if Colors <> nil then
  begin
    Context := Colors.Start('diff.context');
    ContextEnd := Colors.Stop;
  end;
  var WriteContext: TProc<Integer, Integer> :=
      procedure(First, Stop: Integer)
      begin
        for var I := First to Stop - 1 do
        begin
          Writer.Flush;
          var Text := Diff.NewLines.LineBytes(I);
          if (Length(Text) > 0) and (Text[High(Text)] = 10) then
            SetLength(Text, High(Text));
          if Length(Text) > 0 then
          begin
            // A carriage return is not in the color
            var Count := Length(Text);
            if (Text[Count - 1] = 13) and (ContextEnd <> '') then
              Dec(Count);
            if (Count > 0) or (Mode = TWordDiff.Porcelain) then
            begin
              Target.AddText(Context);
              if Mode = TWordDiff.Porcelain then
                Target.AddText(' ');
              Target.Add(Text, 0, Count);
              Target.AddText(ContextEnd);
            end;
            Target.Add(Text, Count, Length(Text) - Count);
          end
          else if Mode = TWordDiff.Porcelain then
            Target.AddText(' ');
          Target.AddByte(10);
          if Mode = TWordDiff.Porcelain then
            Target.AddText('~'#10);
        end;
      end;
  var At := Group.NewStart;
  for var H := Group.First to Group.Last do
  begin
    var Hunk := Diff.Hunks[H];
    WriteContext(At, Hunk.NewStart);
    for var I := Hunk.OldStart to Hunk.OldStart + Hunk.OldCount - 1 do
      Writer.FOld.Append(Diff.OldLines.LineText(I));
    for var I := Hunk.NewStart to Hunk.NewStart + Hunk.NewCount - 1 do
      Writer.FNew.Append(Diff.NewLines.LineText(I));
    At := Hunk.NewStart + Hunk.NewCount;
  end;
  WriteContext(At, Group.NewEnd);
  Writer.Flush;
end;

end.
