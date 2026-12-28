unit Pit.Packets;

// Packet lines and side bands (gitprotocol-common), read from a stream or from bytes.

interface

uses
  Pit.Base,
  System.Classes,
  System.SysUtils;

type
  TPacketKind = (Data, Flush, Delimiter, ResponseEnd, EndOfStream);

  TPacketReader = class(TRefObject)
  private
    FSource: TStream;
    FBuffer: TBytes;
    FAt: Integer;
    FStop: Integer;
    // Makes Count bytes available. False when the source ends before
    function Fill(Count: Integer): Boolean;
  public
    constructor Create(const Source: TStream);
    constructor CreateFromBytes(const Bytes: TBytes);
    // Payload is set for data only
    function Next(out Payload: TBytes): TPacketKind;
    // The text of the next packet without its line break; False at a packet that is not data
    function NextLine(out Text: string): Boolean;
    // The next bytes as text without reading them; shorter at the end
    function Peek(Count: Integer): string;
    // Everything up to the end of the source
    function ReadRest: TBytes;
    // A pack, up to its end or the one of the source. The sender may leave the connection open and
    // wait for an answer.
    function ReadPack: TBytes;
    // Joins what the first channel carries. Shows messages, and raises the errors of the third.
    // With ShowSize it also tells how much has come
    function ReadSideBand(ShowSize: Boolean = False): TBytes;
  end;

  // Writes packets to a stream in larger pieces
  TPacketWriter = class(TRefObject)
  private
    FTarget: TStream;
    FBytes: TByteBuilder;
  public
    // Without a target the bytes are only collected
    constructor Create(const Target: TStream = nil);
    procedure Line(const Text: string);
    procedure Packet(const Payload: TBytes);
    procedure Flush;
    procedure Delimiter;
    procedure Raw(const Bytes: TBytes);
    // In packets for a channel. Size is what a packet may have: 65520, or 1000 for old clients
    procedure Band(Channel: Integer; const Bytes: TBytes; Size: Integer = 65520);
    // Hands everything to the target
    procedure Send;
    function ToBytes: TBytes;
  end;

const
  FlushPacket = '0000';
  DelimiterPacket = '0001';

procedure AddPacket(const Target: TByteBuilder; const Text: string);

implementation

uses
  Pit.Oid,
  Pit.Output,
  Puy.Console,
  System.Diagnostics,
  System.Math;

const
  BufferSize = 65536;

{ TPacketReader }

constructor TPacketReader.Create(const Source: TStream);
begin
  inherited Create;
  FSource := Source;
end;

constructor TPacketReader.CreateFromBytes(const Bytes: TBytes);
begin
  inherited Create;
  FBuffer := Bytes;
  FStop := Length(Bytes);
end;

function TPacketReader.Fill(Count: Integer): Boolean;
begin
  if FStop - FAt >= Count then
    Exit(True);
  if FSource = nil then
    Exit(False);
  var Rest := Copy(FBuffer, FAt, FStop - FAt);
  FStop := Length(Rest);
  FAt := 0;
  SetLength(Rest, Max(BufferSize, Count));
  FBuffer := Rest;
  while FStop < Count do
  begin
    var Got := FSource.Read(FBuffer, FStop, Length(FBuffer) - FStop);
    if Got <= 0 then
      Exit(False);
    Inc(FStop, Got);
  end;
  Result := True;
end;

function TPacketReader.Peek(Count: Integer): string;
begin
  Fill(Count);
  Result := TextOf(FBuffer, FAt, Min(Count, FStop - FAt));
end;

function TPacketReader.Next(out Payload: TBytes): TPacketKind;
begin
  Payload := [];
  if not Fill(4) then
  begin
    if FAt < FStop then
      raise EPit.Create('the remote end hung up unexpectedly');
    Exit(TPacketKind.EndOfStream);
  end;
  var Size := 0;
  for var I := 0 to 3 do
  begin
    var Digit := HexDigit(Chr(FBuffer[FAt + I]));
    if Digit < 0 then
      raise EPit.CreateFmt(
        'protocol error: bad line length character: %s',
        [TextOf(FBuffer, FAt, 4)]
      );
    Size := Size * 16 + Digit;
  end;
  Inc(FAt, 4);
  case Size of
    0: Exit(TPacketKind.Flush);
    1: Exit(TPacketKind.Delimiter);
    2: Exit(TPacketKind.ResponseEnd);
    3: raise EPit.Create('protocol error: bad line length 3');
  end;
  if not Fill(Size - 4) then
    raise EPit.Create('the remote end hung up unexpectedly');
  Payload := Copy(FBuffer, FAt, Size - 4);
  Inc(FAt, Size - 4);
  Result := TPacketKind.Data;
end;

function TPacketReader.NextLine(out Text: string): Boolean;
begin
  var Payload: TBytes;
  Result := Next(Payload) = TPacketKind.Data;
  Text := Chomp(TextOf(Payload));
  if Text.StartsWith('ERR ') then
    raise EPit.Create('remote error: ' + Text.Substring(4));
end;

function TPacketReader.ReadRest: TBytes;
begin
  var Target := TByteBuilder.Create;
  repeat
    Target.Add(FBuffer, FAt, FStop - FAt);
    FAt := FStop;
  until not Fill(1);
  Result := Target.ToBytes;
end;

function TPacketReader.ReadPack: TBytes;
begin
  // The end is where the last bytes are the checksum of all the others. Nothing comes after it
  // before an answer, so that it is always the end of a read too.
  var Target := TByteBuilder.Create;
  var Hash := THasher.Create;
  var Tail: TBytes := [];
  while True do
  begin
    var Fresh := Copy(FBuffer, FAt, FStop - FAt);
    FAt := FStop;
    Target.Add(Fresh);
    Tail := Tail + Fresh;
    if Length(Tail) > OidSize then
    begin
      Hash.Update(Tail, Length(Tail) - OidSize);
      Tail := Copy(Tail, Length(Tail) - OidSize, OidSize);
      // Asking for the result ends a hash, but not its copy
      var Now := Hash;
      if SameBytes(Now.Bytes, Tail) then
        Break;
    end;
    if not Fill(1) then
      Break;
  end;
  Result := Target.ToBytes;
end;

type
  // The messages of the other side, whose lines can be cut anywhere
  TRemoteMessages = record
    Pending: string;
    procedure Add(const Text: string);
    procedure Finish;
  end;

procedure ShowMessage(const Line: string; Stop: Char);
begin
  FlushOutput;
  // What is left of a longer line before is cleared
  var Ending := '        ';
  if TConsole.IsTerminal(TStandardStream.Error) then
    Ending := #27'[K';
  if Line = '' then
    Ending := '';
  Write(ErrOutput, 'remote: ', Line, Ending, Stop);
end;

procedure TRemoteMessages.Add(const Text: string);
begin
  Pending := Pending + Text;
  while True do
  begin
    var At := Pending.IndexOfAny([#10, #13]);
    if At < 0 then
      Break;
    ShowMessage(Pending.Substring(0, At), Pending[At + 1]);
    Pending := Pending.Substring(At + 1);
  end;
end;

procedure TRemoteMessages.Finish;
begin
  if Pending <> '' then
    ShowMessage(Pending, #10);
  Pending := '';
end;

type
  // `Receiving objects: 1.50 MiB | 3.00 MiB/s`, on a line that is written again and again
  TSizeMeter = record
    Watch: TStopwatch;
    Last: Int64;
    class function Create: TSizeMeter; static;
    procedure Show(const Size: Int64; IsLast: Boolean);
  end;

class function TSizeMeter.Create: TSizeMeter;
begin
  Result := Default(TSizeMeter);
  Result.Watch := TStopwatch.StartNew;
end;

procedure TSizeMeter.Show(const Size: Int64; IsLast: Boolean);
const
  // Milliseconds between two lines, and before the first one
  Pause = 500;
  MiB = 1024 * 1024;
begin
  var Now := Watch.ElapsedMilliseconds;
  if not IsLast and (Now - Last < Pause) or IsLast and (Last = 0) then
    Exit;
  Last := Now;
  FlushOutput;
  Write(
    ErrOutput,
    'Receiving objects: ',
    Size / MiB:0:2,
    ' MiB | ',
    Size / MiB / Now * 1000:0:2,
    ' MiB/s'
  );
  if IsLast then
    WriteLn(ErrOutput, ', done.')
  else
    Write(ErrOutput, '   '#13);
end;

function TPacketReader.ReadSideBand(ShowSize: Boolean): TBytes;
begin
  var Target := TByteBuilder.Create;
  var Meter := TSizeMeter.Create;
  var Messages := Default(TRemoteMessages);
  while True do
  begin
    var Payload: TBytes;
    if Next(Payload) <> TPacketKind.Data then
      Break;
    if Length(Payload) = 0 then
      Continue;
    case Payload[0] of
      1:
      begin
        Target.Add(Payload, 1, Length(Payload) - 1);
        if ShowSize then
          Meter.Show(Target.Size, False);
      end;
      2: Messages.Add(TextOf(Payload, 1, Length(Payload) - 1));
      3:
      begin
        Messages.Finish;
        raise EPit.Create('remote error: ' + TextOf(Payload, 1, Length(Payload) - 1).Trim);
      end;
    else
      raise EPit.CreateFmt('protocol error: bad band #%d', [Payload[0]]);
    end;
  end;
  Messages.Finish;
  if ShowSize then
    Meter.Show(Target.Size, True);
  Result := Target.ToBytes;
end;

{ TPacketWriter }

procedure AddPacket(const Target: TByteBuilder; const Text: string);
begin
  var Bytes := BytesOf(Text);
  Target.AddText(LowerCase(IntToHex(Length(Bytes) + 4, 4)));
  Target.Add(Bytes);
end;

constructor TPacketWriter.Create(const Target: TStream);
begin
  inherited Create;
  FTarget := Target;
  FBytes := TByteBuilder.Create;
end;

procedure TPacketWriter.Line(const Text: string);
begin
  AddPacket(FBytes, Text + NewLine);
end;

procedure TPacketWriter.Packet(const Payload: TBytes);
begin
  FBytes.AddText(LowerCase(IntToHex(Length(Payload) + 4, 4)));
  FBytes.Add(Payload);
end;

procedure TPacketWriter.Flush;
begin
  FBytes.AddText(FlushPacket);
end;

procedure TPacketWriter.Delimiter;
begin
  FBytes.AddText(DelimiterPacket);
end;

procedure TPacketWriter.Raw(const Bytes: TBytes);
begin
  FBytes.Add(Bytes);
end;

procedure TPacketWriter.Band(Channel: Integer; const Bytes: TBytes; Size: Integer);
begin
  var At := 0;
  while At < Length(Bytes) do
  begin
    var Count := Min(Size - 5, Length(Bytes) - At);
    FBytes.AddText(LowerCase(IntToHex(Count + 5, 4)));
    FBytes.AddByte(Channel);
    FBytes.Add(Bytes, At, Count);
    Inc(At, Count);
  end;
end;

procedure TPacketWriter.Send;
begin
  if (FTarget = nil) or (FBytes.Size = 0) then
    Exit;
  var Bytes := FBytes.ToBytes;
  FBytes.Clear;
  FTarget.WriteBuffer(Bytes, 0, Length(Bytes));
end;

function TPacketWriter.ToBytes: TBytes;
begin
  Result := FBytes.ToBytes;
end;

end.
