unit Pit.Server;

// A smart HTTP server for the tests, only on the loopback interface: git http-backend, run as a
// CGI program by THttpServer.

interface

uses
  Puy.Net.HttpServer,
  Puy.Tasks,
  System.SysUtils;

type
  TGitServer = class(TRefObject)
  private
    FRoot: string;
    FServer: THttpServer;
    FRunning: ITask;
    FIsTls: Boolean;
    function Handle(const Request: THttpServerRequest): THttpServerResponse;
  public
    // `user:password` that requests have to give, or empty
    Password: string;
    // Paths that start with it are at another server
    RedirectFrom, RedirectTo: string;
    // `Authorization` of each request, and other headers that a test looks at
    Authorizations: TArray<string>;
    Extras: TArray<string>;
    // Answer as a server that only knows the older protocol
    OnlyVersion0: Boolean;
    // The requests as `METHOD /path?query`
    Requests: TArray<string>;
    // Serves the repositories in the directory
    constructor Create(const Root: string; IsTls: Boolean = False);
    procedure Stop;
    // `http://127.0.0.1:PORT`, or `https://` with a certificate that nobody trusts
    function Url: string;
  end;

implementation

uses
  Puy.Net.Sockets,
  Puy.Net.Tls,
  Puy.Process,
  System.NetEncoding,
  System.StrUtils;

const
  // Made for these tests only, and signed by itself
  Certificate = '-----BEGIN CERTIFICATE-----'#10 +
      'MIIBizCCATGgAwIBAgIUax3oHUqcg+ekY0F7ucifr4ZnFMgwCgYIKoZIzj0EAwIw'#10 +
      'EzERMA8GA1UEAwwIcGl0IHRlc3QwIBcNMjYxMjI5MTYxNTA1WhgPMjEyNjEyMDUx'#10 +
      'NjE1MDVaMBMxETAPBgNVBAMMCHBpdCB0ZXN0MFkwEwYHKoZIzj0CAQYIKoZIzj0D'#10 +
      'AQcDQgAEYR38VcDqqYpLAw8czFskSHEKg12BOg1bLYZ43hEJ6kLLOKdAcnyAcX72'#10 +
      'rLLjSx/BTJ1gocN1zahv2kOrrRgDSKNhMF8wHQYDVR0OBBYEFFd3LelPe1PdsXeF'#10 +
      'qtyu4L+7RO22MB8GA1UdIwQYMBaAFFd3LelPe1PdsXeFqtyu4L+7RO22MA8GA1Ud'#10 +
      'EQQIMAaHBH8AAAEwDAYDVR0TAQH/BAIwADAKBggqhkjOPQQDAgNIADBFAiEAtBuR'#10 +
      'gC0EBFrwGGsmqB5C5m0amSwPTA5ImdX2kU2L5EQCIDjKbB5fS/D6n42A4QC93Pc+'#10 +
      'AfP675kEWKRRgoo/AXCz'#10 +
      '-----END CERTIFICATE-----'#10;
  PrivateKey = '-----BEGIN PRIVATE KEY-----'#10 +
      'MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgtwnDruAitzeefOca'#10 +
      'wjeoCHN8tznyme6/Dznwnh48o4uhRANCAARhHfxVwOqpiksDDxzMWyRIcQqDXYE6'#10 +
      'DVsthnjeEQnqQss4p0ByfIBxfvassuNLH8FMnWChw3XNqG/aQ6utGANI'#10 +
      '-----END PRIVATE KEY-----'#10;

constructor TGitServer.Create(const Root: string; IsTls: Boolean);
begin
  inherited Create;
  FRoot := Root;
  FServer := THttpServer.Create(Handle);
  FIsTls := IsTls;
  var Address := TIPEndPoint.Create(TIPAddress.Loopback, 0);
  if IsTls then
  begin
    var Tls := Default(TTlsServerOptions);
    Tls.CertificatePem := Certificate;
    Tls.PrivateKeyPem := PrivateKey;
    FServer.ListenTls(Address, Tls);
  end
  else
    FServer.Listen(Address);
  var Server := FServer;
  FRunning := TTask.Future(
    procedure
    begin
      Server.Run;
    end
  );
end;

procedure TGitServer.Stop;
begin
  FServer.Shutdown;
  FRunning.Wait;
end;

function TGitServer.Url: string;
begin
  Result := IfThen(FIsTls, 'https://', 'http://') + FServer.LocalEndPoints[0].ToString;
end;

function TGitServer.Handle(const Request: THttpServerRequest): THttpServerResponse;
begin
  Requests := Requests + [Request.Method + ' ' + Request.Target];
  Authorizations := Authorizations + [Request.Headers.Value('Authorization')];
  Extras := Extras +
      [
        Request.Headers.Value('X-Extra') + '|' + Request.Headers.Value('Content-Encoding') + '|' +
            Request.Headers.Value('Transfer-Encoding')
      ];
  if (RedirectFrom <> '') and Request.Target.StartsWith(RedirectFrom) then
    Exit(
      THttpServerResponse.Text('elsewhere', 302).WithHeader(
        'Location',
        RedirectTo + Request.Target.Substring(Length(RedirectFrom))
      )
    );
  if Password <> '' then
    if Request.Headers.Value('Authorization') <>
        'Basic ' + TNetEncoding.Base64.Encode(Password) then
      Exit(
        THttpServerResponse.Text('who are you?', 401).WithHeader(
          'WWW-Authenticate',
          'Basic realm="test"'
        )
      );
  var Command := TCommand.Create('git').Args(['http-backend']);
  Command.Env('GIT_PROJECT_ROOT', FRoot);
  Command.Env('GIT_HTTP_EXPORT_ALL', '1');
  Command.Env('GIT_CONFIG_NOSYSTEM', '1');
  Command.Env('GIT_CONFIG_GLOBAL', '/dev/null');
  Command.Env('PATH_INFO', Request.Path);
  Command.Env('QUERY_STRING', Request.Query);
  Command.Env('REQUEST_METHOD', Request.Method);
  Command.Env('CONTENT_TYPE', Request.Headers.Value('Content-Type'));
  // A user is what allows a push
  Command.Env('REMOTE_USER', 'tester');
  Command.Env('REMOTE_ADDR', '127.0.0.1');
  Command.Env('HTTP_CONTENT_ENCODING', Request.Headers.Value('Content-Encoding'));
  if not OnlyVersion0 and (Request.Headers.Value('Git-Protocol') <> '') then
    Command.Env('GIT_PROTOCOL', Request.Headers.Value('Git-Protocol'));
  var Output := Command.Input(Request.ContentAsBytes).Output(False).Stdout;

  // The headers of the program end with an empty line
  var Split := 0;
  while (Split + 3 < Length(Output)) and
      not ((Output[Split] = 13) and (Output[Split + 1] = 10) and
      (Output[Split + 2] = 13) and (Output[Split + 3] = 10)) do
    Inc(Split);
  var Status := 200;
  var ContentType := 'application/octet-stream';
  for var Line in TEncoding.UTF8.GetString(Copy(Output, 0, Split)).Split([#13#10]) do
    if Line.StartsWith('Status: ') then
      Status := StrToInt(Line.Substring(8, 3))
    else if Line.StartsWith('Content-Type: ') then
      ContentType := Line.Substring(14);
  Result := THttpServerResponse.Bytes(Copy(Output, Split + 4, Length(Output)), ContentType, Status);
end;

end.
