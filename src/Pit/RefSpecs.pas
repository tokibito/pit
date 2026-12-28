unit Pit.RefSpecs;

// `+SOURCE:TARGET`, and what the configuration says about a remote (git-fetch, git-config).

interface

uses
  Pit.Config,
  Pit.Repo;

type
  TRefSpec = record
    Force: Boolean;
    // `^refs/x`: leaves out what others match
    IsNegative: Boolean;
    Source, Target: string;
    HasTarget: Boolean;
    class function Parse(const Text: string): TRefSpec; static;
    function IsPattern: Boolean;
    function Matches(const Name: string): Boolean;
    // The name on this side for one of the other side, or an empty string
    function Map(const Name: string): string;
    // And back
    function Unmap(const Name: string): string;
    function ToString: string;
  end;

  TRemoteSettings = record
    // Can also be a URL
    Name: string;
    IsConfigured: Boolean;
    // For fetches the first one counts
    Urls, PushUrls: TArray<string>;
    FetchSpecs, PushSpecs: TArray<TRefSpec>;
    IsMirror: Boolean;
    TagOption: string;
    UploadPack, ReceivePack: string;
    Proxy: string;
    IsPromisor: Boolean;
    Filter: string;
    function Url: string;
  end;

function ParseRefSpecs(const Texts: TArray<string>): TArray<TRefSpec>;
// The target for a name, by the first specification that has one. Empty when there is none or a
// negative one matches
function MapRef(const Specs: TArray<TRefSpec>; const Name: string): string;
function IsExcluded(const Specs: TArray<TRefSpec>; const Name: string): Boolean;

// Everything about a remote, with the URLs after `insteadOf`
function RemoteSettings(const Config: TConfig; const Name: string): TRemoteSettings;
// The names of all remotes
function RemoteNames(const Config: TConfig): TArray<string>;
// branch.NAME.remote of the current branch, or the only remote, or origin
function DefaultRemote(const Repo: TRepo): string;
// And for a push: branch.NAME.pushRemote, remote.pushDefault
function DefaultPushRemote(const Repo: TRepo): string;

implementation

uses
  Pit.Base,
  Pit.Oid,
  Pit.Refs,
  Pit.Urls,
  System.Generics.Collections,
  System.SysUtils;

{ TRefSpec }

class function TRefSpec.Parse(const Text: string): TRefSpec;
begin
  Result := Default(TRefSpec);
  var Rest := Text;
  if Rest.StartsWith('^') then
  begin
    Result.IsNegative := True;
    Rest := Rest.Substring(1);
  end
  else if Rest.StartsWith('+') then
  begin
    Result.Force := True;
    Rest := Rest.Substring(1);
  end;
  var Colon := Rest.LastIndexOf(':');
  Result.HasTarget := Colon >= 0;
  if Colon >= 0 then
  begin
    Result.Source := Rest.Substring(0, Colon);
    Result.Target := Rest.Substring(Colon + 1);
  end
  else
    Result.Source := Rest;
  if Result.Source = '@' then
    Result.Source := 'HEAD';
  var Id: TOid;
  var IsWrong := Result.IsNegative and
      (Result.HasTarget or (Result.Source = '') or TOid.TryParse(Result.Source, Id));
  var Stars: TFunc<string, Integer> :=
      function(Name: string): Integer
      begin
        Result := Length(Name) - Length(Name.Replace('*', ''));
      end;
  if (Stars(Result.Source) > 1) or (Stars(Result.Target) > 1) or
      Result.HasTarget and (Result.Source <> '') and (Result.Target <> '') and
      (Stars(Result.Source) <> Stars(Result.Target)) then
    IsWrong := True;
  if Rest.IndexOfAny([' ', #9, #10]) >= 0 then
    IsWrong := True;
  if IsWrong then
    raise EPit.CreateFmt('invalid refspec ''%s''', [Text]);
end;

function TRefSpec.IsPattern: Boolean;
begin
  Result := Source.Contains('*');
end;

// The part of the name that `*` stands for
function PatternPart(const Pattern, Name: string; out Middle: string): Boolean;
begin
  Middle := '';
  var Star := Pattern.IndexOf('*');
  if Star < 0 then
    Exit(Pattern = Name);
  var Tail := Pattern.Substring(Star + 1);
  Result := (Length(Name) >= Length(Pattern) - 1) and
      Name.StartsWith(Pattern.Substring(0, Star)) and
      Name.EndsWith(Tail);
  if Result then
    Middle := Name.Substring(Star, Length(Name) - Star - Length(Tail));
end;

function TRefSpec.Matches(const Name: string): Boolean;
begin
  var Middle: string;
  Result := PatternPart(Source, Name, Middle);
end;

function TRefSpec.Map(const Name: string): string;
begin
  var Middle: string;
  if IsNegative or not PatternPart(Source, Name, Middle) then
    Exit('');
  Result := Target.Replace('*', Middle);
end;

function TRefSpec.Unmap(const Name: string): string;
begin
  var Middle: string;
  if IsNegative or (Target = '') or not PatternPart(Target, Name, Middle) then
    Exit('');
  Result := Source.Replace('*', Middle);
end;

function TRefSpec.ToString: string;
begin
  Result := Source;
  if HasTarget then
    Result := Result + ':' + Target;
  if IsNegative then
    Result := '^' + Result
  else if Force then
    Result := '+' + Result;
end;

function ParseRefSpecs(const Texts: TArray<string>): TArray<TRefSpec>;
begin
  Result := [];
  for var Text in Texts do
    Result := Result + [TRefSpec.Parse(Text)];
end;

function IsExcluded(const Specs: TArray<TRefSpec>; const Name: string): Boolean;
begin
  Result := False;
  for var Spec in Specs do
    if Spec.IsNegative and Spec.Matches(Name) then
      Exit(True);
end;

function MapRef(const Specs: TArray<TRefSpec>; const Name: string): string;
begin
  Result := '';
  if IsExcluded(Specs, Name) then
    Exit;
  for var Spec in Specs do
  begin
    Result := Spec.Map(Name);
    if Result <> '' then
      Exit;
  end;
end;

{ Remotes }

function TRemoteSettings.Url: string;
begin
  if Length(Urls) = 0 then
    Exit(Name);
  Result := Urls[0];
end;

function RemoteSettings(const Config: TConfig; const Name: string): TRemoteSettings;
begin
  Result := Default(TRemoteSettings);
  Result.Name := Name;
  var Key := 'remote.' + Name + '.';
  var Given := Config.GetAll(Key + 'url');
  // The name can be a URL itself
  if Length(Given) = 0 then
    Given := [Name]
  else
    Result.IsConfigured := True;
  for var Url in Given do
    Result.Urls := Result.Urls + [RewriteUrl(Config, Url, False)];
  var ForPush := Config.GetAll(Key + 'pushurl');
  for var Url in ForPush do
    Result.PushUrls := Result.PushUrls + [RewriteUrl(Config, Url, False)];
  // pushInsteadOf is only for URLs that are not meant for pushes
  if Length(ForPush) = 0 then
    for var Url in Given do
      Result.PushUrls := Result.PushUrls + [RewriteUrl(Config, Url, True)];
  if Name.Contains(NewLine) then
    Exit;
  Result.FetchSpecs := ParseRefSpecs(Config.GetAll(Key + 'fetch'));
  Result.PushSpecs := ParseRefSpecs(Config.GetAll(Key + 'push'));
  Result.IsMirror := Config.GetBool(Key + 'mirror', False);
  Result.TagOption := Config.Get(Key + 'tagopt');
  Result.UploadPack := Config.Get(Key + 'uploadpack');
  Result.ReceivePack := Config.Get(Key + 'receivepack');
  Result.Proxy := Config.Get(Key + 'proxy');
  Result.IsPromisor := Config.GetBool(Key + 'promisor', False) or
      (Config.Get('extensions.partialclone') = Name);
  Result.Filter := Config.Get(Key + 'partialclonefilter');
end;

function RemoteNames(const Config: TConfig): TArray<string>;
begin
  Result := Config.Subsections('remote');
end;

function DefaultRemote(const Repo: TRepo): string;
begin
  Result := '';
  if Repo.Refs.HeadBranch <> '' then
    Result := Repo.Config.Get('branch.' + ShortRefName(Repo.Refs.HeadBranch) + '.remote');
  if Result <> '' then
    Exit;
  var Names := RemoteNames(Repo.Config);
  if Length(Names) = 1 then
    Exit(Names[0]);
  Result := 'origin';
end;

function DefaultPushRemote(const Repo: TRepo): string;
begin
  Result := '';
  if Repo.Refs.HeadBranch <> '' then
    Result := Repo.Config.Get('branch.' + ShortRefName(Repo.Refs.HeadBranch) + '.pushremote');
  if Result = '' then
    Result := Repo.Config.Get('remote.pushdefault');
  if Result = '' then
    Result := DefaultRemote(Repo);
end;

end.
