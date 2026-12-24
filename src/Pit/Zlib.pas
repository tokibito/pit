unit Pit.Zlib;

// The zlib streams of loose objects and packs. System.ZLib moves a source that can seek back to
// the end of the compressed data, which is how a pack without an index is read.

interface

uses
  System.Classes,
  System.SysUtils,
  System.ZLib;

function Deflate(
  const Data: TBytes;
  Level: TZCompressionLevel = TZCompressionLevel.zcDefault
): TBytes;

// Reads the zlib stream at the position of Source, which must have exactly Size bytes of contents,
// and leaves Source after it.
function InflateSized(const Source: TStream; Size: Integer): TBytes;

// The whole contents of a zlib stream
function Inflate(const Data: TBytes): TBytes;

// The first bytes of the contents, at most Count
function InflateHead(const Data: TBytes; Count: Integer): TBytes;

implementation

uses
  Pit.Base;

function Deflate(const Data: TBytes; Level: TZCompressionLevel): TBytes;
begin
  var Target := TMemoryStream.Create;
  var Stream := TZCompressionStream.Create(Level, Target);
  Stream.WriteBuffer(Data, 0, Length(Data));
  Stream.Close;
  Result := Target.ToBytes;
end;

function InflateSized(const Source: TStream; Size: Integer): TBytes;
begin
  // One byte more than needed: only a read past the end checks the checksum and moves Source to
  // the end of the stream
  SetLength(Result, Size + 1);
  var Got := 0;
  try
    var Stream := TZDecompressionStream.Create(Source);
    Got := Stream.Read(Result, 0, Size + 1);
  except
    on E: EZLibError do
      raise EPit.CreateFmt('corrupt zlib stream: %s', [E.Message]);
  end;
  if Got <> Size then
    raise EPit.CreateFmt('zlib stream has not the expected size (%d)', [Size]);
  SetLength(Result, Size);
end;

function Inflate(const Data: TBytes): TBytes;
begin
  try
    ZDecompress(Data, Result);
  except
    on E: EZLibError do
      raise EPit.CreateFmt('corrupt zlib stream: %s', [E.Message]);
  end;
end;

function InflateHead(const Data: TBytes; Count: Integer): TBytes;
begin
  SetLength(Result, Count);
  try
    var Stream := TZDecompressionStream.Create(TBytesStream.Create(Data));
    var Got := Stream.Read(Result, 0, Count);
    SetLength(Result, Got);
  except
    on E: EZLibError do
      raise EPit.CreateFmt('corrupt zlib stream: %s', [E.Message]);
  end;
end;

end.
