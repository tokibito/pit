unit Pit.Blame;

// The commands blame and annotate: which commit each line of a file comes from.

interface

procedure RegisterBlame;

implementation

uses
  Pit.Base,
  Pit.Changes,
  Pit.Color,
  Pit.Command,
  Pit.Config,
  Pit.DateFormat,
  Pit.Dates,
  Pit.Diff,
  Pit.DiffOptions,
  Pit.Drivers,
  Pit.Files,
  Pit.History,
  Pit.Index,
  Pit.Input,
  Pit.LineRange,
  Pit.MailMap,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.Pager,
  Pit.Patch,
  Pit.PathSpec,
  Pit.Repo,
  Pit.Revisions,
  Pit.RevWalk,
  Pit.TextWidth,
  Pit.WorkTree,
  System.Generics.Collections,
  System.Generics.Defaults,
  System.Math,
  System.SysUtils;

type
  // A file of a commit
  TOrigin = class(TRefObject)
  public
    // nil for what is not committed
    Commit: TCommit;
    Path: string;
    // Zero for a file of the work tree
    Blob: TOid;
    Lines: TTextLines;
    // The file of the parent it was compared with last, for `previous`
    Previous: TOrigin;
    IsBoundary: Boolean;
    IsShown: Boolean;
  end;

  // Lines that come from the same place
  TBlock = record
    // In the final text, from 0
    Start, Count: Integer;
    Origin: TOrigin;
    // In the origin
    Source: Integer;
    // The origin did it
    IsDone: Boolean;
    IsIgnored, IsUnknown: Boolean;
  end;

  TBlamer = class(TRefObject)
  private
    FRepo: TRepo;
    FSettings: TDiffSettings;
    FBlocks: TArray<TBlock>;
    FOrigins: TDictionary<string, TOrigin>;
    // The commits that are not looked at
    FHidden: THashSet<TOid>;
    FIgnored: THashSet<TOid>;
    FFirstParent: Boolean;
    FSince: Int64;
    // The least number of letters and digits of moved and copied lines; 0 to not look for them
    FMoveScore, FCopyScore: Integer;
    // How hard to look for copies: 1 in files of the same commit, 2 also in others when the file
    // was made there, 3 always
    FCopyLevel: Integer;
    // For --reverse: the commits after each one
    FChildren: TDictionary<TOid, TArray<TOid>>;
    // And the one it starts from
    FFirst: TOid;
    // Told about the lines of an origin as soon as they are known, or nil
    FOnFound: TProc<TArray<TBlock>>;
    function OriginOf(const Commit: TCommit; const Path: string; const Blob: TOid): TOrigin;
    // The file in the parent, which can have another name there; nil when there is none
    function FindIn(const Origin: TOrigin; const Parent: TCommit): TOrigin;
    function Others(const Origin: TOrigin): TArray<TCommit>;
    // Gives the blocks of Origin that are also in Parent to it
    procedure PassTo(const Origin, Parent: TOrigin);
    procedure PassAll(const Origin, Parent: TOrigin);
    procedure PassIgnored(const Origin, Parent: TOrigin);
    // Looks for the remaining blocks anywhere in Source
    procedure PassMoved(const Origin, Source: TOrigin; Score: Integer);
    procedure PassCopied(const Origin: TOrigin; const Parents: TArray<TCommit>);
    procedure Investigate(const Origin: TOrigin);
    function HasOpen(const Origin: TOrigin): Boolean;
  public
    constructor Create(const ARepo: TRepo);
    destructor Destroy; override;
    procedure Run(const Final: TOrigin; const Ranges: TArray<TLineRange>);
  end;

constructor TBlamer.Create(const ARepo: TRepo);
begin
  inherited Create;
  FRepo := ARepo;
  FOrigins := TDictionary<string, TOrigin>.Create;
  FIgnored := THashSet<TOid>.Create;
  FHidden := THashSet<TOid>.Create;
  FSince := Low(Int64);
end;

destructor TBlamer.Destroy;
begin
  FOrigins.Free;
  FIgnored.Free;
  FHidden.Free;
  FChildren.Free;
  inherited Destroy;
end;

// One character for each byte, so that the lines of all versions can be compared
function LoadLines(const Data: TBytes): TTextLines;
begin
  Result := TTextLines.Create(Data, False);
end;

function TBlamer.OriginOf(
  const Commit: TCommit;
  const Path: string;
  const Blob: TOid
): TOrigin;
begin
  var Key := Commit.Id.ToHex + Path;
  if FOrigins.TryGetValue(Key, Result) then
    Exit;
  Result := TOrigin.Create;
  Result.Commit := Commit;
  Result.Path := Path;
  Result.Blob := Blob;
  Result.Lines := LoadLines(FRepo.Objects.ReadBlob(Blob));
  FOrigins.Add(Key, Result);
end;

function TBlamer.FindIn(const Origin: TOrigin; const Parent: TCommit): TOrigin;
begin
  var Blob: TOid;
  if TryResolve(FRepo, Parent.Id.ToHex + ':' + Origin.Path, Blob) and
      (FRepo.Objects.Read(Blob).Kind = TObjectKind.Blob) then
    Exit(OriginOf(Parent, Origin.Path, Blob));
  Result := nil;
  var Changes: TArray<TChange>;
  if Origin.Commit = nil then
    // The file may have been renamed in the index
    Changes := DetectRenames(
      FRepo.Objects,
      DiffTreeIndex(FRepo.Objects, Parent.Tree, TIndex.Create(FRepo.IndexPath, FRepo.WorkTree))
    )
  else if FChildren <> nil then
    Changes := DetectRenames(
      FRepo.Objects,
      ReverseChanges(DiffTrees(FRepo.Objects, Origin.Commit.Tree, Parent.Tree))
    )
  else
    Changes := DetectRenames(
      FRepo.Objects,
      DiffTrees(FRepo.Objects, Parent.Tree, Origin.Commit.Tree)
    );
  for var Change in Changes do
    if (Change.Status = 'R') and (Change.Path = Origin.Path) then
      Exit(OriginOf(Parent, Change.OldPath, Change.OldId));
end;

function TBlamer.HasOpen(const Origin: TOrigin): Boolean;
begin
  for var Block in FBlocks do
    if (Block.Origin = Origin) and not Block.IsDone then
      Exit(True);
  Result := False;
end;

procedure TBlamer.PassAll(const Origin, Parent: TOrigin);
begin
  for var I := 0 to High(FBlocks) do
    if (FBlocks[I].Origin = Origin) and not FBlocks[I].IsDone then
      FBlocks[I].Origin := Parent;
end;

procedure TBlamer.PassTo(const Origin, Parent: TOrigin);
begin
  var Diff := CompareTexts(Parent.Lines, Origin.Lines, FSettings);
  var Kept := TVec<TBlock>.Create;
  for var Block in FBlocks do
  begin
    if (Block.Origin <> Origin) or Block.IsDone then
    begin
      Kept.Add(Block);
      Continue;
    end;
    // The parts of the block between the hunks come from the parent
    var At := Block.Source;
    var Stop := Block.Source + Block.Count;
    var AddPart: TProc<Integer, Integer, Integer> :=
        procedure(First, Last, Shift: Integer)
        begin
          // Shift is MaxInt for lines that stay
          if First >= Last then
            Exit;
          var Part := Block;
          Part.Start := Block.Start + First - Block.Source;
          Part.Count := Last - First;
          Part.Source := First;
          if Shift <> MaxInt then
          begin
            Part.Source := First + Shift;
            Part.Origin := Parent;
          end;
          Kept.Add(Part);
        end;
    var Shift := 0;
    for var Hunk in Diff.Hunks do
    begin
      if Hunk.NewStart >= Stop then
        Break;
      var HunkEnd := Hunk.NewStart + Hunk.NewCount;
      AddPart(At, Min(Stop, Hunk.NewStart), Shift);
      At := Max(At, Hunk.NewStart);
      AddPart(At, Min(Stop, HunkEnd), MaxInt);
      At := Max(At, Min(Stop, HunkEnd));
      Shift := Hunk.OldStart + Hunk.OldCount - HunkEnd;
    end;
    AddPart(At, Stop, Shift);
  end;
  FBlocks := Kept.ToArray;
end;

// How alike two lines are, from 0 to 100, by the pairs of characters they have
function LikenessOf(const X, Y: string): Integer;
begin
  if X.Trim = Y.Trim then
    Exit(100);
  var Pairs := TDictionary<string, Integer>.Create;
  try
    var A := X.Trim;
    var B := Y.Trim;
    if (Length(A) < 2) or (Length(B) < 2) then
      Exit(0);
    for var I := 1 to Length(A) - 1 do
    begin
      var Key := Copy(A, I, 2);
      var Count: Integer;
      if not Pairs.TryGetValue(Key, Count) then
        Count := 0;
      Pairs.AddOrSetValue(Key, Count + 1);
    end;
    var Common := 0;
    for var I := 1 to Length(B) - 1 do
    begin
      var Key := Copy(B, I, 2);
      var Count: Integer;
      if Pairs.TryGetValue(Key, Count) and (Count > 0) then
      begin
        Pairs[Key] := Count - 1;
        Inc(Common);
      end;
    end;
    Result := 200 * Common div (Length(A) + Length(B) - 2);
  finally
    Pairs.Free;
  end;
end;

// Lines that an ignored commit changed go to the most similar line at the same place of the parent
procedure TBlamer.PassIgnored(const Origin, Parent: TOrigin);
begin
  var Diff := CompareTexts(Parent.Lines, Origin.Lines, FSettings);
  // The line of the parent for each line, or -1
  var Match: TArray<Integer>;
  SetLength(Match, Origin.Lines.Count);
  for var I := 0 to High(Match) do
    Match[I] := -1;
  for var Hunk in Diff.Hunks do
  begin
    var From := Hunk.OldStart;
    for var I := Hunk.NewStart to Hunk.NewStart + Hunk.NewCount - 1 do
    begin
      var Best := 0;
      for var J := From to Hunk.OldStart + Hunk.OldCount - 1 do
      begin
        var Likeness := LikenessOf(
          Chomp(Parent.Lines.LineText(J)),
          Chomp(Origin.Lines.LineText(I))
        );
        if Likeness > Best then
        begin
          Best := Likeness;
          Match[I] := J;
        end;
      end;
      if Match[I] >= 0 then
        From := Match[I];
    end;
  end;
  var Kept := TVec<TBlock>.Create;
  for var Block in FBlocks do
  begin
    if (Block.Origin <> Origin) or Block.IsDone then
    begin
      Kept.Add(Block);
      Continue;
    end;
    for var I := 0 to Block.Count - 1 do
    begin
      var Part := Block;
      Part.Start := Block.Start + I;
      Part.Count := 1;
      Part.Source := Block.Source + I;
      if Match[Part.Source] >= 0 then
      begin
        Part.Source := Match[Part.Source];
        Part.Origin := Parent;
        Part.IsIgnored := True;
      end
      else
        Part.IsUnknown := True;
      Kept.Add(Part);
    end;
  end;
  FBlocks := Kept.ToArray;
end;

function ScoreOf(const Lines: TTextLines; First, Count: Integer): Integer;
begin
  Result := 1;
  for var I := First to First + Count - 1 do
    for var C in Lines.LineText(I) do
      if CharInSet(C, ['a'..'z', 'A'..'Z', '0'..'9']) then
        Inc(Result);
end;

procedure TBlamer.PassMoved(const Origin, Source: TOrigin; Score: Integer);
begin
  var Pending := TVec<TBlock>.Create;
  var Kept := TVec<TBlock>.Create;
  for var Block in FBlocks do
    if (Block.Origin = Origin) and not Block.IsDone then
      Pending.Add(Block)
    else
      Kept.Add(Block);
  while Pending.Count > 0 do
  begin
    var Block := Pending.Pop;
    var Best := 0;
    var BestAt := 0;
    var BestSource := 0;
    var BestCount := 0;
    if ScoreOf(Origin.Lines, Block.Source, Block.Count) > Score then
    begin
      var Part := TTextLines.Create([], Origin.Lines.Utf8);
      Part.Take(Origin.Lines, Block.Source, Block.Count);
      var Diff := CompareTexts(Source.Lines, Part, FSettings);
      // The runs of common lines
      var OldAt := 0;
      var NewAt := 0;
      for var H := 0 to Length(Diff.Hunks) do
      begin
        var Stop := Block.Count;
        if H < Length(Diff.Hunks) then
          Stop := Diff.Hunks[H].NewStart;
        if Stop > NewAt then
        begin
          var Value := ScoreOf(Part, NewAt, Stop - NewAt);
          if Value > Best then
          begin
            Best := Value;
            BestAt := NewAt;
            BestSource := OldAt;
            BestCount := Stop - NewAt;
          end;
        end;
        if H < Length(Diff.Hunks) then
        begin
          NewAt := Diff.Hunks[H].NewStart + Diff.Hunks[H].NewCount;
          OldAt := Diff.Hunks[H].OldStart + Diff.Hunks[H].OldCount;
        end;
      end;
    end;
    if Best <= Score then
    begin
      Kept.Add(Block);
      Continue;
    end;
    var Moved := Block;
    Moved.Start := Block.Start + BestAt;
    Moved.Count := BestCount;
    Moved.Source := BestSource;
    Moved.Origin := Source;
    Kept.Add(Moved);
    if BestAt > 0 then
    begin
      var Head := Block;
      Head.Count := BestAt;
      Pending.Add(Head);
    end;
    if BestAt + BestCount < Block.Count then
    begin
      var Tail := Block;
      Inc(Tail.Start, BestAt + BestCount);
      Inc(Tail.Source, BestAt + BestCount);
      Dec(Tail.Count, BestAt + BestCount);
      Pending.Add(Tail);
    end;
  end;
  FBlocks := Kept.ToArray;
end;

procedure TBlamer.PassCopied(const Origin: TOrigin; const Parents: TArray<TCommit>);
begin
  for var Parent in Parents do
  begin
    var Files: TArray<TFileEntry> := [];
    var OldTree := Parent.Tree;
    var NewTree := OldTree;
    if Origin.Commit <> nil then
      NewTree := Origin.Commit.Tree;
    var IsNew := FindIn(Origin, Parent) = nil;
    if (FCopyLevel >= 3) or (FCopyLevel = 2) and IsNew then
      Files := FlattenTree(FRepo.Objects, OldTree)
    else
      for var Change in DiffTrees(FRepo.Objects, OldTree, NewTree) do
        if Change.OldMode <> 0 then
        begin
          var Item := Default(TFileEntry);
          Item.Path := Change.OldPath;
          Item.Mode := Change.OldMode;
          Item.Id := Change.OldId;
          Files := Files + [Item];
        end;
    for var Item in Files do
    begin
      if (Item.Path = Origin.Path) or (Item.Mode = ModeSubmodule) or (Item.Mode = ModeLink) then
        Continue;
      if not HasOpen(Origin) then
        Exit;
      PassMoved(Origin, OriginOf(Parent, Item.Path, Item.Id), FCopyScore);
    end;
  end;
end;

function TBlamer.Others(const Origin: TOrigin): TArray<TCommit>;
begin
  Result := [];
  var Ids: TArray<TOid>;
  if FChildren <> nil then
  begin
    if not FChildren.TryGetValue(Origin.Commit.Id, Ids) then
      Ids := [];
  end
  else if Origin.Commit = nil then
  begin
    Ids := [];
    if not FRepo.HeadCommit.IsZero then
      Ids := [FRepo.HeadCommit];
    // What is being merged
    if IsFile(FRepo.GitPath('MERGE_HEAD')) then
      for var Line in ReadText(FRepo.GitPath('MERGE_HEAD')).Split([NewLine]) do
      begin
        var Id: TOid;
        if TOid.TryParse(Line.Trim, Id) then
          Ids := Ids + [Id];
      end;
  end
  else
    Ids := Origin.Commit.Parents;
  for var Id in Ids do
  begin
    Result := Result + [FRepo.Objects.ReadCommit(Id)];
    if FFirstParent then
      Break;
  end;
end;

// By their lines, with those that follow each other as one
function JoinBlocks(const Blocks: TArray<TBlock>): TArray<TBlock>;
begin
  var Sorted := Copy(Blocks);
  TArray.Sort<TBlock>(
    Sorted,
    TComparer<TBlock>.Construct(
      function(const X, Y: TBlock): Integer
      begin
        Result := X.Start - Y.Start;
      end
    )
  );
  Result := [];
  for var Block in Sorted do
  begin
    if Length(Result) > 0 then
    begin
      var Last := Result[High(Result)];
      if (Last.Origin = Block.Origin) and (Last.Start + Last.Count = Block.Start) and
          (Last.Source + Last.Count = Block.Source) and (Last.IsIgnored = Block.IsIgnored) and
          (Last.IsUnknown = Block.IsUnknown) then
      begin
        Inc(Result[High(Result)].Count, Block.Count);
        Continue;
      end;
    end;
    Result := Result + [Block];
  end;
end;

procedure TBlamer.Investigate(const Origin: TOrigin);
begin
  var IsLast := False;
  if Origin.Commit <> nil then
    IsLast := FHidden.Contains(Origin.Commit.Id) or
        (Origin.Commit.Time < FSince) and
        (FChildren = nil);
  if IsLast then
    Origin.IsBoundary := True
  else
  begin
    var Parents := Others(Origin);
    if FChildren <> nil then
      Origin.IsBoundary := Origin.Commit.Id = FFirst
    else if (Length(Parents) = 0) and (Origin.Commit <> nil) then
      Origin.IsBoundary := True;
    var Found: TArray<TOrigin> := [];
    for var Parent in Parents do
    begin
      var Other := FindIn(Origin, Parent);
      if Other = nil then
        Continue;
      if (Other.Blob = Origin.Blob) and not Origin.Blob.IsZero then
      begin
        // The file is the same there
        PassAll(Origin, Other);
        Exit;
      end;
      Found := Found + [Other];
    end;
    for var Other in Found do
    begin
      if Origin.Previous = nil then
        Origin.Previous := Other;
      PassTo(Origin, Other);
      if not HasOpen(Origin) then
        Exit;
    end;
    if (Origin.Commit <> nil) and FIgnored.Contains(Origin.Commit.Id) then
      for var Other in Found do
        PassIgnored(Origin, Other);
    if FMoveScore > 0 then
      for var Other in Found do
        PassMoved(Origin, Other, FMoveScore);
    if FCopyLevel > 0 then
      PassCopied(Origin, Parents);
  end;
  var Found: TArray<TBlock> := [];
  for var I := 0 to High(FBlocks) do
    if (FBlocks[I].Origin = Origin) and not FBlocks[I].IsDone then
    begin
      FBlocks[I].IsDone := True;
      Found := Found + [FBlocks[I]];
    end;
  if Assigned(FOnFound) then
    FOnFound(JoinBlocks(Found));
end;

procedure TBlamer.Run(const Final: TOrigin; const Ranges: TArray<TLineRange>);
begin
  for var Range in Ranges do
  begin
    var Block := Default(TBlock);
    Block.Start := Range.Start;
    Block.Count := Range.Stop - Range.Start;
    Block.Source := Range.Start;
    Block.Origin := Final;
    if Block.Count > 0 then
      FBlocks := FBlocks + [Block];
  end;
  // The newest commit comes next; with --reverse the oldest
  while True do
  begin
    var Next: TOrigin := nil;
    for var Block in FBlocks do
    begin
      if Block.IsDone then
        Continue;
      if Block.Origin.Commit = nil then
      begin
        Next := Block.Origin;
        Break;
      end;
      if (Next = nil) or (FChildren = nil) and (Block.Origin.Commit.Time > Next.Commit.Time) or
          (FChildren <> nil) and (Block.Origin.Commit.Time < Next.Commit.Time) then
        Next := Block.Origin;
    end;
    if Next = nil then
      Break;
    Investigate(Next);
  end;
end;

{ Output }

type
  TBlameOutput = class(TRefObject)
  private
    FRepo: TRepo;
    FArgs: TArgs;
    FMailmap: TMailmap;
    FDates: TDateMode;
    FNow: string;
    FFinalLines: TTextLines;
    FFinalPath: string;
    // Of what is not committed
    FOutsideName: string;
    FAnnotate: Boolean;
    function Ident(const Origin: TOrigin; IsAuthor: Boolean): string;
    function IdOf(const Origin: TOrigin): string;
    procedure ShowPorcelain(const Blocks: TArray<TBlock>);
    procedure ShowText(const Blocks: TArray<TBlock>);
    procedure ShowPrevious(const Origin: TOrigin);
    procedure ShowDetails(const Origin: TOrigin);
  end;

function PadRight(const Text: string; Width: Integer): string;
begin
  Result := Text + StringOfChar(' ', Max(Width - DisplayWidth(Text), 0));
end;

// The widest text of the format
function DateWidth(const Dates: TDateMode): Integer;
begin
  case Dates.Style of
    TDateStyle.Relative: Result := 22;
    TDateStyle.Human: Result := 16;
    TDateStyle.Default_: Result := 30;
    TDateStyle.Rfc: Result := 31;
  else
    Result := 0;
  end;
end;

// The color of `--color-by-age` (color.blame.highlightRecent): colors with the times at which the
// next one begins
function AgeColor(const Config: TConfig; const Time: Int64): string;
begin
  var Parts := Config.Get(
    'color.blame.highlightrecent',
    'blue,12 month ago,white,1 month ago,red'
  ).Split([',']);
  Result := ParseColor(Parts[0]);
  var I := 1;
  while I + 1 < Length(Parts) do
  begin
    if ParseLooseDate(Parts[I]) > Time then
      Break;
    Result := ParseColor(Parts[I + 1]);
    Inc(I, 2);
  end;
end;

function TBlameOutput.Ident(const Origin: TOrigin; IsAuthor: Boolean): string;
begin
  if Origin.Commit = nil then
    Exit(FOutsideName + ' ' + FNow);
  Result := Origin.Commit.Committer;
  if IsAuthor then
    Result := Origin.Commit.Author;
  if FMailmap <> nil then
    Result := FMailmap.MapIdent(Result);
end;

function TBlameOutput.IdOf(const Origin: TOrigin): string;
begin
  if Origin.Commit = nil then
    Result := TOid.Zero.ToHex
  else
    Result := Origin.Commit.Id.ToHex;
end;

procedure TBlameOutput.ShowPrevious(const Origin: TOrigin);
begin
  EmitLine('previous ' + IdOf(Origin.Previous) + ' ' + QuotePath(Origin.Previous.Path));
end;

procedure TBlameOutput.ShowDetails(const Origin: TOrigin);
begin
  for var IsAuthor := True downto False do
  begin
    var Name: string;
    var Email: string;
    var Time: Int64;
    var Zone: string;
    SplitIdent(Ident(Origin, IsAuthor), Name, Email, Time, Zone);
    var Role := 'committer';
    if IsAuthor then
      Role := 'author';
    EmitLine(Role + ' ' + Name);
    EmitLine(Role + '-mail <' + Email + '>');
    EmitLine(Role + '-time ' + Time.ToString);
    EmitLine(Role + '-tz ' + Zone);
  end;
  if Origin.Commit = nil then
    EmitLine('summary Version of ' + FFinalPath + ' from ' + FFinalPath)
  else
    EmitLine('summary ' + FirstLine(Origin.Commit.Message.TrimLeft([#10])));
  if Origin.IsBoundary and not FArgs.Has('root') then
    EmitLine('boundary');
  if Origin.Previous <> nil then
    ShowPrevious(Origin);
end;

procedure TBlameOutput.ShowPorcelain(const Blocks: TArray<TBlock>);
begin
  var IsFull := FArgs.Has('line-porcelain');
  // Commits that had a file of another name are named with each line
  var Paths := TDictionary<string, string>.Create;
  var Mixed := THashSet<string>.Create;
  try
    for var Block in Blocks do
    begin
      var Known: string;
      var Id := IdOf(Block.Origin);
      if not Paths.TryGetValue(Id, Known) then
        Paths.Add(Id, Block.Origin.Path)
      else if Known <> Block.Origin.Path then
        Mixed.Add(Id);
    end;
    var Shown := THashSet<string>.Create;
    try
      for var Block in Blocks do
      begin
        var Id := IdOf(Block.Origin);
        for var I := 0 to Block.Count - 1 do
        begin
          var Line := Id + ' ' + (Block.Source + I + 1).ToString + ' ' +
              (Block.Start + I + 1).ToString;
          if I = 0 then
            Line := Line + ' ' + Block.Count.ToString;
          EmitLine(Line);
          var IsNew := (I = 0) and Shown.Add(Id);
          if IsFull or IsNew then
          begin
            ShowDetails(Block.Origin);
            EmitLine('filename ' + QuotePath(Block.Origin.Path));
          end
          else if (I = 0) and Mixed.Contains(Id) then
            EmitLine('filename ' + QuotePath(Block.Origin.Path));
          Emit(#9);
          EmitBytes(FFinalLines.LineBytes(Block.Start + I));
          if FFinalLines.NoNewLine and (Block.Start + I = FFinalLines.Count - 1) then
            EmitLine('');
        end;
      end;
    finally
      Shown.Free;
    end;
  finally
    Paths.Free;
    Mixed.Free;
  end;
end;

procedure TBlameOutput.ShowText(const Blocks: TArray<TBlock>);
begin
  var Colors := TColors.Create(FRepo.Config, FArgs.Has('color-lines') or FArgs.Has('color-by-age'));
  // The widths of the columns
  var Digits := 0;
  var AuthorWidth := 0;
  var PathWidth := 0;
  var HighestLine := 0;
  var HighestSource := 0;
  var ShowsPath := FArgs.Has('show-name');
  var MinDigits := AbbrevSizeOf(FRepo, FArgs);
  for var Block in Blocks do
  begin
    if Block.Origin.Commit <> nil then
      if MinDigits > 0 then
        Digits := Max(Digits, FRepo.Objects.Abbreviate(Block.Origin.Commit.Id, MinDigits).Length)
      else
        Digits := Max(Digits, FRepo.Objects.Abbreviate(Block.Origin.Commit.Id).Length)
    else
      Digits := Max(Digits, Max(MinDigits, 7 * Ord(MinDigits = 0)));
    var Name: string;
    var Email: string;
    var Time: Int64;
    var Zone: string;
    SplitIdent(Ident(Block.Origin, True), Name, Email, Time, Zone);
    if FArgs.Has('show-email') then
      Name := '<' + Email + '>';
    AuthorWidth := Max(AuthorWidth, DisplayWidth(Name));
    PathWidth := Max(PathWidth, DisplayWidth(Block.Origin.Path));
    ShowsPath := ShowsPath or (Block.Origin.Path <> FFinalPath);
    HighestLine := Max(HighestLine, Block.Start + Block.Count);
    HighestSource := Max(HighestSource, Block.Source + Block.Count);
  end;
  // One more digit has room for the mark of a boundary
  Digits := Min(Digits + 1, HexSize);
  if FArgs.Has('l') then
    Digits := HexSize;
  var LineWidth := HighestLine.ToString.Length;
  var SourceWidth := HighestSource.ToString.Length;
  for var Block in Blocks do
    for var I := 0 to Block.Count - 1 do
    begin
      var Origin := Block.Origin;
      var Name: string;
      var Email: string;
      var Time: Int64;
      var Zone: string;
      SplitIdent(Ident(Origin, True), Name, Email, Time, Zone);
      if FArgs.Has('show-email') then
        Name := '<' + Email + '>';
      var Id := IdOf(Origin);
      var Color := '';
      if FArgs.Has('color-by-age') then
        Color := AgeColor(FRepo.Config, Time)
      else if FArgs.Has('color-lines') and (I > 0) then
        Color := ParseColor(FRepo.Config.Get('color.blame.repeatedlines', 'cyan'));
      var DateText := FDates.Show(Time, Zone);
      // A format of the user has at least ten columns, at the right
      if FDates.Style = TDateStyle.Custom then
        DateText := DateText.PadLeft(10);
      var Columns := DateWidth(FDates);
      if FArgs.Has('t') then
      begin
        DateText := Time.ToString + ' ' + Zone;
        Columns := 0;
      end;
      var Line := '';
      if FAnnotate then
      begin
        Line := Copy(Id, 1, Digits) + #9'(' +
            StringOfChar(' ', Max(10 - Length(BytesOf(Name)), 0)) + Name + #9 + DateText + #9 +
            (Block.Start + I + 1).ToString + ')';
      end
      else
      begin
        if Origin.IsBoundary and not FArgs.Has('root') then
        begin
          if FArgs.Has('b') or FRepo.Config.GetBool('blame.blankboundary', False) then
            Id := StringOfChar(' ', HexSize)
          else
            Id := '^' + Id;
        end;
        if Block.IsUnknown and FRepo.Config.GetBool('blame.markunblamablelines', False) then
          Id := '*' + Id
        else if Block.IsIgnored and FRepo.Config.GetBool('blame.markignoredlines', False) then
          Id := '?' + Id;
        Line := Copy(Id, 1, Digits);
        if ShowsPath then
          Line := Line + ' ' + PadRight(Origin.Path, PathWidth);
        if FArgs.Has('show-number') then
          Line := Line + ' ' + (Block.Source + I + 1).ToString.PadLeft(SourceWidth);
        if not FArgs.Has('s') then
          Line := Line + ' (' + PadRight(Name, AuthorWidth) + ' ' +
              PadRight(DateText, Columns);
        Line := Line + ' ' + (Block.Start + I + 1).ToString.PadLeft(LineWidth) + ') ';
      end;
      if Color <> '' then
        Line := Color + Line + ColorReset;
      Emit(Line);
      EmitBytes(FFinalLines.LineBytes(Block.Start + I));
      if FFinalLines.NoNewLine and (Block.Start + I = FFinalLines.Count - 1) then
        EmitLine('');
    end;
end;

const
  BlameFlags = ' L= s e|show-email l t f|show-name n|show-number c b root p|porcelain ' +
      'line-porcelain incremental w ignore-all-space M=? C=? reverse since|after= ignore-rev= ' +
      'ignore-revs-file= date= abbrev=? no-abbrev color-lines color-by-age contents= ' +
      'first-parent progress no-progress minimal patience histogram ' +
      'diff-algorithm= ';

// The value of -M or -C: the score
function ScoreArgument(const Args: TArgs; const Name: string; DefaultValue: Integer): Integer;
begin
  Result := 0;
  if not Args.Has(Name) then
    Exit;
  Result := DefaultValue;
  for var Text in Args.GetAll(Name) do
    if Text <> '' then
      if not TryStrToInt(Text, Result) then
        raise EPit.CreateError('invalid argument to -' + Name, 129);
end;

function RunBlameWith(const Context: TContext; IsAnnotate: Boolean): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, BlameFlags);
  var Repo := Context.Repo;
  StartPager(Repo.Config, 'blame');
  // `REV... FILE`, `REV... -- FILE` or `FILE REV`
  var Names := Args.Free;
  var Given := '';
  if Length(Args.AfterDashes) = 1 then
    Given := Args.AfterDashes[0]
  else if (Length(Args.AfterDashes) = 2) and (Length(Names) = 0) then
  begin
    Given := Args.AfterDashes[0];
    Names := [Args.AfterDashes[1]];
  end
  else if Length(Names) > 0 then
  begin
    Given := Names[High(Names)];
    if (Length(Names) = 2) and
        not StateOf(Repo.FullPath(RepoPath(Repo, Given))).Exists and
        StateOf(Repo.FullPath(RepoPath(Repo, Names[0]))).Exists then
    begin
      Given := Names[0];
      Names := [Names[1]];
    end
    else
      Names := Copy(Names, 0, High(Names));
  end;
  if Given = '' then
    raise EPit.CreateError(
      'usage: git blame [<options>] [<rev-opts>] [<rev>] [--] <file>',
      129
    );
  var Path := RepoPath(Repo, Given);
  var Revisions := Default(TRevisionSet);
  for var Name in Names do
    if not TryAddRevision(Repo, Name, Revisions) then
      raise EPit.CreateFmt('bad revision ''%s''', [Name]);

  var Blamer := TBlamer.Create(Repo);
  Blamer.FFirstParent := Args.Has('first-parent');
  Blamer.FSettings.IgnoreAllSpace := Args.Has('w') or Args.Has('ignore-all-space');
  var Algorithm := Repo.Config.Get('diff.algorithm');
  case Args.LastOf('minimal patience histogram diff-algorithm') of
    'minimal', 'patience', 'histogram':
      Algorithm := Args.LastOf('minimal patience histogram diff-algorithm');
    'diff-algorithm': Algorithm := Args.Get('diff-algorithm');
  end;
  if Algorithm <> '' then
    Blamer.FSettings.Algorithm := ParseAlgorithm(Algorithm);
  if Args.Has('after') then
    Blamer.FSince := ParseLooseDate(Args.Get('after'));
  Blamer.FMoveScore := ScoreArgument(Args, 'M', 20);
  Blamer.FCopyScore := ScoreArgument(Args, 'C', 40);
  Blamer.FCopyLevel := Length(Args.GetAll('C'));
  if (Blamer.FCopyLevel > 0) and (Blamer.FMoveScore = 0) then
    Blamer.FMoveScore := 20;
  var IgnoreRev: TProc<string> :=
      procedure(Name: string)
      begin
        var Id: TOid;
        if not TryResolveCommit(Repo, Name, Id) then
          raise EPit.CreateFmt('cannot find revision %s to ignore', [Name]);
        Blamer.FIgnored.Add(Id);
      end;
  for var FileName in Repo.Config.GetAll('blame.ignorerevsfile') +
      Args.GetAll('ignore-revs-file') do
  begin
    if FileName = '' then
    begin
      Blamer.FIgnored.Clear;
      Continue;
    end;
    var Full := Context.FullPath(FileName);
    if not IsFile(Full) then
      Full := Repo.FullPath(FileName);
    if not IsFile(Full) then
      raise EPit.CreateFmt('could not open object name list: %s', [FileName]);
    for var Line in ReadText(Full).Split([NewLine]) do
    begin
      var Text := Line.Split(['#'])[0].Trim;
      if Text <> '' then
      begin
        var Id: TOid;
        if not TOid.TryParse(Text, Id) then
          raise EPit.CreateFmt('invalid object name: %s', [Text]);
        Blamer.FIgnored.Add(Id);
      end;
    end;
  end;
  for var Name in Args.GetAll('ignore-rev') do
    IgnoreRev(Name);

  var Output := TBlameOutput.Create;
  Output.FRepo := Repo;
  Output.FArgs := Args;
  Output.FAnnotate := IsAnnotate or Args.Has('c');
  Output.FFinalPath := Path;
  Output.FOutsideName := 'Not Committed Yet <not.committed.yet>';
  Output.FNow := DateFrom('');
  if Repo.Config.GetBool('log.mailmap', True) then
    Output.FMailmap := TMailmap.Create(Repo);
  Output.FDates := TDateMode.Parse(Args.Get('date', Repo.Config.Get('blame.date', 'iso')));
  // annotate does not follow --date
  if IsAnnotate then
    Output.FDates := TDateMode.Parse('iso');

  // The commits in the way of --reverse
  var Final: TOrigin := nil;
  var Tip := TOid.Zero;
  if Args.Has('reverse') then
  begin
    if (Length(Revisions.Hidden) = 0) and (Length(Revisions.Shown) = 1) then
    begin
      Revisions.Hidden := Revisions.Shown;
      Revisions.Shown := [Repo.HeadCommit];
    end;
    if (Length(Revisions.Hidden) <> 1) or (Length(Revisions.Shown) <> 1) then
      raise EPit.Create('cannot use --contents with final commit object name');
    Tip := Revisions.Hidden[0];
    Blamer.FFirst := Tip;
    Blamer.FChildren := TDictionary<TOid, TArray<TOid>>.Create;
    var Walk := TRevOptions.Default;
    Walk.AddTip(Revisions.Shown[0]);
    Walk.Hidden := Revisions.Hidden;
    Walk.FirstParent := Args.Has('first-parent');
    WalkRevisions(
      Repo,
      Walk,
      function(Item: TRevItem): Boolean
      begin
        for var Parent in Item.Parents do
        begin
          var Old: TArray<TOid>;
          if not Blamer.FChildren.TryGetValue(Parent, Old) then
            Old := [];
          Blamer.FChildren.AddOrSetValue(Parent, [Item.Commit.Id] + Old);
        end;
        Result := True;
      end
    );
  end
  else
  begin
    for var Id in Revisions.Hidden do
      Blamer.FHidden.Add(Id);
    if Length(Revisions.Hidden) > 0 then
    begin
      var Reached := Reachable(Repo.Objects, Revisions.Hidden);
      Blamer.FHidden.Free;
      Blamer.FHidden := Reached;
    end;
    if Length(Revisions.Shown) > 1 then
      raise EPit.CreateFmt('More than one commit to dig from %s and %s?', [Names[0], Names[1]]);
    if Length(Revisions.Shown) = 1 then
      Tip := Revisions.Shown[0]
    else if Repo.Bare then
      Tip := Repo.HeadCommit;
  end;

  if Args.Has('contents') then
  begin
    var Data: TBytes;
    if Args.Get('contents') = '-' then
      Data := ReadInput
    else
      Data := ReadFile(Context.FullPath(Args.Get('contents')));
    Final := TOrigin.Create;
    Final.Path := Path;
    Final.Lines := LoadLines(Data);
    Output.FOutsideName := 'External file (--contents) <external.file>';
  end
  else if Tip.IsZero then
  begin
    // The file of the work tree
    Repo.NeedWorkTree;
    var State := StateOf(Repo.FullPath(Path));
    var Id: TOid;
    var IsTracked := TryResolve(Repo, ':' + Path, Id) or TryResolve(Repo, 'HEAD:' + Path, Id) or
        TIndex.Create(Repo.IndexPath, Repo.WorkTree).IsUnmerged(Path);
    if not State.Exists then
      raise EPit.CreateFmt('Cannot lstat ''%s'': No such file or directory', [Path]);
    if not IsTracked then
      raise EPit.CreateFmt('no such path ''%s'' in HEAD', [Path]);
    Final := TOrigin.Create;
    Final.Path := Path;
    Final.Lines := LoadLines(TWorkTree.Create(Repo).ReadContents(Path, State));
  end
  else
  begin
    var Id: TOid;
    if not TryResolve(Repo, Tip.ToHex + ':' + Path, Id) or
        (Repo.Objects.Read(Id).Kind <> TObjectKind.Blob) then
      raise EPit.CreateFmt('no such path %s in %s', [Path, Names[High(Names)]]);
    Final := Blamer.OriginOf(Repo.Objects.ReadCommit(Tip), Path, Id);
  end;
  Output.FFinalLines := Final.Lines;

  var Ranges: TArray<TLineRange> := [];
  var After := 0;
  // As text, for the patterns
  var Shown := TByteBuilder.Create;
  for var I := 0 to Final.Lines.Count - 1 do
    Shown.Add(Final.Lines.LineBytes(I));
  var ShownBytes := Shown.ToBytes;
  var ShownLines := TTextLines.Create(ShownBytes, IsUtf8(ShownBytes));
  for var Text in Args.GetAll('L') do
  begin
    var Range := ParseLineRange(
      Text,
      ShownLines,
      After,
      Path,
      DiffDriverOf(Repo, Path).Heading
    );
    After := Range.Stop;
    Ranges := Ranges + [Range];
  end;
  if not Args.Has('L') then
  begin
    var Range := Default(TLineRange);
    Range.Stop := Final.Lines.Count;
    Ranges := [Range];
  end;
  if Args.Has('incremental') then
  begin
    var Known := THashSet<string>.Create;
    Blamer.FOnFound :=
        procedure(Blocks: TArray<TBlock>)
        begin
          for var Block in Blocks do
          begin
            var Id := Output.IdOf(Block.Origin);
            EmitLine(
              Id + ' ' + (Block.Source + 1).ToString + ' ' + (Block.Start + 1).ToString + ' ' +
                  Block.Count.ToString
            );
            if Known.Add(Id) then
              Output.ShowDetails(Block.Origin)
            else if Block.Origin.Previous <> nil then
              Output.ShowPrevious(Block.Origin);
            EmitLine('filename ' + QuotePath(Block.Origin.Path));
          end;
          FlushOutput;
        end;
    Blamer.Run(Final, JoinRanges(Ranges));
    Exit(0);
  end;
  Blamer.Run(Final, JoinRanges(Ranges));
  if Args.Has('porcelain') or Args.Has('line-porcelain') then
    Output.ShowPorcelain(JoinBlocks(Blamer.FBlocks))
  else
    Output.ShowText(JoinBlocks(Blamer.FBlocks));
  Result := 0;
end;

function RunBlame(const Context: TContext): Integer;
begin
  Result := RunBlameWith(Context, False);
end;

function RunAnnotate(const Context: TContext): Integer;
begin
  Result := RunBlameWith(Context, True);
end;

procedure RegisterBlame;
begin
  RegisterCommand('blame', 'Show who last changed each line of a file', RunBlame);
  RegisterCommand('annotate', 'Show who last changed each line, in another format', RunAnnotate);
end;

end.
