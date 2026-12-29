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

// As InflateSized, for a stream at Offset of a larger array, which moves to its end. Limit is where
// it ends at the latest.
function InflateAt(const Source: TBytes; var Offset: Integer; Limit, Size: Integer): TBytes;

// As InflateAt, when it does not matter where the stream ends
function InflateFrom(const Source: TBytes; Offset, Limit, Size: Integer): TBytes;

// The whole contents of a zlib stream
function Inflate(const Data: TBytes): TBytes;

// The first bytes of the contents, at most Count
function InflateHead(const Data: TBytes; Count: Integer): TBytes;

implementation

uses
  Pit.Base,
  Puy.Bytes,
  System.Generics.Collections,
  System.Math;

function Deflate(const Data: TBytes; Level: TZCompressionLevel): TBytes;
begin
  // Many times faster than a stream for small data
  ZCompress(Data, Result, Level);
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

{ Small streams }

// The streams of the library take about 20 microseconds to set up (docs/reports/FRICTION.md F-05), which is more than
// everything else that is done with a small delta. Most of them only have blocks without
// compression or with the fixed codes of RFC 1951, 3.2.6, which need no setup: those are read here.

const
  LengthBases: array[0..28] of Integer = (
    3,
    4,
    5,
    6,
    7,
    8,
    9,
    10,
    11,
    13,
    15,
    17,
    19,
    23,
    27,
    31,
    35,
    43,
    51,
    59,
    67,
    83,
    99,
    115,
    131,
    163,
    195,
    227,
    258
  );
  LengthExtras: array[0..28] of Integer = (
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    1,
    1,
    1,
    1,
    2,
    2,
    2,
    2,
    3,
    3,
    3,
    3,
    4,
    4,
    4,
    4,
    5,
    5,
    5,
    5,
    0
  );
  DistanceBases: array[0..29] of Integer = (
    1,
    2,
    3,
    4,
    5,
    7,
    9,
    13,
    17,
    25,
    33,
    49,
    65,
    97,
    129,
    193,
    257,
    385,
    513,
    769,
    1025,
    1537,
    2049,
    3073,
    4097,
    6145,
    8193,
    12289,
    16385,
    24577
  );
  DistanceExtras: array[0..29] of Integer = (
    0,
    0,
    0,
    0,
    1,
    1,
    2,
    2,
    3,
    3,
    4,
    4,
    5,
    5,
    6,
    6,
    7,
    7,
    8,
    8,
    9,
    9,
    10,
    10,
    11,
    11,
    12,
    12,
    13,
    13
  );

var
  // By the next 9 bits: the symbol * 16 + the bits of its code
  FixedCodes: TArray<Integer>;
  // Five bits in the other order
  Reversed5: TArray<Integer>;

function ReverseBits(Value, Count: Integer): Integer;
begin
  Result := 0;
  for var I := 1 to Count do
  begin
    Result := Result shl 1 or Value and 1;
    Value := Value shr 1;
  end;
end;

procedure MakeFixedCodes;
begin
  SetLength(FixedCodes, 512);
  for var Symbol := 0 to 287 do
  begin
    var Code := 0;
    var Bits := 8;
    if Symbol < 144 then
      Code := $30 + Symbol
    else if Symbol < 256 then
    begin
      Code := $190 + Symbol - 144;
      Bits := 9;
    end
    else if Symbol < 280 then
    begin
      Code := Symbol - 256;
      Bits := 7;
    end
    else
      Code := $C0 + Symbol - 280;
    var Entry := ReverseBits(Code, Bits);
    while Entry < 512 do
    begin
      FixedCodes[Entry] := Symbol * 16 + Bits;
      Inc(Entry, 1 shl Bits);
    end;
  end;
  SetLength(Reversed5, 32);
  for var I := 0 to 31 do
    Reversed5[I] := ReverseBits(I, 5);
end;

// Returns False for a stream that is for the library: with other codes, or not as it should be, so
// that the errors come from one place
function TryInflateSmall(
  const Source: TBytes;
  var Offset: Integer;
  Limit, Size: Integer;
  var Target: TBytes
): Boolean;
begin
  Result := False;
  var At := Offset + 2;
  if (Limit - Offset < 8) or (Source[Offset] and 15 <> 8) or (Source[Offset + 1] and $20 <> 0) or
      (Source[At] and 6 > 2) then
    Exit;
  if FixedCodes = nil then
    MakeFixedCodes;
  var Codes := FixedCodes;
  SetLength(Target, Size);
  var Used := 0;
  var Buffer := 0;
  var Count := 0;
  var IsLast := False;
  while not IsLast do
  begin
    while Count < 3 do
    begin
      if At >= Limit then
        Exit;
      Buffer := Buffer or Integer(Source[At]) shl Count;
      Inc(At);
      Inc(Count, 8);
    end;
    IsLast := Odd(Buffer);
    var Kind := Buffer shr 1 and 3;
    Buffer := Buffer shr 3;
    Dec(Count, 3);
    if Kind > 1 then
      Exit;
    if Kind = 0 then
    begin
      // From the next byte on. The bits that were read too far are given back.
      Dec(At, Count div 8);
      Buffer := 0;
      Count := 0;
      if At + 4 > Limit then
        Exit;
      var Stored := Integer(Source[At]) or Integer(Source[At + 1]) shl 8;
      Inc(At, 4);
      if (At + Stored > Limit) or (Used + Stored > Size) then
        Exit;
      TArray.Copy<Byte>(Source, Target, At, Used, Stored);
      Inc(At, Stored);
      Inc(Used, Stored);
      Continue;
    end;
    while True do
    begin
      while Count < 9 do
      begin
        // Zeros after the end: the checksum follows, so they are never used
        if At < Limit then
          Buffer := Buffer or Integer(Source[At]) shl Count;
        Inc(At);
        Inc(Count, 8);
      end;
      var Code := Codes[Buffer and 511];
      var Bits := Code and 15;
      Buffer := Buffer shr Bits;
      Dec(Count, Bits);
      var Symbol := Code shr 4;
      if Symbol < 256 then
      begin
        if Used >= Size then
          Exit;
        Target[Used] := Symbol;
        Inc(Used);
        Continue;
      end;
      if Symbol = 256 then
        Break;
      Dec(Symbol, 257);
      if Symbol > 28 then
        Exit;
      // At most 5 + 5 bits here, and 13 more below
      while Count < 10 do
      begin
        if At < Limit then
          Buffer := Buffer or Integer(Source[At]) shl Count;
        Inc(At);
        Inc(Count, 8);
      end;
      var Extra := LengthExtras[Symbol];
      var Run := LengthBases[Symbol] + Buffer and (1 shl Extra - 1);
      Buffer := Buffer shr Extra;
      Dec(Count, Extra);
      Symbol := Reversed5[Buffer and 31];
      Buffer := Buffer shr 5;
      Dec(Count, 5);
      if Symbol > 29 then
        Exit;
      Extra := DistanceExtras[Symbol];
      while Count < Extra do
      begin
        if At < Limit then
          Buffer := Buffer or Integer(Source[At]) shl Count;
        Inc(At);
        Inc(Count, 8);
      end;
      var Distance := DistanceBases[Symbol] + Buffer and (1 shl Extra - 1);
      Buffer := Buffer shr Extra;
      Dec(Count, Extra);
      if (Distance > Used) or (Used + Run > Size) then
        Exit;
      for var I := Used to Used + Run - 1 do
        Target[I] := Target[I - Distance];
      Inc(Used, Run);
    end;
  end;
  Dec(At, Count div 8);
  if (Used <> Size) or (At + 4 > Limit) then
    Exit;
  // Adler-32. The sums stay below 2^31 for this many bytes
  var A := 1;
  var B := 0;
  for var I := 0 to Size - 1 do
  begin
    Inc(A, Target[I]);
    Inc(B, A);
  end;
  if (BE16(Source, At) <> B mod 65521) or (BE16(Source, At + 2) <> A mod 65521) then
    Exit;
  Offset := At + 4;
  Result := True;
end;

const
  // B grows by at most 255 * n * (n + 1) / 2
  MaxSmallSize = 4000;

// Expands the start of Part, which must have exactly Size bytes of contents. Stop is where the
// stream ends. Returns False when that cannot be told: the library does not say it, except for its
// streams, which take several times as long. But the stream ends with the checksum of the contents,
// so its end is where these four bytes are, when they are there only once.
function TryInflateWhole(
  const Part: TBytes;
  Size: Integer;
  var Target: TBytes;
  out Stop: Integer
): Boolean;
begin
  Stop := 0;
  try
    ZDecompress(Part, Target);
  except
    // The part was too short, or the data is damaged: the stream tells
    on EZLibError do
      Exit(False);
  end;
  if Length(Target) <> Size then
    Exit(False);
  // Data that is only stored has the same checksum at its end
  var Stored: TBytes;
  ZCompress(Target, Stored, TZCompressionLevel.zcNone);
  var Checksum := Copy(Stored, Length(Stored) - 4, 4);
  var At := BytesIndexOf(Part, Checksum, 2);
  if (At < 0) or (BytesIndexOf(Part, Checksum, At + 1) >= 0) then
    Exit(False);
  Stop := At + 4;
  Result := True;
end;

function InflateAt(const Source: TBytes; var Offset: Integer; Limit, Size: Integer): TBytes;
begin
  Result := nil;
  if (Size <= MaxSmallSize) and TryInflateSmall(Source, Offset, Limit, Size, Result) then
    Exit;
  // Only the part that is needed is copied: data that cannot be compressed grows a little
  var Part := Min(Limit - Offset, Size + Size div 1000 + 128);
  while True do
  begin
    var Data := Copy(Source, Offset, Part);
    var Stop: Integer;
    if TryInflateWhole(Data, Size, Result, Stop) then
    begin
      Inc(Offset, Stop);
      Exit;
    end;
    var Stream := TBytesStream.Create(Data);
    try
      Result := InflateSized(Stream, Size);
      Inc(Offset, Integer(Stream.Position));
      Exit;
    except
      on EPit do
        if Part >= Limit - Offset then
          raise;
    end;
    Part := Limit - Offset;
  end;
end;

function InflateFrom(const Source: TBytes; Offset, Limit, Size: Integer): TBytes;
begin
  Result := nil;
  var Start := Offset;
  if (Size <= MaxSmallSize) and TryInflateSmall(Source, Start, Limit, Size, Result) then
    Exit;
  // Many times faster than a stream for small data. It does not mind what follows the zlib stream.
  try
    ZDecompress(Copy(Source, Offset, Min(Limit - Offset, Size + Size div 1000 + 128)), Result);
    if Length(Result) = Size then
      Exit;
  except
    // The part was too short, or the data is damaged: InflateAt tells
    on EZLibError do
      Result := nil;
  end;
  Result := InflateAt(Source, Start, Limit, Size);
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
