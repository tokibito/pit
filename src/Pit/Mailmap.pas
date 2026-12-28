unit Pit.Mailmap;

// Proper names and addresses (gitmailmap).

interface

uses
  Pit.Base,
  Pit.Repo;

type
  TMailmapLine = record
    NewName, NewEmail, OldName, OldEmail: string;
  end;

  TMailmap = class(TRefObject)
  private
    FLines: TArray<TMailmapLine>;
    procedure AddText(const Text: string);
  public
    // Reads .mailmap, mailmap.file and mailmap.blob
    constructor Create(const Repo: TRepo);
    procedure Map(var Name, Email: string);
    // `Name <email> seconds zone`
    function MapIdent(const Ident: string): string;
  end;

implementation

uses
  Pit.Files,
  Pit.Oid,
  Pit.Platform,
  Pit.Revisions;

constructor TMailmap.Create(const Repo: TRepo);
begin
  inherited Create;
  var Id: TOid;
  if not Repo.Bare and (Repo.WorkTree <> '') then
  begin
    if IsFile(Repo.FullPath('.mailmap')) then
      AddText(ReadText(Repo.FullPath('.mailmap')));
  end;
  var Blob := Repo.Config.Get('mailmap.blob');
  if (Blob = '') and Repo.Bare then
    Blob := 'HEAD:.mailmap';
  if (Blob <> '') and TryResolve(Repo, Blob, Id) then
    AddText(TextOf(Repo.Objects.ReadBlob(Id)));
  var Path := Repo.Config.Get('mailmap.file');
  if Path <> '' then
  begin
    Path := ExpandHome(Path);
    if IsFile(Path) then
      AddText(ReadText(Path));
  end;
end;

procedure TMailmap.AddText(const Text: string);
begin
  for var Source in Text.Split([NewLine]) do
  begin
    var Line := Source.Trim;
    if (Line = '') or Line.StartsWith('#') then
      Continue;
    var Item := Default(TMailmapLine);
    var Open := Line.IndexOf('<');
    var Close := Line.IndexOf('>', Open + 1);
    if (Open < 0) or (Close < 0) then
      Continue;
    Item.NewName := Line.Substring(0, Open).Trim;
    Item.OldEmail := Line.Substring(Open + 1, Close - Open - 1).Trim;
    var Rest := Line.Substring(Close + 1);
    Open := Rest.IndexOf('<');
    Close := Rest.IndexOf('>', Open + 1);
    if (Open >= 0) and (Close >= 0) then
    begin
      Item.NewEmail := Item.OldEmail;
      Item.OldName := Rest.Substring(0, Open).Trim;
      Item.OldEmail := Rest.Substring(Open + 1, Close - Open - 1).Trim;
    end;
    FLines := FLines + [Item];
  end;
end;

procedure TMailmap.Map(var Name, Email: string);
begin
  // A line with the old name goes before one without, and a later line before an earlier one
  var Best := -1;
  for var I := 0 to High(FLines) do
    if FLines[I].OldEmail.ToLower = Email.ToLower then
      if FLines[I].OldName = '' then
      begin
        if (Best < 0) or (FLines[Best].OldName = '') then
          Best := I;
      end
      else if FLines[I].OldName.ToLower = Name.ToLower then
        Best := I;
  if Best < 0 then
    Exit;
  if FLines[Best].NewName <> '' then
    Name := FLines[Best].NewName;
  if FLines[Best].NewEmail <> '' then
    Email := FLines[Best].NewEmail;
end;

function TMailmap.MapIdent(const Ident: string): string;
begin
  if Length(FLines) = 0 then
    Exit(Ident);
  var Open := Ident.LastIndexOf('<');
  var Close := Ident.LastIndexOf('>');
  if (Open < 0) or (Close < Open) then
    Exit(Ident);
  var Name := Ident.Substring(0, Open).Trim;
  var Email := Ident.Substring(Open + 1, Close - Open - 1);
  Map(Name, Email);
  Result := Name + ' <' + Email + Ident.Substring(Close);
end;

end.
