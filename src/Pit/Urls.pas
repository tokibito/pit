unit Pit.Urls;

// URLs of repositories (git-clone, "GIT URLS"), and the configuration that applies to some of them
// only: `url.X.insteadOf`, `http.X.*` and `credential.X.*`.

interface

uses
  Pit.Base,
  Pit.Config;

type
  // Not of the short form `host:path`
  TUrl = record
    // In lowercase; empty for a pattern without one
    Scheme: string;
    // Decoded
    User, Password: string;
    HasUser, HasPassword: Boolean;
    // With the port when it is not the usual one
    Host: string;
    // Without the `/` before it, as it was written
    Path: string;
    class function TryParse(const Text: string; out Url: TUrl): Boolean; static;
    // `scheme://host`, which says where a password may go
    function Origin: string;
  end;

  TTransportKind = (Http, Ssh, GitDaemon, Local, Unsupported);

  // Where a URL leads to
  TLocation = record
    Kind: TTransportKind;
    // `user@host` or `host`
    Host: string;
    Port: string;
    Path: string;
  end;

function LocationOf(const Url: string): TLocation;
// Whether an argument is a URL or `host:path`, and not a path
function LooksLikeUrl(const Text: string): Boolean;

// The URL without the user and the password, or without the password only
function PublicUrl(const Url: string): string;
function WithoutPassword(const Url: string): string;
// Takes `user:password@` out of a URL. Both are still encoded.
function SplitUser(const Url: string; out Rest: string): string;

// Applies `url.<base>.insteadOf`, and `pushInsteadOf` for a push
function RewriteUrl(const Config: TConfig; const Url: string; ForPush: Boolean): string;

// Whether the setting `Section.Pattern.name` is for the URL. Weight orders the matches of http.
function MatchesUrl(const Pattern, Url: string; out Weight: Int64): Boolean;
// All values of http.name or http.<url>.name, those of the best match at the end
function HttpValues(const Config: TConfig; const Url, Name: string): TArray<string>;
function HttpValue(
  const Config: TConfig;
  const Url, Name: string;
  const DefaultValue: string = ''
): string;
function HttpBool(
  const Config: TConfig;
  const Url, Name: string;
  DefaultValue: Boolean
): Boolean;

// `%xx` for all but letters, digits, `-._~` and the characters in Kept
function PercentEncode(
  const Text: string;
  const Kept: string = '';
  Capitals: Boolean = False
): string;
function PercentDecode(const Text: string): string;

implementation

uses
  Pit.Oid,
  Pit.Platform,
  System.SysUtils;

function PercentEncode(const Text, Kept: string; Capitals: Boolean): string;
begin
  Result := '';
  for var B in BytesOf(Text) do
  begin
    var C := Chr(B);
    if CharInSet(C, ['A'..'Z', 'a'..'z', '0'..'9', '-', '.', '_', '~']) or
        (B < 128) and Kept.Contains(C.ToString) then
      Result := Result + C
    else if Capitals then
      Result := Result + '%' + IntToHex(Integer(B), 2)
    else
      Result := Result + '%' + LowerCase(IntToHex(Integer(B), 2));
  end;
end;

function PercentDecode(const Text: string): string;
begin
  if not Text.Contains('%') then
    Exit(Text);
  var Source := BytesOf(Text);
  var Target := TByteBuilder.Create;
  var I := 0;
  while I < Length(Source) do
  begin
    if (Source[I] = Ord('%')) and (I + 2 < Length(Source)) and
        (HexDigit(Chr(Source[I + 1])) >= 0) and
        (HexDigit(Chr(Source[I + 2])) >= 0) then
    begin
      Target.AddByte(HexDigit(Chr(Source[I + 1])) * 16 + HexDigit(Chr(Source[I + 2])));
      Inc(I, 3);
      Continue;
    end;
    Target.AddByte(Source[I]);
    Inc(I);
  end;
  Result := TextOf(Target.ToBytes);
end;

{ TUrl }

class function TUrl.TryParse(const Text: string; out Url: TUrl): Boolean;
begin
  Url := Default(TUrl);
  var At := Text.IndexOf('://');
  if At <= 0 then
    Exit(False);
  Url.Scheme := Text.Substring(0, At).ToLower;
  var Rest: string;
  var User := SplitUser(Text, Rest);
  if User <> '' then
  begin
    Url.HasUser := True;
    var Colon := User.IndexOf(':');
    if Colon >= 0 then
    begin
      Url.HasPassword := True;
      Url.Password := PercentDecode(User.Substring(Colon + 1));
      User := User.Substring(0, Colon);
    end;
    Url.User := PercentDecode(User);
  end;
  Rest := Rest.Substring(At + 3);
  var Slash := Rest.IndexOf('/');
  if Slash < 0 then
    Slash := Length(Rest);
  Url.Host := Rest.Substring(0, Slash).ToLower;
  Url.Path := Rest.Substring(Slash + 1);
  if (Url.Scheme = 'https') and Url.Host.EndsWith(':443') or
      (Url.Scheme = 'http') and Url.Host.EndsWith(':80') then
    Url.Host := Url.Host.Substring(0, Url.Host.LastIndexOf(':'));
  Result := True;
end;

function TUrl.Origin: string;
begin
  Result := Scheme + '://' + Host;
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

function WithoutPassword(const Url: string): string;
begin
  var Rest: string;
  var User := SplitUser(Url, Rest);
  var Colon := User.IndexOf(':');
  if Colon < 0 then
    Exit(Url);
  var Start := Url.IndexOf('://') + 3;
  Result := Url.Substring(0, Start) + User.Substring(0, Colon) + '@' + Rest.Substring(Start);
end;

function LooksLikeUrl(const Text: string): Boolean;
begin
  if Text.Contains('://') then
    Exit(True);
  // `C:/x` is a path on Windows, but `h:C:/x` is one on the host `h`
  if IsRooted(Text) and (Text.LastIndexOf(':') <= 1) then
    Exit(False);
  var Colon := Text.IndexOf(':');
  var Slash := Text.IndexOf('/');
  Result := (Colon > 0) and ((Slash < 0) or (Colon < Slash));
end;

// Splits `host:22`; a name with more colons is an address
procedure SplitColon(const Text: string; out Host, Port: string);
begin
  Host := Text;
  Port := '';
  var Colon := Text.IndexOf(':');
  if (Colon < 0) or (Colon <> Text.LastIndexOf(':')) then
    Exit;
  Host := Text.Substring(0, Colon);
  Port := Text.Substring(Colon + 1);
end;

// The parts of `host:22`, `user@[::1]:22` or `[user@host:22]`
procedure SplitPort(const Text: string; out Host, Port: string);
begin
  var User := '';
  var Rest := Text;
  if not Text.StartsWith('[') and Text.Contains('@') then
  begin
    User := Text.Substring(0, Text.LastIndexOf('@') + 1);
    Rest := Text.Substring(Length(User));
  end;
  var Close := Rest.IndexOf(']');
  if Rest.StartsWith('[') and (Close > 0) then
  begin
    var Tail := Rest.Substring(Close + 1);
    SplitColon(Rest.Substring(1, Close - 1), Host, Port);
    if Tail.StartsWith(':') then
      Port := Tail.Substring(1);
  end
  else
    SplitColon(Rest, Host, Port);
  Host := User + Host;
end;

function LocationOf(const Url: string): TLocation;
begin
  Result := Default(TLocation);
  Result.Kind := TTransportKind.Local;
  Result.Path := Url;
  if not LooksLikeUrl(Url) then
    Exit;
  var At := Url.IndexOf('://');
  if At < 0 then
  begin
    // host:path, user@host:path, [host:port]:path
    Result.Kind := TTransportKind.Ssh;
    var Start := 0;
    var Open := Url.IndexOf('[');
    if (Open = 0) or (Open > 0) and (Url.Substring(Open - 1, 1) = '@') then
      Start := Url.IndexOf(']', Open);
    if Start < 0 then
      Start := 0;
    var Colon := Url.IndexOf(':', Start);
    if Colon < 0 then
      raise EPit.Create('no path specified; see ''git help pull'' for valid url syntax');
    SplitPort(Url.Substring(0, Colon), Result.Host, Result.Port);
    Result.Path := Url.Substring(Colon + 1);
    Exit;
  end;
  var Rest := Url.Substring(At + 3);
  case Url.Substring(0, At).ToLower of
    'http', 'https':
    begin
      Result.Kind := TTransportKind.Http;
      Exit;
    end;
    'file':
    begin
      // file:///C:/x
      if IsWindows and Rest.StartsWith('/') and not Rest.StartsWith('//') and
          IsRooted(Rest.Substring(1)) then
        Rest := Rest.Substring(1);
      Result.Path := PercentDecode(Rest);
      Exit;
    end;
    'ssh', 'git+ssh', 'ssh+git': Result.Kind := TTransportKind.Ssh;
    'git': Result.Kind := TTransportKind.GitDaemon;
  else
    Result.Kind := TTransportKind.Unsupported;
    Exit;
  end;
  var Slash := Rest.IndexOf('/');
  if Slash < 0 then
    raise EPit.Create('no path specified; see ''git help pull'' for valid url syntax');
  SplitPort(PercentDecode(Rest.Substring(0, Slash)), Result.Host, Result.Port);
  Result.Path := PercentDecode(Rest.Substring(Slash));
  // `/~user/x` is below the home directory of the user
  if Result.Path.StartsWith('/~') then
    Result.Path := Result.Path.Substring(1);
end;

function RewriteUrl(const Config: TConfig; const Url: string; ForPush: Boolean): string;
begin
  Result := Url;
  var Best := 0;
  var IsForPush := False;
  for var Entry in Config.Entries do
  begin
    if not Entry.Key.StartsWith('url.') then
      Continue;
    var Dot := Entry.Key.LastIndexOf('.');
    var Name := Entry.Key.Substring(Dot + 1);
    var Push := Name = 'pushinsteadof';
    if (Name <> 'insteadof') and not (Push and ForPush) then
      Continue;
    if (Dot <= 4) or not Url.StartsWith(Entry.Value) or (Entry.Value = '') then
      Continue;
    // Any pushInsteadOf goes before all insteadOf, and then the longest
    if (Push = IsForPush) and (Length(Entry.Value) <= Best) or IsForPush and not Push then
      Continue;
    IsForPush := Push;
    Best := Length(Entry.Value);
    Result := Entry.Key.Substring(4, Dot - 4) + Url.Substring(Best);
  end;
end;

// The labels of a host from the left, where `*` in the pattern stands for any one
function HostMatches(const Pattern, Host: string): Boolean;
begin
  if Pattern = Host then
    Exit(True);
  if not Pattern.Contains('*') then
    Exit(False);
  var A := Pattern.Split(['.']);
  var B := Host.Split(['.']);
  if Length(A) <> Length(B) then
    Exit(False);
  for var I := 0 to High(A) do
    if (A[I] <> '*') and (A[I] <> B[I]) then
      Exit(False);
  Result := True;
end;

function MatchesUrl(const Pattern, Url: string; out Weight: Int64): Boolean;
begin
  Weight := 0;
  var Wanted: TUrl;
  var Actual: TUrl;
  if not TUrl.TryParse(Pattern, Wanted) or not TUrl.TryParse(Url, Actual) then
    Exit(False);
  if (Wanted.Scheme <> Actual.Scheme) or not HostMatches(Wanted.Host, Actual.Host) or
      Wanted.HasUser and (not Actual.HasUser or (Wanted.User <> Actual.User)) then
    Exit(False);
  var Path := PercentDecode(Wanted.Path);
  while Path.EndsWith('/') do
    Path := Path.Substring(0, Length(Path) - 1);
  var Given := PercentDecode(Actual.Path);
  if (Path <> '') and (Given <> Path) and not Given.StartsWith(Path + '/') then
    Exit(False);
  // A longer host goes before a longer path, and that before a user
  Weight := Int64(Length(Wanted.Host)) * $100000000 + Int64(Length(Path)) * 2;
  if Wanted.Host.Contains('*') then
    Weight := Int64(Length(Wanted.Host.Replace('*', ''))) * $100000000 + Int64(Length(Path)) * 2;
  if Wanted.HasUser then
    Inc(Weight);
  Result := True;
end;

function HttpValues(const Config: TConfig; const Url, Name: string): TArray<string>;
begin
  Result := [];
  var Best: Int64 := -1;
  var Wanted := '.' + Name.ToLower;
  var General: TArray<string> := [];
  for var Entry in Config.Entries do
  begin
    if not Entry.Key.StartsWith('http.') or not Entry.Key.EndsWith(Wanted) then
      Continue;
    var Value := Entry.Value;
    if Entry.Bare then
      Value := 'true';
    var Middle := Entry.Key.Substring(5, Length(Entry.Key) - 5 - Length(Wanted));
    if Entry.Key = 'http' + Wanted then
    begin
      General := General + [Value];
      Continue;
    end;
    var Weight: Int64;
    if not MatchesUrl(Middle, Url, Weight) or (Weight < Best) then
      Continue;
    if Weight > Best then
      Result := [];
    Best := Weight;
    Result := Result + [Value];
  end;
  Result := General + Result;
end;

function HttpValue(const Config: TConfig; const Url, Name, DefaultValue: string): string;
begin
  var Values := HttpValues(Config, Url, Name);
  if Length(Values) = 0 then
    Exit(DefaultValue);
  Result := Values[High(Values)];
end;

function HttpBool(
  const Config: TConfig;
  const Url, Name: string;
  DefaultValue: Boolean
): Boolean;
begin
  var Values := HttpValues(Config, Url, Name);
  if Length(Values) = 0 then
    Exit(DefaultValue);
  if not ParseConfigBool(Values[High(Values)], Result) then
    raise EPit.CreateFmt(
      'bad boolean config value ''%s'' for ''http.%s''',
      [Values[High(Values)], Name.ToLower]
    );
end;

end.
