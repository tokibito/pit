unit Pit.GraphWriter;

// Writes the commit graph (gitformat-commit-graph) and the command `commit-graph`.

interface

uses
  Pit.Base,
  Pit.Oid,
  Pit.Repo;

type
  TGraphSplit = (
    // One file
    None,
    // A new file on top of the chain, joined with small ones below it
    Chain,
    NoMerge,
    // A chain of one file
    Replace
  );

  TGraphOptions = record
    Split: TGraphSplit;
    // 1 to add filters of the changed paths, -1 to leave them out, 0 to do as the old file
    ChangedPaths: Integer;
    // Also the commits of the graph there is
    Append: Boolean;
    SizeMultiple: Integer;
    MaxCommits: Integer;
    // How many filters are made in one run; less than 0 for no limit
    MaxFilters: Integer;
    // Files that are no longer in the chain are deleted when they are older
    ExpireBefore: Int64;
    class function Default: TGraphOptions; static;
  end;

// Writes a graph with the commits that can be reached from the tips
procedure WriteCommitGraph(
  const Repo: TRepo;
  const Tips: TArray<TOid>;
  const Options: TGraphOptions
);
// The commits of all references
function GraphTips(const Repo: TRepo): TArray<TOid>;
// After gc or fetch, when Setting (such as gc.writeCommitGraph) says so
procedure UpdateCommitGraph(
  const Repo: TRepo;
  const Setting: string;
  DefaultValue: Boolean;
  Split: Boolean
);

// Removes a graph that has commits which are not there any more
procedure DropStaleGraph(const Repo: TRepo);

procedure RegisterGraph;

implementation

uses
  Pit.Changes,
  Pit.Command,
  Pit.CommitGraph,
  Pit.Dates,
  Pit.Files,
  Pit.Objects,
  Pit.Output,
  Pit.Pack,
  Puy.Console,
  System.Classes,
  System.Generics.Collections,
  System.SysUtils;

class function TGraphOptions.Default: TGraphOptions;
begin
  Result := System.Default(TGraphOptions);
  Result.SizeMultiple := 2;
  Result.MaxFilters := -1;
  Result.ExpireBefore := High(Int64);
end;

type
  // What the file has about a commit
  TGraphNode = class(TRefObject)
  public
    Commit: TCommit;
    Position: Integer;
    // 0 until it is known
    Level: Integer;
    Date: Int64;
  end;

  TGraphWriter = class(TRefObject)
  private
    FRepo: TRepo;
    FOptions: TGraphOptions;
    // The files that stay below the new one
    FBase: TCommitGraph;
    // For the filters that were made before
    FOld: TCommitGraph;
    FNodes: TDictionary<TOid, TGraphNode>;
    FMade: Integer;
    procedure Collect(const Tips: TArray<TOid>);
    procedure Count(const Top: TGraphNode);
    function ParentPosition(const Id: TOid): Integer;
    function FilterOf(const Commit: TCommit): TBytes;
    function Build: TBytes;
  public
    constructor Create(const ARepo: TRepo; const AOptions: TGraphOptions);
    destructor Destroy; override;
    procedure Run(const Tips: TArray<TOid>);
  end;

constructor TGraphWriter.Create(const ARepo: TRepo; const AOptions: TGraphOptions);
begin
  inherited Create;
  FRepo := ARepo;
  FOptions := AOptions;
  FNodes := TDictionary<TOid, TGraphNode>.Create;
end;

destructor TGraphWriter.Destroy;
begin
  FNodes.Free;
  inherited Destroy;
end;

// All commits that can be reached and are not in the files below
procedure TGraphWriter.Collect(const Tips: TArray<TOid>);
begin
  var Pending := TVec<TCommit>.Create;
  var Add: TProc<TCommit> :=
      procedure(Commit: TCommit)
      begin
        if FNodes.ContainsKey(Commit.Id) or (FBase <> nil) and (FBase.Find(Commit.Id) >= 0) then
          Exit;
        var Node := TGraphNode.Create;
        Node.Commit := Commit;
        FNodes.Add(Commit.Id, Node);
        Pending.Add(Commit);
      end;
  for var Id in Tips do
    Add(FRepo.Objects.ReadCommit(Id));
  while Pending.Count > 0 do
    for var Parent in FRepo.Objects.ReadParents(Pending.Pop) do
      Add(Parent);
end;

// The generation of a commit: the longest way to a commit without parents (from 1 on), and a date
// that is larger than the ones of all parents
procedure TGraphWriter.Count(const Top: TGraphNode);
const
  MaxLevel = $3FFFFFFF;
begin
  var Pending := TVec<TGraphNode>.Create;
  Pending.Add(Top);
  while Pending.Count > 0 do
  begin
    var Node := Pending.Last;
    if Node.Level > 0 then
    begin
      Pending.Pop;
      Continue;
    end;
    var Level := 0;
    var Date: Int64 := 0;
    var IsReady := True;
    for var Id in Node.Commit.Parents do
    begin
      var Parent: TGraphNode;
      var ParentLevel := 0;
      var ParentDate: Int64 := 0;
      if FNodes.TryGetValue(Id, Parent) then
      begin
        if Parent.Level = 0 then
        begin
          Pending.Add(Parent);
          IsReady := False;
          Continue;
        end;
        ParentLevel := Parent.Level;
        ParentDate := Parent.Date;
      end
      else
      begin
        var Position := FBase.Find(Id);
        ParentLevel := FBase.LevelAt(Position);
        if FBase.HasDates then
          ParentDate := FBase.GenerationAt(Position);
      end;
      if ParentLevel > Level then
        Level := ParentLevel;
      if ParentDate > Date then
        Date := ParentDate;
    end;
    if not IsReady then
      Continue;
    Node.Level := Level + 1;
    if Node.Level > MaxLevel then
      Node.Level := MaxLevel;
    Node.Date := Date + 1;
    if Node.Commit.Time > Date then
      Node.Date := Node.Commit.Time;
    Pending.Pop;
  end;
end;

function TGraphWriter.ParentPosition(const Id: TOid): Integer;
begin
  var Node: TGraphNode;
  if FNodes.TryGetValue(Id, Node) then
    Exit(Node.Position);
  Result := -1;
  if FBase <> nil then
    Result := FBase.Find(Id);
  if Result < 0 then
    raise EPit.CreateFmt('missing parent %s for the commit-graph', [Id.ToHex]);
end;

// The paths that differ from the first parent, with the directories above them
function TGraphWriter.FilterOf(const Commit: TCommit): TBytes;
begin
  if FOld <> nil then
  begin
    var Position := FOld.Find(Commit.Id);
    if Position >= 0 then
    begin
      Result := FOld.FilterAt(Position);
      if Length(Result) > 0 then
        Exit;
    end;
  end;
  if (FOptions.MaxFilters >= 0) and (FMade >= FOptions.MaxFilters) then
    Exit([]);
  Inc(FMade);
  var OldTree := TOid.Zero;
  if Length(Commit.Parents) > 0 then
    OldTree := FRepo.Objects.ReadCommit(Commit.Parents[0]).Tree;
  var Changes := DiffTrees(FRepo.Objects, OldTree, Commit.Tree);
  if Length(Changes) > MaxFilterPaths then
    Exit([$FF]);
  var Paths := THashSet<string>.Create;
  try
    for var Change in Changes do
    begin
      var Path := Change.Path;
      while (Path <> '') and Paths.Add(Path) do
        Path := ParentOf(Path);
    end;
    Result := BuildFilter(Paths.ToArray);
  finally
    Paths.Free;
  end;
end;

function TGraphWriter.Build: TBytes;
begin
  var Ids := FNodes.Keys.ToArray;
  SortOids(Ids);
  var Nodes: TArray<TGraphNode>;
  SetLength(Nodes, Length(Ids));
  var Below := 0;
  if FBase <> nil then
    Below := FBase.Count;
  for var I := 0 to High(Ids) do
  begin
    Nodes[I] := FNodes[Ids[I]];
    Nodes[I].Position := Below + I;
  end;

  var Fanout := TByteBuilder.Create;
  var At := 0;
  for var First := 0 to 255 do
  begin
    while (At < Length(Ids)) and (Integer(Ids[At].A shr 56) <= First) do
      Inc(At);
    Fanout.AddBE32(At);
  end;
  var Names := TByteBuilder.Create;
  var Commits := TByteBuilder.Create;
  var Edges := TByteBuilder.Create;
  var EdgeCount := 0;
  for var Node in Nodes do
  begin
    Count(Node);
    Node.Commit.Id.AppendTo(Names);
    Node.Commit.Tree.AppendTo(Commits);
    var Parents := Node.Commit.Parents;
    if Length(Parents) = 0 then
      Commits.AddBE32(NoParent)
    else
      Commits.AddBE32(ParentPosition(Parents[0]));
    if Length(Parents) < 2 then
      Commits.AddBE32(NoParent)
    else if Length(Parents) = 2 then
      Commits.AddBE32(ParentPosition(Parents[1]))
    else
    begin
      Commits.AddBE32($80000000 + EdgeCount);
      for var I := 1 to High(Parents) do
      begin
        var Edge := Int64(ParentPosition(Parents[I]));
        if I = High(Parents) then
          Edge := Edge or $80000000;
        Edges.AddBE32(Edge);
        Inc(EdgeCount);
      end;
    end;
    Commits.AddBE32(Int64(Node.Level) shl 2 or Node.Commit.Time shr 32 and 3);
    Commits.AddBE32(Node.Commit.Time and $FFFFFFFF);
  end;

  var ChunkNames: TArray<string> := ['OIDF', 'OIDL', 'CDAT'];
  var Chunks: TArray<TBytes> := [Fanout.ToBytes, Names.ToBytes, Commits.ToBytes];
  // All files of a chain have the dates, or none
  if (FRepo.Config.GetInt('commitgraph.generationversion', 2) = 2) and
      ((FBase = nil) or FBase.HasDates) then
  begin
    var Offsets := TByteBuilder.Create;
    var Far := TByteBuilder.Create;
    var FarCount := 0;
    for var Node in Nodes do
    begin
      var Offset := Node.Date - Node.Commit.Time;
      if Offset <= $7FFFFFFF then
        Offsets.AddBE32(Offset)
      else
      begin
        Offsets.AddBE32($80000000 + FarCount);
        Far.AddBE64(Offset);
        Inc(FarCount);
      end;
    end;
    ChunkNames := ChunkNames + ['GDA2'];
    Chunks := Chunks + [Offsets.ToBytes];
    if FarCount > 0 then
    begin
      ChunkNames := ChunkNames + ['GDO2'];
      Chunks := Chunks + [Far.ToBytes];
    end;
  end;
  if EdgeCount > 0 then
  begin
    ChunkNames := ChunkNames + ['EDGE'];
    Chunks := Chunks + [Edges.ToBytes];
  end;
  if FOptions.ChangedPaths > 0 then
  begin
    var Ends := TByteBuilder.Create;
    var Filters := TByteBuilder.Create;
    Filters.AddBE32(1);
    Filters.AddBE32(FilterHashes);
    Filters.AddBE32(FilterBits);
    for var Node in Nodes do
    begin
      Filters.Add(FilterOf(Node.Commit));
      Ends.AddBE32(Filters.Size - 12);
    end;
    ChunkNames := ChunkNames + ['BIDX', 'BDAT'];
    Chunks := Chunks + [Ends.ToBytes, Filters.ToBytes];
  end;
  var BaseCount := 0;
  if FBase <> nil then
  begin
    BaseCount := Length(FBase.Layers);
    var Bases := TByteBuilder.Create;
    for var Layer in FBase.Layers do
      Layer.Name.AppendTo(Bases);
    ChunkNames := ChunkNames + ['BASE'];
    Chunks := Chunks + [Bases.ToBytes];
  end;

  var Target := TByteBuilder.Create;
  Target.AddBE32(GraphSignature);
  Target.AddByte(1);
  if OidSize = 32 then
    Target.AddByte(2)
  else
    Target.AddByte(1);
  Target.AddByte(Length(Chunks));
  Target.AddByte(BaseCount);
  var Offset := Int64(8 + 12 * (Length(Chunks) + 1));
  for var I := 0 to High(Chunks) do
  begin
    Target.AddText(ChunkNames[I]);
    Target.AddBE64(Offset);
    Inc(Offset, Length(Chunks[I]));
  end;
  Target.AddBE32(0);
  Target.AddBE64(Offset);
  for var Chunk in Chunks do
    Target.Add(Chunk);
  Target.Add(ChecksumOf(Target.ToBytes));
  Result := Target.ToBytes;
end;

procedure TGraphWriter.Run(const Tips: TArray<TOid>);
begin
  var Directory := FRepo.Objects.Directory;
  var Folder := Directory + '/info/commit-graphs';
  // What is read from the old files is as true as the commits
  FOld := FRepo.Objects.Graph;
  if FOptions.ChangedPaths = 0 then
    if FOld <> nil then
      for var Layer in FOld.Layers do
        if Layer.HasFilters then
          FOptions.ChangedPaths := 1;
  var Wanted := Tips;
  if FOptions.Append and (FOld <> nil) then
    for var I := 0 to FOld.Count - 1 do
      Wanted := Wanted + [FOld.IdAt(I)];
  var IsSplit := FOptions.Split <> TGraphSplit.None;
  if IsSplit and (FOptions.Split <> TGraphSplit.Replace) then
    FBase := FOld;
  Collect(Wanted);
  if FNodes.Count = 0 then
    Exit;
  if FOptions.Split = TGraphSplit.Chain then
  begin
    // A file joins the ones below that are not much larger
    var Total := FNodes.Count;
    var Kept: TArray<TGraphLayer> := [];
    if FBase <> nil then
      Kept := FBase.Layers;
    while (Length(Kept) > 0) and
        ((Kept[High(Kept)].Count <= FOptions.SizeMultiple * Total) or
        (FOptions.MaxCommits > 0) and (Total > FOptions.MaxCommits)) do
    begin
      var Top := Kept[High(Kept)];
      Kept := Copy(Kept, 0, High(Kept));
      Inc(Total, Top.Count);
      for var I := 0 to Top.Count - 1 do
      begin
        var Node := TGraphNode.Create;
        Node.Commit := FRepo.Objects.ReadCommit(Top.IdAt(I));
        FNodes.Add(Node.Commit.Id, Node);
      end;
    end;
    FBase := nil;
    if Length(Kept) > 0 then
      FBase := TCommitGraph.Create(Kept);
  end;
  var Data := Build;
  if not IsSplit then
  begin
    var Lock := TLockFile.Create(Directory + '/info/commit-graph');
    Lock.Commit(Data);
    SetReadOnly(Directory + '/info/commit-graph');
    RemoveTree(Folder);
    FRepo.Objects.ForgetCommits;
    Exit;
  end;
  var Lock := TLockFile.Create(Folder + '/commit-graph-chain');
  var Chain := '';
  var Used := THashSet<string>.Create;
  try
    if FBase <> nil then
      for var Layer in FBase.Layers do
      begin
        var Name := 'graph-' + Layer.Name.ToHex + '.graph';
        Used.Add(Name);
        Chain := Chain + Layer.Name.ToHex + NewLine;
        // The one file there was becomes the lowest of the chain
        if not IsFile(Folder + '/' + Name) then
        begin
          WriteFile(Folder + '/' + Name, Layer.Data);
          SetReadOnly(Folder + '/' + Name);
        end;
      end;
    var Id := TOid.FromBytes(Data, Length(Data) - OidSize).ToHex;
    var Path := Folder + '/graph-' + Id + '.graph';
    Used.Add(NameOf(Path));
    if not IsFile(Path) then
    begin
      WriteFile(Path, Data);
      SetReadOnly(Path);
    end;
    Lock.Commit(BytesOf(Chain + Id + NewLine));
    SetReadOnly(Folder + '/commit-graph-chain');
    RemoveFile(Directory + '/info/commit-graph');
    for var Entry in TFileSystem.Host.ListDirectory(Folder) do
      if Entry.Name.EndsWith('.graph') and not Used.Contains(Entry.Name) and
          (StateOf(Folder + '/' + Entry.Name).Modified div 1000000000 <= FOptions.ExpireBefore) then
        RemoveFile(Folder + '/' + Entry.Name);
  finally
    Used.Free;
  end;
  FRepo.Objects.ForgetCommits;
end;

procedure WriteCommitGraph(
  const Repo: TRepo;
  const Tips: TArray<TOid>;
  const Options: TGraphOptions
);
begin
  // The parents of a shallow or replaced commit are not the ones of the commit itself
  if IsFile(Repo.GitPath('shallow')) or Repo.Objects.HasReplacements or
      not Repo.Config.GetBool('core.commitgraph', True) then
    Exit;
  TGraphWriter.Create(Repo, Options).Run(Tips);
end;

function GraphTips(const Repo: TRepo): TArray<TOid>;
begin
  var Tips := TVec<TOid>.Create;
  for var Item in Repo.Refs.List do
  begin
    var Id: TOid;
    if Repo.Objects.TryPeel(Item.Id, TObjectKind.Commit, Id) then
      Tips.Add(Id);
  end;
  Result := Tips.ToArray;
end;

procedure UpdateCommitGraph(
  const Repo: TRepo;
  const Setting: string;
  DefaultValue: Boolean;
  Split: Boolean
);
begin
  if not Repo.Config.GetBool(Setting, DefaultValue) then
    Exit;
  var Options := TGraphOptions.Default;
  Options.MaxFilters := Repo.Config.GetInt('commitgraph.maxnewfilters', -1);
  if Split then
    Options.Split := TGraphSplit.Chain;
  WriteCommitGraph(Repo, GraphTips(Repo), Options);
end;

procedure DropStaleGraph(const Repo: TRepo);
begin
  // Also one that is not used at the moment
  if not IsFile(Repo.Objects.Directory + '/info/commit-graph') and
      (Length(GraphChain(Repo.Objects.Directory)) = 0) then
    Exit;
  var Graph := LoadCommitGraph(Repo.Objects.Directory);
  if Graph = nil then
    Exit;
  for var I := 0 to Graph.Count - 1 do
    if not Repo.Objects.Exists(Graph.IdAt(I)) then
    begin
      RemoveFile(Repo.Objects.Directory + '/info/commit-graph');
      RemoveTree(Repo.Objects.Directory + '/info/commit-graphs');
      Repo.Objects.ForgetCommits;
      Exit;
    end;
end;

{ commit-graph }

// Compares a file with the commits it is about. Returns the problems
function VerifyLayer(
  const Repo: TRepo;
  const Graph: TCommitGraph;
  const Layer: TGraphLayer
): Boolean;
begin
  var IsGood := True;
  var Report: TProc<string> :=
      procedure(Text: string)
      begin
        Note(Text);
        IsGood := False;
      end;
  var Hash := THasher.Create;
  Hash.Update(Layer.Data, Length(Layer.Data) - OidSize);
  if Hash.Id <> Layer.Name then
    Report('the commit-graph file has incorrect checksum and is likely corrupt');
  var Last := TOid.Zero;
  for var I := 0 to Layer.Count - 1 do
  begin
    var Id := Layer.IdAt(I);
    if (I > 0) and not (Last < Id) then
      Report(
        'commit-graph has incorrect OID order: ' + Last.ToHex + ' then ' + Id.ToHex
      );
    Last := Id;
    var Item: TRawObject;
    if not Repo.Objects.TryRead(Id, Item) or (Item.Kind <> TObjectKind.Commit) then
    begin
      Report('failed to parse commit ' + Id.ToHex + ' from object database for commit-graph');
      Continue;
    end;
    var Commit := ParseCommit(Id, Item.Data);
    var Position := Layer.Below + I;
    if Graph.TreeAt(Position) <> Commit.Tree then
      Report(
        'root tree OID for commit ' + Id.ToHex + ' in commit-graph is ' +
            Graph.TreeAt(Position).ToHex + ' != ' + Commit.Tree.ToHex
      );
    var Largest: Int64 := 0;
    try
      var Parents := Graph.ParentsAt(Position);
      if Length(Parents) > Length(Commit.Parents) then
        Report('commit-graph parent list for commit ' + Id.ToHex + ' is too long')
      else if Length(Parents) < Length(Commit.Parents) then
        Report('commit-graph parent list for commit ' + Id.ToHex + ' terminates early')
      else
        for var J := 0 to High(Parents) do
        begin
          var Parent := Graph.IdAt(Parents[J]);
          if Parent <> Commit.Parents[J] then
            Report(
              'commit-graph parent for ' + Id.ToHex + ' is ' + Parent.ToHex + ' != ' +
                  Commit.Parents[J].ToHex
            );
          if Graph.GenerationAt(Parents[J]) > Largest then
            Largest := Graph.GenerationAt(Parents[J]);
        end;
      var Generation := Graph.GenerationAt(Position);
      if Generation <= Largest then
        Report(
          'commit-graph generation for commit ' + Id.ToHex + ' is ' + Generation.ToString + ' < ' +
              (Largest + 1).ToString
        );
    except
      on E: EPit do
        Report(E.Message);
    end;
    if Graph.TimeAt(Position) <> Commit.Time then
      Report(
        'commit date for commit ' + Id.ToHex + ' in commit-graph is ' +
            Graph.TimeAt(Position).ToString + ' != ' + Commit.Time.ToString
      );
  end;
  Result := IsGood;
end;

const
  GraphUsage =
      'usage: pit commit-graph verify [--object-dir <dir>] [--shallow] [--[no-]progress]'#10 +
      '   or: pit commit-graph write [--object-dir <dir>] [--append]'#10 +
      '                              [--split[=<strategy>]] [--reachable | --stdin-packs | --stdin-commits]'#10 +
      '                              [--changed-paths] [--[no-]max-new-filters <n>] [--[no-]progress]'#10 +
      '                              <split options>';

function InputLines: TArray<string>;
begin
  Result := [];
  while not Eof do
    Result := Result + [TConsole.ReadLine];
end;

function RunCommitGraph(const Context: TContext): Integer;
begin
  if Length(Context.Arguments) = 0 then
    raise EPit.CreateError('need a subcommand'#10 + GraphUsage, 129);
  var Verb := Context.Arguments[0];
  if (Verb <> 'write') and (Verb <> 'verify') then
    raise EPit.CreateError('unknown subcommand: `' + Verb + ''''#10 + GraphUsage, 129);
  var Rest := Copy(Context.Arguments, 1, Length(Context.Arguments));
  var Repo := Context.Repo;
  Result := 0;
  var Args := TArgs.Create(
    Rest,
    'object-dir= append split=? reachable stdin-packs stdin-commits changed-paths ' +
        'max-new-filters= progress max-commits= size-multiple= expire-time= shallow'
  );
  if Length(Args.All) > 0 then
    raise EPit.CreateError(GraphUsage, 129);
  if Args.Has('object-dir') and
      (Context.FullPath(Args.Get('object-dir')) <> Repo.Objects.Directory) then
    raise EPit.CreateFmt(
      'could not find object directory matching %s',
      [Args.Get('object-dir')]
    );
  if Verb = 'verify' then
  begin
    Repo.Objects.IgnoresReplacements := True;
    // Also when it would not be used
    var Graph := LoadCommitGraph(Repo.Objects.Directory);
    if Graph = nil then
    begin
      if IsFile(Repo.Objects.Directory + '/info/commit-graph') or
          (Length(GraphChain(Repo.Objects.Directory)) > 0) then
        Result := 1;
      Exit;
    end;
    for var I := High(Graph.Layers) downto 0 do
      if not Args.Has('shallow') or (I = High(Graph.Layers)) then
        if not VerifyLayer(Repo, Graph, Graph.Layers[I]) then
          Result := 1;
    Exit;
  end;

  var Sources := 0;
  var Names: TArray<string> := ['reachable', 'stdin-packs', 'stdin-commits'];
  for var Name in Names do
    if Args.Has(Name) then
      Inc(Sources);
  if Sources > 1 then
    raise EPit.Create('use at most one of --reachable, --stdin-commits, or --stdin-packs');
  var Options := TGraphOptions.Default;
  if Args.Has('split') then
    case Args.Get('split') of
      '': Options.Split := TGraphSplit.Chain;
      'no-merge': Options.Split := TGraphSplit.NoMerge;
      'replace': Options.Split := TGraphSplit.Replace;
    else
      raise EPit.CreateFmt('unrecognized --split argument, %s', [Args.Get('split')]);
    end;
  for var Text in Rest do
    if Text = '--changed-paths' then
      Options.ChangedPaths := 1
    else if Text = '--no-changed-paths' then
      Options.ChangedPaths := -1;
  Options.Append := Args.Has('append');
  Options.SizeMultiple := Args.GetInt('size-multiple', 2);
  Options.MaxCommits := Args.GetInt('max-commits', 0);
  Options.MaxFilters := Args.GetInt(
    'max-new-filters',
    Repo.Config.GetInt('commitgraph.maxnewfilters', -1)
  );
  if Args.Has('expire-time') then
    Options.ExpireBefore := Int64.Parse(ParseDate(Args.Get('expire-time')).Split([' '])[0]);

  var Tips := TVec<TOid>.Create;
  var AddPacked: TProc<TPack> :=
      procedure(Pack: TPack)
      begin
        for var I := 0 to Pack.Count - 1 do
          if Pack.KindAt(Pack.OffsetAt(I)) = TObjectKind.Commit then
            Tips.Add(Pack.IdAt(I));
      end;
  if Args.Has('reachable') then
    Tips.AddRange(GraphTips(Repo))
  else if Args.Has('stdin-commits') then
    for var Line in InputLines do
    begin
      var Id: TOid;
      if not TOid.TryParse(Line, Id) then
        raise EPit.CreateError('unexpected non-hex object ID: ' + Line);
      if Repo.Objects.TryPeel(Id, TObjectKind.Commit, Id) then
        Tips.Add(Id);
    end
  else if Args.Has('stdin-packs') then
    for var Line in InputLines do
    begin
      var IsFound := False;
      for var Pack in Repo.Objects.Packs do
        if (NameOf(Pack.Path) + '.idx' = NameOf(Line)) or
            (NameOf(Pack.Path) + '.pack' = NameOf(Line)) then
        begin
          AddPacked(Pack);
          IsFound := True;
        end;
      if not IsFound then
        raise EPit.CreateError('error adding pack ' + Line);
    end
  else
    for var Pack in Repo.Objects.Packs do
      AddPacked(Pack);
  WriteCommitGraph(Repo, Tips.ToArray, Options);
end;

procedure RegisterGraph;
begin
  RegisterCommand('commit-graph', 'Write or check the file that makes walks fast', RunCommitGraph);
end;

end.
