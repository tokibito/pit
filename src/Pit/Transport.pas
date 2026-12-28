unit Pit.Transport;

// Other repositories: over smart HTTP (gitprotocol-common, -http, -v2 and -pack), or in a
// directory of this computer.

interface

uses
  Pit.Base,
  Pit.Config,
  Pit.Oid,
  Pit.PackWriter,
  Pit.Repo,
  System.Generics.Collections,
  System.SysUtils;

type
  TRemoteRef = record
    Name: string;
    Id: TOid;
    // Of an annotated tag
    Peeled: TOid;
    // Of HEAD: the branch it stands for
    Target: string;
  end;

  // One reference to change on the other side. A zero name creates or deletes
  TRefUpdate = record
    Name: string;
    OldId, NewId: TOid;
    // Empty when the other side has accepted it
    Failure: string;
  end;

  TRemote = class abstract(TRefObject)
  public
    Url: string;
    // The branch HEAD stands for, also when it has no commit yet
    HeadTarget: string;
    function ListRefs(ForPush: Boolean): TArray<TRemoteRef>; virtual; abstract;
    // A pack with what is reachable from Wants but not from Haves
    function Fetch(const Wants, Haves: TArray<TOid>): TBytes; virtual; abstract;
    // Sends the pack, which is empty when nothing is new, and fills in the failures
    procedure Push(var Updates: TArray<TRefUpdate>; const Pack: TBytes); virtual; abstract;
  end;

// Url can be http://, https://, file:// or a path
function OpenRemote(const Url, Directory: string; const Config: TConfig): TRemote;
// The URL without a password, for messages
function PublicUrl(const Url: string): string;

implementation

uses
  Pit.Changes,
  Pit.Checkout,
  Pit.Files,
  Pit.History,
  Pit.Hooks,
  Pit.Index,
  Pit.Objects,
  Pit.Output,
  Pit.Pack,
  Pit.Platform,
  Pit.Refs,
  Pit.WorkTree,
  Puy.Net.Http,
  Puy.Net.HttpClient,
  System.Classes,
  System.NetEncoding;

{ Packet lines }

type
  TPacketKind = (Data, Flush, Delimiter, ResponseEnd, EndOfStream);

  TPacketReader = class(TRefObject)
  private
    FBytes: TBytes;
    FAt: Integer;
  public
    constructor Create(const Bytes: TBytes);
    // Payload is set for data only
    function Next(out Payload: TBytes): TPacketKind;
    // The text of the next packet without its line break; False at a packet that is not data
    function NextLine(out Text: string): Boolean;
    // Joins what the first channel carries. Shows messages, and raises the errors of the third
    function ReadSideBand: TBytes;
  end;

constructor TPacketReader.Create(const Bytes: TBytes);
begin
  inherited Create;
  FBytes := Bytes;
end;

function TPacketReader.Next(out Payload: TBytes): TPacketKind;
begin
  Payload := [];
  if FAt >= Length(FBytes) then
    Exit(TPacketKind.EndOfStream);
  var Size := 0;
  for var I := 0 to 3 do
  begin
    var Digit := -1;
    if FAt + I < Length(FBytes) then
      Digit := HexDigit(Chr(FBytes[FAt + I]));
    if Digit < 0 then
      raise EPit.Create('protocol error: bad line length character');
    Size := Size * 16 + Digit;
  end;
  case Size of
    0..2:
    begin
      Inc(FAt, 4);
      case Size of
        0: Result := TPacketKind.Flush;
        1: Result := TPacketKind.Delimiter;
      else
        Result := TPacketKind.ResponseEnd;
      end;
      Exit;
    end;
    3: raise EPit.Create('protocol error: bad line length 3');
  end;
  if FAt + Size > Length(FBytes) then
    raise EPit.Create('the remote end hung up unexpectedly');
  Payload := Copy(FBytes, FAt + 4, Size - 4);
  Inc(FAt, Size);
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

function TPacketReader.ReadSideBand: TBytes;
begin
  var Target := TByteBuilder.Create;
  while True do
  begin
    var Payload: TBytes;
    if Next(Payload) <> TPacketKind.Data then
      Break;
    if Length(Payload) = 0 then
      Continue;
    case Payload[0] of
      1: Target.Add(Payload, 1, Length(Payload) - 1);
      2:
        for var Line in TextOf(Payload, 1, Length(Payload) - 1).Split([#10, #13]) do
          if Line.Trim <> '' then
            Note('remote: ' + Line.TrimRight);
      3: raise EPit.Create('remote error: ' + TextOf(Payload, 1, Length(Payload) - 1).Trim);
    else
      raise EPit.Create('protocol error: bad band');
    end;
  end;
  Result := Target.ToBytes;
end;

procedure AddPacket(const Target: TByteBuilder; const Text: string);
begin
  var Bytes := BytesOf(Text);
  Target.AddText(LowerCase(IntToHex(Length(Bytes) + 4, 4)));
  Target.Add(Bytes);
end;

const
  FlushPacket = '0000';
  DelimiterPacket = '0001';
  Agent = 'pit/0.1.0';

{ HTTP }

type
  THttpRemote = class(TRemote)
  private
    FClient: THTTPClient;
    FBase: string;
    FAuthorization: string;
    FVersion: Integer;
    FCapabilities: TArray<string>;
    function Request(
      const Method, Path, ContentType, Accept: string;
      const Body: TBytes;
      WithVersion: Boolean
    ): TBytes;
    function HasCapability(const Name: string): Boolean;
    // Uses the object names of the server, which must be those of the repository when there is one
    procedure AdoptFormat;
    function ReadAdvertisement(const Reader: TPacketReader): TArray<TRemoteRef>;
    function ListRefsV2: TArray<TRemoteRef>;
  public
    constructor Create(const AUrl: string; const Config: TConfig);
    function ListRefs(ForPush: Boolean): TArray<TRemoteRef>; override;
    function Fetch(const Wants, Haves: TArray<TOid>): TBytes; override;
    procedure Push(var Updates: TArray<TRefUpdate>; const Pack: TBytes); override;
  end;

function SplitUser(const Url: string; out Rest: string): string;
begin
  // scheme://user:password@host/path
  Result := '';
  Rest := Url;
  var Start := Url.IndexOf('://');
  if Start < 0 then
    Exit;
  Inc(Start, 3);
  var Stop := Url.IndexOf('/', Start);
  if Stop < 0 then
    Stop := Length(Url);
  var At := Url.Substring(Start, Stop - Start).LastIndexOf('@');
  if At < 0 then
    Exit;
  Result := Url.Substring(Start, At);
  Rest := Url.Substring(0, Start) + Url.Substring(Start + At + 1);
end;

function PublicUrl(const Url: string): string;
begin
  SplitUser(Url, Result);
end;

constructor THttpRemote.Create(const AUrl: string; const Config: TConfig);
const
  // The library limits bodies; packs are only limited by what fits into an array
  MaxBody = 2147483647;
begin
  inherited Create;
  Url := AUrl;
  var User := SplitUser(AUrl, FBase);
  while FBase.EndsWith('/') do
    FBase := FBase.Substring(0, Length(FBase) - 1);
  if User <> '' then
  begin
    var Name := User;
    var Password := '';
    var Colon := User.IndexOf(':');
    if Colon >= 0 then
    begin
      Name := User.Substring(0, Colon);
      Password := User.Substring(Colon + 1);
    end;
    Name := TNetEncoding.URL.Decode(Name);
    Password := TNetEncoding.URL.Decode(Password);
    FAuthorization := 'Basic ' +
        TNetEncoding.Base64.Encode(Name + ':' + Password).Replace(#13, '').Replace(#10, '');
  end;
  FClient := THTTPClient.Create;
  FClient.UserAgent := 'git/2.0 (' + Agent + ')';
  FClient.ResponseTimeout := 600000;
  var Limits := FClient.Limits;
  Limits.MaxBodySize := MaxBody;
  FClient.Limits := Limits;
end;

function THttpRemote.Request(
  const Method, Path, ContentType, Accept: string;
  const Body: TBytes;
  WithVersion: Boolean
): TBytes;
begin
  var Headers := THttpHeaders.Create;
  Headers.Add('Accept', Accept);
  if ContentType <> '' then
    Headers.Add('Content-Type', ContentType);
  if WithVersion then
    Headers.Add('Git-Protocol', 'version=2');
  if FAuthorization <> '' then
    Headers.Add('Authorization', FAuthorization);
  var Response: IHTTPResponse;
  try
    if Method = 'GET' then
      Response := FClient.Get(FBase + Path, Headers)
    else
      Response := FClient.Post(FBase + Path, TBytesStream.Create(Body), Headers);
    case Response.StatusCode of
      200: Result := Response.ContentAsBytes;
      401, 403: raise EPit.CreateFmt('Authentication failed for ''%s''', [PublicUrl(Url)]);
      404: raise EPit.CreateFmt('repository ''%s'' not found', [PublicUrl(Url)]);
    else
      raise EPit.CreateFmt(
        'unable to access ''%s'': The requested URL returned error: %d',
        [PublicUrl(Url), Response.StatusCode]
      );
    end;
  except
    on E: EPit do
      raise;
    on E: Exception do
      raise EPit.CreateFmt('unable to access ''%s'': %s', [PublicUrl(Url), E.Message]);
  end;
end;

procedure THttpRemote.AdoptFormat;
begin
  var Name := 'sha1';
  for var Item in FCapabilities do
    if Item.StartsWith('object-format=') then
      Name := Item.Substring(14);
  FixObjectFormat(Name);
end;

function THttpRemote.HasCapability(const Name: string): Boolean;
begin
  Result := False;
  for var Item in FCapabilities do
    if (Item = Name) or Item.StartsWith(Name + '=') then
      Exit(True);
end;

// The list of the older protocol: names, with the capabilities after the first one
function THttpRemote.ReadAdvertisement(const Reader: TPacketReader): TArray<TRemoteRef>;
begin
  var Found := TVec<TRemoteRef>.Create;
  var IsFirst := True;
  var Line: string;
  while Reader.NextLine(Line) do
  begin
    if Line = 'version 1' then
      Continue;
    if IsFirst then
    begin
      IsFirst := False;
      var Zero := Line.IndexOf(#0);
      if Zero >= 0 then
      begin
        FCapabilities := Line.Substring(Zero + 1).Trim.Split([' ']);
        Line := Line.Substring(0, Zero);
      end;
      AdoptFormat;
    end;
    var Item := Default(TRemoteRef);
    if not TOid.TryParse(Line.Substring(0, HexSize), Item.Id) then
      raise EPit.CreateFmt('protocol error: unexpected ''%s''', [Line]);
    Item.Name := Line.Substring(HexSize + 1);
    if Item.Name = 'capabilities^{}' then
      Continue;
    if Item.Name.EndsWith('^{}') then
    begin
      if Found.Count > 0 then
      begin
        var Last := Found.Last;
        Last.Peeled := Item.Id;
        Found[Found.Count - 1] := Last;
      end;
      Continue;
    end;
    Found.Add(Item);
  end;
  for var Item in FCapabilities do
    if Item.StartsWith('symref=HEAD:') then
      HeadTarget := Item.Substring(12);
  Result := Found.ToArray;
  for var I := 0 to High(Result) do
    if Result[I].Name = 'HEAD' then
      Result[I].Target := HeadTarget;
end;

function THttpRemote.ListRefsV2: TArray<TRemoteRef>;
begin
  var Body := TByteBuilder.Create;
  AddPacket(Body, 'command=ls-refs'#10);
  AddPacket(Body, 'agent=' + Agent + #10);
  if HasCapability('object-format') then
    AddPacket(Body, 'object-format=' + ObjectFormat + #10);
  Body.AddText(DelimiterPacket);
  AddPacket(Body, 'peel'#10);
  AddPacket(Body, 'symrefs'#10);
  for var Item in FCapabilities do
    if Item.StartsWith('ls-refs=') and Item.Contains('unborn') then
      AddPacket(Body, 'unborn'#10);
  AddPacket(Body, 'ref-prefix HEAD'#10);
  AddPacket(Body, 'ref-prefix refs/'#10);
  Body.AddText(FlushPacket);
  var Reader := TPacketReader.Create(
    Request(
      'POST',
      '/git-upload-pack',
      'application/x-git-upload-pack-request',
      'application/x-git-upload-pack-result',
      Body.ToBytes,
      True
    )
  );
  var Found := TVec<TRemoteRef>.Create;
  var Line: string;
  while Reader.NextLine(Line) do
  begin
    var Words := Line.Split([' ']);
    if Length(Words) < 2 then
      Continue;
    var Item := Default(TRemoteRef);
    Item.Name := Words[1];
    for var Word in Copy(Words, 2, Length(Words)) do
      if Word.StartsWith('symref-target:') then
        Item.Target := Word.Substring(14)
      else if Word.StartsWith('peeled:') then
        Item.Peeled := TOid.Parse(Word.Substring(7));
    if Item.Name = 'HEAD' then
      HeadTarget := Item.Target;
    if Words[0] = 'unborn' then
      Continue;
    Item.Id := TOid.Parse(Words[0]);
    Found.Add(Item);
  end;
  Result := Found.ToArray;
end;

function THttpRemote.ListRefs(ForPush: Boolean): TArray<TRemoteRef>;
begin
  var Service := 'git-upload-pack';
  if ForPush then
    Service := 'git-receive-pack';
  FCapabilities := [];
  FVersion := 0;
  var Bytes := Request('GET', '/info/refs?service=' + Service, '', '*/*', [], not ForPush);
  var Reader := TPacketReader.Create(Bytes);
  if (Length(Bytes) < 4) or not IsHex(TextOf(Bytes, 0, 4)) then
    raise EPit.CreateFmt('%s/info/refs not valid: is this a git repository?', [PublicUrl(Url)]);
  var Line: string;
  // `# service=...` and a flush, which version 2 may leave out
  var Probe := TPacketReader.Create(Bytes);
  if Probe.NextLine(Line) and Line.StartsWith('# service=') then
  begin
    Reader.NextLine(Line);
    var Payload: TBytes;
    Reader.Next(Payload);
    Probe := TPacketReader.Create(Copy(Bytes, Reader.FAt, Length(Bytes)));
    if not Probe.NextLine(Line) then
      Line := '';
  end;
  if Line = 'version 2' then
  begin
    FVersion := 2;
    Reader.NextLine(Line);
    while Reader.NextLine(Line) do
      FCapabilities := FCapabilities + [Line];
    AdoptFormat;
    Exit(ListRefsV2);
  end;
  Result := ReadAdvertisement(Reader);
end;

function THttpRemote.Fetch(const Wants, Haves: TArray<TOid>): TBytes;
begin
  var Body := TByteBuilder.Create;
  if FVersion = 2 then
  begin
    AddPacket(Body, 'command=fetch'#10);
    AddPacket(Body, 'agent=' + Agent + #10);
    if HasCapability('object-format') then
      AddPacket(Body, 'object-format=' + ObjectFormat + #10);
    Body.AddText(DelimiterPacket);
    AddPacket(Body, 'thin-pack'#10);
    AddPacket(Body, 'ofs-delta'#10);
    AddPacket(Body, 'no-progress'#10);
    AddPacket(Body, 'include-tag'#10);
    for var Id in Wants do
      AddPacket(Body, 'want ' + Id.ToHex + #10);
  end
  else
  begin
    var Options := '';
    var Wanted: TArray<string> := [
      'side-band-64k',
      'ofs-delta',
      'thin-pack',
      'no-progress',
      'include-tag'
    ];
    for var Name in Wanted do
      if HasCapability(Name) then
        Options := Options + ' ' + Name;
    if HasCapability('object-format') then
      Options := Options + ' object-format=' + ObjectFormat;
    Options := Options + ' agent=' + Agent;
    for var Id in Wants do
    begin
      AddPacket(Body, 'want ' + Id.ToHex + Options + #10);
      Options := '';
    end;
    Body.AddText(FlushPacket);
  end;
  // One round: everything is said at once, and the server uses what it knows
  for var Id in Haves do
    AddPacket(Body, 'have ' + Id.ToHex + #10);
  AddPacket(Body, 'done'#10);
  if FVersion = 2 then
    Body.AddText(FlushPacket);
  var Reader := TPacketReader.Create(
    Request(
      'POST',
      '/git-upload-pack',
      'application/x-git-upload-pack-request',
      'application/x-git-upload-pack-result',
      Body.ToBytes,
      FVersion = 2
    )
  );
  var Line: string;
  if FVersion = 2 then
  begin
    // Sections until the pack
    while True do
    begin
      if not Reader.NextLine(Line) then
        raise EPit.Create('protocol error: the server has sent no pack');
      if Line = 'packfile' then
        Break;
      while Reader.NextLine(Line) do
        Continue;
    end;
    Exit(Reader.ReadSideBand);
  end;
  // ACK for each common commit, or NAK, and then the pack
  var Start := Reader.FAt;
  if not Reader.NextLine(Line) or not (Line.StartsWith('ACK ') or (Line = 'NAK')) then
    raise EPit.CreateFmt('protocol error: expected ACK/NAK, got ''%s''', [Line]);
  while Line.StartsWith('ACK ') or (Line = 'NAK') do
  begin
    Start := Reader.FAt;
    var Payload: TBytes;
    // Without a side band the pack follows directly
    if TextOf(Reader.FBytes, Start, 4) = 'PACK' then
      Break;
    if Reader.Next(Payload) <> TPacketKind.Data then
      Break;
    Line := '';
    if (Length(Payload) > 0) and (Payload[0] > 3) then
      Line := Chomp(TextOf(Payload));
  end;
  Reader.FAt := Start;
  if HasCapability('side-band-64k') then
    Result := Reader.ReadSideBand
  else
    Result := Copy(Reader.FBytes, Reader.FAt, Length(Reader.FBytes));
end;

procedure THttpRemote.Push(var Updates: TArray<TRefUpdate>; const Pack: TBytes);
begin
  var Body := TByteBuilder.Create;
  var Options := #0' report-status';
  if HasCapability('side-band-64k') then
    Options := Options + ' side-band-64k';
  if HasCapability('delete-refs') then
    Options := Options + ' delete-refs';
  if HasCapability('object-format') then
    Options := Options + ' object-format=' + ObjectFormat;
  Options := Options + ' agent=' + Agent;
  for var Item in Updates do
  begin
    AddPacket(Body, Item.OldId.ToHex + ' ' + Item.NewId.ToHex + ' ' + Item.Name + Options);
    Options := '';
  end;
  Body.AddText(FlushPacket);
  Body.Add(Pack);
  var Reader := TPacketReader.Create(
    Request(
      'POST',
      '/git-receive-pack',
      'application/x-git-receive-pack-request',
      'application/x-git-receive-pack-result',
      Body.ToBytes,
      False
    )
  );
  if HasCapability('side-band-64k') then
    Reader := TPacketReader.Create(Reader.ReadSideBand);
  var Line: string;
  if not Reader.NextLine(Line) or not Line.StartsWith('unpack ') then
    raise EPit.CreateFmt('protocol error: expected the result of the push, got ''%s''', [Line]);
  var Unpacked := Line.Substring(7);
  for var I := 0 to High(Updates) do
  begin
    Updates[I].Failure := 'no report';
    if Unpacked <> 'ok' then
      Updates[I].Failure := 'unpacker error: ' + Unpacked;
  end;
  while Reader.NextLine(Line) do
    for var I := 0 to High(Updates) do
      if Line = 'ok ' + Updates[I].Name then
        Updates[I].Failure := ''
      else if Line.StartsWith('ng ' + Updates[I].Name + ' ') then
        Updates[I].Failure := Line.Substring(Length(Updates[I].Name) + 4);
end;

{ A directory }

type
  TLocalRemote = class(TRemote)
  private
    FRepo: TRepo;
  public
    constructor Create(const AUrl, Directory: string);
    function ListRefs(ForPush: Boolean): TArray<TRemoteRef>; override;
    function Fetch(const Wants, Haves: TArray<TOid>): TBytes; override;
    procedure Push(var Updates: TArray<TRefUpdate>; const Pack: TBytes); override;
  end;

constructor TLocalRemote.Create(const AUrl, Directory: string);
begin
  inherited Create;
  Url := AUrl;
  var Path := AUrl;
  if Path.StartsWith('file://') then
    Path := Path.Substring(7);
  // file:///C:/x
  if IsWindows and Path.StartsWith('/') and IsRooted(Path.Substring(1)) and
      not Path.StartsWith('//') then
    Path := Path.Substring(1);
  Path := JoinPath(Directory, Path);
  if not IsDirectory(Path) and IsDirectory(Path + '.git') then
    Path := Path + '.git';
  if IsDirectory(Path + '/.git') then
    FRepo := TRepo.Create(Path + '/.git', Path, '', [])
  else if IsFile(Path + '/HEAD') and IsDirectory(Path + '/objects') then
    FRepo := TRepo.Create(Path, '', '', [])
  else
    raise EPit.CreateFmt(
      '''%s'' does not appear to be a git repository'#10'fatal: Could not read from remote repository.',
      [AUrl]
    );
  HeadTarget := FRepo.Refs.HeadBranch;
end;

function TLocalRemote.ListRefs(ForPush: Boolean): TArray<TRemoteRef>;
begin
  var Found := TVec<TRemoteRef>.Create;
  if not ForPush and not FRepo.HeadCommit.IsZero then
  begin
    var Item := Default(TRemoteRef);
    Item.Name := 'HEAD';
    Item.Id := FRepo.HeadCommit;
    Item.Target := HeadTarget;
    Found.Add(Item);
  end;
  for var Ref in FRepo.Refs.List do
  begin
    var Item := Default(TRemoteRef);
    Item.Name := Ref.Name;
    Item.Id := Ref.Id;
    var Kind: TObjectKind;
    var Size: Integer;
    if FRepo.Objects.TryHead(Ref.Id, Kind, Size) and (Kind = TObjectKind.Tag) then
      Item.Peeled := FRepo.Objects.Peel(Ref.Id, TObjectKind.Unknown);
    Found.Add(Item);
  end;
  Result := Found.ToArray;
end;

function TLocalRemote.Fetch(const Wants, Haves: TArray<TOid>): TBytes;
begin
  var Items := CollectObjects(FRepo.Objects, Wants, Haves);
  Result := WritePack(FRepo.Objects, Items, TPackSettings.Default).Pack;
end;

// Brings the files of a repository that is pushed to up to the new commit. Returns why not
function UpdateInstead(const Repo: TRepo; const NewId: TOid): string;
begin
  Result := '';
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
  if (Length(TWorkTree.Create(Repo).Changes(Index, nil, False)) > 0) or
      (Length(DiffTreeIndex(Repo.Objects, Repo.HeadTree, Index)) > 0) then
    Exit('Working directory has unstaged changes');
  TCheckout.Create(Repo, Index).Move(Repo.HeadTree, Repo.Objects.ReadCommit(NewId).Tree);
  Index.Save;
end;

// What the hooks of the other side write, with `remote: ` before each line
function RemoteWriter: TProc<TBytes>;
begin
  var Rest := '';
  Result :=
      procedure(Data: TBytes)
      begin
        Rest := Rest + TextOf(Data);
        while Rest.Contains(NewLine) do
        begin
          Note('remote: ' + FirstLine(Rest) + '        ');
          Rest := Rest.Substring(Rest.IndexOf(NewLine) + 1);
        end;
      end;
end;

procedure TLocalRemote.Push(var Updates: TArray<TRefUpdate>; const Pack: TBytes);
begin
  if Length(Pack) > 0 then
    SavePack(FRepo.Objects, IndexPack(FRepo.Objects, Pack));
  AttachReferenceHook(FRepo);
  var Options := Default(THookOptions);
  Options.OnOutput := RemoteWriter();
  Options.Variables := ['GIT_DIR=.'];
  // The hooks of a push run in the repository itself
  var All: TArray<THookUpdate> := [];
  for var Item in Updates do
    All := All + [THookUpdate.Create(Item.Name, Item.OldId, Item.NewId)];
  if not RunPreReceive(FRepo, All, Options) then
  begin
    for var I := 0 to High(Updates) do
      Updates[I].Failure := 'pre-receive hook declined';
    Exit;
  end;
  var Done: TArray<THookUpdate> := [];
  for var I := 0 to High(Updates) do
  begin
    var Item := Updates[I];
    var Current: TOid;
    if not FRepo.Refs.TryRead(Item.Name, Current) then
      Current := TOid.Zero;
    var IsCurrent := not FRepo.Bare and (FRepo.Refs.HeadBranch = Item.Name);
    var Policy := FRepo.Config.Get('receive.denycurrentbranch', 'refuse').ToLower;
    if Current <> Item.OldId then
      Updates[I].Failure := 'failed to update ref'
    else if IsCurrent and (Policy = 'refuse') then
      Updates[I].Failure := 'branch is currently checked out'
    else if FRepo.Config.GetBool('receive.denynonfastforwards', False) and
        not Item.OldId.IsZero and not Item.NewId.IsZero and
        not IsAncestor(FRepo.Objects, Item.OldId, Item.NewId) then
      Updates[I].Failure := 'non-fast-forward'
    else if not RunUpdateHook(FRepo, All[I], Options) then
    begin
      Options.OnOutput(BytesOf('error: hook declined to update ' + Item.Name + NewLine));
      Updates[I].Failure := 'hook declined';
    end
    else
      try
        if IsCurrent and (Policy = 'updateinstead') then
        begin
          var IsThere: Boolean;
          var IsDone := RunPushToCheckout(FRepo, Item.NewId, Options, IsThere);
          if IsThere and not IsDone then
          begin
            Updates[I].Failure := 'push-to-checkout hook declined';
            Continue;
          end;
          if not IsThere then
          begin
            Updates[I].Failure := UpdateInstead(FRepo, Item.NewId);
            if Updates[I].Failure <> '' then
              Continue;
          end;
        end;
        if Item.NewId.IsZero then
          FRepo.Refs.DeleteFrom(Item.Name, Item.OldId)
        else
          FRepo.Refs.UpdateFrom(Item.Name, Item.OldId, Item.NewId, 'push');
        Done := Done + [All[I]];
      except
        // Locked, or changed by another process
        on EPit do
          Updates[I].Failure := 'failed to update ref';
      end;
  end;
  RunPostReceive(FRepo, Done, Options);
  RunPostUpdate(FRepo, Done, Options);
end;

function OpenRemote(const Url, Directory: string; const Config: TConfig): TRemote;
begin
  if IsRooted(Url) then
    Exit(TLocalRemote.Create(Url, Directory));
  if Url.StartsWith('http://') or Url.StartsWith('https://') then
    Exit(THttpRemote.Create(Url, Config));
  if Url.Contains('://') and not Url.StartsWith('file://') or
      not Url.Contains('/') and Url.Contains(':') or Url.StartsWith('git@') then
    raise EPit.CreateFmt('the transport of ''%s'' is not supported: use http(s) or a path', [Url]);
  Result := TLocalRemote.Create(Url, Directory);
end;

end.
