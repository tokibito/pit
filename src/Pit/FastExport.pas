unit Pit.FastExport;

// Histories as a stream of commands (git-fast-export, git-fast-import).

interface

procedure RegisterFastExport;

implementation

uses
  Pit.Base,
  Pit.Changes,
  Pit.Command,
  Pit.CommitPatch,
  Pit.Dates,
  Pit.Files,
  Pit.History,
  Pit.Input,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.PatchText,
  Pit.PathSpec,
  Pit.Refs,
  Pit.Repo,
  Pit.Revisions,
  System.Generics.Collections,
  System.Math,
  System.SysUtils;

// `:12 ID` for each line of a file with marks
function ReadMarks(const Path: string): TArray<TArray<string>>;
begin
  Result := [];
  for var Line in Chomp(ReadText(Path)).Split([NewLine]) do
  begin
    if Line = '' then
      Continue;
    var Words := Line.Split([' ']);
    if (Length(Words) <> 2) or not Words[0].StartsWith(':') or
        not IsDigits(Words[0].Substring(1)) then
      raise EPit.CreateFmt('corrupt mark line: %s', [Line]);
    Result := Result + [[Words[0].Substring(1), Words[1]]];
  end;
end;

procedure WriteMarks(const Path: string; const Marks: TDictionary<Integer, TOid>);
begin
  var Numbers := Marks.Keys.ToArray;
  TArray.Sort<Integer>(Numbers);
  var Text := TByteBuilder.Create;
  for var Number in Numbers do
    Text.AddLine(':' + Number.ToString + ' ' + Marks[Number].ToHex);
  MakeDirectories(ParentOf(Path));
  WriteFile(Path, Text.ToBytes);
end;

{ fast-export }

type
  TExporter = class(TRefObject)
  private
    FRepo: TRepo;
    FArgs: TArgs;
    FSpec: TPathSpec;
    FMarks: TDictionary<TOid, Integer>;
    FNext: Integer;
    // The reference each commit was found from
    FSources: TDictionary<TOid, string>;
    // Pairs of old and new names
    FRefSpecs: TArray<TArray<string>>;
    function TargetName(const Name: string): string;
    function Mark(const Id: TOid): Integer;
    procedure ShowData(const Data: TBytes);
    procedure ShowOriginal(const Id: TOid);
    procedure ShowBlob(const Id: TOid);
    procedure ShowCommit(const Commit: TCommit; const Parents: TArray<TOid>);
    procedure ShowTag(const Name: string; const Id: TOid);
    function LivingParents(const Commit: TCommit; const Shown: THashSet<TOid>): TArray<TOid>;
  public
    constructor Create(const Context: TContext);
    destructor Destroy; override;
    function Run(const Context: TContext): Integer;
  end;

constructor TExporter.Create(const Context: TContext);
begin
  inherited Create;
  FRepo := Context.Repo;
  FArgs := TArgs.Create(
    Context.Arguments,
    'all branches tags progress= signed-tags= tag-of-filtered-object= M|find-renames=? ' +
        'export-marks= import-marks= import-marks-if-exists= fake-missing-tagger ' +
        'use-done-feature no-data full-tree refspec= reference-excluded-parents ' +
        'show-original-ids mark-tags reencode= topo-order date-order first-parent max-count= #'
  );
  FMarks := TDictionary<TOid, Integer>.Create;
  FSources := TDictionary<TOid, string>.Create;
  for var Text in FArgs.GetAll('refspec') do
  begin
    var Parts := Text.TrimLeft(['+']).Split([':']);
    if Length(Parts) <> 2 then
      raise EPit.CreateFmt('invalid refspec ''%s''', [Text]);
    FRefSpecs := FRefSpecs + [Parts];
  end;
end;

destructor TExporter.Destroy;
begin
  FMarks.Free;
  FSources.Free;
  inherited Destroy;
end;

function TExporter.TargetName(const Name: string): string;
begin
  for var Pair in FRefSpecs do
  begin
    if Pair[0] = Name then
      Exit(Pair[1]);
    if Pair[0].EndsWith('*') and Pair[1].EndsWith('*') and
        Name.StartsWith(Pair[0].TrimRight(['*'])) then
      Exit(Pair[1].TrimRight(['*']) + Name.Substring(Length(Pair[0]) - 1));
  end;
  Result := Name;
end;

function TExporter.Mark(const Id: TOid): Integer;
begin
  if FMarks.TryGetValue(Id, Result) then
    Exit;
  Inc(FNext);
  Result := FNext;
  FMarks.Add(Id, Result);
end;

procedure TExporter.ShowData(const Data: TBytes);
begin
  EmitLine('data ' + Length(Data).ToString);
  EmitBytes(Data);
end;

procedure TExporter.ShowOriginal(const Id: TOid);
begin
  if FArgs.Has('show-original-ids') then
    EmitLine('original-oid ' + Id.ToHex);
end;

procedure TExporter.ShowBlob(const Id: TOid);
begin
  if FMarks.ContainsKey(Id) or FArgs.Has('no-data') then
    Exit;
  EmitLine('blob');
  EmitLine('mark :' + Mark(Id).ToString);
  ShowOriginal(Id);
  ShowData(FRepo.Objects.ReadBlob(Id));
  EmitLine('');
end;

procedure TExporter.ShowCommit(const Commit: TCommit; const Parents: TArray<TOid>);
begin
  // Against the first parent when the reader has it
  var OldTree := TOid.Zero;
  var IsFull := FArgs.Has('full-tree');
  if not IsFull and (Length(Parents) > 0) and
      (FMarks.ContainsKey(Parents[0]) or
      FArgs.Has('reference-excluded-parents')) then
    OldTree := FRepo.Objects.ReadCommit(Parents[0]).Tree;
  var Changes := DiffTrees(FRepo.Objects, OldTree, Commit.Tree, PathFilterOf(FSpec));
  if FArgs.Has('M') or FArgs.Has('find-renames') then
    Changes := DetectRenames(FRepo.Objects, Changes);
  for var Change in Changes do
    if (Change.NewMode <> 0) and (Change.NewMode <> ModeSubmodule) and
        ((Change.Status <> 'R') or (Change.OldId <> Change.NewId)) then
      ShowBlob(Change.NewId);
  var Name: string;
  if not FSources.TryGetValue(Commit.Id, Name) then
    Name := 'HEAD';
  Name := TargetName(Name);
  if (Length(Parents) = 0) and not IsFull then
    EmitLine('reset ' + Name);
  EmitLine('commit ' + Name);
  EmitLine('mark :' + Mark(Commit.Id).ToString);
  ShowOriginal(Commit.Id);
  EmitLine('author ' + Commit.Author);
  EmitLine('committer ' + Commit.Committer);
  // In the encoding of the commit
  var Raw := FRepo.Objects.Read(Commit.Id).Data;
  var Start := 0;
  while (Start < High(Raw)) and not ((Raw[Start] = 10) and (Raw[Start + 1] = 10)) do
    Inc(Start);
  for var Line in Commit.Extra.Split([NewLine]) do
    if Line.StartsWith('encoding ') then
      EmitLine(Line);
  ShowData(Copy(Raw, Start + 2, Length(Raw)));
  var Count := 0;
  for var Parent in Parents do
  begin
    var Number: Integer;
    var Text := '';
    if FMarks.TryGetValue(Parent, Number) then
      Text := ':' + Number.ToString
    else if FArgs.Has('reference-excluded-parents') then
      Text := Parent.ToHex
    else
      Continue;
    if Count = 0 then
      EmitLine('from ' + Text)
    else
      EmitLine('merge ' + Text);
    Inc(Count);
  end;
  if IsFull then
    EmitLine('deleteall');
  for var Change in Changes do
    if Change.NewMode = 0 then
      EmitLine('D ' + QuotePath(Change.Path));
  for var Change in Changes do
  begin
    if Change.NewMode = 0 then
      Continue;
    if Change.Status = 'R' then
    begin
      EmitLine('R ' + QuotePath(Change.OldPath, True) + ' ' + QuotePath(Change.Path));
      if (Change.OldId = Change.NewId) and (Change.OldMode = Change.NewMode) then
        Continue;
    end;
    var Source := Change.NewId.ToHex;
    if not FArgs.Has('no-data') and (Change.NewMode <> ModeSubmodule) then
      Source := ':' + Mark(Change.NewId).ToString;
    EmitLine(
      'M ' + IntToOctal(Change.NewMode).PadLeft(6, '0') + ' ' + Source + ' ' +
          QuotePath(Change.Path)
    );
  end;
  EmitLine('');
end;

procedure TExporter.ShowTag(const Name: string; const Id: TOid);
begin
  var Data := TextOf(FRepo.Objects.Read(Id).Data);
  var Tag := FRepo.Objects.ReadTag(Id);
  var Number: Integer;
  if not FMarks.TryGetValue(Tag.Target, Number) then
    case FArgs.Get('tag-of-filtered-object', 'abort') of
      'drop': Exit;
      'rewrite':
        raise EPit.CreateError('unknown option `tag-of-filtered-object=rewrite''', 129);
    else
      raise EPit.CreateFmt(
        'tag %s tags unexported object; use --tag-of-filtered-object=<mode> to handle it',
        [Id.ToHex]
      );
    end;
  var Message := '';
  var Body := Data.IndexOf(#10#10);
  if Body >= 0 then
    Message := Data.Substring(Body + 2);
  var Signature := (#10 + Message).IndexOf(#10'-----BEGIN ');
  if Signature >= 0 then
    case FArgs.Get('signed-tags', 'abort') of
      'verbatim', 'warn', 'warn-verbatim': ;
      'strip', 'warn-strip': Message := Message.Substring(0, Signature);
    else
      raise EPit.CreateFmt(
        'encountered signed tag %s; use --signed-tags=<mode> to handle it',
        [Id.ToHex]
      );
    end;
  EmitLine('tag ' + TargetName(Name).Replace('refs/tags/', ''));
  if FArgs.Has('mark-tags') then
    EmitLine('mark :' + Mark(Id).ToString);
  EmitLine('from :' + Number.ToString);
  ShowOriginal(Id);
  if Tag.Tagger <> '' then
    EmitLine('tagger ' + Tag.Tagger)
  else if FArgs.Has('fake-missing-tagger') then
    EmitLine('tagger Unspecified Tagger <unspecified-tagger> 0 +0000');
  ShowData(BytesOf(Message));
  EmitLine('');
end;

// The parents that are shown, instead of those the paths leave out their ancestors
function TExporter.LivingParents(
  const Commit: TCommit;
  const Shown: THashSet<TOid>
): TArray<TOid>;
begin
  if FSpec.IsEmpty then
    Exit(Commit.Parents);
  Result := [];
  for var Parent in Commit.Parents do
  begin
    var Id := Parent;
    while not Id.IsZero and not Shown.Contains(Id) do
      Id := FRepo.Objects.ReadCommit(Id).FirstParent;
    if not Id.IsZero and not TArray.Contains<TOid>(Result, Id) then
      Result := Result + [Id];
  end;
end;

function TExporter.Run(const Context: TContext): Integer;
begin
  Result := 0;
  if Length(Context.Arguments) = 0 then
    raise EPit.CreateError('usage: pit fast-export [<rev-list-opts>]', 129);
  var Names: TArray<string>;
  var Paths: TArray<string>;
  SplitRevisions(FRepo, FArgs, Names, Paths);
  FSpec := TPathSpec.Create(FRepo, Paths);
  for var Option in ['import-marks', 'import-marks-if-exists'] do
    if FArgs.Has(Option) then
    begin
      var Path := Context.FullPath(FArgs.Get(Option));
      if not IsFile(Path) and (Option = 'import-marks-if-exists') then
        Continue;
      if not IsFile(Path) then
        raise EPit.CreateFmt('cannot read ''%s'': No such file or directory', [FArgs.Get(Option)]);
      for var Pair in ReadMarks(Path) do
      begin
        FMarks.AddOrSetValue(TOid.Parse(Pair[1]), StrToInt(Pair[0]));
        FNext := Max(FNext, StrToInt(Pair[0]));
      end;
    end;

  var Revisions := RevisionsOf(FRepo, Names);
  // The references by name, with their objects
  var Tips: TArray<TRef> := [];
  var AddTip: TProc<string, TOid> :=
      procedure(Name: string; Id: TOid)
      begin
        for var Item in Tips do
          if Item.Name = Name then
            Exit;
        var Item := Default(TRef);
        Item.Name := Name;
        Item.Id := Id;
        Tips := Tips + [Item];
      end;
  for var Name in Names do
  begin
    var Text := Name;
    if Text.StartsWith('^') then
      Continue;
    if Text.Contains('..') then
      Text := Text.Substring(Text.LastIndexOf('..') + 2);
    if Text = '' then
      Text := 'HEAD';
    var Full := FullRefName(FRepo, Text);
    var Id: TOid;
    if (Full = '') or not FRepo.Refs.TryRead(Full, Id) then
    begin
      // Without a reference the name itself stands for one
      if TryResolveCommit(FRepo, Text, Id) then
        FSources.AddOrSetValue(Id, Text);
      Continue;
    end;
    if Full = 'HEAD' then
      Full := FRepo.Refs.FinalName(Full);
    AddTip(Full, Id);
  end;
  for var Item in FRepo.Refs.List do
    if FArgs.Has('all') or FArgs.Has('branches') and Item.Name.StartsWith('refs/heads/') or
        FArgs.Has('tags') and Item.Name.StartsWith('refs/tags/') then
    begin
      AddTip(Item.Name, Item.Id);
      var Id: TOid;
      if FRepo.Objects.TryPeel(Item.Id, TObjectKind.Commit, Id) then
        Revisions.Shown := Revisions.Shown + [Id];
    end;
  if Length(Revisions.Shown) = 0 then
    Exit;

  var Walk := Default(TWalkOptions);
  Walk.Order := TWalkOrder.Topological;
  Walk.FirstParent := FArgs.Has('first-parent');
  Walk.MaxCount := FArgs.GetInt('max-count', FArgs.GetInt('#', -1));
  Walk.Filter := TouchesPaths(FRepo, FSpec);
  var Commits := WalkCommits(FRepo.Objects, Revisions.Shown, Revisions.Hidden, Walk);
  for var Item in Tips do
  begin
    var Id: TOid;
    if FRepo.Objects.TryPeel(Item.Id, TObjectKind.Commit, Id) and
        not FSources.ContainsKey(Id) then
      FSources.Add(Id, Item.Name);
  end;
  // From children to parents
  for var Commit in WalkCommits(
    FRepo.Objects,
    Revisions.Shown,
    Revisions.Hidden,
    Default(TWalkOptions)
  ) do
  begin
    var Name: string;
    if FSources.TryGetValue(Commit.Id, Name) then
      for var Parent in Commit.Parents do
        if not FSources.ContainsKey(Parent) then
          FSources.Add(Parent, Name);
  end;

  if FArgs.Has('use-done-feature') then
    EmitLine('feature done');
  var Shown := THashSet<TOid>.Create;
  try
    for var Commit in Commits do
      Shown.Add(Commit.Id);
    var Count := 0;
    for var I := High(Commits) downto 0 do
    begin
      if FMarks.ContainsKey(Commits[I].Id) then
        Continue;
      ShowCommit(Commits[I], LivingParents(Commits[I], Shown));
      Inc(Count);
      if (FArgs.GetInt('progress', 0) > 0) and (Count mod FArgs.GetInt('progress', 0) = 0) then
        EmitLine('progress ' + Count.ToString + ' objects');
    end;
    // References to commits that belong to another one, and tags
    for var Pass := 1 to 2 do
      for var J := High(Tips) downto 0 do
      begin
        var Item := Tips[J];
        var IsTag := FRepo.Objects.Read(Item.Id).Kind = TObjectKind.Tag;
        if IsTag then
        begin
          if Pass = 2 then
            ShowTag(Item.Name, Item.Id);
          Continue;
        end;
        if Pass = 2 then
          Continue;
        var Source: string;
        if FSources.TryGetValue(Item.Id, Source) and (Source = Item.Name) and
            (Shown.Contains(Item.Id) or not FSpec.IsEmpty and (Length(Commits) > 0)) then
          Continue;
        var Id := Item.Id;
        while not Id.IsZero and not FMarks.ContainsKey(Id) do
          if FRepo.Objects.Read(Id).Kind = TObjectKind.Commit then
            Id := FRepo.Objects.ReadCommit(Id).FirstParent
          else
            Id := TOid.Zero;
        EmitLine('reset ' + TargetName(Item.Name));
        if Id.IsZero then
          EmitLine('from ' + Id.ToHex)
        else
          EmitLine('from :' + FMarks[Id].ToString);
        EmitLine('');
      end;
  finally
    Shown.Free;
  end;
  if FArgs.Has('use-done-feature') then
    EmitLine('done');
  if FArgs.Has('export-marks') then
  begin
    // Only commits, and tags when they were asked for
    var Kept := TDictionary<Integer, TOid>.Create;
    for var Id in FMarks.Keys.ToArray do
      if FRepo.Objects.Read(Id).Kind <> TObjectKind.Blob then
        Kept.Add(FMarks[Id], Id);
    WriteMarks(Context.FullPath(FArgs.Get('export-marks')), Kept);
    Kept.Free;
  end;
end;

{ fast-import }

type
  TImportedFile = record
    Mode: Integer;
    Id: TOid;
  end;

  TImporter = class(TRefObject)
  private
    FRepo: TRepo;
    FArgs: TArgs;
    FData: TBytes;
    FAt: Integer;
    // A line that was looked at but not used
    FLine: string;
    FHasLine: Boolean;
    FMarks: TDictionary<Integer, TOid>;
    // What the references are going to be, in the order they came
    FTips: TDictionary<string, TOid>;
    FNames: TArray<string>;
    FIsDone: Boolean;
    FDateFormat: string;
    FExportMarks: string;
    function NextLine(out Line: string): Boolean;
    procedure Unread(const Line: string);
    function Peek(const Start: string; out Rest: string): Boolean;
    function ReadData: TBytes;
    function ReadMark: Integer;
    procedure SetMark(Number: Integer; const Id: TOid);
    function ReadIdent(const Text: string): string;
    function CommitOf(const Text: string): TOid;
    procedure SetTip(const Name: string; const Id: TOid);
    procedure ImportBlob;
    procedure ImportCommit(const Name: string);
    procedure ImportTag(const Name: string);
    procedure ImportReset(const Name: string);
    procedure ChangeFiles(const Files: TDictionary<string, TImportedFile>; const Base: TOid);
    function WriteFiles(const Files: TDictionary<string, TImportedFile>): TOid;
    procedure LoadMarks(const Context: TContext; const Name: string; MustExist: Boolean);
    procedure UseFeature(const Context: TContext; const Text: string);
    function UpdateRefs: Integer;
  public
    constructor Create(const Context: TContext);
    destructor Destroy; override;
    function Run(const Context: TContext): Integer;
  end;

constructor TImporter.Create(const Context: TContext);
begin
  inherited Create;
  FRepo := Context.Repo;
  FArgs := TArgs.Create(
    Context.Arguments,
    'quiet stats force done date-format= export-marks= import-marks= import-marks-if-exists= ' +
        'relative-marks no-relative-marks allow-unsafe-features active-branches= depth= ' +
        'big-file-threshold= max-pack-size='
  );
  FMarks := TDictionary<Integer, TOid>.Create;
  FTips := TDictionary<string, TOid>.Create;
  FDateFormat := FArgs.Get('date-format', 'raw');
  FExportMarks := FArgs.Get('export-marks');
end;

destructor TImporter.Destroy;
begin
  FMarks.Free;
  FTips.Free;
  inherited Destroy;
end;

function TImporter.NextLine(out Line: string): Boolean;
begin
  Line := '';
  if FHasLine then
  begin
    Line := FLine;
    FHasLine := False;
    Exit(True);
  end;
  while True do
  begin
    Line := '';
    if FAt >= Length(FData) then
      Exit(False);
    var Stop := IndexOfByte(FData, 10, FAt);
    if Stop < 0 then
      Stop := Length(FData);
    Line := TextOf(FData, FAt, Stop - FAt);
    FAt := Stop + 1;
    if not Line.StartsWith('#') then
      Exit(True);
  end;
  Result := False;
end;

procedure TImporter.Unread(const Line: string);
begin
  FLine := Line;
  FHasLine := True;
end;

// Takes the next line when it starts so
function TImporter.Peek(const Start: string; out Rest: string): Boolean;
begin
  Rest := '';
  var Line: string;
  if not NextLine(Line) then
    Exit(False);
  if not Line.StartsWith(Start) then
  begin
    Unread(Line);
    Exit(False);
  end;
  Rest := Line.Substring(Length(Start));
  Result := True;
end;

function TImporter.ReadData: TBytes;
begin
  var Text: string;
  if not Peek('data ', Text) then
  begin
    NextLine(Text);
    raise EPit.CreateFmt('expected ''data n'' command, found: %s', [Text]);
  end;
  var Size: Integer;
  if Text.StartsWith('<<') then
  begin
    // Up to a line with only the word
    var Target := TByteBuilder.Create;
    var Word := Text.Substring(2);
    while True do
    begin
      if FAt >= Length(FData) then
        raise EPit.CreateFmt('EOF in data (terminator ''%s'' not found)', [Word]);
      var Stop := IndexOfByte(FData, 10, FAt);
      if Stop < 0 then
        Stop := Length(FData);
      if TextOf(FData, FAt, Stop - FAt) = Word then
      begin
        FAt := Stop + 1;
        Break;
      end;
      Target.Add(FData, FAt, Min(Stop + 1, Length(FData)) - FAt);
      FAt := Stop + 1;
    end;
    Result := Target.ToBytes;
  end
  else
  begin
    if not TryStrToInt(Text, Size) or (Size < 0) then
      raise EPit.CreateFmt('expected ''data n'' command, found: data %s', [Text]);
    if FAt + Size > Length(FData) then
      raise EPit.CreateFmt('EOF in data (%d bytes remaining)', [FAt + Size - Length(FData)]);
    Result := Copy(FData, FAt, Size);
    Inc(FAt, Size);
  end;
  // A line break after the data does not count
  if (FAt < Length(FData)) and (FData[FAt] = 10) then
    Inc(FAt);
end;

function TImporter.ReadMark: Integer;
begin
  Result := 0;
  var Text: string;
  if Peek('mark :', Text) then
    if not TryStrToInt(Text, Result) or (Result <= 0) then
      raise EPit.CreateFmt('invalid mark: :%s', [Text]);
  Peek('original-oid ', Text);
end;

procedure TImporter.SetMark(Number: Integer; const Id: TOid);
begin
  if Number > 0 then
    FMarks.AddOrSetValue(Number, Id);
end;

function TImporter.ReadIdent(const Text: string): string;
begin
  var Close := Text.LastIndexOf('>');
  if Close < 0 then
    raise EPit.CreateFmt('missing > in ident string: %s', [Text]);
  var Who := Text.Substring(0, Close + 1);
  var Date := Text.Substring(Close + 1).Trim;
  case FDateFormat of
    'now':
    begin
      if Date <> 'now' then
        raise EPit.CreateFmt('date in ident must be ''now'': %s', [Text]);
      Date := DateFrom('');
    end;
    'rfc2822': Date := ParseDate(Date);
  else
    var Words := Date.Split([' ']);
    if (Length(Words) <> 2) or not IsDigits(Words[0]) then
      raise EPit.CreateFmt('Invalid raw date "%s" in ident: %s', [Date, Text]);
  end;
  Result := Who + ' ' + Date;
end;

function TImporter.CommitOf(const Text: string): TOid;
begin
  if Text.StartsWith(':') then
  begin
    var Number: Integer;
    if not TryStrToInt(Text.Substring(1), Number) or not FMarks.TryGetValue(Number, Result) then
      raise EPit.CreateFmt('mark :%s not declared', [Text.Substring(1)]);
    Exit;
  end;
  var Name := Text;
  if Name.EndsWith('^0') then
    Name := Copy(Name, 1, Length(Name) - 2);
  if FTips.TryGetValue(Name, Result) then
    Exit;
  if not TryResolve(FRepo, Text, Result) then
    raise EPit.CreateFmt('invalid ref name or SHA1 expression: %s', [Text]);
end;

procedure TImporter.SetTip(const Name: string; const Id: TOid);
begin
  if not TArray.Contains<string>(FNames, Name) then
    FNames := FNames + [Name];
  FTips.AddOrSetValue(Name, Id);
end;

procedure TImporter.ImportBlob;
begin
  var Number := ReadMark;
  SetMark(Number, FRepo.Objects.Write(TObjectKind.Blob, ReadData));
end;

// The path at a position of a line, which can be in quotes. At moves after it
function ReadPath(const Text: string; var At: Integer; IsLast: Boolean): string;
begin
  if (At <= Length(Text)) and (Text[At] = '"') then
    Exit(UnquoteName(Text, At));
  var Start := At;
  if IsLast then
    At := Length(Text) + 1
  else
    while (At <= Length(Text)) and (Text[At] <> ' ') do
      Inc(At);
  Result := Copy(Text, Start, At - Start);
end;

// The files at the path or below it
function FilesAt(const Files: TDictionary<string, TImportedFile>; const Path: string): TArray<
  string
>;
begin
  Result := [];
  if Files.ContainsKey(Path) then
    Exit([Path]);
  for var Name in Files.Keys.ToArray do
    if (Path = '') or Name.StartsWith(Path + '/') then
      Result := Result + [Name];
end;

procedure TImporter.ChangeFiles(
  const Files: TDictionary<string, TImportedFile>;
  const Base: TOid
);
begin
  var Line: string;
  while NextLine(Line) do
  begin
    if Line.StartsWith('M ') then
    begin
      var Words := Line.Split([' ']);
      if Length(Words) < 4 then
        raise EPit.CreateFmt('corrupt mode: %s', [Line]);
      var Item := Default(TImportedFile);
      case Words[1] of
        '644', '100644': Item.Mode := ModeFile;
        '755', '100755': Item.Mode := ModeExecutable;
        '120000': Item.Mode := ModeLink;
        '160000': Item.Mode := ModeSubmodule;
        '040000', '40000': Item.Mode := ModeTree;
      else
        raise EPit.CreateFmt('corrupt mode: %s', [Line]);
      end;
      var At := Length(Words[1]) + Length(Words[2]) + 5;
      var Path := ReadPath(Line, At, True);
      if Words[2] = 'inline' then
        Item.Id := FRepo.Objects.Write(TObjectKind.Blob, ReadData)
      else if Words[2].StartsWith(':') then
        Item.Id := CommitOf(Words[2])
      else if not TOid.TryParse(Words[2], Item.Id) then
        raise EPit.CreateFmt('invalid dataref: %s', [Line]);
      // A file takes the place of a directory and the other way round
      for var Name in FilesAt(Files, Path) do
        Files.Remove(Name);
      var Parent := ParentOf(Path);
      while Parent <> '' do
      begin
        Files.Remove(Parent);
        Parent := ParentOf(Parent);
      end;
      if Item.Mode = ModeTree then
      begin
        for var Entry in FlattenTree(FRepo.Objects, Item.Id) do
        begin
          var Below := Default(TImportedFile);
          Below.Mode := Entry.Mode;
          Below.Id := Entry.Id;
          Files.AddOrSetValue(JoinPath(Path, Entry.Path), Below);
        end;
        Continue;
      end;
      Files.AddOrSetValue(Path, Item);
    end
    else if Line.StartsWith('D ') then
    begin
      var At := 3;
      for var Name in FilesAt(Files, ReadPath(Line, At, True)) do
        Files.Remove(Name);
    end
    else if Line.StartsWith('R ') or Line.StartsWith('C ') then
    begin
      var At := 3;
      var Source := ReadPath(Line, At, False);
      Inc(At);
      var Target := ReadPath(Line, At, True);
      var Names := FilesAt(Files, Source);
      if Length(Names) = 0 then
        raise EPit.CreateFmt('path %s not in branch', [Source]);
      var Moved: TArray<TImportedFile> := [];
      for var Name in Names do
      begin
        Moved := Moved + [Files[Name]];
        if Line.StartsWith('R ') then
          Files.Remove(Name);
      end;
      for var Name in FilesAt(Files, Target) do
        Files.Remove(Name);
      for var I := 0 to High(Names) do
        if Names[I] = Source then
          Files.AddOrSetValue(Target, Moved[I])
        else
          Files.AddOrSetValue(JoinPath(Target, Names[I].Substring(Length(Source) + 1)), Moved[I]);
    end
    else if Line.StartsWith('N ') then
    begin
      // A note: its path is the name of the commit
      var Words := Line.Split([' ']);
      if Length(Words) <> 3 then
        raise EPit.CreateFmt('invalid dataref: %s', [Line]);
      var Item := Default(TImportedFile);
      Item.Mode := ModeFile;
      var Path := '';
      if Words[1] = 'inline' then
      begin
        Item.Id := FRepo.Objects.Write(TObjectKind.Blob, ReadData);
        Path := CommitOf(Words[2]).ToHex;
      end
      else
      begin
        Path := CommitOf(Words[2]).ToHex;
        if Words[1].StartsWith(':') then
          Item.Id := CommitOf(Words[1])
        else
          Item.Id := TOid.Parse(Words[1]);
      end;
      for var Name in Files.Keys.ToArray do
        if Name.Replace('/', '') = Path then
          Files.Remove(Name);
      if not Item.Id.IsZero then
        Files.AddOrSetValue(Path, Item);
    end
    else if Line = 'deleteall' then
      Files.Clear
    else if Line = '' then
      Exit
    else
    begin
      Unread(Line);
      Exit;
    end;
  end;
end;

function TImporter.WriteFiles(const Files: TDictionary<string, TImportedFile>): TOid;
begin
  var Build: TFunc<string, TArray<string>, TOid> := nil;
  Build :=
      function(Prefix: string; Names: TArray<string>): TOid
      begin
        var Entries: TArray<TTreeEntry> := [];
        var I := 0;
        while I < Length(Names) do
        begin
          var Rest := Names[I].Substring(Length(Prefix));
          var Entry := Default(TTreeEntry);
          var Slash := Rest.IndexOf('/');
          if Slash < 0 then
          begin
            Entry.Name := Rest;
            Entry.Mode := Files[Names[I]].Mode;
            Entry.Id := Files[Names[I]].Id;
            Inc(I);
          end
          else
          begin
            // Sorted names below one directory follow each other
            var Folder := Prefix + Rest.Substring(0, Slash + 1);
            var First := I;
            while (I < Length(Names)) and Names[I].StartsWith(Folder) do
              Inc(I);
            Entry.Name := Rest.Substring(0, Slash);
            Entry.Mode := ModeTree;
            Entry.Id := Build(Folder, Copy(Names, First, I - First));
          end;
          Entries := Entries + [Entry];
        end;
        SortTree(Entries);
        Result := FRepo.Objects.Write(TObjectKind.Tree, BuildTree(Entries));
      end;
  var Sorted := Files.Keys.ToArray;
  TArray.Sort<string>(Sorted);
  Result := Build('', Sorted);
end;

procedure TImporter.ImportCommit(const Name: string);
begin
  if not IsValidRefName(Name) then
    raise EPit.CreateFmt('branch name doesn''t conform to GIT standards: %s', [Name]);
  var Number := ReadMark;
  var Author := '';
  var Text: string;
  if Peek('author ', Text) then
    Author := ReadIdent(Text);
  if not Peek('committer ', Text) then
    raise EPit.Create('expected committer but didn''t get one');
  var Committer := ReadIdent(Text);
  if Author = '' then
    Author := Committer;
  var Encoding := '';
  Peek('encoding ', Encoding);
  var Message := ReadData;
  var Parents: TArray<TOid> := [];
  if Peek('from ', Text) then
  begin
    var Id := CommitOf(Text);
    if not Id.IsZero then
      Parents := [FRepo.Objects.Peel(Id, TObjectKind.Commit)];
  end
  else
  begin
    // The commit goes on top of the branch
    var Tip: TOid;
    if FTips.TryGetValue(Name, Tip) and not Tip.IsZero then
      Parents := [Tip];
  end;
  while Peek('merge ', Text) do
    Parents := Parents + [FRepo.Objects.Peel(CommitOf(Text), TObjectKind.Commit)];
  var Files := TDictionary<string, TImportedFile>.Create;
  try
    if Length(Parents) > 0 then
      for var Entry in FlattenTree(
        FRepo.Objects,
        FRepo.Objects.ReadCommit(Parents[0]).Tree
      ) do
      begin
        var Item := Default(TImportedFile);
        Item.Mode := Entry.Mode;
        Item.Id := Entry.Id;
        Files.Add(Entry.Path, Item);
      end;
    ChangeFiles(Files, TOid.Zero);
    var Target := TByteBuilder.Create;
    Target.AddLine('tree ' + WriteFiles(Files).ToHex);
    for var Parent in Parents do
      Target.AddLine('parent ' + Parent.ToHex);
    Target.AddLine('author ' + Author);
    Target.AddLine('committer ' + Committer);
    if Encoding <> '' then
      Target.AddLine('encoding ' + Encoding);
    Target.AddLine('');
    Target.Add(Message);
    var Id := FRepo.Objects.Write(TObjectKind.Commit, Target.ToBytes);
    SetMark(Number, Id);
    SetTip(Name, Id);
  finally
    Files.Free;
  end;
end;

procedure TImporter.ImportTag(const Name: string);
begin
  var Number := ReadMark;
  var Text: string;
  if not Peek('from ', Text) then
    raise EPit.CreateFmt('expected from command, got %s', ['']);
  var Target := CommitOf(Text);
  Peek('original-oid ', Text);
  var Tagger := '';
  if Peek('tagger ', Text) then
    Tagger := 'tagger ' + ReadIdent(Text) + NewLine;
  var Message := ReadData;
  var Kind: TObjectKind;
  var Size: Integer;
  FRepo.Objects.TryHead(Target, Kind, Size);
  var Data := TByteBuilder.Create;
  Data.AddText(
    'object ' + Target.ToHex + #10'type ' + KindNames[Kind] + #10'tag ' + Name + #10 + Tagger + #10
  );
  Data.Add(Message);
  var Id := FRepo.Objects.Write(TObjectKind.Tag, Data.ToBytes);
  SetMark(Number, Id);
  SetTip('refs/tags/' + Name, Id);
end;

procedure TImporter.ImportReset(const Name: string);
begin
  var Text: string;
  if Peek('from ', Text) then
    SetTip(Name, CommitOf(Text))
  else if FTips.ContainsKey(Name) then
    FTips[Name] := TOid.Zero;
end;

procedure TImporter.LoadMarks(const Context: TContext; const Name: string; MustExist: Boolean);
begin
  var Path := Context.FullPath(Name);
  if not IsFile(Path) then
    if MustExist then
      raise EPit.CreateFmt('cannot read ''%s'': No such file or directory', [Name])
    else
      Exit;
  for var Pair in ReadMarks(Path) do
    FMarks.AddOrSetValue(StrToInt(Pair[0]), TOid.Parse(Pair[1]));
end;

procedure TImporter.UseFeature(const Context: TContext; const Text: string);
begin
  var Name := Text;
  var Value := '';
  if Text.Contains('=') then
  begin
    Name := Text.Substring(0, Text.IndexOf('='));
    Value := Text.Substring(Text.IndexOf('=') + 1);
  end;
  case Name of
    'date-format': FDateFormat := Value;
    'done': FIsDone := False;
    'force', 'notes', 'ls', 'cat-blob', 'get-mark', 'relative-marks', 'no-relative-marks': ;
    'import-marks', 'import-marks-if-exists', 'export-marks':
    begin
      if not FArgs.Has('allow-unsafe-features') then
        raise EPit.CreateFmt(
          'feature ''%s'' forbidden in input without --allow-unsafe-features',
          [Name]
        );
      if Name = 'export-marks' then
      begin
        if FExportMarks = '' then
          FExportMarks := Value;
      end
      else
        LoadMarks(Context, Value, Name = 'import-marks');
    end;
  else
    raise EPit.CreateFmt('this version of fast-import does not support feature %s.', [Text]);
  end;
end;

function TImporter.UpdateRefs: Integer;
begin
  Result := 0;
  for var Name in FNames do
  begin
    var Id := FTips[Name];
    var Old: TOid;
    if not FRepo.Refs.TryRead(Name, Old) then
      Old := TOid.Zero;
    if Id = Old then
      Continue;
    if Id.IsZero then
    begin
      if FArgs.Has('force') and not Old.IsZero then
        FRepo.Refs.DeleteFrom(Name, Old);
      Continue;
    end;
    var OldCommit: TOid;
    var NewCommit: TOid;
    if not Old.IsZero and not FArgs.Has('force') and not Name.StartsWith('refs/tags/') and
        FRepo.Objects.TryPeel(Old, TObjectKind.Commit, OldCommit) and
        FRepo.Objects.TryPeel(Id, TObjectKind.Commit, NewCommit) and
        not IsAncestor(FRepo.Objects, OldCommit, NewCommit) then
    begin
      Note(
        'warning: Not updating ' + Name + ' (new tip ' + Id.ToHex + ' does not contain ' +
            Old.ToHex + ')'
      );
      Result := 1;
      Continue;
    end;
    FRepo.Refs.UpdateFrom(Name, Old, Id, 'fast-import');
  end;
end;

function TImporter.Run(const Context: TContext): Integer;
begin
  for var Name in FArgs.GetAll('import-marks') do
    LoadMarks(Context, Name, True);
  for var Name in FArgs.GetAll('import-marks-if-exists') do
    LoadMarks(Context, Name, False);
  FData := ReadInput;
  var NeedsDone := FArgs.Has('done');
  var Line: string;
  while NextLine(Line) do
  begin
    if Line = '' then
      Continue;
    if Line = 'blob' then
      ImportBlob
    else if Line.StartsWith('commit ') then
      ImportCommit(Line.Substring(7))
    else if Line.StartsWith('tag ') then
      ImportTag(Line.Substring(4))
    else if Line.StartsWith('reset ') then
      ImportReset(Line.Substring(6))
    else if Line = 'checkpoint' then
    begin
      UpdateRefs;
    end
    else if Line.StartsWith('progress ') then
      EmitLine(Line)
    else if Line.StartsWith('feature ') then
    begin
      NeedsDone := NeedsDone or (Line = 'feature done');
      UseFeature(Context, Line.Substring(8));
    end
    else if Line.StartsWith('option ') then
    begin
      // Options for git itself have to be known, the ones of others do not matter
      if Line.StartsWith('option git ') and (Line <> 'option git quiet') and
          (Line <> 'option git stats') then
        raise EPit.CreateFmt('this version of fast-import does not support option: %s', [Line]);
    end
    else if Line.StartsWith('get-mark :') then
      EmitLine(CommitOf(Line.Substring(9)).ToHex)
    else if Line.StartsWith('cat-blob ') then
    begin
      var Id := CommitOf(Line.Substring(9));
      var Data := FRepo.Objects.ReadBlob(Id);
      EmitLine(Id.ToHex + ' blob ' + Length(Data).ToString);
      EmitBytes(Data);
      EmitLine('');
    end
    else if Line = 'done' then
    begin
      FIsDone := True;
      Break;
    end
    else
      raise EPit.CreateFmt('Unsupported command: %s', [Line]);
  end;
  if NeedsDone and not FIsDone then
    raise EPit.Create('stream ends early');
  Result := UpdateRefs;
  if FExportMarks <> '' then
    WriteMarks(Context.FullPath(FExportMarks), FMarks);
end;

function RunFastExport(const Context: TContext): Integer;
begin
  Result := TExporter.Create(Context).Run(Context);
end;

function RunFastImport(const Context: TContext): Integer;
begin
  Result := TImporter.Create(Context).Run(Context);
end;

procedure RegisterFastExport;
begin
  RegisterCommand('fast-export', 'Write histories as a stream of commands', RunFastExport);
  RegisterCommand('fast-import', 'Make objects and references of such a stream', RunFastImport);
end;

end.
