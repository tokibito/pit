unit Pit.MultiPack;

// Reads the multi-pack-index (gitformat-pack): one index for the objects of many packs.

interface

uses
  Pit.Base,
  Pit.Oid,
  System.SysUtils;

const
  MultiPackSignature = $4D494458; // MIDX

type
  TMultiPack = class(TRefObject)
  private
    FData: TBytes;
    FNames: TOidTable;
    FFanout, FOffsets, FFar, FFarSize: Integer;
    FPackNames: TArray<string>;
  public
    constructor Create(const Path: string);
    // The position, or -1
    function Find(const Id: TOid): Integer;
    function LowerBound(const Id: TOid): Integer;
    function IdAt(Position: Integer): TOid;
    procedure LocationOf(Position: Integer; out Pack: Integer; out Offset: Int64);
    function Count: Integer;
    // Without `.idx`
    property PackNames: TArray<string> read FPackNames;
    property Data: TBytes read FData;
  end;

implementation

uses
  Pit.Files;

constructor TMultiPack.Create(const Path: string);
begin
  inherited Create;
  FData := ReadFile(Path);
  if (Length(FData) < 12 + 12 + OidSize) or (BE32(FData, 0) <> MultiPackSignature) then
    raise EPit.CreateError('multi-pack-index file has a wrong signature');
  if FData[4] <> 1 then
    raise EPit.CreateError(
      'multi-pack-index version ' + FData[4].ToString + ' not recognized'
    );
  var HashVersion := 1;
  if OidSize = 32 then
    HashVersion := 2;
  if FData[5] <> HashVersion then
    raise EPit.CreateError(
      'multi-pack-index hash version ' + FData[5].ToString + ' does not match version ' +
          HashVersion.ToString
    );
  var Chunks := Integer(FData[6]);
  var Packs := Integer(BE32(FData, 8));
  var Names := 0;
  var NameSize := 0;
  var Offsets := 0;
  var Listed := 0;
  if 12 + 12 * (Chunks + 1) > Length(FData) then
    raise EPit.CreateError('multi-pack-index file is too small');
  for var I := 0 to Chunks - 1 do
  begin
    var At := 12 + 12 * I;
    var Start := BE64(FData, At + 4);
    var Stop := BE64(FData, At + 16);
    if (Start > Stop) or (Stop > UInt64(Length(FData) - OidSize)) then
      raise EPit.CreateError('multi-pack-index has improper chunk offsets');
    var Offset := Integer(Start);
    var Size := Integer(Stop - Start);
    case TextOf(FData, At, 4) of
      'PNAM':
      begin
        Listed := 1;
        while (Length(FPackNames) < Packs) and (Offset < Integer(Stop)) do
        begin
          var Next := IndexOfByte(FData, 0, Offset);
          if (Next < 0) or (Next >= Integer(Stop)) then
            Break;
          FPackNames := FPackNames +
              [TextOf(FData, Offset, Next - Offset).Replace('.idx', '').Replace('.pack', '')];
          Offset := Next + 1;
        end;
      end;
      'OIDF':
        if Size = 1024 then
          FFanout := Offset;
      'OIDL':
      begin
        Names := Offset;
        NameSize := Size;
      end;
      'OOFF':
      begin
        FOffsets := Offset;
        Offsets := Size;
      end;
      'LOFF':
      begin
        FFar := Offset;
        FFarSize := Size;
      end;
    end;
  end;
  if (Listed = 0) or (Length(FPackNames) <> Packs) or (FFanout = 0) or (Names = 0) or
      (FOffsets = 0) then
    raise EPit.CreateError('multi-pack-index misses a required chunk');
  var Count := Integer(BE32(FData, FFanout + 1020));
  if (NameSize <> Count * OidSize) or (Offsets <> Count * 8) then
    raise EPit.CreateError('multi-pack-index chunks have wrong sizes');
  FNames := TOidTable.Create(FData, Names, Count);
end;

function TMultiPack.Count: Integer;
begin
  Result := FNames.Count;
end;

function TMultiPack.IdAt(Position: Integer): TOid;
begin
  Result := FNames.At(Position);
end;

function TMultiPack.LowerBound(const Id: TOid): Integer;
begin
  var First := Integer(Id.A shr 56);
  var Low := 0;
  if First > 0 then
    Low := Integer(BE32(FData, FFanout + (First - 1) * 4));
  Result := FNames.LowerBound(Id, Low, Integer(BE32(FData, FFanout + First * 4)));
end;

function TMultiPack.Find(const Id: TOid): Integer;
begin
  Result := LowerBound(Id);
  if (Result >= FNames.Count) or (FNames.At(Result) <> Id) then
    Result := -1;
end;

procedure TMultiPack.LocationOf(Position: Integer; out Pack: Integer; out Offset: Int64);
begin
  Pack := Integer(BE32(FData, FOffsets + 8 * Position));
  Offset := BE32(FData, FOffsets + 8 * Position + 4);
  if Pack >= Length(FPackNames) then
    raise EPit.Create('bad pack number in the multi-pack-index');
  if (FFar > 0) and (Offset >= $80000000) then
  begin
    var At := Integer(Offset and $7FFFFFFF) * 8;
    if At + 8 > FFarSize then
      raise EPit.Create('multi-pack-index large offset out of bounds');
    Offset := Int64(BE64(FData, FFar + At));
  end;
end;

end.
