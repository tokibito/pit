unit Pit.Combined;

// Differences between a merged file and its versions in the parents (git-diff, "Combined diff
// format"), as `diff --cc` shows them.

interface

uses
  Pit.Base,
  Pit.Oid,
  Pit.Patch,
  Pit.Repo,
  System.SysUtils;

type
  TParentFile = record
    Mode: Integer;
    Id: TOid;
    Data: TBytes;
  end;

// Shows the file unless every change was taken over from one of the parents. NewId is zero for a
// file of the work tree.
procedure ShowCombined(
  const Repo: TRepo;
  const Path: string;
  const Parents: TArray<TParentFile>;
  NewMode: Integer;
  const NewId: TOid;
  const NewData: TBytes
); overload;
procedure ShowCombined(
  const Repo: TRepo;
  const Path: string;
  const Parents: TArray<TParentFile>;
  NewMode: Integer;
  const NewId: TOid;
  const NewData: TBytes;
  const Options: TShowOptions
); overload;

implementation

uses
  Pit.Diff,
  Pit.Drivers,
  Pit.Output,
  System.Math;

type
  // A line that some parents had before a line of the result
  TLostLine = record
    Text: TBytes;
    Key: string;
    // One bit for each parent
    Parents: Integer;
  end;

  TResultLine = record
    // The parents that do not have the line
    Missing: Integer;
    Lost: TArray<TLostLine>;
    // The number of the line of each parent that comes next
    Next: TArray<Integer>;
  end;

// Adds the lines another parent has lost at the same place. Lines both have lost become one.
function JoinLost(const Old: TArray<TLostLine>; const New: TArray<TLostLine>): TArray<TLostLine>;
begin
  if Length(Old) = 0 then
    Exit(New);
  if Length(New) = 0 then
    Exit(Old);
  // The longest common sequence
  var Sizes: TArray<TArray<Integer>>;
  SetLength(Sizes, Length(Old) + 1);
  for var I := 0 to Length(Old) do
    SetLength(Sizes[I], Length(New) + 1);
  for var I := High(Old) downto 0 do
    for var J := High(New) downto 0 do
      if Old[I].Key = New[J].Key then
        Sizes[I][J] := Sizes[I + 1][J + 1] + 1
      else
        Sizes[I][J] := Max(Sizes[I + 1][J], Sizes[I][J + 1]);
  var Joined := TVec<TLostLine>.Create;
  var I := 0;
  var J := 0;
  while (I < Length(Old)) or (J < Length(New)) do
    if (I < Length(Old)) and (J < Length(New)) and (Old[I].Key = New[J].Key) then
    begin
      var Item := Old[I];
      Item.Parents := Item.Parents or New[J].Parents;
      Joined.Add(Item);
      Inc(I);
      Inc(J);
    end
    else if (J = Length(New)) or (I < Length(Old)) and (Sizes[I + 1][J] >= Sizes[I][J + 1]) then
    begin
      Joined.Add(Old[I]);
      Inc(I);
    end
    else
    begin
      Joined.Add(New[J]);
      Inc(J);
    end;
  Result := Joined.ToArray;
end;

function IsChanged(const Line: TResultLine): Boolean;
begin
  Result := (Line.Missing <> 0) or (Length(Line.Lost) > 0);
end;

// A range of changed lines is left out when it is as in one parent: when all changes in it are
// against the same parents, and not against all of them
function IsInteresting(const Lines: TArray<TResultLine>; First, Last, AllParents: Integer): Boolean;
begin
  var Same := 0;
  for var I := First to Last do
  begin
    if Lines[I].Missing <> 0 then
    begin
      if Same = 0 then
        Same := Lines[I].Missing;
      if (Same <> Lines[I].Missing) or (Same = AllParents) then
        Exit(True);
    end;
    for var Lost in Lines[I].Lost do
    begin
      if Same = 0 then
        Same := Lost.Parents;
      if (Same <> Lost.Parents) or (Same = AllParents) then
        Exit(True);
    end;
  end;
  Result := False;
end;

// In this format git shows at most 40 characters, and never the last one
function ShortHeading(const Heading: string): string;
begin
  Result := Copy(Heading, 1, 41).TrimRight;
  Result := Copy(Result, 1, Length(Result) - 1);
end;

procedure ShowConverted(
  const Repo: TRepo;
  const Path: string;
  const Parents: TArray<TParentFile>;
  NewMode: Integer;
  const NewId: TOid;
  const NewData: TBytes;
  const Driver: TDiffDriver;
  const Options: TShowOptions
);
begin
  var Context := Options.Context;
  var Count := Length(Parents);
  var AllParents := 1 shl Count - 1;
  var Utf8 := IsUtf8(NewData);
  var HasBinary := (Driver.TextConv = '') and Driver.IsBinary(NewData);
  for var Parent in Parents do
  begin
    Utf8 := Utf8 and IsUtf8(Parent.Data);
    HasBinary := HasBinary or (Driver.TextConv = '') and Driver.IsBinary(Parent.Data);
  end;

  var NewLines := TTextLines.Create(NewData, Utf8);
  // One more for what is lost at the end
  var Lines: TArray<TResultLine>;
  SetLength(Lines, NewLines.Count + 1);
  for var I := 0 to High(Lines) do
    SetLength(Lines[I].Next, Count);
  if not HasBinary then
    for var P := 0 to Count - 1 do
    begin
      var Diff := CompareTexts(Parents[P].Data, NewData, Options.Settings);
      var OldAt := 0;
      var NewAt := 0;
      var H := 0;
      while NewAt < Length(Lines) do
      begin
        Lines[NewAt].Next[P] := OldAt;
        if (H < Length(Diff.Hunks)) and (Diff.Hunks[H].NewStart = NewAt) then
        begin
          var Hunk := Diff.Hunks[H];
          Inc(H);
          var Lost: TArray<TLostLine> := [];
          for var I := Hunk.OldStart to Hunk.OldStart + Hunk.OldCount - 1 do
          begin
            var Item := Default(TLostLine);
            Item.Text := Diff.OldLines.LineBytes(I);
            Item.Key := Chomp(Diff.OldLines.LineText(I));
            Item.Parents := 1 shl P;
            Lost := Lost + [Item];
          end;
          Lines[NewAt].Lost := JoinLost(Lines[NewAt].Lost, Lost);
          Inc(OldAt, Hunk.OldCount);
          if Hunk.NewCount > 0 then
          begin
            for var I := 0 to Hunk.NewCount - 1 do
            begin
              Lines[NewAt + I].Missing := Lines[NewAt + I].Missing or 1 shl P;
              Lines[NewAt + I].Next[P] := OldAt;
              if I = 0 then
                Lines[NewAt].Next[P] := OldAt - Hunk.OldCount;
            end;
            Inc(NewAt, Hunk.NewCount);
            Continue;
          end;
        end;
        Inc(NewAt);
        Inc(OldAt);
      end;
    end;

  // Groups of changes with their context
  var Starts := TVec<Integer>.Create;
  var Stops := TVec<Integer>.Create;
  var At := 0;
  while At < Length(Lines) do
  begin
    if not IsChanged(Lines[At]) then
    begin
      Inc(At);
      Continue;
    end;
    // Changes with little between them belong together
    var Last := At;
    var Next := At + 1;
    while (Next < Length(Lines)) and
        (Next - Last - Ord(Lines[Last].Missing <> 0) < Context) do
    begin
      if IsChanged(Lines[Next]) then
        Last := Next;
      Inc(Next);
    end;
    if Options.AllCombined or IsInteresting(Lines, At, Last, AllParents) then
    begin
      Starts.Add(At);
      // Lines that are gone come before the line they are at
      Stops.Add(Last + Ord(Lines[Last].Missing <> 0));
    end;
    At := Last + 1;
  end;

  var ModesDiffer := False;
  for var Parent in Parents do
    ModesDiffer := ModesDiffer or (Parent.Mode <> NewMode);
  // A file of the work tree is always named
  if (Starts.Count = 0) and not ModesDiffer and not HasBinary and not NewId.IsZero then
    Exit;

  var EmitMeta: TProc<string> :=
      procedure(Text: string)
      begin
        EmitLine(Options.Paint('diff.meta', Text));
      end;
  var IdText: TFunc<TOid, string> :=
      function(Id: TOid): string
      begin
        if Options.FullIndex then
          Result := Id.ToHex
        else
          Result := ShownId(Repo, Options, Id);
      end;
  if Options.AllCombined then
    EmitMeta('diff --combined ' + Options.NameText(Path))
  else
    EmitMeta('diff --cc ' + Options.NameText(Path));
  var Ids := '';
  var Modes := '';
  for var Parent in Parents do
  begin
    if Ids <> '' then
    begin
      Ids := Ids + ',';
      Modes := Modes + ',';
    end;
    Ids := Ids + IdText(Parent.Id);
    Modes := Modes + IntToOctal(Parent.Mode).PadLeft(6, '0');
  end;
  EmitMeta('index ' + Ids + '..' + IdText(NewId));
  if ModesDiffer then
  begin
    var IsAdded := True;
    for var Parent in Parents do
      IsAdded := IsAdded and (Parent.Mode = 0);
    if IsAdded then
      EmitMeta('new file mode ' + IntToOctal(NewMode))
    else if NewMode = 0 then
      EmitMeta('deleted file mode ' + Modes)
    else
      EmitMeta('mode ' + Modes + '..' + IntToOctal(NewMode));
  end;
  if HasBinary then
  begin
    EmitLine('Binary files differ');
    Exit;
  end;
  var IsNew := True;
  for var Parent in Parents do
    IsNew := IsNew and (Parent.Mode = 0);
  if IsNew then
    EmitMeta('--- /dev/null')
  else
    EmitMeta('--- ' + QuotePath(Options.OldPrefix + Path));
  if NewMode = 0 then
    EmitMeta('+++ /dev/null')
  else
    EmitMeta('+++ ' + QuotePath(Options.NewPrefix + Path));

  var Target := TByteBuilder.Create;
  var AddLine: TProc<string, TBytes> :=
      procedure(Marks: string; Text: TBytes)
      begin
        var Slot := 'diff.context';
        if Marks.Contains('-') then
          Slot := 'diff.old'
        else if Marks.Contains('+') then
          Slot := 'diff.new';
        if Options.Colors = nil then
          AddPainted(Target, Marks, '', Text)
        else
          AddPainted(Target, Options.Colors.Start(Slot) + Marks, Options.Colors.Stop, Text);
        if (Length(Text) = 0) or (Text[High(Text)] <> 10) then
          // This format does not tell that the file has no line break at its end
          Target.AddText(NewLine);
      end;
  var I := 0;
  while I < Starts.Count do
  begin
    var Last := I;
    while (Last + 1 < Starts.Count) and (Starts[Last + 1] - Stops[Last] <= 2 * Context) do
      Inc(Last);
    var First := Max(Starts[I] - Context, 0);
    var Stop := Min(Stops[Last] + Context, NewLines.Count);
    var Fence := StringOfChar('@', Count + 1);
    var Header := Fence;
    for var P := 0 to Count - 1 do
    begin
      // The lines of the parent in this part: the common ones and the lost ones
      var Size := 0;
      for var L := First to Min(Stop, Length(Lines) - 1) do
      begin
        if (L < Stop) or (Stop = NewLines.Count) then
          for var Lost in Lines[L].Lost do
            if Lost.Parents and (1 shl P) <> 0 then
              Inc(Size);
        if (L < Stop) and (Lines[L].Missing and (1 shl P) = 0) then
          Inc(Size);
      end;
      Header := Header + ' -' + (Lines[First].Next[P] + 1).ToString + ',' +
          Size.ToString;
    end;
    var NewSize := Stop - First;
    Header := Header + ' +' + (First + 1).ToString + ',' + NewSize.ToString + ' ' +
        Fence;
    var Heading := HeadingBefore(NewLines, First, Driver.Heading);
    Target.AddText(Options.Paint('diff.frag', Header));
    if Heading <> '' then
      Target.Add(FromLossless(ShortHeading(Heading), Utf8));
    Target.AddByte(10);
    for var L := First to Min(Stop, Length(Lines) - 1) do
    begin
      // Lines that are gone before the first line of the context are counted, but git does not
      // show them
      if ((L < Stop) or (Stop = NewLines.Count)) and ((L > First) or (L >= Starts[I])) then
        for var Lost in Lines[L].Lost do
        begin
          var Marks := '';
          for var P := 0 to Count - 1 do
            if Lost.Parents and (1 shl P) <> 0 then
              Marks := Marks + '-'
            else
              Marks := Marks + ' ';
          AddLine(Marks, Lost.Text);
        end;
      if L >= Stop then
        Break;
      var Marks := '';
      for var P := 0 to Count - 1 do
        if Lines[L].Missing and (1 shl P) <> 0 then
          Marks := Marks + '+'
        else
          Marks := Marks + ' ';
      AddLine(Marks, NewLines.LineBytes(L));
    end;
    I := Last + 1;
  end;
  EmitBytes(Target.ToBytes);
end;

procedure ShowCombined(
  const Repo: TRepo;
  const Path: string;
  const Parents: TArray<TParentFile>;
  NewMode: Integer;
  const NewId: TOid;
  const NewData: TBytes
);
begin
  ShowCombined(Repo, Path, Parents, NewMode, NewId, NewData, TShowOptions.Default);
end;

procedure ShowCombined(
  const Repo: TRepo;
  const Path: string;
  const Parents: TArray<TParentFile>;
  NewMode: Integer;
  const NewId: TOid;
  const NewData: TBytes;
  const Options: TShowOptions
);
begin
  var Driver := DiffDriverOf(Repo, Path);
  if Driver.TextConv = '' then
  begin
    ShowConverted(Repo, Path, Parents, NewMode, NewId, NewData, Driver, Options);
    Exit;
  end;
  var Texts := Copy(Parents);
  for var I := 0 to High(Texts) do
    if Texts[I].Mode <> 0 then
      Texts[I].Data := ConvertToText(Repo, Driver, Texts[I].Data, Texts[I].Id);
  var Text := NewData;
  if NewMode <> 0 then
    Text := ConvertToText(Repo, Driver, Text, NewId);
  ShowConverted(Repo, Path, Texts, NewMode, NewId, Text, Driver, Options);
end;

end.
