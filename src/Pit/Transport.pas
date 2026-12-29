unit Pit.Transport;

// Other repositories: over HTTP, SSH, the protocol of the git daemon, or in a directory of this
// computer (gitprotocol-common, -http, -v2 and -pack).

interface

uses
  Pit.Base,
  Pit.Config,
  Pit.Negotiation,
  Pit.Oid,
  Pit.Packets,
  Pit.Repo,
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

  TFetchRequest = record
    Wants: TArray<TOid>;
    // What there is here; nil for nothing
    Negotiator: TNegotiator;
    // The boundary of the history here
    Shallow: TArray<TOid>;
    // 0 for all, or a limit to the history
    Depth: Integer;
    IsRelative: Boolean;
    // Seconds since 1970, or 0
    Since: Int64;
    ExcludedRefs: TArray<string>;
    Filter: string;
    WantsTags: Boolean;
    // How the boundary changes, from the answer
    NewShallow, Unshallow: TArray<TOid>;
    function LimitsDepth: Boolean;
  end;

  TPushRequest = record
    Updates: TArray<TRefUpdate>;
    // Empty when nothing is new
    Pack: TBytes;
    Atomic: Boolean;
    Options: TArray<string>;
    Shallow: TArray<TOid>;
    Quiet: Boolean;
  end;

  TRemoteOptions = record
    // The program on the other side, when not git-upload-pack or git-receive-pack
    Program_: string;
    // remote.NAME.proxy
    Proxy: string;
    ServerOptions: TArray<string>;
    // Whether to ask for messages about the progress
    ShowProgress: Boolean;
    Quiet: Boolean;
    // -4 or -6, for ssh
    AddressFamily: string;
  end;

  TRemote = class abstract(TRefObject)
  protected
    FVersion: Integer;
    FCapabilities: TArray<string>;
    FHasFetched: Boolean;
    // For a stream: what the other side says
    FReader: TPacketReader;
    // The first request of a service, which is answered with its capabilities or references
    function Open(const Service: string): TPacketReader; virtual; abstract;
    // Sends the next request
    function Exchange(const Service: string; const Body: TBytes): TPacketReader; virtual; abstract;
    // Whether every request has to say everything again
    function IsStateless: Boolean; virtual;
    // Uses the object names of the server, which must be those of the repository when there is one
    procedure AdoptFormat;
    function ReadAdvertisement(const Reader: TPacketReader): TArray<TRemoteRef>;
    procedure StartCommand(const Body: TPacketWriter; const Name: string);
    procedure AddDepth(const Body: TPacketWriter; const Request: TFetchRequest);
    function ReadShallow(const Line: string; var Request: TFetchRequest): Boolean;
    function FetchV0(var Request: TFetchRequest): TBytes;
    function FetchV2(var Request: TFetchRequest): TBytes;
  public
    // As the user gave it
    Url: string;
    Options: TRemoteOptions;
    // Where fetched objects go to, for bundles
    Repo: TRepo;
    // The branch HEAD stands for, also when it has no commit yet
    HeadTarget: string;
    // The boundary of the history on the other side, when it has one
    ServerShallow: TArray<TOid>;
    function HasCapability(const Name: string): Boolean;
    function SupportsFilter: Boolean;
    // Prefixes tells which ones are of interest; the others can be missing. Nil for all
    function ListRefs(
      ForPush: Boolean;
      const Prefixes: TArray<string>
    ): TArray<TRemoteRef>; virtual;
    // A pack with what is reachable from Wants
    function Fetch(var Request: TFetchRequest): TBytes; virtual;
    // Fills in the failures
    procedure Push(var Request: TPushRequest); virtual;
    // Ends the connection
    procedure Close; virtual;
  end;

function DefaultOptions: TRemoteOptions;
// Url is a URL, `host:path` or a path from Directory
// Asks the other side for an archive. The arguments are those of `archive`
function RequestArchive(
  const Url, Directory: string;
  const Config: TConfig;
  const Options: TRemoteOptions;
  const Arguments: TArray<string>
): TBytes;
function OpenRemote(
  const Url, Directory: string;
  const Config: TConfig;
  const Options: TRemoteOptions
): TRemote;

implementation

uses
  Pit.Bundles,
  Pit.Credentials,
  Pit.Files,
  Pit.Objects,
  Pit.Output,
  Pit.Platform,
  Pit.Serving,
  Pit.Urls,
  Puy.Console,
  Puy.Net.Http,
  Puy.Net.HttpClient,
  Puy.Net.Sockets,
  Puy.Net.Tls,
  Puy.Process,
  Puy.Tasks,
  System.Classes,
  System.Generics.Collections,
  System.IOUtils,
  System.Math,
  System.NetEncoding,
  System.ZLib;

const
  UploadPack = 'git-upload-pack';
  ReceivePack = 'git-receive-pack';
  Unreadable = 'Could not read from remote repository.'#10#10 +
      'Please make sure you have the correct access rights'#10'and the repository exists.';

var
  // Those that WarnUnverified has named
  UnverifiedHosts: TArray<string>;

function DefaultOptions: TRemoteOptions;
begin
  Result := Default(TRemoteOptions);
  Result.ShowProgress := TConsole.IsTerminal(TStandardStream.Error);
end;

function TFetchRequest.LimitsDepth: Boolean;
begin
  Result := (Depth > 0) or (Since > 0) or (Length(ExcludedRefs) > 0);
end;

{ TRemote }

function TRemote.IsStateless: Boolean;
begin
  Result := False;
end;

procedure TRemote.Close;
begin
  FReader := nil;
end;

procedure TRemote.AdoptFormat;
begin
  var Name := 'sha1';
  for var Item in FCapabilities do
    if Item.StartsWith('object-format=') then
      Name := Item.Substring(14);
  FixObjectFormat(Name);
end;

function TRemote.HasCapability(const Name: string): Boolean;
begin
  Result := False;
  for var Item in FCapabilities do
    if (Item = Name) or Item.StartsWith(Name + '=') then
      Exit(True);
end;

function TRemote.SupportsFilter: Boolean;
begin
  if FVersion < 2 then
    Exit(HasCapability('filter'));
  Result := False;
  for var Item in FCapabilities do
    if Item.StartsWith('fetch=') then
      Exit(TArray.Contains<string>(Item.Substring(6).Split([' ']), 'filter'));
end;

// The list of the older protocol: names, with the capabilities after the first one
function TRemote.ReadAdvertisement(const Reader: TPacketReader): TArray<TRemoteRef>;
begin
  var Found := TVec<TRemoteRef>.Create;
  var IsFirst := True;
  var Line: string;
  while Reader.NextLine(Line) do
  begin
    if Line = 'version 1' then
      Continue;
    if Line.StartsWith('shallow ') then
    begin
      ServerShallow := ServerShallow + [TOid.Parse(Line.Substring(8))];
      Continue;
    end;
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

procedure TRemote.StartCommand(const Body: TPacketWriter; const Name: string);
begin
  Body.Line('command=' + Name);
  Body.Line('agent=' + Agent);
  if HasCapability('object-format') then
    Body.Line('object-format=' + ObjectFormat);
  if Length(Options.ServerOptions) > 0 then
  begin
    if not HasCapability('server-option') then
      raise EPit.Create('server doesn''t support ''server-option''');
    for var Item in Options.ServerOptions do
      Body.Line('server-option=' + Item);
  end;
  Body.Delimiter;
end;

function TRemote.ListRefs(ForPush: Boolean; const Prefixes: TArray<string>): TArray<TRemoteRef>;
begin
  FCapabilities := [];
  FVersion := 0;
  ServerShallow := [];
  var Reader := Open(IfThen(ForPush, ReceivePack, UploadPack));
  var Line: string;
  if Reader.Peek(13).EndsWith('version 2') then
  begin
    FVersion := 2;
    Reader.NextLine(Line);
    while Reader.NextLine(Line) do
      FCapabilities := FCapabilities + [Line];
    AdoptFormat;
  end
  else
  begin
    if Length(Options.ServerOptions) > 0 then
      raise EPit.Create('see protocol.version in ''git help config'' for more details');
    Exit(ReadAdvertisement(Reader));
  end;

  var Body := TPacketWriter.Create;
  StartCommand(Body, 'ls-refs');
  Body.Line('peel');
  Body.Line('symrefs');
  for var Item in FCapabilities do
    if Item.StartsWith('ls-refs=') and Item.Contains('unborn') then
      Body.Line('unborn');
  for var Prefix in Prefixes do
    Body.Line('ref-prefix ' + Prefix);
  Body.Flush;
  Reader := Exchange(UploadPack, Body.ToBytes);
  var Found := TVec<TRemoteRef>.Create;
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

procedure TRemote.AddDepth(const Body: TPacketWriter; const Request: TFetchRequest);
begin
  for var Id in Request.Shallow do
    Body.Line('shallow ' + Id.ToHex);
  if Request.Depth > 0 then
    Body.Line('deepen ' + Request.Depth.ToString);
  if Request.Since > 0 then
    Body.Line('deepen-since ' + Request.Since.ToString);
  for var Name in Request.ExcludedRefs do
    Body.Line('deepen-not ' + Name);
  if (FVersion = 2) and Request.IsRelative then
    Body.Line('deepen-relative');
  if Request.Filter <> '' then
    Body.Line('filter ' + Request.Filter);
end;

function TRemote.ReadShallow(const Line: string; var Request: TFetchRequest): Boolean;
begin
  Result := True;
  if Line.StartsWith('shallow ') then
  begin
    var Id := TOid.Parse(Line.Substring(8));
    if not TArray.Contains<TOid>(Request.NewShallow, Id) then
      Request.NewShallow := Request.NewShallow + [Id];
  end
  else if Line.StartsWith('unshallow ') then
  begin
    var Id := TOid.Parse(Line.Substring(10));
    if not TArray.Contains<TOid>(Request.Unshallow, Id) then
      Request.Unshallow := Request.Unshallow + [Id];
  end
  else
    Result := False;
end;

const
  FirstRound = 16;
  LargestRound = 1024;
  // So many commits that the other side does not know mean that there is nothing more to find
  MaxInVain = 256;

function TRemote.FetchV2(var Request: TFetchRequest): TBytes;
begin
  Result := [];
  var Round := FirstRound;
  var InVain := 0;
  while True do
  begin
    var Body := TPacketWriter.Create;
    StartCommand(Body, 'fetch');
    Body.Line('thin-pack');
    if not Options.ShowProgress then
      Body.Line('no-progress');
    if Request.WantsTags then
      Body.Line('include-tag');
    Body.Line('ofs-delta');
    AddDepth(Body, Request);
    for var Id in Request.Wants do
      Body.Line('want ' + Id.ToHex);
    var Fresh: TArray<TOid> := [];
    if Request.Negotiator <> nil then
    begin
      for var Id in Request.Negotiator.Confirmed.ToArray do
        Body.Line('have ' + Id.ToHex);
      if (Request.Negotiator.Confirmed.Count = 0) or (InVain < MaxInVain) then
        Fresh := Request.Negotiator.Next(Round);
      for var Id in Fresh do
        Body.Line('have ' + Id.ToHex);
    end;
    if Length(Fresh) = 0 then
      Body.Line('done');
    Body.Flush;
    Round := Min(Round * 2, LargestRound);
    var Reader := Exchange(UploadPack, Body.ToBytes);
    // Sections until the pack
    while True do
    begin
      var Line: string;
      if not Reader.NextLine(Line) then
        raise EPit.Create('expected ''packfile''');
      case Line of
        'acknowledgments':
        begin
          var IsReady := False;
          var HasNew := False;
          while Reader.NextLine(Line) do
            if Line = 'ready' then
              IsReady := True
            else if Line.StartsWith('ACK ') then
            begin
              HasNew := True;
              Request.Negotiator.Acknowledge(TOid.Parse(Line.Substring(4, HexSize)));
            end;
          if IsReady then
            Continue;
          if HasNew then
            InVain := 0
          else
            Inc(InVain, Length(Fresh));
          Break;
        end;
        'shallow-info':
          while Reader.NextLine(Line) do
            if not ReadShallow(Line, Request) then
              raise EPit.CreateFmt('unexpected line in shallow-info: ''%s''', [Line]);
        'packfile': Exit(Reader.ReadSideBand(Options.ShowProgress));
      else
        // One that this version does not know
        while Reader.NextLine(Line) do
          Continue;
      end;
    end;
  end;
end;

function TRemote.FetchV0(var Request: TFetchRequest): TBytes;
begin
  var Features := '';
  var Wanted: TArray<string> := ['multi_ack_detailed', 'side-band-64k', 'thin-pack'];
  if not Options.ShowProgress then
    Wanted := Wanted + ['no-progress'];
  if Request.WantsTags then
    Wanted := Wanted + ['include-tag'];
  Wanted := Wanted + ['ofs-delta'];
  if Request.Since > 0 then
    Wanted := Wanted + ['deepen-since'];
  if Length(Request.ExcludedRefs) > 0 then
    Wanted := Wanted + ['deepen-not'];
  if Request.IsRelative then
    Wanted := Wanted + ['deepen-relative'];
  if Request.Filter <> '' then
    Wanted := Wanted + ['filter'];
  for var Name in Wanted do
    if HasCapability(Name) then
      Features := Features + ' ' + Name
    else if (Name = 'filter') or Name.StartsWith('deepen-') then
      raise EPit.CreateFmt('Server does not support %s', [Name]);
  if (Request.LimitsDepth or (Length(Request.Shallow) > 0)) and not HasCapability('shallow') then
    raise EPit.Create('Server does not support shallow clients');
  if HasCapability('object-format') then
    Features := Features + ' object-format=' + ObjectFormat;
  if HasCapability('agent') then
    Features := Features + ' agent=' + Agent;
  var Start := TPacketWriter.Create;
  for var Id in Request.Wants do
  begin
    Start.Line('want ' + Id.ToHex + Features);
    Features := '';
  end;
  AddDepth(Start, Request);
  Start.Flush;
  var IsDetailed := HasCapability('multi_ack_detailed');
  var Round := FirstRound;
  var InVain := 0;
  var IsReady := False;
  var IsFirst := True;
  var Reader: TPacketReader := nil;
  while True do
  begin
    var Body := TPacketWriter.Create;
    if IsFirst or IsStateless then
    begin
      Body.Raw(Start.ToBytes);
      if Request.Negotiator <> nil then
        for var Id in Request.Negotiator.Confirmed.ToArray do
          Body.Line('have ' + Id.ToHex);
    end;
    var Fresh: TArray<TOid> := [];
    if (Request.Negotiator <> nil) and not IsReady and
        ((Request.Negotiator.Confirmed.Count = 0) or (InVain < MaxInVain)) then
      // Without the detailed answers everything is said at once
      Fresh := Request.Negotiator.Next(IfThen(IsDetailed, Round, LargestRound));
    for var Id in Fresh do
      Body.Line('have ' + Id.ToHex);
    var IsLast := (Length(Fresh) = 0) or not IsDetailed;
    if IsLast then
      Body.Line('done')
    else
      Body.Flush;
    Round := Min(Round * 2, LargestRound);
    Reader := Exchange(UploadPack, Body.ToBytes);
    var Line: string;
    if Request.LimitsDepth and (IsFirst or IsStateless) then
      while Reader.NextLine(Line) do
        if not ReadShallow(Line, Request) then
          raise EPit.CreateFmt('expected shallow/unshallow, got ''%s''', [Line]);
    IsFirst := False;
    var HasNew := False;
    while True do
    begin
      if not Reader.NextLine(Line) or not (Line.StartsWith('ACK ') or (Line = 'NAK')) then
        raise EPit.CreateFmt('protocol error: expected ACK/NAK, got ''%s''', [Line]);
      if Line = 'NAK' then
        Break;
      var Id := TOid.Parse(Line.Substring(4, HexSize));
      var Word := Line.Substring(4 + HexSize).Trim;
      // The last one, before the pack
      if Word = '' then
        Break;
      if Word = 'ready' then
        IsReady := True
      else
        HasNew := True;
      Request.Negotiator.Acknowledge(Id);
    end;
    if IsLast then
      Break;
    if HasNew then
      InVain := 0
    else
      Inc(InVain, Length(Fresh));
  end;
  if HasCapability('side-band-64k') then
    Result := Reader.ReadSideBand(Options.ShowProgress)
  else
    Result := Reader.ReadRest;
end;

function TRemote.Fetch(var Request: TFetchRequest): TBytes;
begin
  if (Request.Filter <> '') and not SupportsFilter then
  begin
    Note('warning: filtering not recognized by server, ignoring');
    Request.Filter := '';
  end;
  if FVersion = 2 then
    Exit(FetchV2(Request));
  // The older protocol ends a connection after the pack
  if FHasFetched and not IsStateless then
  begin
    Close;
    FCapabilities := [];
    ReadAdvertisement(Open(UploadPack));
  end;
  FHasFetched := True;
  Result := FetchV0(Request);
end;

procedure TRemote.Push(var Request: TPushRequest);
begin
  var Body := TPacketWriter.Create;
  var Features := ' report-status';
  if HasCapability('side-band-64k') then
    Features := Features + ' side-band-64k';
  if Request.Quiet and HasCapability('quiet') then
    Features := Features + ' quiet';
  if Request.Atomic then
  begin
    if not HasCapability('atomic') then
      raise EPit.Create('the receiving end does not support --atomic push');
    Features := Features + ' atomic';
  end;
  if Length(Request.Options) > 0 then
  begin
    if not HasCapability('push-options') then
      raise EPit.Create('the receiving end does not support push options');
    Features := Features + ' push-options';
  end;
  if HasCapability('object-format') then
    Features := Features + ' object-format=' + ObjectFormat;
  if HasCapability('agent') then
    Features := Features + ' agent=' + Agent;
  for var Id in Request.Shallow do
    Body.Line('shallow ' + Id.ToHex);
  var NeedsPack := False;
  for var Item in Request.Updates do
  begin
    if Item.NewId.IsZero and not HasCapability('delete-refs') then
      raise EPit.Create('the receiving end does not support deleting refs');
    NeedsPack := NeedsPack or not Item.NewId.IsZero;
    var Text := Item.OldId.ToHex + ' ' + Item.NewId.ToHex + ' ' + Item.Name;
    if Features <> '' then
      Text := Text + #0 + Features;
    Body.Packet(BytesOf(Text));
    Features := '';
  end;
  Body.Flush;
  if Length(Request.Options) > 0 then
  begin
    for var Item in Request.Options do
      Body.Packet(BytesOf(Item));
    Body.Flush;
  end;
  if NeedsPack then
    Body.Raw(Request.Pack);
  var Reader := Exchange(ReceivePack, Body.ToBytes);
  if HasCapability('side-band-64k') then
    Reader := TPacketReader.CreateFromBytes(Reader.ReadSideBand);
  var Line: string;
  if not Reader.NextLine(Line) or not Line.StartsWith('unpack ') then
    raise EPit.Create('the remote end hung up unexpectedly');
  var Unpacked := Line.Substring(7);
  if Unpacked <> 'ok' then
    Note('error: remote unpack failed: ' + Unpacked);
  for var I := 0 to High(Request.Updates) do
    Request.Updates[I].Failure := 'remote failed to report status';
  while Reader.NextLine(Line) do
    for var I := 0 to High(Request.Updates) do
      if Line = 'ok ' + Request.Updates[I].Name then
        Request.Updates[I].Failure := ''
      else if Line.StartsWith('ng ' + Request.Updates[I].Name + ' ') then
        Request.Updates[I].Failure := Line.Substring(Length(Request.Updates[I].Name) + 4);
end;

{ HTTP }

type
  // Does not tell its size, so that it is sent in chunks
  TChunkedSource = class(TStream)
  private
    FInner: TBytesStream;
  protected
    function GetCanSeek: Boolean; override;
  public
    constructor Create(const Bytes: TBytes);
    function Read(var Buffer: TBytes; Offset, Count: Integer): Integer; overload; override;
    function Write(const Buffer: TBytes; Offset, Count: Integer): Integer; overload; override;
    function Seek(const Offset: Int64; Origin: TSeekOrigin): Int64; override;
  end;

  THttpRemote = class(TRemote)
  private
    FClient: THTTPClient;
    FConfig: TConfig;
    // Without the user, and after redirects
    FBase: string;
    FCredential: TCredential;
    FAuthorization: string;
    // Whether the credential comes from a helper or the user, who then learn whether it works
    FIsFilled: Boolean;
    FIsApproved: Boolean;
    FPostBuffer: Integer;
    // What the header `Git-Protocol` asks for
    FAskedVersion: Integer;
    // Whether `Authorization` of http.extraHeader may be sent
    FIsOriginal: Boolean;
    // Which setting turns off the verification of certificates; empty when they are verified
    FUnverifiedBy: string;
    procedure Configure;
    // Says once for each host that anyone could answer in its place
    procedure WarnUnverified;
    procedure UsePassword;
    function ReadNetrc: Boolean;
    function Send(
      const Method, Path, ContentType, Accept: string;
      const Body: TBytes;
      IsFirst: Boolean
    ): TStream;
    // Goes on at another place
    procedure Redirect(const Location, Path: string);
  protected
    function Open(const Service: string): TPacketReader; override;
    function Exchange(const Service: string; const Body: TBytes): TPacketReader; override;
    function IsStateless: Boolean; override;
  public
    constructor Create(const AUrl: string; const Config: TConfig; const AOptions: TRemoteOptions);
  end;

constructor TChunkedSource.Create(const Bytes: TBytes);
begin
  inherited Create;
  FInner := TBytesStream.Create(Bytes);
end;

function TChunkedSource.GetCanSeek: Boolean;
begin
  Result := False;
end;

function TChunkedSource.Read(var Buffer: TBytes; Offset, Count: Integer): Integer;
begin
  Result := FInner.Read(Buffer, Offset, Count);
end;

function TChunkedSource.Write(const Buffer: TBytes; Offset, Count: Integer): Integer;
begin
  raise EStreamError.Create('this stream can only be read');
end;

function TChunkedSource.Seek(const Offset: Int64; Origin: TSeekOrigin): Int64;
begin
  raise EStreamError.Create('this stream has no position');
end;

constructor THttpRemote.Create(
  const AUrl: string;
  const Config: TConfig;
  const AOptions: TRemoteOptions
);
begin
  inherited Create;
  Url := AUrl;
  Options := AOptions;
  FConfig := Config;
  FIsOriginal := True;
  SplitUser(AUrl, FBase);
  while FBase.EndsWith('/') do
    FBase := FBase.Substring(0, Length(FBase) - 1);
  FCredential := TCredential.Create(Config);
  FCredential.SetUrl(AUrl);
  if FCredential.Password <> '' then
    UsePassword;
  Configure;
end;

procedure THttpRemote.UsePassword;
begin
  FAuthorization := 'Basic ' +
      TNetEncoding.Base64.Encode(FCredential.User + ':' + FCredential.Password)
          .Replace(#13, '')
          .Replace(#10, '');
end;

// The files that curl reads too
function THttpRemote.ReadNetrc: Boolean;
begin
  Result := False;
  var Path := JoinPath(HomeDirectory, IfThen(IsWindows, '_netrc', '.netrc'));
  if not IsFile(Path) then
    Exit;
  var Host := FCredential.Host;
  if Host.Contains(':') and not Host.EndsWith(']') then
    Host := Host.Substring(0, Host.LastIndexOf(':'));
  var Words: TArray<string> := [];
  for var Word in ReadText(Path)
      .Replace(#13, ' ')
      .Replace(NewLine, ' ')
      .Replace(#9, ' ')
      .Split([' ']) do
    if Word <> '' then
      Words := Words + [Word];
  var IsHere := False;
  var Login := '';
  var Password := '';
  var I := 0;
  while I < Length(Words) do
  begin
    var Value := '';
    if I < High(Words) then
      Value := Words[I + 1];
    case Words[I] of
      'machine', 'default':
      begin
        // The first one that matches
        if IsHere and (Password <> '') then
          Break;
        IsHere := (Words[I] = 'default') or (Value.ToLower = Host.ToLower);
        Login := '';
        Password := '';
        if Words[I] = 'machine' then
          Inc(I);
      end;
      'login':
      begin
        if IsHere then
          Login := Value;
        Inc(I);
      end;
      'password':
      begin
        if IsHere then
          Password := Value;
        Inc(I);
      end;
    end;
    Inc(I);
  end;
  if not IsHere or (Password = '') or
      (FCredential.User <> '') and (FCredential.User <> Login) then
    Exit;
  FCredential.User := Login;
  FCredential.Password := Password;
  Result := True;
end;

// What the configuration says about the present URL
procedure THttpRemote.Configure;
const
  // The library limits bodies; packs are only limited by what fits into an array
  MaxBody = 2147483647;
  DefaultPostBuffer = 1048576;
  Second = 1000;
begin
  FClient := THTTPClient.Create;
  FClient.HandleRedirects := False;
  FClient.ResponseTimeout := 600 * Second;
  var Limits := FClient.Limits;
  Limits.MaxBodySize := MaxBody;
  FClient.Limits := Limits;
  FClient.UserAgent := EnvVar('GIT_HTTP_USER_AGENT');
  if FClient.UserAgent = '' then
    FClient.UserAgent := HttpValue(FConfig, FBase, 'useragent', 'git/2.0 (' + Agent + ')');
  FPostBuffer := DefaultPostBuffer;
  var Size := HttpValue(FConfig, FBase, 'postbuffer').ToLower;
  if Size <> '' then
  begin
    var Factor := 1;
    if Size.EndsWith('k') then
      Factor := 1024
    else if Size.EndsWith('m') then
      Factor := 1024 * 1024
    else if Size.EndsWith('g') then
      Factor := 1024 * 1024 * 1024;
    if Factor > 1 then
      Size := Size.Substring(0, Length(Size) - 1);
    var Value: Int64;
    if not Int64.TryParse(Size, Value) then
      raise EPit.CreateFmt(
        'bad numeric config value ''%s'' for ''http.postbuffer'': invalid unit',
        [Size]
      );
    FPostBuffer := Integer(Min(Value * Factor, Int64(MaxBody)));
  end;

  var Proxy := Options.Proxy;
  var Configured := HttpValues(FConfig, FBase, 'proxy');
  if (Proxy = '') and (Length(Configured) > 0) then
  begin
    Proxy := Configured[High(Configured)];
    // An empty one means none
    if Proxy = '' then
      FClient.ProxySettings := TProxySettings.None;
  end;
  if Proxy <> '' then
  begin
    if not Proxy.Contains('://') then
      Proxy := 'http://' + Proxy;
    // The hosts of NO_PROXY stay without
    var Settings := FClient.ProxySettings;
    Settings.HttpProxy := Proxy;
    Settings.HttpsProxy := Proxy;
    FClient.ProxySettings := Settings;
  end;

  if HttpValue(FConfig, FBase, 'pinnedpubkey') <> '' then
    raise EPit.Create('http.pinnedPubkey is not supported');
  var Tls := FClient.TlsOptions;
  FUnverifiedBy := '';
  if HasEnvVar('GIT_SSL_NO_VERIFY') then
    FUnverifiedBy := 'GIT_SSL_NO_VERIFY is set'
  else if not HttpBool(FConfig, FBase, 'sslverify', True) then
    FUnverifiedBy := 'http.sslVerify is false';
  Tls.DangerousAcceptAnyCertificate := FUnverifiedBy <> '';
  var Certificates := '';
  var Path := EnvVar('GIT_SSL_CAINFO');
  if Path = '' then
    Path := ExpandHome(HttpValue(FConfig, FBase, 'sslcainfo'));
  if Path <> '' then
  begin
    if not IsFile(Path) then
      raise EPit.CreateFmt(
        'unable to access ''%s/'': error setting certificate file: %s',
        [PublicUrl(Url), Path]
      );
    Certificates := ReadText(Path);
  end;
  Path := EnvVar('GIT_SSL_CAPATH');
  if Path = '' then
    Path := ExpandHome(HttpValue(FConfig, FBase, 'sslcapath'));
  if IsDirectory(Path) then
    for var Entry in TFileSystem.Host.ListDirectory(Path) do
      if IsFile(Path + '/' + Entry.Name) then
      begin
        var Text := ReadText(Path + '/' + Entry.Name);
        if Text.Contains('-----BEGIN CERTIFICATE-----') then
          Certificates := Certificates + NewLine + Text;
      end;
  if Certificates <> '' then
  begin
    Tls.Trust := TTlsTrust.Create;
    Tls.Trust.ReplaceWith(Certificates);
  end;
  Path := EnvVar('GIT_SSL_CERT');
  if Path = '' then
    Path := ExpandHome(HttpValue(FConfig, FBase, 'sslcert'));
  if Path <> '' then
  begin
    Tls.ClientCertificatePem := ReadText(Path);
    // The key can be in the same file
    Tls.ClientPrivateKeyPem := Tls.ClientCertificatePem;
    var Key := EnvVar('GIT_SSL_KEY');
    if Key = '' then
      Key := ExpandHome(HttpValue(FConfig, FBase, 'sslkey'));
    if Key <> '' then
      Tls.ClientPrivateKeyPem := ReadText(Key);
  end;
  // The oldest version to accept. The library has none below 1.2, which is safer than asked for
  case HttpValue(FConfig, FBase, 'sslversion').ToLower of
    '', 'default', 'tlsv1', 'tlsv1.0', 'tlsv1.1', 'tlsv1.2': ;
    'tlsv1.3': Tls.MinVersion := TTlsVersion.Tls13;
  else
    raise EPit.CreateFmt(
      'unsupported ssl version %s',
      [HttpValue(FConfig, FBase, 'sslversion')]
    );
  end;
  FClient.TlsOptions := Tls;

  // Lines of the form of Netscape: domain, subdomains, path, secure, expiry, name, value
  Path := ExpandHome(HttpValue(FConfig, FBase, 'cookiefile'));
  if IsFile(Path) then
    for var Line in ReadText(Path).Split([NewLine]) do
    begin
      var Text := Line.TrimRight([#13]);
      if Text.StartsWith('#HttpOnly_') then
        Text := Text.Substring(10);
      var Parts := Text.Split([#9]);
      if Text.StartsWith('#') or (Length(Parts) <> 7) then
        Continue;
      var Domain := Parts[0];
      if Domain.StartsWith('.') then
        Domain := Domain.Substring(1);
      var Cookie := Parts[5] + '=' + Parts[6] + '; Path=' + Parts[2];
      if Parts[1].ToUpper = 'TRUE' then
        Cookie := Cookie + '; Domain=' + Domain;
      if Parts[3].ToUpper = 'TRUE' then
        Cookie := Cookie + '; Secure';
      var Parsed: TCookie;
      if TCookie.TryParse(Cookie, Parsed) then
        FClient.CookieManager.SetCookies(
          IfThen(Parts[3].ToUpper = 'TRUE', 'https://', 'http://') + Domain + '/',
          [Parsed]
        );
    end;
end;

procedure THttpRemote.WarnUnverified;
begin
  var Target: TUrl;
  if (FUnverifiedBy = '') or not TUrl.TryParse(FBase, Target) or (Target.Scheme <> 'https') or
      TArray.Contains<string>(UnverifiedHosts, Target.Host) then
    Exit;
  UnverifiedHosts := UnverifiedHosts + [Target.Host];
  Note(
    Format(
      'warning: TLS certificate verification is disabled for %s (%s)',
      [Target.Host, FUnverifiedBy]
    )
  );
end;

function THttpRemote.IsStateless: Boolean;
begin
  Result := True;
end;

procedure THttpRemote.Redirect(const Location, Path: string);
begin
  var Target := TURI.Create(FBase + Path).Resolve(Location).ToString;
  if not Target.EndsWith(Path) then
    raise EPit.CreateFmt(
      'unable to update url base from redirection:'#10'  asked for: %s'#10'   redirect: %s',
      [FBase + Path, PublicUrl(Target)]
    );
  var Old: TUrl;
  var New: TUrl;
  TUrl.TryParse(FBase, Old);
  if not TUrl.TryParse(Target, New) or (New.Scheme <> 'http') and (New.Scheme <> 'https') then
    raise EPit.CreateFmt('unable to follow the redirection to ''%s''', [PublicUrl(Target)]);
  if (Old.Scheme = 'https') and (New.Scheme = 'http') then
    raise EPit.CreateFmt(
      'refusing the redirection from https to ''%s''',
      [PublicUrl(Target)]
    );
  var Rest: string;
  SplitUser(Target, Rest);
  FBase := Rest.Substring(0, Length(Rest) - Length(Path));
  if not Options.Quiet then
    Note('warning: redirecting to ' + FBase + '/');
  // A password is for one server only
  if Old.Origin <> New.Origin then
  begin
    FAuthorization := '';
    FIsFilled := False;
    FIsOriginal := False;
    FCredential := TCredential.Create(FConfig);
    FCredential.SetUrl(FBase);
  end;
  Configure;
end;

function THttpRemote.Send(
  const Method, Path, ContentType, Accept: string;
  const Body: TBytes;
  IsFirst: Boolean
): TStream;
const
  // Smaller requests are not worth the work
  CompressFrom = 1024;
  MaxRedirects = 20;
begin
  Result := nil;
  var Shown := PublicUrl(Url);
  if not Shown.EndsWith('/') then
    Shown := Shown + '/';
  var Data := Body;
  var IsCompressed := (Length(Body) > CompressFrom) and Path.EndsWith(UploadPack);
  if IsCompressed then
  begin
    var Target := TMemoryStream.Create;
    var Stream := TZCompressionStream.Create(TZCompressionLevel.zcDefault, Target, 31);
    Stream.WriteBuffer(Body, 0, Length(Body));
    Stream.Close;
    Data := Target.ToBytes;
  end;
  var HasAsked := False;
  var Redirects := 0;
  while True do
  begin
    var Headers := THttpHeaders.Create;
    Headers.Add('Accept', Accept);
    Headers.Add('Accept-Encoding', 'deflate, gzip');
    if ContentType <> '' then
      Headers.Add('Content-Type', ContentType);
    if IsCompressed then
      Headers.Add('Content-Encoding', 'gzip');
    if FAskedVersion > 0 then
      Headers.Add('Git-Protocol', 'version=' + FAskedVersion.ToString);
    var Extra: TArray<string> := [];
    // An empty one drops those before
    for var Item in HttpValues(FConfig, FBase, 'extraheader') do
      if Item = '' then
        Extra := []
      else
        Extra := Extra + [Item];
    var HasOwnAuthorization := False;
    for var Item in Extra do
    begin
      var Colon := Item.IndexOf(':');
      if Colon <= 0 then
        Continue;
      var Name := Item.Substring(0, Colon).Trim;
      var IsSecret := (Name.ToLower = 'authorization') or (Name.ToLower = 'cookie');
      if IsSecret and not FIsOriginal then
        Continue;
      HasOwnAuthorization := HasOwnAuthorization or (Name.ToLower = 'authorization');
      Headers.Add(Name, Item.Substring(Colon + 1).Trim);
    end;
    if (FAuthorization <> '') and not HasOwnAuthorization then
      Headers.Add('Authorization', FAuthorization);
    WarnUnverified;
    var Response: IHTTPResponse;
    try
      var Source: TStream := nil;
      if Method = 'POST' then
        if Length(Data) > FPostBuffer then
          Source := TChunkedSource.Create(Data)
        else
          Source := TBytesStream.Create(Data);
      Response := FClient.OpenStream(Method, FBase + Path, Source, Headers);
    except
      on E: Exception do
        raise EPit.CreateFmt('unable to access ''%s'': %s', [Shown, E.Message]);
    end;
    case Response.StatusCode of
      200:
      begin
        if FIsFilled and not FIsApproved then
        begin
          FIsApproved := True;
          FCredential.Approve;
        end;
        Result := Response.ContentStream;
        case Response.HeaderValue('Content-Encoding').ToLower of
          'gzip', 'x-gzip': Result := TZDecompressionStream.Create(Result, 31);
          'deflate': Result := TZDecompressionStream.Create(Result);
        end;
        Exit;
      end;
      301, 302, 303, 307, 308:
      begin
        var Follows := HttpValue(FConfig, FBase, 'followredirects', 'initial').ToLower;
        var Allowed := Follows = 'initial';
        if not Allowed and not ParseConfigBool(Follows, Allowed) then
          Allowed := True
        else if Follows = 'initial' then
          Allowed := IsFirst;
        Inc(Redirects);
        if not Allowed or (Redirects > MaxRedirects) then
          raise EPit.CreateFmt(
            'unable to access ''%s'': The requested URL returned error: %d',
            [Shown, Response.StatusCode]
          );
        var Location := Response.HeaderValue('Location');
        Response.ContentStream.Close;
        Redirect(Location, Path);
        Continue;
      end;
      401:
      begin
        FCredential.Challenges := [];
        for var Header in Response.Headers.Values('WWW-Authenticate') do
          FCredential.Challenges := FCredential.Challenges + [Header];
        Response.ContentStream.Close;
        if (FAuthorization <> '') or HasOwnAuthorization then
        begin
          if FIsFilled or (FAuthorization <> '') then
            FCredential.Reject;
          raise EPit.CreateFmt('Authentication failed for ''%s''', [Shown]);
        end;
        if not HasAsked and ReadNetrc then
        begin
          HasAsked := True;
          UsePassword;
          Continue;
        end;
        FCredential.Fill;
        FIsFilled := True;
        FIsApproved := False;
        UsePassword;
        Continue;
      end;
      404, 410: raise EPit.CreateFmt('repository ''%s'' not found', [Shown]);
    else
      if not IsFirst then
        Note(
          'error: RPC failed; HTTP ' + Response.StatusCode.ToString +
              ' The requested URL returned error: ' + Response.StatusCode.ToString
        );
      raise EPit.CreateFmt(
        'unable to access ''%s'': The requested URL returned error: %d',
        [Shown, Response.StatusCode]
      );
    end;
  end;
end;

function THttpRemote.Open(const Service: string): TPacketReader;
begin
  // Version 2 has no pushes
  FAskedVersion := FConfig.GetInt('protocol.version', 2);
  if (Service = ReceivePack) and (FAskedVersion = 2) then
    FAskedVersion := 0;
  var Reader := TPacketReader.Create(
    Send('GET', '/info/refs?service=' + Service, '', '*/*', [], True)
  );
  if not IsHex(Reader.Peek(4)) or (Reader.Peek(4).Length < 4) then
    raise EPit.CreateFmt(
      '%s/info/refs not valid: is this a git repository?',
      [PublicUrl(Url)]
    );
  // `# service=...` and a flush, which version 2 may leave out
  if Reader.Peek(14).Substring(4).StartsWith('# service=') then
  begin
    var Line: string;
    Reader.NextLine(Line);
    var Payload: TBytes;
    Reader.Next(Payload);
  end;
  Result := Reader;
end;

function THttpRemote.Exchange(const Service: string; const Body: TBytes): TPacketReader;
begin
  Result := TPacketReader.Create(
    Send(
      'POST',
      '/' + Service,
      'application/x-' + Service + '-request',
      'application/x-' + Service + '-result',
      Body,
      False
    )
  );
end;

{ Streams: ssh, the git daemon, and other programs }

type
  TStreamRemote = class(TRemote)
  private
    FChild: TChildProcess;
    FSource, FTarget: TStream;
    FWriter: ITask;
    // Whether the other side still waits for what is wanted
    FIsWaiting: Boolean;
  protected
    // Starts the service and sets the streams
    procedure Connect(const Service: string; Version: Integer); virtual; abstract;
    procedure Start(const Command: TCommand);
    function Open(const Service: string): TPacketReader; override;
    function Exchange(const Service: string; const Body: TBytes): TPacketReader; override;
  public
    Config: TConfig;
    destructor Destroy; override;
    procedure Close; override;
  end;

  TSshRemote = class(TStreamRemote)
  protected
    procedure Connect(const Service: string; Version: Integer); override;
  end;

  TDaemonRemote = class(TStreamRemote)
  protected
    procedure Connect(const Service: string; Version: Integer); override;
  end;

  // A directory of this computer that a program of the user serves
  TProgramRemote = class(TStreamRemote)
  public
    Path: string;
  protected
    procedure Connect(const Service: string; Version: Integer); override;
  end;

destructor TStreamRemote.Destroy;
begin
  Close;
  inherited Destroy;
end;

procedure TStreamRemote.Start(const Command: TCommand);
begin
  // Our own output comes first
  FlushOutput;
  FChild := Command.Stdin(TStdio.Pipe).Stdout(TStdio.Pipe).Stderr(TStdio.Inherit).Spawn;
  FSource := FChild.Stdout;
  FTarget := FChild.Stdin;
end;

function TStreamRemote.Open(const Service: string): TPacketReader;
begin
  var Version := Config.GetInt('protocol.version', 2);
  // Version 2 has no pushes
  if (Service = ReceivePack) and (Version = 2) then
    Version := 0;
  Connect(Service, Version);
  FReader := TPacketReader.Create(FSource);
  if FReader.Peek(4).Length < 4 then
  begin
    Close;
    raise EPit.Create(Unreadable);
  end;
  FIsWaiting := True;
  Result := FReader;
end;

function TStreamRemote.Exchange(const Service: string; const Body: TBytes): TPacketReader;
begin
  // While this side writes, the other one may already answer: both go on at the same time, or
  // full pipes would stop them forever
  if FWriter <> nil then
    FWriter.Wait;
  FIsWaiting := FVersion = 2;
  var Target := FTarget;
  FWriter := TTask.Future(
    procedure
    begin
      try
        Target.WriteBuffer(Body, 0, Length(Body));
      except
        // The other side has ended. What it said before tells why
        on EInOutError do
          Exit;
      end;
    end
  );
  Result := FReader;
end;

procedure TStreamRemote.Close;
begin
  if FTarget = nil then
    Exit;
  var Target := FTarget;
  FTarget := nil;
  try
    if FWriter <> nil then
      FWriter.Wait;
    // Nothing is wanted
    if FIsWaiting and (FVersion < 2) then
      Target.WriteBuffer(BytesOf(FlushPacket), 0, 4);
    Target.Close;
  except
    on EInOutError do
      FIsWaiting := False;
  end;
  // After an error it may still be writing, which would never end while nobody reads
  if FSource <> nil then
    FSource.Close;
  if FChild <> nil then
    FChild.Wait;
  FChild := nil;
  FSource := nil;
  inherited Close;
end;

procedure CheckArgument(const What, Text: string);
begin
  // It would be an option for ssh, or for the program on the other side
  if Text.StartsWith('-') then
    raise EPit.CreateFmt('strange %s ''%s'' blocked', [What, Text]);
end;

procedure TSshRemote.Connect(const Service: string; Version: Integer);
begin
  var Location := LocationOf(Url);
  CheckArgument('hostname', Location.Host);
  CheckArgument('port', Location.Port);
  CheckArgument('pathname', Location.Path);
  var Line := EnvVar('GIT_SSH_COMMAND');
  if Line = '' then
    Line := Config.Get('core.sshcommand');
  var Program_ := 'ssh';
  if Line <> '' then
  begin
    var Words := SplitCommandLine(Line);
    if Length(Words) > 0 then
      Program_ := Words[0];
  end
  else if EnvVar('GIT_SSH') <> '' then
    Program_ := EnvVar('GIT_SSH');
  var Make: TFunc<TArray<string>, TCommand> :=
      function(Args: TArray<string>): TCommand
      begin
        if Line <> '' then
          Exit(ShellCommand(Line, Args));
        Result := TCommand.Create(Program_).Args(Args);
      end;

  var Variant := EnvVar('GIT_SSH_VARIANT');
  if Variant = '' then
    Variant := Config.Get('ssh.variant', 'auto');
  Variant := Variant.ToLower;
  if Variant = 'auto' then
  begin
    var Name := NameOf(SlashPath(Program_)).ToLower;
    if Name.EndsWith('.exe') then
      Name := Name.Substring(0, Length(Name) - 4);
    case Name of
      'ssh', 'plink', 'tortoiseplink': Variant := Name;
    else
      // Only OpenSSH knows -G
      var Probe: TArray<string> := ['-G', Location.Host];
      Variant := 'simple';
      try
        if Make(Probe)
            .Stdin(TStdio.Null)
            .Stdout(TStdio.Null)
            .Stderr(TStdio.Null)
            .Status
            .Success then
          Variant := 'ssh';
      except
        on E: EInOutError do
          raise EPit.CreateFmt('cannot run %s: %s', [Program_, E.Message]);
      end;
    end;
  end;
  var Args: TArray<string> := [];
  var SendsVersion := False;
  case Variant of
    'simple':
    begin
      if Location.Port <> '' then
        raise EPit.Create('ssh variant ''simple'' does not support setting port');
      if Options.AddressFamily <> '' then
        raise EPit.CreateFmt(
          'ssh variant ''simple'' does not support %s',
          [Options.AddressFamily]
        );
    end;
    'plink', 'putty', 'tortoiseplink':
    begin
      if Variant = 'tortoiseplink' then
        Args := ['-batch'];
      if Options.AddressFamily <> '' then
        Args := Args + [Options.AddressFamily];
      if Location.Port <> '' then
        Args := Args + ['-P', Location.Port];
    end;
  else
    if Version > 0 then
    begin
      Args := ['-o', 'SendEnv=GIT_PROTOCOL'];
      SendsVersion := True;
    end;
    if Options.AddressFamily <> '' then
      Args := Args + [Options.AddressFamily];
    if Location.Port <> '' then
      Args := Args + ['-p', Location.Port];
  end;
  var Remote := Service;
  if Options.Program_ <> '' then
    Remote := Options.Program_;
  var Command := Make(Args + [Location.Host, Remote + ' ' + QuoteForShell(Location.Path)]);
  Command.EnvRemove('GIT_PROTOCOL');
  if SendsVersion then
    Command.Env('GIT_PROTOCOL', 'version=' + Version.ToString);
  try
    Start(Command);
  except
    on E: EInOutError do
      raise EPit.CreateFmt('cannot run %s: %s'#10'fatal: unable to fork', [Program_, E.Message]);
  end;
end;

procedure TDaemonRemote.Connect(const Service: string; Version: Integer);
const
  DefaultPort = 9418;
  Timeout = 60000;
begin
  var Location := LocationOf(Url);
  CheckArgument('hostname', Location.Host);
  CheckArgument('port', Location.Port);
  if Location.Path.Contains(NewLine) then
    raise EPit.Create('newline is forbidden in git:// hosts and repo paths');
  if Config.Get('core.gitproxy') <> '' then
    raise EPit.Create('core.gitProxy is not supported');
  var Port := DefaultPort;
  var Host := Location.Host;
  if Host.Contains(':') then
    Host := '[' + Host + ']';
  if Location.Port <> '' then
  begin
    if not TryStrToInt(Location.Port, Port) or (Port < 1) or (Port > 65535) then
      raise EPit.CreateFmt('unable to look up %s (port %s)', [Location.Host, Location.Port]);
    Host := Host + ':' + Location.Port;
  end;
  var Client: TTcpClient := nil;
  try
    Client := TTcpClient.Connect(Location.Host, Word(Port), Timeout);
  except
    on E: EInOutError do
      raise EPit.CreateFmt('unable to connect to %s:'#10'%s'#10, [Location.Host, E.Message]);
  end;
  FSource := Client;
  FTarget := Client;
  var Text := Service + ' ' + Location.Path + #0'host=' + Host + #0;
  if Version > 0 then
    Text := Text + #0'version=' + Version.ToString + #0;
  var Request := TPacketWriter.Create(Client);
  Request.Packet(BytesOf(Text));
  Request.Send;
end;

const
  // What is about the repository here is not for the one there
  LocalVariables: array[0..8] of string = (
    'GIT_DIR',
    'GIT_WORK_TREE',
    'GIT_INDEX_FILE',
    'GIT_OBJECT_DIRECTORY',
    'GIT_ALTERNATE_OBJECT_DIRECTORIES',
    'GIT_COMMON_DIR',
    'GIT_CONFIG_PARAMETERS',
    'GIT_CONFIG_COUNT',
    'GIT_PREFIX'
  );

procedure TProgramRemote.Connect(const Service: string; Version: Integer);
begin
  var Command := ShellCommand(Options.Program_ + ' ' + QuoteForShell(Path), []);
  for var Name in LocalVariables do
    Command.EnvRemove(Name);
  Command.EnvRemove('GIT_PROTOCOL');
  if Version > 0 then
    Command.Env('GIT_PROTOCOL', 'version=' + Version.ToString);
  Start(Command);
end;

{ A directory, without another program }

type
  TLocalRemote = class(TRemote)
  private
    FRepo: TRepo;
    FReceiver: TReceivePack;
    FSender: TUploadPack;
  protected
    function Open(const Service: string): TPacketReader; override;
    function Exchange(const Service: string; const Body: TBytes): TPacketReader; override;
    function IsStateless: Boolean; override;
  end;

function TLocalRemote.Open(const Service: string): TPacketReader;
begin
  var Target := TPacketWriter.Create;
  if Service = ReceivePack then
  begin
    FReceiver := TReceivePack.Create(FRepo);
    FReceiver.AdvertiseRefs(Target);
  end
  else
  begin
    FSender := TUploadPack.Create(FRepo);
    FSender.AdvertiseCapabilities(Target);
  end;
  Result := TPacketReader.CreateFromBytes(Target.ToBytes);
end;

function TLocalRemote.IsStateless: Boolean;
begin
  Result := True;
end;

function TLocalRemote.Exchange(const Service: string; const Body: TBytes): TPacketReader;
begin
  var Source := TPacketReader.CreateFromBytes(Body);
  var Target := TPacketWriter.Create;
  if Service = ReceivePack then
    FReceiver.Serve(Source, Target)
  else
    FSender.ServeCommand(Source, Target);
  Result := TPacketReader.CreateFromBytes(Target.ToBytes);
end;

{ A bundle }

type
  TBundleRemote = class(TRemote)
  private
    FBundle: TBundle;
  protected
    function Open(const Service: string): TPacketReader; override;
    function Exchange(const Service: string; const Body: TBytes): TPacketReader; override;
  public
    function ListRefs(
      ForPush: Boolean;
      const Prefixes: TArray<string>
    ): TArray<TRemoteRef>; override;
    function Fetch(var Request: TFetchRequest): TBytes; override;
  end;

function TBundleRemote.Open(const Service: string): TPacketReader;
begin
  raise EPit.CreateError('failed to push some refs to ''' + PublicUrl(Url) + '''');
end;

function TBundleRemote.Exchange(const Service: string; const Body: TBytes): TPacketReader;
begin
  Result := Open(Service);
end;

function TBundleRemote.ListRefs(
  ForPush: Boolean;
  const Prefixes: TArray<string>
): TArray<TRemoteRef>;
begin
  if ForPush then
    Open('');
  Result := [];
  // git has the last one first
  for var I := High(FBundle.Refs) downto 0 do
  begin
    var Item := Default(TRemoteRef);
    Item.Name := FBundle.Refs[I].Name;
    Item.Id := FBundle.Refs[I].Id;
    Result := Result + [Item];
  end;
end;

function TBundleRemote.Fetch(var Request: TFetchRequest): TBytes;
begin
  if Length(FBundle.Prerequisites) > 0 then
  begin
    var Missing := FBundle.Missing(Repo);
    if Length(Missing) > 0 then
    begin
      FBundle.TellMissing(Missing);
      raise EPit.Create('remote transport reported error');
    end;
  end;
  Result := FBundle.Pack;
end;

// protocol.allow and GIT_ALLOW_PROTOCOL
procedure CheckAllowed(const Config: TConfig; const Name: string);
begin
  if HasEnvVar('GIT_ALLOW_PROTOCOL') then
  begin
    if not TArray.Contains<string>(EnvVar('GIT_ALLOW_PROTOCOL').Split([':']), Name) then
      raise EPit.CreateFmt('transport ''%s'' not allowed', [Name]);
    Exit;
  end;
  var Setting := Config.Get('protocol.' + Name + '.allow', Config.Get('protocol.allow'));
  if Setting = '' then
    Setting := IfThen(Name = 'file', 'user', 'always');
  case Setting.ToLower of
    'always': ;
    'user':
      if EnvVar('GIT_PROTOCOL_FROM_USER') = '0' then
        raise EPit.CreateFmt('transport ''%s'' not allowed', [Name]);
    'never': raise EPit.CreateFmt('transport ''%s'' not allowed', [Name]);
  else
    raise EPit.CreateFmt('unknown value for config ''protocol.allow'': %s', [Setting]);
  end;
end;

function OpenRemote(
  const Url, Directory: string;
  const Config: TConfig;
  const Options: TRemoteOptions
): TRemote;
begin
  var Location := LocationOf(Url);
  case Location.Kind of
    TTransportKind.Http:
    begin
      CheckAllowed(Config, Url.Substring(0, Url.IndexOf('://')).ToLower);
      Exit(THttpRemote.Create(Url, Config, Options));
    end;
    TTransportKind.Ssh, TTransportKind.GitDaemon:
    begin
      var Stream: TStreamRemote := nil;
      if Location.Kind = TTransportKind.Ssh then
      begin
        CheckAllowed(Config, 'ssh');
        Stream := TSshRemote.Create;
      end
      else
      begin
        CheckAllowed(Config, 'git');
        Stream := TDaemonRemote.Create;
      end;
      Stream.Config := Config;
      Stream.Url := Url;
      Stream.Options := Options;
      Exit(Stream);
    end;
    TTransportKind.Unsupported:
      raise EPit.CreateFmt(
        'Unable to find remote helper for ''%s''',
        [Url.Substring(0, Url.IndexOf('://'))]
      );
  end;
  CheckAllowed(Config, 'file');
  var Path := JoinPath(Directory, Location.Path);
  if TBundle.IsBundle(Path) then
  begin
    var Bundle := TBundleRemote.Create;
    Bundle.Url := Url;
    Bundle.Options := Options;
    Bundle.FBundle := TBundle.Create(ReadFile(Path), Location.Path);
    Exit(Bundle);
  end;
  var Repo: TRepo := nil;
  try
    // The variables of this process speak of the repository here
    HideRepoVariables(True);
    try
      Repo := OpenServed(Path, False);
      // Found now, while they are hidden
      for var Store in Repo.Objects.Alternates do
        Store.Reload;
    finally
      HideRepoVariables(False);
    end;
  except
    on E: EPit do
    begin
      if E.Message.EndsWith('does not appear to be a git repository') then
        raise EPit.CreateFmt(
          '''%s'' does not appear to be a git repository'#10'fatal: %s',
          [Location.Path, Unreadable]
        );
      if E.Message.StartsWith('detected dubious ownership') then
        raise EPit.CreateFmt('%s'#10'fatal: %s', [E.Message, Unreadable]);
      raise;
    end;
  end;
  if Options.Program_ <> '' then
  begin
    var Other := TProgramRemote.Create;
    Other.Config := Config;
    Other.Url := Url;
    Other.Options := Options;
    Other.Path := Path;
    Exit(Other);
  end;
  var Local := TLocalRemote.Create;
  Local.Url := Url;
  Local.Options := Options;
  Local.FRepo := Repo;
  Result := Local;
end;

function RequestArchive(
  const Url, Directory: string;
  const Config: TConfig;
  const Options: TRemoteOptions;
  const Arguments: TArray<string>
): TBytes;
begin
  var Remote := OpenRemote(Url, Directory, Config, Options);
  if not (Remote is TStreamRemote) then
    raise EPit.Create('operation not supported by protocol');
  var Stream := Remote as TStreamRemote;
  Stream.Connect('git-upload-archive', 0);
  try
    Stream.FReader := TPacketReader.Create(Stream.FSource);
    var Request := TPacketWriter.Create;
    for var Item in Arguments do
      Request.Line('argument ' + Item);
    Request.Flush;
    Stream.Exchange('git-upload-archive', Request.ToBytes);
    var Line: string;
    if not Stream.FReader.NextLine(Line) then
      raise EPit.Create('git archive: expected ACK/NAK, got a flush packet');
    if Line.StartsWith('NACK ') then
      raise EPit.CreateFmt('git archive: NACK %s', [Line.Substring(5)]);
    if Line.StartsWith('ERR ') then
      raise EPit.CreateFmt('remote error: %s', [Line.Substring(4)]);
    if Line <> 'ACK' then
      raise EPit.Create('git archive: protocol error');
    if Stream.FReader.NextLine(Line) then
      raise EPit.Create('git archive: expected a flush');
    Result := Stream.FReader.ReadSideBand;
  finally
    Stream.FIsWaiting := False;
    Stream.Close;
  end;
end;

end.
