unit Pit.MovedLines;

// Finds lines that a change has only moved (git-diff, `--color-moved`).

interface

uses
  Pit.Base,
  System.Generics.Collections;

type
  TMoveMode = (None, Plain, Blocks, Zebra, DimmedZebra);

  // What is ignored when lines are compared. Indent wants the same change for a whole block
  TMoveSpace = (AtEnd, Change, All, Indent);
  TMoveSpaces = set of TMoveSpace;

  // Sees the lines of all patches twice: first to compare them, then to give out their colors
  TMovedLines = class(TRefObject)
  private
    FMode: TMoveMode;
    FSpaces: TMoveSpaces;
    // `+`, `-` or another character for what comes between them
    FMarks: TVec<Char>;
    FTexts: TVec<string>;
    FIndents: TVec<Integer>;
    // The setting of the color, or an empty string
    FSlots: TArray<string>;
    FNext: Integer;
    FIsReady: Boolean;
    function KeyOf(const Line: string): string;
  public
    constructor Create(Mode: TMoveMode; Spaces: TMoveSpaces);
    procedure Add(Mark: Char; const Line: string);
    procedure Find;
    // The color for the next line, or an empty string for the usual one
    function Take: string;
    property IsReady: Boolean read FIsReady;
  end;

function ParseMoveMode(const Text: string): TMoveMode;
function ParseMoveSpaces(const Text: string): TMoveSpaces;

implementation

uses
  Pit.Config,
  System.SysUtils;

function ParseMoveMode(const Text: string): TMoveMode;
begin
  var Flag: Boolean;
  if (Text <> '') and ParseConfigBool(Text, Flag) then
    if Flag then
      Exit(TMoveMode.Zebra)
    else
      Exit(TMoveMode.None);
  case Text of
    'no': Result := TMoveMode.None;
    '', 'default', 'zebra': Result := TMoveMode.Zebra;
    'plain': Result := TMoveMode.Plain;
    'blocks': Result := TMoveMode.Blocks;
    'dimmed-zebra', 'dimmed_zebra': Result := TMoveMode.DimmedZebra;
  else
    raise EPit.CreateError(
      'color moved setting must be one of ''no'', ''default'', ''blocks'', ''zebra'', ' +
          '''dimmed-zebra'', ''plain'''#10'error: bad --color-moved argument: ' + Text,
      129
    );
  end;
end;

function ParseMoveSpaces(const Text: string): TMoveSpaces;
begin
  Result := [];
  for var Item in Text.Split([',']) do
    case Item.Trim of
      'no', '': Result := [];
      'ignore-space-at-eol': Include(Result, TMoveSpace.AtEnd);
      'ignore-space-change': Include(Result, TMoveSpace.Change);
      'ignore-all-space': Include(Result, TMoveSpace.All);
      'allow-indentation-change': Include(Result, TMoveSpace.Indent);
    else
      raise EPit.CreateError(
        'unknown color-moved-ws mode ''' + Item.Trim + ''', possible values are ' +
            '''ignore-space-change'', ''ignore-space-at-eol'', ''ignore-all-space'', ' +
            '''allow-indentation-change'''#10'error: invalid mode ''' + Text +
            ''' in --color-moved-ws',
        129
      );
    end;
  if (TMoveSpace.Indent in Result) and (Result <> [TMoveSpace.Indent]) then
    raise EPit.CreateError(
      'color-moved-ws: allow-indentation-change cannot be combined with other whitespace ' +
          'modes'#10'error: invalid mode ''' + Text + ''' in --color-moved-ws',
      129
    );
end;

function IsSpace(C: Char): Boolean;
begin
  Result := CharInSet(C, [' ', #9, #11, #12, #13]);
end;

constructor TMovedLines.Create(Mode: TMoveMode; Spaces: TMoveSpaces);
begin
  inherited Create;
  FMode := Mode;
  FSpaces := Spaces;
  FMarks := TVec<Char>.Create;
  FTexts := TVec<string>.Create;
  FIndents := TVec<Integer>.Create;
end;

function TMovedLines.KeyOf(const Line: string): string;
begin
  if (FSpaces = []) or (TMoveSpace.Indent in FSpaces) then
    Exit(Line);
  Result := '';
  var Pending := False;
  for var C in Line do
    if not IsSpace(C) then
    begin
      if Pending and (TMoveSpace.Change in FSpaces) and not (TMoveSpace.All in FSpaces) then
        Result := Result + ' ';
      Pending := False;
      Result := Result + C;
    end
    else if (TMoveSpace.All in FSpaces) or (TMoveSpace.Change in FSpaces) then
      Pending := True
    else
      Result := Result + C;
  if not (TMoveSpace.All in FSpaces) and not (TMoveSpace.Change in FSpaces) then
    while (Result <> '') and IsSpace(Result[Length(Result)]) do
      Result := Copy(Result, 1, Length(Result) - 1);
end;

procedure TMovedLines.Add(Mark: Char; const Line: string);
const
  TabWidth = 8;
begin
  var Indent := 0;
  var Text := KeyOf(Line);
  if TMoveSpace.Indent in FSpaces then
  begin
    var At := 1;
    while (At <= Length(Line)) and IsSpace(Line[At]) do
    begin
      if Line[At] = #9 then
        Indent := Indent + TabWidth - Indent mod TabWidth
      else
        Inc(Indent);
      Inc(At);
    end;
    Text := Copy(Line, At, Length(Line));
  end;
  FMarks.Add(Mark);
  FTexts.Add(Text);
  FIndents.Add(Indent);
end;

function LetterCount(const Text: string): Integer;
begin
  Result := 0;
  for var C in Text do
    if CharInSet(C, ['a'..'z', 'A'..'Z', '0'..'9']) then
      Inc(Result);
end;

type
  // A place that the block could have come from, and how its indentation has changed
  TSource = record
    Index: Integer;
    Shift: Integer;
    HasShift: Boolean;
  end;

procedure TMovedLines.Find;
const
  // Shorter blocks are not of interest
  LeastLetters = 20;
begin
  FIsReady := True;
  FNext := 0;
  var Count := FMarks.Count;
  SetLength(FSlots, Count);
  var Olds := TDictionary<string, TArray<Integer>>.Create;
  var News := TDictionary<string, TArray<Integer>>.Create;
  var Moved: TArray<Boolean>;
  var Other: TArray<Boolean>;
  SetLength(Moved, Count);
  SetLength(Other, Count);
  try
    for var I := 0 to Count - 1 do
    begin
      var Items := Olds;
      if FMarks[I] = '+' then
        Items := News
      else if FMarks[I] <> '-' then
        Continue;
      var Known: TArray<Integer>;
      if not Items.TryGetValue(FTexts[I], Known) then
        Known := [];
      Items.AddOrSetValue(FTexts[I], Known + [I]);
    end;
    var Fit: TFunc<Integer, TSource, TSource> :=
        function(Line: Integer; Source: TSource): TSource
        begin
          // Index is -1 when the lines do not go together
          Result := Source;
          if not (TMoveSpace.Indent in FSpaces) then
            Exit;
          // Empty lines go with any block when they are the same, or when they have changed as
          // the others
          if (FTexts[Line] = '') and
              (not Source.HasShift or (FIndents[Line] = FIndents[Source.Index])) then
            Exit;
          var Shift := FIndents[Line] - FIndents[Source.Index];
          if Source.HasShift and (Source.Shift <> Shift) then
            Result.Index := -1;
          Result.Shift := Shift;
          Result.HasShift := True;
        end;
    var Sources: TArray<TSource> := [];
    var Start := 0;
    var IsOther := False;
    // Ends the block before the line. Returns whether it was long enough
    var Close: TFunc<Integer, Boolean> :=
        function(Stop: Integer): Boolean
        begin
          var Letters := 0;
          for var I := Start to Stop - 1 do
            Inc(Letters, LetterCount(FTexts[I]));
          Result := (FMode = TMoveMode.Plain) or (Letters >= LeastLetters);
          if not Result then
            for var I := Start to Stop - 1 do
              Moved[I] := False;
          Start := Stop;
        end;
    for var I := 0 to Count - 1 do
    begin
      var Known: TArray<Integer> := [];
      if FMarks[I] = '+' then
      begin
        if not Olds.TryGetValue(FTexts[I], Known) then
          Known := [];
      end
      else if FMarks[I] = '-' then
        if not News.TryGetValue(FTexts[I], Known) then
          Known := [];
      if Length(Known) = 0 then
      begin
        Close(I);
        Start := I + 1;
        Sources := [];
        IsOther := False;
        Continue;
      end;
      Moved[I] := True;
      if FMode = TMoveMode.Plain then
        Continue;
      // The places that go on in the same way
      var Next: TArray<TSource> := [];
      if (I > 0) and (FMarks[I - 1] = FMarks[I]) then
        for var Source in Sources do
          if (Source.Index + 1 < Count) and
              (FMarks[Source.Index + 1] = FMarks[Source.Index]) and
              (FTexts[Source.Index + 1] = FTexts[I]) then
          begin
            var Item := Source;
            Inc(Item.Index);
            Item := Fit(I, Item);
            if Item.Index >= 0 then
              Next := Next + [Item];
          end;
      if Length(Next) = 0 then
      begin
        var HadBlock := (I > Start) and (FMarks[I - 1] = FMarks[I]);
        var WasLong := Close(I);
        IsOther := HadBlock and WasLong and not IsOther;
        for var Index in Known do
        begin
          var Item := Default(TSource);
          Item.Index := Index;
          Next := Next + [Fit(I, Item)];
        end;
      end;
      Sources := Next;
      Other[I] := IsOther;
    end;
    Close(Count);
  finally
    Olds.Free;
    News.Free;
  end;
  if FMode in [TMoveMode.Plain, TMoveMode.Blocks] then
    Other := [];
  SetLength(Other, Count);
  for var I := 0 to Count - 1 do
  begin
    if not Moved[I] then
      Continue;
    var Slot := 'diff.newmoved';
    if FMarks[I] = '-' then
      Slot := 'diff.oldmoved';
    if Other[I] then
      Slot := Slot + 'alternative';
    if FMode = TMoveMode.DimmedZebra then
    begin
      // The lines at the border of two blocks are the ones to look at
      var IsBorder := False;
      for var J in [I - 1, I + 1] do
        IsBorder := IsBorder or
            (J >= 0) and (J < Count) and Moved[J] and
            (FMarks[J] = FMarks[I]) and (Other[J] <> Other[I]);
      if not IsBorder then
        Slot := Slot + 'dimmed';
    end;
    FSlots[I] := Slot;
  end;
end;

function TMovedLines.Take: string;
begin
  Result := FSlots[FNext];
  Inc(FNext);
end;

end.
