unit Pit.MailMap;

// The names and addresses that stand for others (gitmailmap).

interface

uses
  Pit.Base,
  Pit.Repo,
  System.Generics.Collections,
  System.SysUtils;

type
  TMailMap = class(TRefObject)
  private
    // By the old address and name in lower case; the name is empty when any will do
    FItems: TDictionary<string, TArray<string>>;
    procedure LoadText(const Text: string);
  public
    // The file .mailmap at the top, mailmap.blob and mailmap.file. Later ones win.
    constructor Create(const Repo: TRepo);
    destructor Destroy; override;
    // Whether there was something to replace
    function Map(var Name, Email: string): Boolean;
    // `Name <email> seconds zone` with the other name
    function MapIdent(const Ident: string): string;
  end;

procedure RegisterMailMap;

implementation

uses
  Pit.Command,
  Pit.Files,
  Pit.Input,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.Platform,
  Pit.Revisions;

constructor TMailMap.Create(const Repo: TRepo);
begin
  inherited Create;
  FItems := TDictionary<string, TArray<string>>.Create;
  var Blob := Repo.Config.Get('mailmap.blob');
  if Repo.WorkTree <> '' then
  begin
    // A link could lead anywhere
    var Path := Repo.FullPath('.mailmap');
    if StateOf(Path).Exists and (StateOf(Path).Kind = TFileKind.fkFile) then
      LoadText(TextOf(ReadFile(Path)));
  end
  else if Blob = '' then
    Blob := 'HEAD:.mailmap';
  var Id: TOid;
  if (Blob <> '') and TryResolve(Repo, Blob, Id) then
  begin
    var Item := Repo.Objects.Read(Id);
    if Item.Kind = TObjectKind.Blob then
      LoadText(TextOf(Item.Data));
  end;
  var Path := Repo.Config.Get('mailmap.file');
  if Path <> '' then
  begin
    Path := ExpandHome(Path);
    if not IsRooted(Path) and (Repo.WorkTree <> '') then
      Path := Repo.FullPath(Path);
    if IsFile(Path) then
      LoadText(TextOf(ReadFile(Path)));
  end;
end;

destructor TMailMap.Destroy;
begin
  FItems.Free;
  inherited Destroy;
end;

procedure TMailMap.LoadText(const Text: string);
begin
  for var Item in Text.Split([NewLine]) do
  begin
    var Line := Item.Trim;
    if (Line = '') or Line.StartsWith('#') then
      Continue;
    // `Name <address>` once or twice
    var Names: TArray<string> := [];
    var Emails: TArray<string> := [];
    while Length(Emails) < 2 do
    begin
      var Open := Line.IndexOf('<');
      var Close := Line.IndexOf('>', Open + 1);
      if (Open < 0) or (Close < 0) then
        Break;
      Names := Names + [Line.Substring(0, Open).Trim];
      Emails := Emails + [Line.Substring(Open + 1, Close - Open - 1).Trim];
      Line := Line.Substring(Close + 1);
    end;
    if Length(Emails) = 0 then
      Continue;
    var NewName := Names[0];
    var NewEmail := Emails[0];
    var OldName := '';
    var OldEmail := Emails[0];
    if Length(Emails) = 2 then
    begin
      OldName := Names[1];
      OldEmail := Emails[1];
    end
    else
      // Only the name is another one
      NewEmail := '';
    var Key := OldEmail.ToLower + #0 + OldName.ToLower;
    var Old: TArray<string>;
    if FItems.TryGetValue(Key, Old) then
    begin
      if NewName = '' then
        NewName := Old[0];
      if NewEmail = '' then
        NewEmail := Old[1];
    end;
    FItems.AddOrSetValue(Key, [NewName, NewEmail]);
  end;
end;

function TMailMap.Map(var Name, Email: string): Boolean;
begin
  var Found: TArray<string>;
  Result := FItems.TryGetValue(Email.ToLower + #0 + Name.ToLower, Found) or
      FItems.TryGetValue(Email.ToLower + #0, Found);
  if not Result then
    Exit;
  if Found[0] <> '' then
    Name := Found[0];
  if Found[1] <> '' then
    Email := Found[1];
end;

function TMailMap.MapIdent(const Ident: string): string;
begin
  if FItems.Count = 0 then
    Exit(Ident);
  var Name: string;
  var Email: string;
  var Time: Int64;
  var Zone: string;
  SplitIdent(Ident, Name, Email, Time, Zone);
  if not Map(Name, Email) then
    Exit(Ident);
  Result := Name + ' <' + Email + '>' + Ident.Substring(Ident.LastIndexOf('>') + 1);
end;

function RunCheckMailMap(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'stdin');
  var Names := Args.All;
  if (Length(Names) = 0) and not Args.Has('stdin') then
    raise EPit.Create('no contacts specified');
  var Map := TMailMap.Create(Context.Repo);
  if Args.Has('stdin') then
    Names := Names + InputLines;
  for var Contact in Names do
  begin
    var Open := Contact.IndexOf('<');
    var Close := Contact.IndexOf('>');
    if (Open < 0) or (Close < Open) then
      raise EPit.Create('unable to parse contact: ' + Contact);
    var Name := Contact.Substring(0, Open).Trim;
    var Email := Contact.Substring(Open + 1, Close - Open - 1);
    Map.Map(Name, Email);
    if Name <> '' then
      Name := Name + ' ';
    EmitLine(Name + '<' + Email + '>');
  end;
  Result := 0;
end;

procedure RegisterMailMap;
begin
  RegisterCommand('check-mailmap', 'Show the names that stand for others', RunCheckMailMap);
end;

end.
