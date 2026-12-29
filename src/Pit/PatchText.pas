unit Pit.PatchText;

// Reads patches: the unified format with the headers of git (git-diff, "GENERATING PATCH TEXT")
// and without them, and binary patches. Lines are kept with one character for each byte.

interface

uses
  Pit.Base,
  Pit.Delta,
  System.SysUtils;

type
  EPatch = class(Exception);

  TPatchLine = record
    // ' ', '-' or '+'
    Kind: Char;
    // With the line break, if it has one
    Text: string;
    // In the patch, from 1
    Number: Integer;
  end;

  TPatchHunk = record
    OldStart, OldCount, NewStart, NewCount: Integer;
    Lines: TArray<TPatchLine>;
    // Unchanged lines at the start and at the end
    Leading, Trailing: Integer;
    // As in the patch, for the file of rejected hunks
    Source: string;
  end;

  TBinaryKind = (None, Literal, Delta);

  TBinaryPart = record
    Kind: TBinaryKind;
    Data: TBytes;
  end;

  TFilePatch = class(TRefObject)
  public
    // Without the prefix. Empty for a file that is not there
    OldName, NewName: string;
    IsNew, IsDeleted, IsRename, IsCopy: Boolean;
    // 0 when the patch does not tell
    OldMode, NewMode: Integer;
    // Percent; the dissimilarity of a rewrite when IsRewrite is set
    Score: Integer;
    IsRewrite: Boolean;
    // As in the line `index`, or empty
    OldId, NewId: string;
    // Has a line `diff --git`
    FromGit: Boolean;
    IsBinary: Boolean;
    Forward, Backward: TBinaryPart;
    Hunks: TArray<TPatchHunk>;
    Added, Deleted: Integer;
    function Name: string;
    // Swaps the old and the new side
    procedure Turn;
  end;

  TPatchSettings = record
    // Leading directories to take away
    Strip: Integer;
    // The user has said so. Else names of plain patches without a directory are taken as they are.
    StripKnown: Boolean;
    // Goes before every name, empty or with `/` at its end
    Root: string;
    Recount: Boolean;
    UnidiffZero: Boolean;
    class function Default: TPatchSettings; static;
  end;

// Raises EPatch with the message for a malformed patch
function ParsePatch(const Data: TBytes; const Settings: TPatchSettings): TArray<TFilePatch>;

// `"a\tb"` as in the headers of patches and in other listings. At moves after the name.
function UnquoteName(const Text: string; var At: Integer): string;

function EncodeBase85(const Data: TBytes): string;
// The lines of a binary patch from Old to New: the contents or a delta, whatever is shorter
function BinaryPatchText(const Old, New: TBytes): string;

implementation

uses
  Pit.Oid,
  Pit.PackWriter,
  Pit.Zlib,
  System.ZLib;

const
  Digits85 =
      '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz!#$%&()*+-;<=>?@^_`{|}~';
  NullName = '/dev/null';

class function TPatchSettings.Default: TPatchSettings;
begin
  Result := System.Default(TPatchSettings);
  Result.Strip := 1;
end;

function TFilePatch.Name: string;
begin
  Result := NewName;
  if Result = '' then
    Result := OldName;
end;

procedure TFilePatch.Turn;
begin
  var Text := OldName;
  OldName := NewName;
  NewName := Text;
  Text := OldId;
  OldId := NewId;
  NewId := Text;
  var Mode := OldMode;
  OldMode := NewMode;
  NewMode := Mode;
  var Flag := IsNew;
  IsNew := IsDeleted;
  IsDeleted := Flag;
  var Count := Added;
  Added := Deleted;
  Deleted := Count;
  var Part := Forward;
  Forward := Backward;
  Backward := Part;
  // The other way round a copy is a file that goes away, and its source stays as it is
  for var I := 0 to High(Hunks) do
  begin
    Count := Hunks[I].OldStart;
    Hunks[I].OldStart := Hunks[I].NewStart;
    Hunks[I].NewStart := Count;
    Count := Hunks[I].OldCount;
    Hunks[I].OldCount := Hunks[I].NewCount;
    Hunks[I].NewCount := Count;
    for var J := 0 to High(Hunks[I].Lines) do
      case Hunks[I].Lines[J].Kind of
        '+': Hunks[I].Lines[J].Kind := '-';
        '-': Hunks[I].Lines[J].Kind := '+';
      end;
  end;
end;

{ Base 85 }

function EncodeBase85(const Data: TBytes): string;
begin
  Result := '';
  var At := 0;
  while At < Length(Data) do
  begin
    var Value: Int64 := 0;
    for var I := 0 to 3 do
    begin
      Value := Value * 256;
      if At + I < Length(Data) then
        Value := Value + Data[At + I];
    end;
    var Group := '';
    for var I := 1 to 5 do
    begin
      Group := Digits85[Integer(Value mod 85) + 1] + Group;
      Value := Value div 85;
    end;
    Result := Result + Group;
    Inc(At, 4);
  end;
end;

function DecodeBase85(const Text: string; Count: Integer; out Data: TBytes): Boolean;
begin
  Data := [];
  if (Length(Text) mod 5 <> 0) or (Length(Text) div 5 * 4 < Count) then
    Exit(False);
  SetLength(Data, Length(Text) div 5 * 4);
  for var Group := 0 to Length(Text) div 5 - 1 do
  begin
    var Value: Int64 := 0;
    for var I := 1 to 5 do
    begin
      var Digit := Pos(Text[Group * 5 + I], Digits85);
      if Digit = 0 then
        Exit(False);
      Value := Value * 85 + Digit - 1;
    end;
    if Value > $FFFFFFFF then
      Exit(False);
    for var I := 3 downto 0 do
    begin
      Data[Group * 4 + I] := Integer(Value and 255);
      Value := Value shr 8;
    end;
  end;
  SetLength(Data, Count);
  Result := True;
end;

function PartText(const Name: string; Size: Integer; const Data: TBytes): string;
const
  LineSize = 52;
begin
  Result := Name + ' ' + Size.ToString + NewLine;
  var At := 0;
  while At < Length(Data) do
  begin
    var Part := Copy(Data, At, LineSize);
    var Mark := Chr(Ord('A') + Length(Part) - 1);
    if Length(Part) > 26 then
      Mark := Chr(Ord('a') + Length(Part) - 27);
    Result := Result + Mark + EncodeBase85(Part) + NewLine;
    Inc(At, LineSize);
  end;
  Result := Result + NewLine;
end;

// The second byte tells the level. git has the one of the lowest there.
function Compressed(const Data: TBytes): TBytes;
begin
  ZCompress(Data, Result);
  Result[1] := $01;
end;

function BinaryPatchText(const Old, New: TBytes): string;
  function Side(const Source, Target: TBytes): string;
  begin
    var Whole := Compressed(Target);
    if (Length(Source) > 0) and (Length(Target) > 0) then
    begin
      var Delta := MakeDelta(Source, Target, Length(Whole));
      if Length(Delta) > 0 then
      begin
        var Smaller := Compressed(Delta);
        if Length(Smaller) < Length(Whole) then
          Exit(PartText('delta', Length(Delta), Smaller));
      end;
    end;
    Result := PartText('literal', Length(Target), Whole);
  end;

begin
  Result := 'GIT binary patch' + NewLine + Side(Old, New) + Side(New, Old);
end;

{ Names }

function UnquoteName(const Text: string; var At: Integer): string;
begin
  // The bytes of the escapes are UTF-8 together
  var Bytes := TByteBuilder.Create;
  Inc(At);
  while (At <= Length(Text)) and (Text[At] <> '"') do
  begin
    var C := Text[At];
    if (C = '\') and (At < Length(Text)) then
    begin
      Inc(At);
      C := Text[At];
      case C of
        'a': Bytes.AddByte(7);
        'b': Bytes.AddByte(8);
        't': Bytes.AddByte(9);
        'n': Bytes.AddByte(10);
        'v': Bytes.AddByte(11);
        'f': Bytes.AddByte(12);
        'r': Bytes.AddByte(13);
        '0', '1', '2', '3':
        begin
          Bytes.AddByte(OctalToInt(Copy(Text, At, 3)));
          Inc(At, 2);
        end;
      else
        Bytes.AddByte(Ord(C));
      end;
    end
    else if C < #256 then
      Bytes.AddByte(Ord(C))
    else
      Bytes.AddText(C);
    Inc(At);
  end;
  Inc(At);
  Result := TextOf(Bytes.ToBytes);
end;

function Decode(const Text: string): string;
begin
  Result := TextOf(FromLossless(Text, False));
end;

type
  TPatchReader = class(TRefObject)
  private
    FLines: TArray<string>;
    FAt: Integer;
    FSettings: TPatchSettings;
    function Line: string;
    function StripName(const Name: string; IsPlain: Boolean = False): string;
    // A name of a header after `--- ` and the like. Stops at a tab
    function ReadName(const Text: string): string;
    function IsHunk(const Text: string): Boolean;
    procedure ReadGitHeader(const Item: TFilePatch);
    function ReadPlainHeader(const Item: TFilePatch): Boolean;
    procedure ReadHunks(const Item: TFilePatch);
    procedure ReadBinary(const Item: TFilePatch);
    function ReadBinaryPart(out Part: TBinaryPart): Boolean;
  public
    constructor Create(const Data: TBytes; const Settings: TPatchSettings);
    function ReadAll: TArray<TFilePatch>;
  end;

constructor TPatchReader.Create(const Data: TBytes; const Settings: TPatchSettings);
begin
  inherited Create;
  FSettings := Settings;
  var Text := ToLossless(Data, False);
  if Text = '' then
    Exit;
  FLines := Text.Split([NewLine]);
  for var I := 0 to High(FLines) - 1 do
    FLines[I] := FLines[I] + NewLine;
  if FLines[High(FLines)] = '' then
    SetLength(FLines, Length(FLines) - 1);
end;

function TPatchReader.Line: string;
begin
  if FAt > High(FLines) then
    Exit('');
  Result := FLines[FAt];
end;

function TPatchReader.StripName(const Name: string; IsPlain: Boolean): string;
begin
  Result := Name;
  if IsPlain and not FSettings.StripKnown and not Name.Contains('/') then
    Exit(FSettings.Root + Name);
  for var I := 1 to FSettings.Strip do
  begin
    var Slash := Result.IndexOf('/');
    if Slash < 0 then
      Exit('');
    Result := Result.Substring(Slash).TrimLeft(['/']);
  end;
  if Result <> '' then
    Result := FSettings.Root + Result;
end;

function TPatchReader.ReadName(const Text: string): string;
begin
  var Name := Text.TrimRight([#10, #13]);
  if Name.StartsWith('"') then
  begin
    var At := 1;
    Exit(UnquoteName(Name, At));
  end;
  var Tab := Name.IndexOf(#9);
  if Tab >= 0 then
    Name := Name.Substring(0, Tab);
  Result := Decode(Name);
end;

function TPatchReader.IsHunk(const Text: string): Boolean;
begin
  Result := Text.StartsWith('@@ -');
end;

// The name when both sides of `diff --git a/x b/x` have the same one
function CommonName(const Reader: TPatchReader; const Text: string): string;
begin
  var Rest := Text.TrimRight([#10, #13]);
  if Rest.Contains('"') then
  begin
    var First := '';
    var At := 1;
    if Rest.StartsWith('"') then
    begin
      First := UnquoteName(Rest, At);
      Rest := Copy(Rest, At + 1, Length(Rest));
    end
    else
    begin
      At := Rest.IndexOf(' "');
      First := Decode(Rest.Substring(0, At));
      Rest := Rest.Substring(At + 1);
    end;
    var Second := Decode(Rest);
    At := 1;
    if Rest.StartsWith('"') then
      Second := UnquoteName(Rest, At);
    First := Reader.StripName(First);
    if First = Reader.StripName(Second) then
      Exit(First);
    Exit('');
  end;
  // A name can have spaces: the one where both are equal is right
  for var I := 1 to Length(Rest) do
    if Rest[I] = ' ' then
    begin
      var First := Reader.StripName(Decode(Copy(Rest, 1, I - 1)));
      if (First <> '') and (First = Reader.StripName(Decode(Copy(Rest, I + 1, Length(Rest))))) then
        Exit(First);
    end;
  Result := '';
end;

procedure TPatchReader.ReadGitHeader(const Item: TFilePatch);
begin
  Item.FromGit := True;
  var Common := CommonName(Self, Line.Substring(Length('diff --git ')));
  Inc(FAt);
  var OldKnown := False;
  var NewKnown := False;
  while FAt <= High(FLines) do
  begin
    var Text := Line.TrimRight([#10, #13]);
    if Text.StartsWith('--- ') then
    begin
      var Name := ReadName(Text.Substring(4));
      if Name <> NullName then
        Item.OldName := StripName(Name);
      if not Item.IsNew or (Name <> NullName) then
        OldKnown := True;
      if Name = NullName then
        OldKnown := True;
    end
    else if Text.StartsWith('+++ ') then
    begin
      var Name := ReadName(Text.Substring(4));
      if Name <> NullName then
        Item.NewName := StripName(Name);
      NewKnown := True;
    end
    else if Text.StartsWith('old mode ') then
      Item.OldMode := OctalToInt(Text.Substring(9))
    else if Text.StartsWith('new mode ') then
      Item.NewMode := OctalToInt(Text.Substring(9))
    else if Text.StartsWith('deleted file mode ') then
    begin
      Item.IsDeleted := True;
      Item.OldMode := OctalToInt(Text.Substring(18));
    end
    else if Text.StartsWith('new file mode ') then
    begin
      Item.IsNew := True;
      Item.NewMode := OctalToInt(Text.Substring(14));
    end
    else if Text.StartsWith('copy from ') or Text.StartsWith('rename from ') then
    begin
      Item.IsCopy := Text.StartsWith('copy');
      Item.IsRename := not Item.IsCopy;
      Item.OldName := FSettings.Root + ReadName(Text.Substring(Text.IndexOf(' from ') + 6));
      OldKnown := True;
    end
    else if Text.StartsWith('copy to ') or Text.StartsWith('rename to ') then
    begin
      Item.NewName := FSettings.Root + ReadName(Text.Substring(Text.IndexOf(' to ') + 4));
      NewKnown := True;
    end
    else if Text.StartsWith('similarity index ') then
      Item.Score := StrToIntDef(Text.Substring(17).TrimRight(['%']), 0)
    else if Text.StartsWith('dissimilarity index ') then
    begin
      Item.Score := StrToIntDef(Text.Substring(20).TrimRight(['%']), 0);
      Item.IsRewrite := True;
    end
    else if Text.StartsWith('index ') then
    begin
      var Words := Text.Substring(6).Split([' ']);
      var Dots := Words[0].IndexOf('..');
      if Dots > 0 then
      begin
        Item.OldId := Words[0].Substring(0, Dots);
        Item.NewId := Words[0].Substring(Dots + 2);
      end;
      if Length(Words) > 1 then
      begin
        Item.OldMode := OctalToInt(Words[1]);
        Item.NewMode := Item.OldMode;
      end;
    end
    else
      Break;
    Inc(FAt);
  end;
  if not OldKnown and not Item.IsNew then
    Item.OldName := Common;
  if not NewKnown and not Item.IsDeleted then
    Item.NewName := Common;
  if Item.IsNew then
    Item.OldName := '';
  if Item.IsDeleted then
    Item.NewName := '';
  if (Item.OldName = '') and not Item.IsNew or (Item.NewName = '') and not Item.IsDeleted then
  begin
    var Plural: string := 's';
    if FSettings.Strip = 1 then
      Plural := '';
    raise EPatch.CreateFmt(
      'git diff header lacks filename information when removing %d leading pathname ' +
          'component%s (line %d)',
      [FSettings.Strip, Plural, FAt + 1]
    );
  end;
end;

// The time in a header that stands for no file: 1970-01-01
function IsEpoch(const Text: string): Boolean;
begin
  var Tab := Text.IndexOf(#9);
  if Tab < 0 then
    Exit(False);
  var Stamp := Text.Substring(Tab + 1).Trim;
  Result := Stamp.StartsWith('1970-01-01 00:00:00') and
      (Stamp.EndsWith('+0000') or not Stamp.Contains(' +') and not Stamp.Contains(' -'));
end;

function TPatchReader.ReadPlainHeader(const Item: TFilePatch): Boolean;
begin
  if (FAt + 2 > High(FLines)) or not Line.StartsWith('--- ') or
      not FLines[FAt + 1].StartsWith('+++ ') or not IsHunk(FLines[FAt + 2]) then
    Exit(False);
  var OldText := Line.Substring(4);
  var NewText := FLines[FAt + 1].Substring(4);
  var OldName := ReadName(OldText);
  var NewName := ReadName(NewText);
  if OldName = NullName then
  begin
    Item.IsNew := True;
    Item.NewName := StripName(NewName, True);
  end
  else if NewName = NullName then
  begin
    Item.IsDeleted := True;
    Item.OldName := StripName(OldName, True);
  end
  else
  begin
    OldName := StripName(OldName, True);
    NewName := StripName(NewName, True);
    // The name of the file is the one without the ending of a backup
    var Name := OldName;
    if (Name = '') or (NewName <> '') and (Length(NewName) < Length(OldName)) then
      Name := NewName;
    if IsEpoch(OldText) then
    begin
      Item.IsNew := True;
      Item.NewName := Name;
    end
    else if IsEpoch(NewText) then
    begin
      Item.IsDeleted := True;
      Item.OldName := Name;
    end
    else
    begin
      Item.OldName := Name;
      Item.NewName := Name;
    end;
  end;
  if Item.Name = '' then
    raise EPatch.CreateFmt('unable to find filename in patch at line %d', [FAt + 1]);
  Inc(FAt, 2);
  Result := True;
end;

// `12,3` or `12`
function ReadRange(const Text: string; out Start, Count: Integer): Boolean;
begin
  var Parts := Text.Split([',']);
  Count := 1;
  Result := TryStrToInt(Parts[0], Start) and (Length(Parts) <= 2);
  if Result and (Length(Parts) = 2) then
    Result := TryStrToInt(Parts[1], Count);
end;

procedure TPatchReader.ReadHunks(const Item: TFilePatch);
begin
  var Hunks := TVec<TPatchHunk>.Create;
  while IsHunk(Line) do
  begin
    var Hunk := Default(TPatchHunk);
    var Words := Line.Split([' ']);
    if (Length(Words) < 4) or not ReadRange(Words[1].Substring(1), Hunk.OldStart, Hunk.OldCount) or
        not ReadRange(Words[2].Substring(1), Hunk.NewStart, Hunk.NewCount) then
      raise EPatch.CreateFmt('corrupt patch at line %d', [FAt + 1]);
    var Source := TStringBuilder.Create(Line);
    Inc(FAt);
    var OldLeft := Hunk.OldCount;
    var NewLeft := Hunk.NewCount;
    if FSettings.Recount then
    begin
      OldLeft := High(Integer);
      NewLeft := High(Integer);
    end;
    var Lines := TVec<TPatchLine>.Create;
    var IsChanged := False;
    while (FAt <= High(FLines)) and ((OldLeft > 0) or (NewLeft > 0)) do
    begin
      var Text := Line;
      var Entry := Default(TPatchLine);
      Entry.Number := FAt + 1;
      Entry.Kind := Text[1];
      Entry.Text := Copy(Text, 2, Length(Text));
      // Some mail programs take away the space of an empty line
      if (Text[1] = #10) and not FSettings.Recount or
          (Text[1] = #10) and (FAt < High(FLines)) and
          CharInSet(FLines[FAt + 1][1], [' ', '+', '-']) and
          not FLines[FAt + 1].StartsWith('-- ') then
      begin
        Entry.Kind := ' ';
        Entry.Text := Text;
      end;
      if FSettings.Recount and
          (Text.StartsWith('-- '#10) or
          Text.StartsWith('--- ') and (FAt < High(FLines)) and
          FLines[FAt + 1].StartsWith('+++ ')) then
        Break;
      case Entry.Kind of
        ' ':
        begin
          Dec(OldLeft);
          Dec(NewLeft);
          if not IsChanged then
            Inc(Hunk.Leading);
          Inc(Hunk.Trailing);
        end;
        '-':
        begin
          Dec(OldLeft);
          IsChanged := True;
          Hunk.Trailing := 0;
          Inc(Item.Deleted);
        end;
        '+':
        begin
          Dec(NewLeft);
          IsChanged := True;
          Hunk.Trailing := 0;
          Inc(Item.Added);
        end;
        '\':
        begin
          if Lines.Count > 0 then
          begin
            var Previous := Lines.Last;
            Previous.Text := Chomp(Previous.Text);
            Lines[Lines.Count - 1] := Previous;
          end;
          Source.Append(Text);
          Inc(FAt);
          Continue;
        end;
      else
        if FSettings.Recount then
          Break;
        raise EPatch.CreateFmt('corrupt patch at line %d', [FAt + 1]);
      end;
      if (OldLeft < 0) or (NewLeft < 0) then
        raise EPatch.CreateFmt('corrupt patch at line %d', [FAt + 1]);
      Lines.Add(Entry);
      Source.Append(Text);
      Inc(FAt);
    end;
    if (Lines.Count = 0) or
        not FSettings.Recount and ((OldLeft > 0) or (NewLeft > 0)) then
      raise EPatch.CreateFmt('corrupt patch at line %d', [FAt + 1]);
    // After the last line, whose line break it takes away
    if (FAt <= High(FLines)) and Line.StartsWith('\ ') then
    begin
      var Previous := Lines.Last;
      Previous.Text := Chomp(Previous.Text);
      Lines[Lines.Count - 1] := Previous;
      Source.Append(Line);
      Inc(FAt);
    end;
    Hunk.Lines := Lines.ToArray;
    if FSettings.Recount then
    begin
      Hunk.OldCount := 0;
      Hunk.NewCount := 0;
      for var Entry in Hunk.Lines do
      begin
        if Entry.Kind <> '+' then
          Inc(Hunk.OldCount);
        if Entry.Kind <> '-' then
          Inc(Hunk.NewCount);
      end;
    end;
    Hunk.Source := Source.ToString;
    Source.Free;
    Hunks.Add(Hunk);
  end;
  Item.Hunks := Hunks.ToArray;
end;

function TPatchReader.ReadBinaryPart(out Part: TBinaryPart): Boolean;
begin
  Part := Default(TBinaryPart);
  var Words := Line.TrimRight([#10, #13]).Split([' ']);
  var Size: Integer;
  if (Length(Words) <> 2) or not TryStrToInt(Words[1], Size) then
    Exit(False);
  case Words[0] of
    'literal': Part.Kind := TBinaryKind.Literal;
    'delta': Part.Kind := TBinaryKind.Delta;
  else
    Exit(False);
  end;
  Inc(FAt);
  var Data := TByteBuilder.Create;
  while (FAt <= High(FLines)) and (Line.TrimRight([#10, #13]) <> '') do
  begin
    var Text := Line.TrimRight([#10, #13]);
    var Count := 0;
    case Text[1] of
      'A'..'Z': Count := Ord(Text[1]) - Ord('A') + 1;
      'a'..'z': Count := Ord(Text[1]) - Ord('a') + 27;
    end;
    var Bytes: TBytes;
    if (Count = 0) or not DecodeBase85(Text.Substring(1), Count, Bytes) then
      raise EPatch.CreateFmt('corrupt binary patch at line %d: %s', [FAt + 1, Text]);
    Data.Add(Bytes);
    Inc(FAt);
  end;
  Inc(FAt);
  try
    ZDecompress(Data.ToBytes, Part.Data);
  except
    on E: Exception do
      raise EPatch.CreateFmt('corrupt binary patch at line %d: %s', [FAt, '']);
  end;
  if Length(Part.Data) <> Size then
    raise EPatch.CreateFmt('corrupt binary patch at line %d: %s', [FAt, '']);
  Result := True;
end;

procedure TPatchReader.ReadBinary(const Item: TFilePatch);
begin
  Item.IsBinary := True;
  Inc(FAt);
  if not ReadBinaryPart(Item.Forward) then
    raise EPatch.CreateFmt('unrecognized binary patch at line %d', [FAt + 1]);
  ReadBinaryPart(Item.Backward);
end;

function TPatchReader.ReadAll: TArray<TFilePatch>;
begin
  var Found := TVec<TFilePatch>.Create;
  while FAt <= High(FLines) do
  begin
    var Item := TFilePatch.Create;
    if Line.StartsWith('diff --git ') then
      ReadGitHeader(Item)
    else if IsHunk(Line) and (Found.Count = 0) then
      raise EPatch.CreateFmt(
        'patch fragment without header at line %d: %s',
        [FAt + 1, Chomp(Line)]
      )
    else if not ReadPlainHeader(Item) then
    begin
      Inc(FAt);
      Continue;
    end;
    var Start := FAt;
    ReadHunks(Item);
    if (Length(Item.Hunks) = 0) and Line.StartsWith('GIT binary patch') then
      ReadBinary(Item)
    else if (Length(Item.Hunks) = 0) and
        (Line.StartsWith('Binary files ') or Line.StartsWith('Files ')) and
        Line.TrimRight.EndsWith(' differ') then
    begin
      Item.IsBinary := True;
      Inc(FAt);
    end;
    // Without a change the names are all there is
    if (Start = FAt) and not Item.IsNew and not Item.IsDeleted and not Item.IsRename and
        not Item.IsCopy and (Item.OldMode = Item.NewMode) then
      raise EPatch.CreateFmt('patch with only garbage at line %d', [Start + 1]);
    Found.Add(Item);
  end;
  Result := Found.ToArray;
end;

function ParsePatch(const Data: TBytes; const Settings: TPatchSettings): TArray<TFilePatch>;
begin
  Result := TPatchReader.Create(Data, Settings).ReadAll;
end;

end.
