unit Pit.NotesStore;

// Reads and stores the notes of commits (git-notes).

interface

uses
  Pit.Base,
  Pit.Oid,
  Pit.Output,
  Pit.Repo,
  System.Generics.Collections,
  System.SysUtils;

type
  // The notes of one reference
  TNotes = class(TRefObject)
  private
    FRepo: TRepo;
    FRef: string;
    FItems: TDictionary<TOid, TOid>;
    // Entries that are no notes, by their path
    FOther: TDictionary<string, TOid>;
    FTip: TOid;
    // The names were split into directories
    FHasFanout: Boolean;
    procedure Load(const Tree: TOid; const Prefix: string);
  public
    // Ref is a full name or the name of a commit
    constructor Create(const ARepo: TRepo; const ARef: string);
    destructor Destroy; override;
    // The object of the note, which is a blob
    function TryGet(const Id: TOid; out Note: TOid): Boolean;
    procedure Put(const Id, Note: TOid);
    procedure Remove(const Id: TOid);
    // The objects that have notes, in order
    function Ids: TArray<TOid>;
    function WriteTree: TOid;
    // Stores a commit and moves the reference to it. Author is the usual one when it is empty
    procedure Save(const Message: string; const Author: string = '');
    property Tip: TOid read FTip;
  end;

// The reference that is changed: GIT_NOTES_REF, core.notesRef or refs/notes/commits
function NotesRef(const Repo: TRepo): string;
// `x` as `refs/notes/x`
function ExpandNotesRef(const Name: string): string;
// The references that `log` and `show` take notes from. With ShowDefault there is the one of
// NotesRef and those of notes.displayRef; Extra are the ones of `--notes=REF`.
function DisplayedNotesRefs(
  const Repo: TRepo;
  ShowDefault: Boolean;
  const Extra: TArray<string>
): TArray<string>;

type
  // Finds the notes of commits for `log` and the like
  TNotesReader = class(TRefObject)
  private
    FRepo: TRepo;
    FRefs: TArray<string>;
    FNotes: TArray<TNotes>;
  public
    constructor Create(const ARepo: TRepo; const Refs: TArray<string>);
    property Refs: TArray<string> read FRefs;
    // As `log` shows them after a message: an empty line, `Notes:` and the indented text for each
    // reference. An empty string when there are none.
    function Describe(const Id: TOid): string;
    // Only the texts, as `%N` shows them
    function Plain(const Id: TOid): string;
  end;

// The notes that `--notes` and `--no-notes` ask for, or nil for none. The later options undo the
// ones before `--no-notes`.
function NotesFrom(const Repo: TRepo; const Args: TArgs; ByDefault: Boolean): TNotesReader;

implementation

uses
  Pit.Committing,
  Pit.Objects,
  Pit.Pack,
  Pit.Refs,
  Pit.Wild,
  Puy.OS;

{ TNotes }

constructor TNotes.Create(const ARepo: TRepo; const ARef: string);
begin
  inherited Create;
  FRepo := ARepo;
  FRef := ARef;
  FItems := TDictionary<TOid, TOid>.Create;
  FOther := TDictionary<string, TOid>.Create;
  if TOid.TryParse(ARef, FTip) or ARepo.Refs.TryRead(ARef, FTip) then
    Load(ARepo.Objects.Peel(FTip, TObjectKind.Tree), '');
end;

destructor TNotes.Destroy;
begin
  FItems.Free;
  FOther.Free;
  inherited Destroy;
end;

procedure TNotes.Load(const Tree: TOid; const Prefix: string);
begin
  for var Entry in FRepo.Objects.ReadTree(Tree) do
  begin
    var Name := Prefix.Replace('/', '') + Entry.Name;
    var Id: TOid;
    if Entry.IsTree and (Length(Entry.Name) = 2) and IsHex(Entry.Name) then
    begin
      FHasFanout := True;
      Load(Entry.Id, Prefix + Entry.Name + '/');
    end
    else if not Entry.IsTree and TOid.TryParse(Name, Id) then
      FItems.AddOrSetValue(Id, Entry.Id)
    else
      FOther.AddOrSetValue(IntToOctal(Entry.Mode) + ' ' + Prefix + Entry.Name, Entry.Id);
  end;
end;

function TNotes.TryGet(const Id: TOid; out Note: TOid): Boolean;
begin
  Result := FItems.TryGetValue(Id, Note);
end;

procedure TNotes.Put(const Id, Note: TOid);
begin
  FItems.AddOrSetValue(Id, Note);
end;

procedure TNotes.Remove(const Id: TOid);
begin
  FItems.Remove(Id);
end;

function TNotes.Ids: TArray<TOid>;
begin
  var Names: TArray<string> := [];
  for var Id in FItems.Keys.ToArray do
    Names := Names + [Id.ToHex];
  TArray.Sort<string>(Names);
  SetLength(Result, Length(Names));
  for var I := 0 to High(Names) do
    Result[I] := TOid.Parse(Names[I]);
end;

function TNotes.WriteTree: TOid;
const
  // From about this number on directories make the changes smaller
  FanoutCount = 256;
begin
  var Top := TVec<TTreeEntry>.Create;
  var MakeItem: TFunc<Integer, string, TOid, TTreeEntry> :=
      function(Mode: Integer; Name: string; Id: TOid): TTreeEntry
      begin
        Result := Default(TTreeEntry);
        Result.Mode := Mode;
        Result.Name := Name;
        Result.Id := Id;
      end;
  var UseFanout := FItems.Count > FanoutCount;
  var Folder := TVec<TTreeEntry>.Create;
  var FolderName := '';
  var Finish: TProc :=
      procedure
      begin
        if Folder.Count > 0 then
          Top.Add(
            MakeItem(
              ModeTree,
              FolderName,
              FRepo.Objects.Write(TObjectKind.Tree, BuildTree(Folder.ToArray))
            )
          );
        Folder.Clear;
      end;
  for var Id in Ids do
  begin
    var Name := Id.ToHex;
    if not UseFanout then
    begin
      Top.Add(MakeItem(ModeFile, Name, FItems[Id]));
      Continue;
    end;
    if Name.Substring(0, 2) <> FolderName then
      Finish();
    FolderName := Name.Substring(0, 2);
    Folder.Add(MakeItem(ModeFile, Name.Substring(2), FItems[Id]));
  end;
  Finish();
  for var Key in FOther.Keys.ToArray do
  begin
    var Space := Key.IndexOf(' ');
    var Path := Key.Substring(Space + 1);
    if not Path.Contains('/') then
      Top.Add(MakeItem(OctalToInt(Key.Substring(0, Space)), Path, FOther[Key]));
  end;
  var Entries := Top.ToArray;
  SortTree(Entries);
  Result := FRepo.Objects.Write(TObjectKind.Tree, BuildTree(Entries));
end;

procedure TNotes.Save(const Message, Author: string);
begin
  var Who := Author;
  if Who = '' then
    Who := FRepo.AuthorIdent;
  var Parents: TArray<TOid> := [];
  if not FTip.IsZero then
    Parents := [FTip];
  var Data := BuildCommit(
    WriteTree,
    Parents,
    Who,
    FRepo.CommitterIdent,
    Message + NewLine
  );
  var Id := FRepo.Objects.Write(TObjectKind.Commit, Data);
  FRepo.Refs.UpdateFrom(FRef, FTip, Id, 'notes: ' + Message);
  FTip := Id;
end;

{ References }

function ExpandNotesRef(const Name: string): string;
begin
  if Name.StartsWith('refs/notes/') then
    Result := Name
  else if Name.StartsWith('notes/') then
    Result := 'refs/' + Name
  else
    Result := 'refs/notes/' + Name;
end;

function NotesRef(const Repo: TRepo): string;
begin
  Result := EnvVar('GIT_NOTES_REF');
  if Result = '' then
    Result := Repo.Config.Get('core.notesref', 'refs/notes/commits');
end;

function DisplayedNotesRefs(
  const Repo: TRepo;
  ShowDefault: Boolean;
  const Extra: TArray<string>
): TArray<string>;
begin
  Result := [];
  var Patterns: TArray<string> := [];
  if ShowDefault then
  begin
    Patterns := [NotesRef(Repo)];
    if EnvVar('GIT_NOTES_DISPLAY_REF') <> '' then
      Patterns := Patterns + EnvVar('GIT_NOTES_DISPLAY_REF').Split([':'])
    else
      Patterns := Patterns + Repo.Config.GetAll('notes.displayref');
  end;
  for var Name in Extra do
    Patterns := Patterns + [ExpandNotesRef(Name)];
  for var Pattern in Patterns do
  begin
    var Found: TArray<string> := [Pattern];
    if HasWildcards(Pattern) then
    begin
      Found := [];
      for var Item in Repo.Refs.List('refs/') do
        if WildMatch(Pattern, Item.Name, False) then
          Found := Found + [Item.Name];
    end;
    for var Name in Found do
      if (Name <> '') and not TArray.Contains<string>(Result, Name) then
        Result := Result + [Name];
  end;
end;

{ TNotesReader }

constructor TNotesReader.Create(const ARepo: TRepo; const Refs: TArray<string>);
begin
  inherited Create;
  FRepo := ARepo;
  FRefs := Refs;
  for var Name in Refs do
    FNotes := FNotes + [TNotes.Create(ARepo, Name)];
end;

function TNotesReader.Describe(const Id: TOid): string;
begin
  Result := '';
  for var I := 0 to High(FRefs) do
  begin
    var Note: TOid;
    if not FNotes[I].TryGet(Id, Note) then
      Continue;
    var Text := TextOf(FRepo.Objects.ReadBlob(Note));
    if Text = '' then
      Continue;
    var Title := 'Notes';
    if FRefs[I] <> 'refs/notes/commits' then
    begin
      Title := FRefs[I];
      if Title.StartsWith('refs/notes/') then
        Title := Title.Substring(11)
      else if Title.StartsWith('refs/') then
        Title := Title.Substring(5);
      Title := 'Notes (' + Title + ')';
    end;
    Result := Result + NewLine + Title + ':' + NewLine + IndentText(Text, '    ');
  end;
end;

function TNotesReader.Plain(const Id: TOid): string;
begin
  Result := '';
  for var Item in FNotes do
  begin
    var Note: TOid;
    if not Item.TryGet(Id, Note) then
      Continue;
    var Text := TextOf(FRepo.Objects.ReadBlob(Note));
    if (Text <> '') and not Text.EndsWith(NewLine) then
      Text := Text + NewLine;
    Result := Result + Text;
  end;
end;

function NotesFrom(const Repo: TRepo; const Args: TArgs; ByDefault: Boolean): TNotesReader;
begin
  var Wanted := Args.GetSince('notes', 'no-notes');
  var Refs: TArray<string> := [];
  for var Name in Wanted do
    if Name <> '' then
      Refs := Refs + [Name];
  var ShowDefault := Length(Refs) < Length(Wanted);
  if Length(Wanted) = 0 then
    ShowDefault := ByDefault and not Args.Has('no-notes');
  if not ShowDefault and (Length(Refs) = 0) then
    Exit(nil);
  Result := TNotesReader.Create(Repo, DisplayedNotesRefs(Repo, ShowDefault, Refs));
end;

end.
