unit Pit.Promisors;

// Partial clones: gets objects that were left out when they are needed, and knows what may be
// missing (git "partial clone").

interface

uses
  Pit.Oid,
  Pit.PackWriter,
  Pit.Repo,
  System.Generics.Collections;

// Whether objects may be missing because a remote has promised to have them
function IsPartial(const Repo: TRepo): Boolean;
// Saves a pack of such a remote. Lines says which references it came with
procedure SavePromisorPack(const Repo: TRepo; const Pack: TPackResult; const Lines: string);
function IsPromisorPack(const Path: string): Boolean;
// The objects of the packs of promisors, and all that they refer to. The caller frees it
function PromisedObjects(const Repo: TRepo; WithReferred: Boolean): THashSet<TOid>;

procedure RegisterPromisors;

implementation

uses
  Pit.Base,
  Pit.Files,
  Pit.Objects,
  Pit.Pack,
  Pit.RefSpecs,
  Pit.Transport,
  System.SysUtils;

type
  TRepoPromisor = class(TPromisor)
  private
    // It is reached through the repository
    [weak]
    FRepo: TRepo;
  public
    constructor Create(const ARepo: TRepo);
    function Fetch(const Ids: TArray<TOid>): Boolean; override;
  end;

function PromisorNames(const Repo: TRepo): TArray<string>;
begin
  Result := [];
  for var Name in Repo.Config.Subsections('remote') do
    if RemoteSettings(Repo.Config, Name).IsPromisor then
      Result := Result + [Name];
end;

function IsPartial(const Repo: TRepo): Boolean;
begin
  Result := Repo.Objects.Promisor <> nil;
end;

function IsPromisorPack(const Path: string): Boolean;
begin
  Result := IsFile(Path + '.promisor');
end;

procedure SavePromisorPack(const Repo: TRepo; const Pack: TPackResult; const Lines: string);
begin
  // The mark first, so that the pack is never without it
  var Path := Repo.Objects.Directory + '/pack/pack-' + Pack.Name;
  MakeDirectories(ParentOf(Path));
  WriteText(Path + '.promisor', Lines);
  SavePack(Repo.Objects, Pack);
end;

function PromisedObjects(const Repo: TRepo; WithReferred: Boolean): THashSet<TOid>;
begin
  Result := THashSet<TOid>.Create;
  for var Pack in Repo.Objects.Packs do
  begin
    if not IsPromisorPack(Pack.Path) then
      Continue;
    for var I := 0 to Pack.Count - 1 do
    begin
      Result.Add(Pack.IdAt(I));
      if not WithReferred then
        Continue;
      var Kind := Pack.KindAt(Pack.OffsetAt(I));
      if Kind = TObjectKind.Blob then
        Continue;
      var Item := Pack.ReadAt(Pack.OffsetAt(I));
      case Kind of
        TObjectKind.Tree:
          for var Entry in ParseTree(Item.Data) do
            Result.Add(Entry.Id);
        TObjectKind.Commit:
        begin
          var Commit := ParseCommit(Pack.IdAt(I), Item.Data);
          Result.Add(Commit.Tree);
          for var Parent in Commit.Parents do
            Result.Add(Parent);
        end;
        TObjectKind.Tag: Result.Add(ParseTag(Item.Data).Target);
      end;
    end;
  end;
end;

constructor TRepoPromisor.Create(const ARepo: TRepo);
begin
  inherited Create;
  FRepo := ARepo;
end;

function TRepoPromisor.Fetch(const Ids: TArray<TOid>): Boolean;
begin
  if HasEnvVar('GIT_NO_LAZY_FETCH') and (EnvVar('GIT_NO_LAZY_FETCH') <> '0') then
    Exit(False);
  var Failure := '';
  for var Name in PromisorNames(FRepo) do
    try
      var Settings := RemoteSettings(FRepo.Config, Name);
      var Options := DefaultOptions;
      Options.Program_ := Settings.UploadPack;
      Options.Proxy := Settings.Proxy;
      var Remote := OpenRemote(Settings.Url, FRepo.StartDirectory, FRepo.Config, Options);
      // Only the capabilities are needed
      Remote.ListRefs(False, ['HEAD']);
      var Request := Default(TFetchRequest);
      Request.Wants := Ids;
      Request.Shallow := FRepo.Objects.ShallowIds;
      if Remote.SupportsFilter then
        Request.Filter := 'blob:none';
      var Pack := Remote.Fetch(Request);
      Remote.Close;
      SavePromisorPack(FRepo, IndexPack(FRepo.Objects, Pack), '');
      Exit(True);
    except
      on E: EPit do
        Failure := E.Message;
    end;
  raise EPit.CreateFmt(
    '%s'#10'fatal: could not fetch %s from promisor remote',
    [Failure, Ids[0].ToHex]
  );
end;

procedure Attach(const Repo: TRepo);
begin
  if Length(PromisorNames(Repo)) > 0 then
    Repo.Objects.Promisor := TRepoPromisor.Create(Repo);
end;

procedure RegisterPromisors;
begin
  OnOpen := Attach;
end;

end.
