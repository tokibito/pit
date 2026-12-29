unit Pit.FilterProcess;

// Filters that convert many files while they run (gitattributes, "Long Running Filter Process").

interface

uses
  Pit.Base,
  Puy.Process,
  System.SysUtils;

type
  TFilterStatus = (Success, Failed, Delayed);

  TFilterProcess = class(TRefObject)
  private
    FChild: TChildProcess;
    FCapabilities: TArray<string>;
    // It can not be used any more
    FBroken: Boolean;
    function ReadExactly(Count: Integer): TBytes;
    // False at a flush packet
    function ReadPacket(out Data: TBytes): Boolean;
    function ReadLines: TArray<string>;
    procedure WriteLines(const Lines: TArray<string>);
    procedure WriteContents(const Data: TBytes);
    procedure ReadStatus(var Status: string);
  public
    constructor Create(const Command: TCommand);
    function CanDo(const Name: string): Boolean;
    // Lines are the ones after `command=`, such as `pathname=a`
    function Convert(
      const Action: string;
      const Lines: TArray<string>;
      const Data: TBytes;
      out Converted: TBytes
    ): TFilterStatus;
    // The delayed files that are ready
    function ReadyFiles: TArray<string>;
    // Ends the process and waits for it
    procedure Close;
    property Broken: Boolean read FBroken;
  end;

implementation

uses
  Pit.Oid,
  System.Classes,
  System.Generics.Collections;

const
  MaxPacket = 65516;

constructor TFilterProcess.Create(const Command: TCommand);
begin
  inherited Create;
  FChild := Command.Stdin(TStdio.Pipe).Stdout(TStdio.Pipe).Stderr(TStdio.Inherit).Spawn;
  WriteLines(['git-filter-client', 'version=2']);
  var Lines := ReadLines;
  if (Length(Lines) = 0) or (Lines[0] <> 'git-filter-server') then
    raise EPit.CreateError(
      'Unexpected line ''' + string.Join(' ', Lines) + ''', expected git-filter-server'
    );
  if not TArray.Contains<string>(Lines, 'version=2') then
    raise EPit.CreateError('Unexpected version of the filter');
  WriteLines(['capability=clean', 'capability=smudge', 'capability=delay']);
  for var Line in ReadLines do
    if Line.StartsWith('capability=') then
      FCapabilities := FCapabilities + [Line.Substring(11)];
end;

function TFilterProcess.CanDo(const Name: string): Boolean;
begin
  Result := not FBroken and TArray.Contains<string>(FCapabilities, Name);
end;

function TFilterProcess.ReadExactly(Count: Integer): TBytes;
begin
  SetLength(Result, Count);
  var Done := 0;
  while Done < Count do
  begin
    var Got := FChild.Stdout.Read(Result, Done, Count - Done);
    if Got <= 0 then
      raise EPit.CreateError('the filter process ended');
    Inc(Done, Got);
  end;
end;

function TFilterProcess.ReadPacket(out Data: TBytes): Boolean;
begin
  Data := [];
  var Size := 0;
  for var B in ReadExactly(4) do
  begin
    var Digit := HexDigit(Chr(B));
    if Digit < 0 then
      raise EPit.CreateError('the filter process does not keep to the protocol');
    Size := Size * 16 + Digit;
  end;
  if Size = 0 then
    Exit(False);
  if Size < 4 then
    raise EPit.CreateError('the filter process does not keep to the protocol');
  Data := ReadExactly(Size - 4);
  Result := True;
end;

function TFilterProcess.ReadLines: TArray<string>;
begin
  Result := [];
  var Data: TBytes;
  while ReadPacket(Data) do
    Result := Result + [Chomp(TextOf(Data))];
end;

procedure TFilterProcess.WriteLines(const Lines: TArray<string>);
begin
  var Target := TByteBuilder.Create;
  for var Line in Lines do
  begin
    var Data := BytesOf(Line + NewLine);
    Target.AddText(IntToHex(Length(Data) + 4, 4).ToLower);
    Target.Add(Data);
  end;
  Target.AddText('0000');
  var Bytes := Target.ToBytes;
  FChild.Stdin.WriteBuffer(Bytes, 0, Length(Bytes));
end;

procedure TFilterProcess.WriteContents(const Data: TBytes);
begin
  var At := 0;
  while At < Length(Data) do
  begin
    var Count := Length(Data) - At;
    if Count > MaxPacket then
      Count := MaxPacket;
    var Head := BytesOf(IntToHex(Count + 4, 4).ToLower);
    FChild.Stdin.WriteBuffer(Head, 0, 4);
    FChild.Stdin.WriteBuffer(Data, At, Count);
    Inc(At, Count);
  end;
  WriteLines([]);
end;

procedure TFilterProcess.ReadStatus(var Status: string);
begin
  // Without a line the one before stays
  for var Line in ReadLines do
    if Line.StartsWith('status=') then
      Status := Line.Substring(7);
end;

function TFilterProcess.Convert(
  const Action: string;
  const Lines: TArray<string>;
  const Data: TBytes;
  out Converted: TBytes
): TFilterStatus;
begin
  Converted := [];
  Result := TFilterStatus.Failed;
  if FBroken then
    Exit;
  try
    WriteLines(['command=' + Action] + Lines);
    WriteContents(Data);
    var Status := '';
    ReadStatus(Status);
    if Status = 'delayed' then
      Exit(TFilterStatus.Delayed);
    if Status = 'success' then
    begin
      var Target := TByteBuilder.Create;
      var Part: TBytes;
      while ReadPacket(Part) do
        Target.Add(Part);
      ReadStatus(Status);
      if Status = 'success' then
      begin
        Converted := Target.ToBytes;
        Exit(TFilterStatus.Success);
      end;
    end;
    if Status = 'abort' then
    begin
      // It does not want to be asked again
      var Kept: TArray<string> := [];
      for var Name in FCapabilities do
        if Name <> Action then
          Kept := Kept + [Name];
      FCapabilities := Kept;
    end
    else if Status <> 'error' then
      FBroken := True;
  except
    on Exception do
      FBroken := True;
  end;
end;

function TFilterProcess.ReadyFiles: TArray<string>;
begin
  Result := [];
  if FBroken then
    Exit;
  WriteLines(['command=list_available_blobs']);
  for var Line in ReadLines do
    if Line.StartsWith('pathname=') then
      Result := Result + [Line.Substring(9)];
  var Status := '';
  ReadStatus(Status);
  if Status <> 'success' then
    Result := [];
end;

procedure TFilterProcess.Close;
begin
  if FChild = nil then
    Exit;
  try
    FChild.Stdin.Close;
    FChild.Wait;
  except
    // It may have ended before
    on Exception do
      FBroken := True;
  end;
  FChild := nil;
end;

end.
