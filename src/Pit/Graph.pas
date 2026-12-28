unit Pit.Graph;

// The lines of `log --graph`, found by looking at what git draws. Each commit that is awaited has a
// column. A line of the graph has places for characters: a column rests at an even one (`|`), and an
// edge that is on its way to a column further left is at an odd one (`/`).

interface

uses
  Pit.Oid;

type
  TGraphColumn = record
    Commit: TOid;
    Color: Integer;
  end;

  // What is drawn next for the current commit
  TGraphStage = (Settled, Skipping, Expanding, CommitLine, MergeLine, Collapsing);

  TGraph = class(TRefObject)
  private
    FColors: TArray<string>;
    FReset: string;
    FColumns: TArray<TGraphColumn>;
    FNextColor: Integer;
    // The column each place leads to, or -1
    FPlaces: TArray<Integer>;
    // The places after the last line that moved edges, of this commit and of the one before
    FMoved, FOldMoved: TArray<Integer>;
    FStage: TGraphStage;
    // The characters of all lines of the commit
    FWidth: Integer;
    FMark: Char;
    // The columns before the commit, its own among them
    FBefore: TArray<TGraphColumn>;
    FAt: Integer;
    // It had no column before
    FIsNew: Boolean;
    FParents: TArray<TOid>;
    // The first parent is in a column further left, and its edge starts with `/`
    FLeans: Boolean;
    // How many columns the edges of a merge need besides its own
    FSpread: Integer;
    // The last edge of a merge goes into the next column on the right
    FJoinsRight: Boolean;
    FExpanded: Integer;
    // The columns from here on were drawn with `\` in the last line of the commit before
    FBentFrom, FNextBent: Integer;
    // The same, when that line was the one of a merge whose edges all went to columns of others
    FMergedFrom, FNextMerged: Integer;
    // The line that is drawn
    FCells: TArray<Char>;
    FCellColors: TArray<Integer>;
    procedure Put(Place: Integer; C: Char; Color: Integer);
    function Finish: string;
    function ColumnOf(const Commit: TOid): Integer;
    function TakeColor: Integer;
    function IsSettled: Boolean;
    // Whether the edge that arrived in the column goes on to the left
    function GoesOn(Column: Integer): Boolean;
    procedure BeginCommit;
    function DrawSkip: string;
    function DrawPadding: string;
    function DrawExpansion: string;
    function DrawCommit: string;
    function DrawMerge: string;
    function DrawCollapse: string;
  public
    // Colors are the escape sequences of the columns; none for no colors
    constructor Create(const Colors: TArray<string>);
    // Goes on to the next commit. Parents are the ones that have a line.
    procedure Next(const Commit: TOid; const Parents: TArray<TOid>; Mark: Char);
    // The start of the next line, with a space at its end
    function NextLine: string;
    // The start of a line that moves nothing
    function Padding: string;
    // The characters before each line of the commit, with the ones of the colors, which git counts
    function PaddingSize: Integer;
    // Whether the line of the commit was drawn
    function IsCommitDrawn: Boolean;
    // Whether all edges are at their columns
    function IsDone: Boolean;
    // Whether NextLine draws the line of the commit
    function IsAtCommit: Boolean;
  end;

implementation

uses
  System.Math;

constructor TGraph.Create(const Colors: TArray<string>);
begin
  inherited Create;
  FColors := Colors;
  if Length(Colors) > 0 then
    FReset := #27'[m';
  FNextColor := -1;
  FNextBent := MaxInt;
  FNextMerged := MaxInt;
end;

procedure TGraph.Put(Place: Integer; C: Char; Color: Integer);
begin
  while Length(FCells) <= Place do
  begin
    FCells := FCells + [' '];
    FCellColors := FCellColors + [-1];
  end;
  FCells[Place] := C;
  FCellColors[Place] := Color;
end;

function TGraph.Finish: string;
begin
  Result := '';
  for var I := 0 to Max(High(FCells), FWidth - 1) do
    if I > High(FCells) then
      Result := Result + ' '
    else if (FCellColors[I] < 0) or (Length(FColors) = 0) then
      Result := Result + FCells[I]
    else
      Result := Result + FColors[FCellColors[I] mod Length(FColors)] + FCells[I] + FReset;
  FCells := [];
  FCellColors := [];
end;

function TGraph.ColumnOf(const Commit: TOid): Integer;
begin
  for var I := 0 to High(FColumns) do
    if FColumns[I].Commit = Commit then
      Exit(I);
  Result := -1;
end;

function TGraph.TakeColor: Integer;
begin
  Result := Max(FNextColor, 0);
end;

function TGraph.IsSettled: Boolean;
begin
  for var I := 0 to High(FPlaces) do
    if (FPlaces[I] >= 0) and (FPlaces[I] <> I div 2) then
      Exit(False);
  Result := True;
end;

procedure TGraph.Next(const Commit: TOid; const Parents: TArray<TOid>; Mark: Char);
begin
  FMark := Mark;
  FIsNew := False;
  FParents := Parents;
  FBefore := FColumns;
  FAt := ColumnOf(Commit);
  if FAt < 0 then
  begin
    var Column := Default(TGraphColumn);
    Column.Commit := Commit;
    // The first parent of a merge gets the color
    if Length(Parents) = 1 then
      Inc(FNextColor);
    Column.Color := TakeColor;
    FIsNew := True;
    FAt := Length(FBefore);
    FBefore := FBefore + [Column];
  end;
  FColumns := [];
  FLeans := False;
  FSpread := 0;
  FJoinsRight := False;
  FBentFrom := FNextBent;
  FNextBent := MaxInt;
  FMergedFrom := FNextMerged;
  FNextMerged := MaxInt;
  FOldMoved := FMoved;
  FMoved := [];
  var Places: TArray<Integer> := [];
  // The place that comes next
  var Free := 0;
  var Lead: TProc<Integer, Integer> :=
      procedure(Place, Column: Integer)
      begin
        while Length(Places) <= Place do
          Places := Places + [-1];
        Places[Place] := Column;
      end;
  var Join: TFunc<TOid, Integer, Integer> :=
      function(Id: TOid; Color: Integer): Integer
      begin
        Result := ColumnOf(Id);
        if Result >= 0 then
          Exit;
        var Column := Default(TGraphColumn);
        Column.Commit := Id;
        Column.Color := Color;
        // A commit that is awaited already keeps its color
        for var Old in FBefore do
          if Old.Commit = Id then
            Column.Color := Old.Color;
        FColumns := FColumns + [Column];
        Result := High(FColumns);
      end;
  for var I := 0 to High(FBefore) do
  begin
    if I <> FAt then
    begin
      var Column := Join(FBefore[I].Commit, FBefore[I].Color);
      // The last edge of a merge that leads to the column next to it goes right into it
      if (I = FAt + 1) and (FSpread > 0) and (Places[Free - 2] = Column) then
        FJoinsRight := True
      else
      begin
        Lead(Free, Column);
        Inc(Free, 2);
      end;
      Continue;
    end;
    var Start := Free;
    for var P := 0 to High(Parents) do
    begin
      var Known := ColumnOf(Parents[P]);
      if Length(Parents) > 1 then
        Inc(FNextColor);
      var Column := Join(Parents[P], TakeColor);
      if (P = 0) and (Length(Parents) > 1) and (Known >= 0) then
      begin
        FLeans := True;
        Lead(Free - 1, Column);
        Continue;
      end;
      Lead(Free, Column);
      // An edge to the column on the left can share its place with the next one
      if FLeans and (P < High(Parents)) and (Free >= 2) and (Places[Free - 2] = Column) then
        Continue;
      Inc(Free, 2);
    end;
    if Length(Parents) = 0 then
      Inc(Free, 2);
    FSpread := Max(Length(Parents) - 1 - Ord(FLeans), 0);
    if Free = Start then
      Inc(Free, 2);
  end;
  FPlaces := Places;
  FWidth := Max(Free, 2 * Length(FBefore));
  FExpanded := 0;
  // The lines of the commit before were not all drawn
  if FStage <> TGraphStage.Settled then
    FStage := TGraphStage.Skipping
  else
    BeginCommit;
end;

procedure TGraph.BeginCommit;
begin
  if (FSpread >= 2) and (FAt < High(FBefore)) then
    FStage := TGraphStage.Expanding
  else
    FStage := TGraphStage.CommitLine;
end;

function TGraph.IsDone: Boolean;
begin
  Result := (FStage in [TGraphStage.Settled, TGraphStage.Collapsing]) and IsSettled;
end;

function TGraph.IsCommitDrawn: Boolean;
begin
  Result := not (FStage in [TGraphStage.Skipping, TGraphStage.Expanding, TGraphStage.CommitLine]);
end;

function TGraph.IsAtCommit: Boolean;
begin
  Result := FStage = TGraphStage.CommitLine;
end;

function TGraph.Padding: string;
begin
  if FStage in [TGraphStage.Skipping, TGraphStage.Expanding] then
    Exit(NextLine);
  if FStage = TGraphStage.CommitLine then
  begin
    // git moves the columns one place here before such merges
    var Gap := Ord(FLeans and (Length(FParents) = 3));
    if (Gap > 0) and not FIsNew then
      Put(2 * FAt + 2, ' ', -1);
    for var I := 0 to High(FBefore) - Ord(FIsNew) do
      Put(2 * I + Gap * Ord(I > FAt), '|', FBefore[I].Color);
    // Nothing goes on from the lines before
    FOldMoved := [];
    FBentFrom := MaxInt;
    FMergedFrom := MaxInt;
    Exit(Finish);
  end;
  Result := DrawPadding;
end;

function TGraph.DrawSkip: string;
begin
  for var I := 0 to 2 do
    Put(I, '.', -1);
  BeginCommit;
  Result := Finish;
end;

function TGraph.PaddingSize: Integer;
begin
  Result := Length(DrawPadding);
end;

function TGraph.DrawPadding: string;
begin
  for var I := 0 to High(FColumns) do
    Put(2 * I, '|', FColumns[I].Color);
  Result := Finish;
end;

function TGraph.DrawExpansion: string;
begin
  for var I := 0 to High(FBefore) do
    if (I > FAt) and ((FExpanded > 0) or (I >= FMergedFrom)) then
      Put(2 * I + FExpanded, '\', FBefore[I].Color)
    else
      Put(2 * I, '|', FBefore[I].Color);
  Inc(FExpanded);
  if FExpanded = 2 * (FSpread - 1) then
    FStage := TGraphStage.CommitLine;
  Result := Finish;
end;

function TGraph.GoesOn(Column: Integer): Boolean;
begin
  Result := (2 * Column + 1 < Length(FOldMoved)) and
      (FOldMoved[2 * Column + 1] = Column) and (2 * Column < Length(FPlaces)) and
      (FPlaces[2 * Column] >= 0) and (FPlaces[2 * Column] < Column);
end;

function TGraph.DrawCommit: string;
begin
  for var I := 0 to High(FBefore) do
    if I = FAt then
    begin
      Put(2 * I, FMark, -1);
      // The dashes lead to the later parents
      for var J := 0 to 2 * (FSpread - 1) - 1 do
      begin
        var Color := FColumns[ColumnOf(FParents[Ord(FLeans) + J div 2 + 2])].Color;
        if J = 2 * (FSpread - 1) - 1 then
          Put(2 * I + 1 + J, '.', Color)
        else
          Put(2 * I + 1 + J, '-', Color);
      end;
    end
    else if (I > FAt) and (FSpread >= 2) then
    begin
      var Line := '\';
      if FJoinsRight then
        Line := '|';
      Put(2 * I + 2 * (FSpread - 1), Line, FBefore[I].Color);
    end
    else if (I > FAt) and (FSpread = 1) and not FJoinsRight and (I >= FBentFrom) then
      // Goes on from the line of the merge before
      Put(2 * I, '\', FBefore[I].Color)
    else if (I > FAt) and (FSpread = Ord(FJoinsRight)) and GoesOn(I) then
      Put(2 * I, '/', FBefore[I].Color)
    else
      Put(2 * I, '|', FBefore[I].Color);
  if Length(FParents) > 1 then
    FStage := TGraphStage.MergeLine
  else if IsSettled then
    FStage := TGraphStage.Settled
  else
    FStage := TGraphStage.Collapsing;
  Result := Finish;
end;

function TGraph.DrawMerge: string;
begin
  for var I := 0 to High(FBefore) do
    if I = FAt then
      for var P := Ord(FLeans) to High(FParents) do
      begin
        var Color := FColumns[ColumnOf(FParents[P])].Color;
        var Edge := P - Ord(FLeans);
        if Edge = 0 then
          Put(2 * I, '|', Color)
        else
          Put(2 * I + 2 * Edge - 1, '\', Color);
      end
    else if (I > FAt) and FJoinsRight then
      Put(2 * I + 2 * (FSpread - 1), '|', FBefore[I].Color)
    else if (I > FAt) and (FSpread > 0) then
      Put(2 * I + 2 * FSpread - 1, '\', FBefore[I].Color)
    else
      Put(2 * I, '|', FBefore[I].Color);
  if FLeans then
  begin
    // The edge to a first parent on the left goes there as far as it can
    var Target := ColumnOf(FParents[0]);
    var Place := 2 * FAt - 1;
    Put(Place, '/', FColumns[Target].Color);
    if 2 * Target + 3 < Place then
    begin
      FPlaces[Place] := -1;
      while Place > 2 * Target + 3 do
      begin
        Dec(Place, 2);
        Put(Place, '_', FColumns[Target].Color);
      end;
      FPlaces[Place] := Target;
    end;
  end;
  if IsSettled then
  begin
    FStage := TGraphStage.Settled;
    if FSpread > Ord(FJoinsRight) then
      FNextBent := FAt + 1;
    FNextMerged := FAt + 1;
  end
  else
    FStage := TGraphStage.Collapsing;
  Result := Finish;
end;

function TGraph.DrawCollapse: string;
begin
  var Moved: TArray<Integer>;
  SetLength(Moved, Length(FPlaces));
  for var I := 0 to High(Moved) do
    Moved[I] := -1;
  // Only one edge in a line can pass several columns at once, and only before others cross one
  var HasLong := False;
  for var I := 0 to High(FPlaces) do
  begin
    var Target := FPlaces[I];
    if Target < 0 then
      Continue;
    var Color := FColumns[Target].Color;
    if I = 2 * Target then
    begin
      Moved[I] := Target;
      Put(I, '|', Color);
      Continue;
    end;
    if Moved[I - 1] = Target then
      Continue;
    var Place := I - 1;
    // A column in the way is crossed
    var IsCrossing := Moved[Place] >= 0;
    if IsCrossing then
      Dec(Place);
    if Moved[Place] >= 0 then
      Continue;
    if Place = 2 * Target then
    begin
      Moved[Place] := Target;
      Put(Place, '|', Color);
      Continue;
    end;
    Put(Place, '/', Color);
    if not HasLong and (2 * Target + 3 < Place - Ord(not Odd(Place))) then
    begin
      var IsFree := True;
      for var J := 2 * Target + 3 to Place - 1 do
        if Odd(J) and (Moved[J] >= 0) then
          IsFree := False;
      if IsFree then
      begin
        HasLong := True;
        // At an even place the edge is not next to the last column yet
        if not Odd(Place) then
          Dec(Place);
        while Place > 2 * Target + 3 do
        begin
          Dec(Place, 2);
          Put(Place, '_', Color);
        end;
      end;
    end;
    HasLong := HasLong or IsCrossing;
    Moved[Place] := Target;
  end;
  FPlaces := Moved;
  FMoved := Moved;
  if IsSettled then
    FStage := TGraphStage.Settled;
  Result := Finish;
end;

function TGraph.NextLine: string;
begin
  case FStage of
    TGraphStage.Skipping: Result := DrawSkip;
    TGraphStage.Expanding: Result := DrawExpansion;
    TGraphStage.CommitLine: Result := DrawCommit;
    TGraphStage.MergeLine: Result := DrawMerge;
    TGraphStage.Collapsing: Result := DrawCollapse;
  else
    Result := DrawPadding;
  end;
end;

end.
