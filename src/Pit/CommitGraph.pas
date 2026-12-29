unit Pit.CommitGraph;

// Reads the commit graph (gitformat-commit-graph): one file, or a chain of them. It has the trees,
// parents and times of commits, so that walks do not have to read the commits themselves.

interface

uses
  Pit.Base,
  Pit.Oid,
  System.SysUtils;

const
  GraphSignature = $43475048; // CGPH
  NoParent = $70000000;

type
  // One file of the chain
  TGraphLayer = class(TRefObject)
  private
    // The rows of the CDAT chunk, read in blocks when they are needed
    FRows: TArray<TArray<Cardinal>>;
    FRowSize: Integer;
    FNames: TOidTable;
    FCommits, FGenerations, FFarGenerations, FFarSize: Integer;
    FEdges, FEdgeSize: Integer;
    FFilterEnds, FFilters, FFiltersSize: Integer;
    procedure Parse;
    function RowOf(Position: Integer; out At: Integer): TArray<Cardinal>;
    function Cell(Position, Column: Integer): Cardinal;
  public
    Path: string;
    Data: TBytes;
    // The commits in this file and in the ones below it
    Count, Below: Integer;
    // Names of the files below it, the first one first
    Bases: TArray<TOid>;
    constructor Create(const APath: string);
    function IdAt(Position: Integer): TOid;
    // The position in this layer, or -1
    function Find(const Id: TOid): Integer;
    function HasDates: Boolean;
    function HasFilters: Boolean;
    // The checksum at the end, which names the file of a chain
    function Name: TOid;
  end;

  // Positions count from the lowest layer on
  TCommitGraph = class(TRefObject)
  private
    FLayers: TArray<TGraphLayer>;
    FCount: Integer;
    FHasDates: Boolean;
    function LayerOf(var Position: Integer): TGraphLayer;
  public
    constructor Create(const ALayers: TArray<TGraphLayer>);
    function Find(const Id: TOid): Integer;
    function IdAt(Position: Integer): TOid;
    function TreeAt(Position: Integer): TOid;
    function TimeAt(Position: Integer): Int64;
    function ParentsAt(Position: Integer): TArray<Integer>;
    // The only parent, -1 when there is none, or -2 when there are more
    function OnlyParentAt(Position: Integer): Integer;
    // All of these at once, which is faster
    procedure LoadAt(
      Position: Integer;
      out Id, Tree: TOid;
      out Time, Generation: Int64
    );
    // More than the number of every parent
    function GenerationAt(Position: Integer): Int64;
    // The one that every file has, even when there are dates to use instead
    function LevelAt(Position: Integer): Integer;
    // The filter of the paths a commit has changed. Empty when there is none
    function FilterAt(Position: Integer): TBytes;
    property Count: Integer read FCount;
    // Whether the generations are corrected dates
    property HasDates: Boolean read FHasDates;
    property Layers: TArray<TGraphLayer> read FLayers;
  end;

// The graph of an object directory, or nil when there is none that can be used
function LoadCommitGraph(const Directory: string): TCommitGraph;
// The files of a chain, the lowest first
function GraphChain(const Directory: string): TArray<string>;

{ Filters of changed paths }

type
  // The bits a path sets, before they are taken modulo the size of a filter
  TPathHash = record
    First, Second: Cardinal;
    class function Create(const Path: string): TPathHash; static;
  end;

const
  FilterHashes = 7;
  FilterBits = 10;
  MaxFilterPaths = 512;

function BuildFilter(const Paths: TArray<string>): TBytes;
// False only when the path has not changed for sure
function FilterMayHave(const Filter: TBytes; const Hash: TPathHash): Boolean;

implementation

uses
  Pit.Files,
  Pit.Platform,
  Puy.Bytes;

const
  BlockBits = 10;

{ TGraphLayer }

constructor TGraphLayer.Create(const APath: string);
begin
  inherited Create;
  Path := APath;
  Data := ReadFile(APath);
  Parse;
end;

procedure TGraphLayer.Parse;
begin
  if (Length(Data) < 8 + 12 + 1024 + OidSize) or (BE32(Data, 0) <> GraphSignature) then
    raise EPit.CreateError('commit-graph file is too small or has another signature');
  if Data[4] <> 1 then
    raise EPit.CreateError(
      'commit-graph version ' + Data[4].ToString + ' does not match version 1'
    );
  var HashVersion := 1;
  if OidSize = 32 then
    HashVersion := 2;
  if Data[5] <> HashVersion then
    raise EPit.CreateError(
      'commit-graph hash version ' + Data[5].ToString + ' does not match version ' +
          HashVersion.ToString
    );
  var Chunks := Integer(Data[6]);
  var Fanout := 0;
  var Names := 0;
  var NameSize := 0;
  var Commits := 0;
  if 8 + 12 * (Chunks + 1) > Length(Data) then
    raise EPit.CreateError('commit-graph file is too small');
  for var I := 0 to Chunks - 1 do
  begin
    var At := 8 + 12 * I;
    var Start := BE64(Data, At + 4);
    var Stop := BE64(Data, At + 16);
    if (Start > Stop) or (Stop > UInt64(Length(Data) - OidSize)) then
      raise EPit.CreateError('commit-graph has improper chunk offsets');
    var Offset := Integer(Start);
    var Size := Integer(Stop - Start);
    case TextOf(Data, At, 4) of
      'OIDF':
        if Size = 1024 then
          Fanout := Offset;
      'OIDL':
      begin
        Names := Offset;
        NameSize := Size;
      end;
      'CDAT':
      begin
        FCommits := Offset;
        Commits := Size;
      end;
      'GDA2': FGenerations := Offset;
      'GDO2':
      begin
        FFarGenerations := Offset;
        FFarSize := Size;
      end;
      'EDGE':
      begin
        FEdges := Offset;
        FEdgeSize := Size div 4;
      end;
      'BIDX': FFilterEnds := Offset;
      'BDAT':
        // Only filters as they are made here
        if (Size >= 12) and (BE32(Data, Offset) = 1) and (BE32(Data, Offset + 4) = FilterHashes) and
            (BE32(Data, Offset + 8) = FilterBits) then
        begin
          FFilters := Offset + 12;
          FFiltersSize := Size - 12;
        end;
      'BASE':
        for var J := 0 to Size div OidSize - 1 do
          Bases := Bases + [TOid.FromBytes(Data, Offset + J * OidSize)];
    end;
  end;
  if (Fanout = 0) or (Names = 0) or (FCommits = 0) then
    raise EPit.CreateError('commit-graph misses a required chunk');
  Count := Integer(BE32(Data, Fanout + 1020));
  FRowSize := OidSize div 4 + 4;
  if (NameSize <> Count * OidSize) or (Commits <> Count * FRowSize * 4) then
    raise EPit.CreateError('commit-graph chunks have wrong sizes');
  if FGenerations > Length(Data) - OidSize - 4 * Count then
    FGenerations := 0;
  if FFilterEnds > Length(Data) - OidSize - 4 * Count then
    FFilterEnds := 0;
  FNames := TOidTable.Create(Data, Names, Count);
  SetLength(FRows, Count shr BlockBits + 1);
end;

// The numbers of a block, and where the ones of the commit start
function TGraphLayer.RowOf(Position: Integer; out At: Integer): TArray<Cardinal>;
begin
  At := (Position and (1 shl BlockBits - 1)) * FRowSize;
  var Block := Position shr BlockBits;
  Result := FRows[Block];
  if Result <> nil then
    Exit;
  var First := Block shl BlockBits;
  var Rows := Count - First;
  if Rows > 1 shl BlockBits then
    Rows := 1 shl BlockBits;
  Result := BytesToCardinals(
    Data,
    FCommits + First * FRowSize * 4,
    Rows * FRowSize,
    TByteOrder.BigEndian
  );
  FRows[Block] := Result;
end;

function TGraphLayer.Cell(Position, Column: Integer): Cardinal;
begin
  var At: Integer;
  var Row := RowOf(Position, At);
  Result := Row[At + Column];
end;

function TGraphLayer.IdAt(Position: Integer): TOid;
begin
  Result := FNames.At(Position);
end;

function TGraphLayer.Find(const Id: TOid): Integer;
begin
  Result := FNames.Find(Id);
end;

function TGraphLayer.HasDates: Boolean;
begin
  Result := FGenerations > 0;
end;

function TGraphLayer.HasFilters: Boolean;
begin
  Result := (FFilterEnds > 0) and (FFilters > 0);
end;

function TGraphLayer.Name: TOid;
begin
  Result := TOid.FromBytes(Data, Length(Data) - OidSize);
end;

{ TCommitGraph }

constructor TCommitGraph.Create(const ALayers: TArray<TGraphLayer>);
begin
  inherited Create;
  FLayers := ALayers;
  FHasDates := True;
  for var Layer in FLayers do
  begin
    Layer.Below := FCount;
    Inc(FCount, Layer.Count);
    FHasDates := FHasDates and Layer.HasDates;
    // Very old files have no generations, and walks would stop too early
    if (Layer.Count > 0) and (Layer.Cell(0, OidSize div 4 + 2) shr 2 = 0) then
      raise EPit.CreateError('commit-graph has no generation numbers');
  end;
end;

function TCommitGraph.LayerOf(var Position: Integer): TGraphLayer;
begin
  // Mostly there is only one
  if (Length(FLayers) = 1) and (Position < FCount) then
    Exit(FLayers[0]);
  for var I := High(FLayers) downto 0 do
    if Position >= FLayers[I].Below then
    begin
      Result := FLayers[I];
      Dec(Position, Result.Below);
      if Position >= Result.Count then
        Break;
      Exit;
    end;
  raise EPit.Create('invalid position in the commit-graph');
end;

function TCommitGraph.Find(const Id: TOid): Integer;
begin
  for var I := High(FLayers) downto 0 do
  begin
    Result := FLayers[I].Find(Id);
    if Result >= 0 then
    begin
      Inc(Result, FLayers[I].Below);
      Exit;
    end;
  end;
  Result := -1;
end;

function TCommitGraph.IdAt(Position: Integer): TOid;
begin
  var Layer := LayerOf(Position);
  Result := Layer.IdAt(Position);
end;

function TCommitGraph.TreeAt(Position: Integer): TOid;
begin
  var Layer := LayerOf(Position);
  var At: Integer;
  var Row := Layer.RowOf(Position, At);
  Result := TOid.FromWords(Row, At);
end;

function TCommitGraph.TimeAt(Position: Integer): Int64;
begin
  var Layer := LayerOf(Position);
  var Column := OidSize div 4 + 2;
  Result := Int64(Layer.Cell(Position, Column) and 3) shl 32 or
      Int64(Layer.Cell(Position, Column + 1));
end;

function TCommitGraph.LevelAt(Position: Integer): Integer;
begin
  var Layer := LayerOf(Position);
  Result := Integer(Layer.Cell(Position, OidSize div 4 + 2) shr 2);
end;

function TCommitGraph.OnlyParentAt(Position: Integer): Integer;
begin
  var Layer := LayerOf(Position);
  var At: Integer;
  var Row := Layer.RowOf(Position, At);
  Inc(At, OidSize shr 2);
  if Row[At + 1] <> NoParent then
    Result := -2
  else if Row[At] = NoParent then
    Result := -1
  else
    Result := Integer(Row[At]);
end;

function TCommitGraph.ParentsAt(Position: Integer): TArray<Integer>;
begin
  var Layer := LayerOf(Position);
  var At: Integer;
  var Row := Layer.RowOf(Position, At);
  Inc(At, OidSize shr 2);
  var First := Row[At];
  var Second := Row[At + 1];
  if First = NoParent then
    Exit([]);
  if Second = NoParent then
    Exit([Integer(First)]);
  if Second < $80000000 then
    Exit([Integer(First), Integer(Second)]);
  // Three or more: the others are in a list of their own
  Result := [Integer(First)];
  At := Integer(Second and $7FFFFFFF);
  repeat
    if At >= Layer.FEdgeSize then
      raise EPit.Create('commit-graph extra-edges pointer out of bounds');
    var Edge := BE32(Layer.Data, Layer.FEdges + 4 * At);
    Result := Result + [Integer(Edge and $7FFFFFFF)];
    Inc(At);
    if Edge >= $80000000 then
      Break;
  until False;
end;

function TCommitGraph.GenerationAt(Position: Integer): Int64;
begin
  if not FHasDates then
    Exit(LevelAt(Position));
  var Layer := LayerOf(Position);
  var At: Integer;
  var Row := Layer.RowOf(Position, At);
  Inc(At, OidSize shr 2 + 2);
  Result := Int64(Row[At] and 3) shl 32 or Int64(Row[At + 1]);
  var Offset := BE32(Layer.Data, Layer.FGenerations + 4 * Position);
  if Offset >= $80000000 then
  begin
    At := Integer(Offset and $7FFFFFFF) * 8;
    if At + 8 > Layer.FFarSize then
      raise EPit.Create('commit-graph overflow generation data is too small');
    Offset := Int64(BE64(Layer.Data, Layer.FFarGenerations + At));
  end;
  Inc(Result, Offset);
end;

function TCommitGraph.FilterAt(Position: Integer): TBytes;
begin
  var Layer := LayerOf(Position);
  if not Layer.HasFilters then
    Exit([]);
  var Start: Int64 := 0;
  if Position > 0 then
    Start := BE32(Layer.Data, Layer.FFilterEnds + 4 * (Position - 1));
  var Stop := BE32(Layer.Data, Layer.FFilterEnds + 4 * Position);
  if (Stop < Start) or (Stop > Layer.FFiltersSize) then
    Exit([]);
  Result := Copy(Layer.Data, Layer.FFilters + Integer(Start), Integer(Stop - Start));
end;

procedure TCommitGraph.LoadAt(
  Position: Integer;
  out Id, Tree: TOid;
  out Time, Generation: Int64
);
begin
  var Whole := Position;
  var Layer := LayerOf(Position);
  Id := Layer.FNames.At(Position);
  var At: Integer;
  var Row := Layer.RowOf(Position, At);
  Tree := TOid.FromWords(Row, At);
  Inc(At, OidSize shr 2 + 2);
  Time := Int64(Row[At] and 3) shl 32 or Int64(Row[At + 1]);
  if not FHasDates then
  begin
    Generation := Int64(Row[At] shr 2);
    Exit;
  end;
  var Offset := BE32(Layer.Data, Layer.FGenerations + 4 * Position);
  if Offset < $80000000 then
    Generation := Time + Int64(Offset)
  else
    Generation := GenerationAt(Whole);
end;

{ Loading }

function GraphChain(const Directory: string): TArray<string>;
begin
  Result := [];
  var Folder := Directory + '/info/commit-graphs/';
  if IsFile(Folder + 'commit-graph-chain') then
    for var Line in ReadText(Folder + 'commit-graph-chain').Split([NewLine]) do
      if Line <> '' then
        Result := Result + [Folder + 'graph-' + Line + '.graph'];
end;

function LoadCommitGraph(const Directory: string): TCommitGraph;
begin
  Result := nil;
  try
    var Layers: TArray<TGraphLayer> := [];
    if IsFile(Directory + '/info/commit-graph') then
      Layers := [TGraphLayer.Create(Directory + '/info/commit-graph')]
    else
      for var Path in GraphChain(Directory) do
      begin
        if not IsFile(Path) then
        begin
          WriteLn(ErrOutput, 'warning: unable to find all commit-graph files');
          Break;
        end;
        var Layer := TGraphLayer.Create(Path);
        if Length(Layer.Bases) <> Length(Layers) then
        begin
          WriteLn(ErrOutput, 'warning: commit-graph chain does not match');
          Break;
        end;
        Layers := Layers + [Layer];
      end;
    if Length(Layers) > 0 then
      Result := TCommitGraph.Create(Layers);
  except
    // Everything in it can be found without it
    on E: EPit do
      WriteLn(ErrOutput, E.Prefix, E.Message);
  end;
end;

{ Filters }

function RotateLeft(Value: Cardinal; Count: Integer): Cardinal;
begin
  Result := Cardinal(
    (UInt64(Value) shl Count or UInt64(Value) shr (32 - Count)) and $FFFFFFFF
  );
end;

function Times(X, Y: Cardinal): Cardinal;
begin
  Result := Cardinal(UInt64(X) * UInt64(Y) and $FFFFFFFF);
end;

// Whether git was built with a `char` that has a sign, as it is almost everywhere
function HasSignedChars: Boolean;
begin
  Result := IsWindows or IsMacOS or (TOSVersion.Architecture <> TOSVersion.TArchitecture.arARM64);
end;

// Murmur3 with 32 bits. The first version of the filters takes the bytes for numbers with a sign,
// so that the ones from 128 on change the bits above them too.
function MurmurHash(const Data: TBytes; Seed: Cardinal): Cardinal;
begin
  var HasSign := HasSignedChars;
  var ByteAt: TFunc<Integer, Cardinal> :=
      function(At: Integer): Cardinal
      begin
        Result := Data[At];
        if HasSign and (Result >= 128) then
          Result := Result or $FFFFFF00;
      end;
  var Hash := Seed;
  var Blocks := Length(Data) div 4;
  for var I := 0 to Blocks - 1 do
  begin
    var Part := ByteAt(4 * I) or ByteAt(4 * I + 1) shl 8 or ByteAt(4 * I + 2) shl 16 or
        ByteAt(4 * I + 3) shl 24;
    Part := Times(RotateLeft(Times(Part, $CC9E2D51), 15), $1B873593);
    Hash := RotateLeft(Hash xor Part, 13);
    Hash := Cardinal((UInt64(Times(Hash, 5)) + $E6546B64) and $FFFFFFFF);
  end;
  var Rest: Cardinal := 0;
  for var I := High(Data) downto 4 * Blocks do
    Rest := Rest xor ByteAt(I) shl (8 * (I and 3));
  Hash := Hash xor Times(RotateLeft(Times(Rest, $CC9E2D51), 15), $1B873593);
  Hash := Hash xor Cardinal(Length(Data));
  Hash := Times(Hash xor Hash shr 16, $85EBCA6B);
  Hash := Times(Hash xor Hash shr 13, $C2B2AE35);
  Result := Hash xor Hash shr 16;
end;

class function TPathHash.Create(const Path: string): TPathHash;
begin
  var Data := BytesOf(Path);
  Result := Default(TPathHash);
  Result.First := MurmurHash(Data, $293AE76F);
  Result.Second := MurmurHash(Data, $7E646E2C);
end;

function BitOf(const Hash: TPathHash; Number: Integer; Size: Integer): Integer;
begin
  Result := Integer(
    ((UInt64(Hash.First) + UInt64(Number) * UInt64(Hash.Second)) and $FFFFFFFF) mod
        UInt64(8 * Size)
  );
end;

function BuildFilter(const Paths: TArray<string>): TBytes;
begin
  // Too many paths: a filter that has all of them
  if Length(Paths) > MaxFilterPaths then
    Exit([$FF]);
  var Size := (Length(Paths) * FilterBits + 7) div 8;
  if Size = 0 then
    Size := 1;
  SetLength(Result, Size);
  for var Path in Paths do
  begin
    var Hash := TPathHash.Create(Path);
    for var I := 0 to FilterHashes - 1 do
    begin
      var Bit := BitOf(Hash, I, Size);
      Result[Bit shr 3] := Result[Bit shr 3] or 1 shl (Bit and 7);
    end;
  end;
end;

function FilterMayHave(const Filter: TBytes; const Hash: TPathHash): Boolean;
begin
  if Length(Filter) = 0 then
    Exit(True);
  for var I := 0 to FilterHashes - 1 do
  begin
    var Bit := BitOf(Hash, I, Length(Filter));
    if Filter[Bit shr 3] and (1 shl (Bit and 7)) = 0 then
      Exit(False);
  end;
  Result := True;
end;

end.
