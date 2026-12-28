unit Pit.Objects;

// The object database: loose objects and packs, and the parsed forms of trees, commits and tags.

interface

uses
  Pit.Base,
  Pit.Oid,
  Pit.Pack,
  System.Generics.Collections,
  System.SysUtils;

const
  ModeFile = $81A4; // 100644
  ModeExecutable = $81ED; // 100755
  ModeLink = $A000; // 120000
  ModeTree = $4000; // 40000
  ModeSubmodule = $E000; // 160000

type
  TTreeEntry = record
    Mode: Integer;
    Name: string;
    Id: TOid;
    function IsTree: Boolean;
  end;

  TCommit = class(TRefObject)
  public
    Id: TOid;
    Tree: TOid;
    Parents: TArray<TOid>;
    // `Name <email> seconds zone`
    Author: string;
    Committer: string;
    // The other headers with their line breaks
    Extra: string;
    Message: string;
    // Seconds of the committer
    Time: Int64;
    function Subject: string;
    function FirstParent: TOid;
  end;

  TTag = record
    Target: TOid;
    Kind: TObjectKind;
    Name: string;
    Tagger: string;
    Message: string;
  end;

  // The objects that others stand in for, and those (git-replace)
  TReplacements = TDictionary<TOid, TOid>;
  // Gets objects that a partial clone has left out
  TPromisor = class abstract(TRefObject)
  public
    // Returns whether anything was fetched
    function Fetch(const Ids: TArray<TOid>): Boolean; virtual; abstract;
  end;

  TObjectStore = class(TBaseSource)
  private
    // Nil when there are none
    FReplacements: TReplacements;
    FReplacementsLoaded: Boolean;
    FIgnores: Boolean;
    FDirectory: string;
    FPacks: TArray<TPack>;
    FPacksLoaded: Boolean;
    FCommits: TDictionary<TOid, TCommit>;
    FTrees: TDictionary<TOid, TArray<TTreeEntry>>;
    FLoose: TDictionary<Integer, TArray<TOid>>;
    // Other directories of objects to read from (objects/info/alternates)
    FAlternates: TArray<TObjectStore>;
    FAlternatesLoaded: Boolean;
    // The commits whose parents are not here, although they have some
    FShallow: THashSet<TOid>;
    FShallowPath: string;
    // While it fetches, what is missing is missing
    FFetching: Boolean;
    function GetAlternates: TArray<TObjectStore>;
    function GetShallow: THashSet<TOid>;
    function FetchMissing(const Ids: TArray<TOid>): Boolean;
    function ExistsHere(const Id: TOid): Boolean;
    function TryReadHere(const Id: TOid; out Item: TRawObject): Boolean;
    function TryHeadHere(const Id: TOid; out Kind: TObjectKind; out Size: Integer): Boolean;
    function LoosePath(const Id: TOid): string;
    function GetPacks: TArray<TPack>;
    function GetIgnores: Boolean;
    procedure SetIgnores(Value: Boolean);
    function Replaced(const Id: TOid): TOid;
    function TryHeadStored(const Id: TOid; out Kind: TObjectKind; out Size: Integer): Boolean;
    function TryReadStored(const Id: TOid; out Item: TRawObject): Boolean;
    procedure StoreLoose(const Id: TOid; Kind: TObjectKind; const Data: TBytes);
    function TryReadLoose(const Id: TOid; out Item: TRawObject): Boolean;
    function LooseNames(First: Integer): TArray<TOid>;
    function FindPacked(const Id: TOid; out Pack: TPack): Integer;
  public
    // Asked for the replacements before the first object is read
    LoadReplacements: TFunc<TReplacements>;
    // Set for a partial clone
    Promisor: TPromisor;
    constructor Create(const ADirectory: string);
    destructor Destroy; override;
    // Forgets which packs there are
    procedure Reload;
    function Exists(const Id: TOid): Boolean;
    function TryRead(const Id: TOid; out Item: TRawObject): Boolean;
    function Read(const Id: TOid): TRawObject;
    function ReadBase(const Id: TOid): TRawObject; override;
    function ReadKind(const Id: TOid; Kind: TObjectKind): TBytes;
    function TryHead(const Id: TOid; out Kind: TObjectKind; out Size: Integer): Boolean;
    function Write(Kind: TObjectKind; const Data: TBytes): TOid;
    // As Write, also when the object is in a pack
    function WriteLoose(Kind: TObjectKind; const Data: TBytes): TOid;
    function ReadLoose(const Id: TOid): TRawObject;
    function ReadBlob(const Id: TOid): TBytes;
    function ReadTree(const Id: TOid): TArray<TTreeEntry>;
    function ReadCommit(const Id: TOid): TCommit;
    function ReadTag(const Id: TOid): TTag;
    // Follows tags to an object of the kind; any kind when it is Unknown
    function Peel(const Id: TOid; Kind: TObjectKind): TOid;
    function TryPeel(const Id: TOid; Kind: TObjectKind; out Peeled: TOid): Boolean;
    function FindByPrefix(const Prefix: string): TArray<TOid>;
    // The shortest unique name of at least 7 digits
    function Abbreviate(const Id: TOid; MinDigits: Integer = 7): string;
    function LooseIds: TArray<TOid>;
    // Fetches in one go what is going to be read, when this is a partial clone
    procedure Prefetch(const Ids: TArray<TOid>);
    function IsShallow(const Id: TOid): Boolean;
    function ShallowIds: TArray<TOid>;
    // Changes the file `shallow`, which goes away when nothing is left
    procedure UpdateShallow(const Added, Removed: TArray<TOid>);
    function PathOfLoose(const Id: TOid): string;
    // While this is set every object is what is stored under its name: for packs and checks
    property IgnoresReplacements: Boolean read GetIgnores write SetIgnores;
    property Directory: string read FDirectory;
    // Without those of the alternates
    property Packs: TArray<TPack> read GetPacks;
    property Alternates: TArray<TObjectStore> read GetAlternates;
    property ShallowPath: string read FShallowPath write FShallowPath;
  end;

function HashObject(Kind: TObjectKind; const Data: TBytes): TOid;
function ParseTree(const Data: TBytes): TArray<TTreeEntry>;
function BuildTree(const Entries: TArray<TTreeEntry>): TBytes;
// Sorts entries as a tree has them: a directory as if its name ended with `/`
procedure SortTree(var Entries: TArray<TTreeEntry>);
function ParseCommit(const Id: TOid; const Data: TBytes): TCommit;
function ParseTag(const Data: TBytes): TTag;
function BuildCommit(
  const Tree: TOid;
  const Parents: TArray<TOid>;
  const Author, Committer, Message: string
): TBytes;

// The parts of `Name <email> seconds zone`
procedure SplitIdent(
  const Ident: string;
  out Name, Email: string;
  out Time: Int64;
  out Zone: string
);

implementation

uses
  Pit.Files,
  Pit.Platform,
  Pit.Zlib,
  System.Classes,
  System.IOUtils,
  System.Math,
  System.ZLib;

const
  // Trees are kept only while there are few enough of them
  MaxTrees = 20000;

function TTreeEntry.IsTree: Boolean;
begin
  Result := Mode = ModeTree;
end;

function TCommit.Subject: string;
begin
  // The lines up to the first empty one, joined
  Result := '';
  for var Line in Message.Split([NewLine]) do
  begin
    if Line.Trim = '' then
    begin
      if Result = '' then
        Continue;
      Break;
    end;
    if Result <> '' then
      Result := Result + ' ';
    Result := Result + Line.TrimRight;
  end;
end;

function TCommit.FirstParent: TOid;
begin
  if Length(Parents) = 0 then
    Exit(TOid.Zero);
  Result := Parents[0];
end;

function HashObject(Kind: TObjectKind; const Data: TBytes): TOid;
begin
  var Header := BytesOf(KindNames[Kind] + ' ' + Length(Data).ToString + #0);
  var Hash := THasher.Create;
  Hash.Update(Header);
  Hash.Update(Data);
  Result := Hash.Id;
end;

function ParseTree(const Data: TBytes): TArray<TTreeEntry>;
begin
  var Entries := TVec<TTreeEntry>.Create;
  var At := 0;
  var Size := Length(Data);
  while At < Size do
  begin
    var Entry := Default(TTreeEntry);
    var Mode := 0;
    while Data[At] <> 32 do
    begin
      if (Data[At] < 48) or (Data[At] > 55) then
        raise EPit.Create('malformed mode in tree entry');
      Mode := Mode * 8 + Data[At] - 48;
      Inc(At);
    end;
    Inc(At);
    var Start := At;
    while Data[At] <> 0 do
      Inc(At);
    if At + OidSize >= Size then
      raise EPit.Create('too-short tree object');
    Entry.Mode := Mode;
    Entry.Name := TextOf(Data, Start, At - Start);
    Entry.Id := TOid.FromBytes(Data, At + 1);
    Entries.Add(Entry);
    Inc(At, 1 + OidSize);
  end;
  Result := Entries.ToArray;
end;

function BuildTree(const Entries: TArray<TTreeEntry>): TBytes;
begin
  var Target := TByteBuilder.Create;
  for var Entry in Entries do
  begin
    Target.AddText(IntToOctal(Entry.Mode) + ' ' + Entry.Name + #0);
    Entry.Id.AppendTo(Target);
  end;
  Result := Target.ToBytes;
end;

procedure SortTree(var Entries: TArray<TTreeEntry>);
begin
  // Sorting the names as text and finding the entries again avoids a comparer in Pascal
  var Keys: TArray<string>;
  SetLength(Keys, Length(Entries));
  var Sorted := True;
  for var I := 0 to High(Entries) do
  begin
    Keys[I] := Entries[I].Name;
    if Entries[I].IsTree then
      Keys[I] := Keys[I] + '/';
    if (I > 0) and (Keys[I] < Keys[I - 1]) then
      Sorted := False;
  end;
  if Sorted then
    Exit;
  var ByKey := TDictionary<string, TTreeEntry>.Create;
  try
    for var I := 0 to High(Entries) do
      ByKey.AddOrSetValue(Keys[I], Entries[I]);
    TArray.Sort<string>(Keys);
    for var I := 0 to High(Entries) do
      Entries[I] := ByKey[Keys[I]];
  finally
    ByKey.Free;
  end;
end;

procedure SplitIdent(
  const Ident: string;
  out Name, Email: string;
  out Time: Int64;
  out Zone: string
);
begin
  Name := Ident;
  Email := '';
  Time := 0;
  Zone := '+0000';
  var Open := Pos('<', Ident);
  var Close := Ident.LastIndexOf('>') + 1;
  if (Open = 0) or (Close < Open) then
    Exit;
  Name := Copy(Ident, 1, Open - 1).TrimRight;
  Email := Copy(Ident, Open + 1, Close - Open - 1);
  var Rest := Copy(Ident, Close + 1, Length(Ident)).Trim.Split([' ']);
  if Length(Rest) > 0 then
    if not Int64.TryParse(Rest[0], Time) then
      Time := 0;
  if Length(Rest) > 1 then
    Zone := Rest[1];
end;

function TimeOf(const Ident: string): Int64;
begin
  Result := 0;
  var Close := Ident.LastIndexOf('> ');
  if Close < 0 then
    Exit(0);
  var Rest := Ident.Substring(Close + 2);
  var Space := Rest.IndexOf(' ');
  if Space >= 0 then
    Rest := Rest.Substring(0, Space);
  if not Int64.TryParse(Rest, Result) then
    Result := 0;
end;

// Whether the text is in the bytes at the offset
function StartsAt(const Data: TBytes; Offset: Integer; const Text: string): Boolean;
begin
  if Offset + Length(Text) > Length(Data) then
    Exit(False);
  for var I := 1 to Length(Text) do
    if Data[Offset + I - 1] <> Ord(Text[I]) then
      Exit(False);
  Result := True;
end;

function ParseCommit(const Id: TOid; const Data: TBytes): TCommit;
begin
  Result := TCommit.Create;
  Result.Id := Id;
  // The fixed part from the bytes, without making text of the names
  var At := 0;
  if StartsAt(Data, 0, 'tree ') then
  begin
    Result.Tree := TOid.FromHexBytes(Data, 5);
    At := 6 + HexSize;
  end;
  while StartsAt(Data, At, 'parent ') do
  begin
    Result.Parents := Result.Parents + [TOid.FromHexBytes(Data, At + 7)];
    Inc(At, 8 + HexSize);
  end;
  var Text := TextOf(Data, At, Length(Data) - At);
  At := 0;
  while At < Length(Text) do
  begin
    var Stop := Text.IndexOf(NewLine, At);
    if Stop < 0 then
      Stop := Length(Text);
    if Stop = At then
    begin
      Result.Message := Text.Substring(At + 1);
      Break;
    end;
    var Line := Text.Substring(At, Stop - At);
    At := Stop + 1;
    if Line.StartsWith('author ') then
      Result.Author := Line.Substring(7)
    else if Line.StartsWith('committer ') then
      Result.Committer := Line.Substring(10)
    else
      Result.Extra := Result.Extra + Line + NewLine;
  end;
  Result.Time := TimeOf(Result.Committer);
end;

function BuildCommit(
  const Tree: TOid;
  const Parents: TArray<TOid>;
  const Author, Committer, Message: string
): TBytes;
begin
  var Text := 'tree ' + Tree.ToHex + NewLine;
  for var Parent in Parents do
    Text := Text + 'parent ' + Parent.ToHex + NewLine;
  Text := Text + 'author ' + Author + NewLine + 'committer ' + Committer + NewLine;
  Result := BytesOf(Text + NewLine + Message);
end;

function ParseTag(const Data: TBytes): TTag;
begin
  Result := Default(TTag);
  var Text := TextOf(Data);
  var Split := Text.IndexOf(NewLine + NewLine);
  var Head := Text;
  if Split >= 0 then
  begin
    Head := Text.Substring(0, Split);
    Result.Message := Text.Substring(Split + 2);
  end;
  for var Line in Head.Split([NewLine]) do
    if Line.StartsWith('object ') then
      Result.Target := TOid.Parse(Line.Substring(7))
    else if Line.StartsWith('type ') then
      Result.Kind := KindFromName(Line.Substring(5))
    else if Line.StartsWith('tag ') then
      Result.Name := Line.Substring(4)
    else if Line.StartsWith('tagger ') then
      Result.Tagger := Line.Substring(7);
end;

{ TObjectStore }

constructor TObjectStore.Create(const ADirectory: string);
begin
  inherited Create;
  FDirectory := ADirectory;
  FCommits := TDictionary<TOid, TCommit>.Create;
  FTrees := TDictionary<TOid, TArray<TTreeEntry>>.Create;
  FLoose := TDictionary<Integer, TArray<TOid>>.Create;
end;

destructor TObjectStore.Destroy;
begin
  FCommits.Free;
  FTrees.Free;
  FLoose.Free;
  if FReplacements <> nil then
    FReplacements.Free;
  if FShallow <> nil then
    FShallow.Free;
  inherited Destroy;
end;

procedure TObjectStore.Reload;
begin
  FPacksLoaded := False;
  FPacks := [];
  FLoose.Clear;
end;

// The directories of `objects/info/alternates` and of those that they name
procedure CollectAlternates(const Directory: string; const Found: TVec<string>; Depth: Integer);
const
  MaxDepth = 5;
begin
  var Path := Directory + '/info/alternates';
  if (Depth > MaxDepth) or not FileExists(Path) then
    Exit;
  for var Line in ReadText(Path).Split([NewLine]) do
  begin
    var Item := Line.TrimRight([#13]);
    if (Item = '') or Item.StartsWith('#') then
      Continue;
    var Target := AbsolutePath(JoinPath(Directory, Item));
    if (Target = AbsolutePath(Directory)) or
        TArray.Contains<string>(Found.ToArray, Target) then
      Continue;
    if not DirectoryExists(Target) then
    begin
      WriteLn(
        ErrOutput,
        'error: object directory ' + Target + ' does not exist; check .git/objects/info/alternates'
      );
      Continue;
    end;
    Found.Add(Target);
    CollectAlternates(Target, Found, Depth + 1);
  end;
end;

function TObjectStore.GetAlternates: TArray<TObjectStore>;
begin
  if not FAlternatesLoaded then
  begin
    FAlternatesLoaded := True;
    FAlternates := [];
    var Found := TVec<string>.Create;
    CollectAlternates(FDirectory, Found, 0);
    if EnvVar('GIT_ALTERNATE_OBJECT_DIRECTORIES') <> '' then
      for var Item in EnvVar('GIT_ALTERNATE_OBJECT_DIRECTORIES').Split([TPath.PathSeparator]) do
        if (Item <> '') and DirectoryExists(Item) then
        begin
          Found.Add(AbsolutePath(Item));
          CollectAlternates(AbsolutePath(Item), Found, 1);
        end;
    for var Item in Found.ToArray do
      if Item <> AbsolutePath(FDirectory) then
      begin
        var Store := TObjectStore.Create(Item);
        // The list has theirs already
        Store.FAlternatesLoaded := True;
        FAlternates := FAlternates + [Store];
      end;
  end;
  Result := FAlternates;
end;

function TObjectStore.GetShallow: THashSet<TOid>;
begin
  if FShallow = nil then
  begin
    FShallow := THashSet<TOid>.Create;
    if (FShallowPath <> '') and FileExists(FShallowPath) then
      for var Line in ReadText(FShallowPath).Split([NewLine]) do
      begin
        var Id: TOid;
        if TOid.TryParse(Line.Trim, Id) then
          FShallow.Add(Id);
      end;
  end;
  Result := FShallow;
end;

function TObjectStore.IsShallow(const Id: TOid): Boolean;
begin
  Result := (FShallowPath <> '') and GetShallow.Contains(Id);
end;

function TObjectStore.ShallowIds: TArray<TOid>;
begin
  Result := GetShallow.ToArray;
  TArray.Sort<TOid>(Result);
end;

procedure TObjectStore.UpdateShallow(const Added, Removed: TArray<TOid>);
const
  Timeout = 1000;
begin
  if (Length(Added) = 0) and (Length(Removed) = 0) then
    Exit;
  var Lock := TLockFile.Create(FShallowPath, Timeout);
  // Another process may have changed it
  if FShallow <> nil then
    FShallow.Free;
  FShallow := nil;
  var Kept := GetShallow;
  for var Id in Removed do
    Kept.Remove(Id);
  for var Id in Added do
    Kept.Add(Id);
  var Lines: TArray<string> := [];
  for var Id in ShallowIds do
    Lines := Lines + [Id.ToHex];
  if Length(Lines) = 0 then
  begin
    RemoveFile(FShallowPath);
    Lock.Release;
  end
  else
    Lock.Commit(BytesOf(string.Join(NewLine, Lines) + NewLine));
  // They have other parents now
  FCommits.Clear;
end;

function TObjectStore.FetchMissing(const Ids: TArray<TOid>): Boolean;
begin
  if (Promisor = nil) or FFetching or (Length(Ids) = 0) then
    Exit(False);
  FFetching := True;
  try
    Result := Promisor.Fetch(Ids);
  finally
    FFetching := False;
  end;
  if Result then
    Reload;
end;

procedure TObjectStore.Prefetch(const Ids: TArray<TOid>);
begin
  if Promisor = nil then
    Exit;
  var Missing := TVec<TOid>.Create;
  var Seen := THashSet<TOid>.Create;
  try
    for var Id in Ids do
      if not Id.IsZero and Seen.Add(Id) and not Exists(Id) then
        Missing.Add(Id);
  finally
    Seen.Free;
  end;
  FetchMissing(Missing.ToArray);
end;

function TObjectStore.LoosePath(const Id: TOid): string;
begin
  var Hex := Id.ToHex;
  Result := FDirectory + '/' + Copy(Hex, 1, 2) + '/' + Copy(Hex, 3, HexSize);
end;

function TObjectStore.PathOfLoose(const Id: TOid): string;
begin
  Result := LoosePath(Id);
end;

function TObjectStore.GetPacks: TArray<TPack>;
begin
  if not FPacksLoaded then
  begin
    FPacksLoaded := True;
    FPacks := [];
    var Folder := FDirectory + '/pack';
    if DirectoryExists(Folder) then
      for var Entry in TFileSystem.Host.ListDirectory(Folder) do
        if Entry.Name.EndsWith('.idx') then
        begin
          var Path := Folder + '/' + Entry.Name.Substring(0, Length(Entry.Name) - 4);
          if FileExists(Path + '.pack') then
            FPacks := FPacks + [TPack.Create(Path, Self)];
        end;
  end;
  Result := FPacks;
end;

function TObjectStore.FindPacked(const Id: TOid; out Pack: TPack): Integer;
begin
  for var Candidate in GetPacks do
  begin
    var Position := Candidate.Find(Id);
    if Position >= 0 then
    begin
      Pack := Candidate;
      Exit(Position);
    end;
  end;
  Pack := nil;
  Result := -1;
end;

function TObjectStore.ExistsHere(const Id: TOid): Boolean;
begin
  var Pack: TPack;
  Result := (FindPacked(Id, Pack) >= 0) or FileExists(LoosePath(Id));
end;

function TObjectStore.Exists(const Id: TOid): Boolean;
begin
  if ExistsHere(Id) then
    Exit(True);
  for var Store in GetAlternates do
    if Store.ExistsHere(Id) then
      Exit(True);
  Result := False;
end;

procedure ParseLooseHeader(const Head: TBytes; out Kind: TObjectKind; out Size, Start: Integer);
begin
  var Stop := IndexOfByte(Head, 0, 0);
  if Stop < 0 then
    raise EPit.Create('unable to parse the header of a loose object');
  var Parts := TextOf(Head, 0, Stop).Split([' ']);
  Kind := TObjectKind.Unknown;
  Size := 0;
  if Length(Parts) = 2 then
    Kind := KindFromName(Parts[0]);
  if (Kind = TObjectKind.Unknown) or not TryStrToInt(Parts[1], Size) then
    raise EPit.Create('unable to parse the header of a loose object');
  Start := Stop + 1;
end;

function TObjectStore.TryReadLoose(const Id: TOid; out Item: TRawObject): Boolean;
const
  FirstPart = 4096;
begin
  Item := Default(TRawObject);
  var Path := LoosePath(Id);
  if not FileExists(Path) then
    Exit(False);
  try
    var Stream := TZDecompressionStream.Create(TBytesStream.Create(ReadFile(Path)));
    var Buffer: TBytes;
    SetLength(Buffer, FirstPart);
    var Got := Stream.Read(Buffer, 0, FirstPart);
    if Got < FirstPart then
      SetLength(Buffer, Got);
    var Size: Integer;
    var Start: Integer;
    ParseLooseHeader(Buffer, Item.Kind, Size, Start);
    if Got = FirstPart then
    begin
      // One byte more, which must not be there
      SetLength(Buffer, Start + Size + 1);
      if Start + Size + 1 > Got then
        Inc(Got, Stream.Read(Buffer, Got, Start + Size + 1 - Got));
    end;
    if Got <> Start + Size then
      raise EPit.CreateFmt('loose object %s is corrupt', [Id.ToHex]);
    Item.Data := Copy(Buffer, Start, Size);
  except
    on EZLibError do
      raise EPit.CreateFmt('loose object %s (stored in %s) is corrupt', [Id.ToHex, Path]);
  end;
  Result := True;
end;

function TObjectStore.TryReadHere(const Id: TOid; out Item: TRawObject): Boolean;
begin
  var Pack: TPack;
  var Position := FindPacked(Id, Pack);
  if Position >= 0 then
  begin
    Item := Pack.ReadAt(Pack.OffsetAt(Position));
    Exit(True);
  end;
  Result := TryReadLoose(Id, Item);
end;

function TObjectStore.GetIgnores: Boolean;
begin
  Result := FIgnores;
end;

procedure TObjectStore.SetIgnores(Value: Boolean);
begin
  if Value = FIgnores then
    Exit;
  FIgnores := Value;
  // What was read before may stand for something else now
  if FReplacementsLoaded and (FReplacements = nil) then
    Exit;
  FCommits.Clear;
  FTrees.Clear;
end;

function TObjectStore.Replaced(const Id: TOid): TOid;
begin
  Result := Id;
  if FIgnores then
    Exit;
  if not FReplacementsLoaded then
  begin
    FReplacementsLoaded := True;
    if Assigned(LoadReplacements) then
      FReplacements := LoadReplacements();
  end;
  if FReplacements = nil then
    Exit;
  var Other: TOid;
  var Depth := 0;
  while FReplacements.TryGetValue(Result, Other) do
  begin
    Result := Other;
    Inc(Depth);
    if Depth > 5 then
      raise EPit.CreateFmt('replace depth too high for object %s', [Id.ToHex]);
  end;
end;

function TObjectStore.TryRead(const Id: TOid; out Item: TRawObject): Boolean;
begin
  Result := TryReadStored(Replaced(Id), Item);
end;

function TObjectStore.TryReadStored(const Id: TOid; out Item: TRawObject): Boolean;
begin
  if TryReadHere(Id, Item) then
    Exit(True);
  for var Store in GetAlternates do
    if Store.TryReadHere(Id, Item) then
      Exit(True);
  if Id = EmptyTree then
  begin
    // git knows this one without storing it
    Item.Kind := TObjectKind.Tree;
    Item.Data := [];
    Exit(True);
  end;
  Result := FetchMissing([Id]) and TryReadHere(Id, Item);
end;

function TObjectStore.Read(const Id: TOid): TRawObject;
begin
  if not TryRead(Id, Result) then
    raise EPit.CreateFmt('unable to read %s', [Id.ToHex]);
end;

function TObjectStore.ReadBase(const Id: TOid): TRawObject;
begin
  if not TryReadStored(Id, Result) then
    raise EPit.CreateFmt('unable to read %s', [Id.ToHex]);
end;

function TObjectStore.ReadKind(const Id: TOid; Kind: TObjectKind): TBytes;
begin
  var Item := Read(Id);
  if Item.Kind <> Kind then
    raise EPit.CreateFmt(
      'object %s is a %s, not a %s',
      [Id.ToHex, KindNames[Item.Kind], KindNames[Kind]]
    );
  Result := Item.Data;
end;

function TObjectStore.TryHeadHere(
  const Id: TOid;
  out Kind: TObjectKind;
  out Size: Integer
): Boolean;
begin
  Kind := TObjectKind.Unknown;
  Size := 0;
  var Stored := Replaced(Id);
  var Pack: TPack;
  var Position := FindPacked(Stored, Pack);
  if Position >= 0 then
  begin
    Kind := Pack.HeadAt(Pack.OffsetAt(Position), Size);
    Exit(True);
  end;
  var Path := LoosePath(Stored);
  if FileExists(Path) then
  begin
    var Start: Integer;
    ParseLooseHeader(InflateHead(ReadFile(Path), 64), Kind, Size, Start);
    Exit(True);
  end;
  Result := False;
end;

function TObjectStore.TryHead(const Id: TOid; out Kind: TObjectKind; out Size: Integer): Boolean;
begin
  Result := TryHeadStored(Replaced(Id), Kind, Size);
end;

function TObjectStore.TryHeadStored(
  const Id: TOid;
  out Kind: TObjectKind;
  out Size: Integer
): Boolean;
begin
  if TryHeadHere(Id, Kind, Size) then
    Exit(True);
  for var Store in GetAlternates do
    if Store.TryHeadHere(Id, Kind, Size) then
      Exit(True);
  if Id = EmptyTree then
  begin
    Kind := TObjectKind.Tree;
    Exit(True);
  end;
  Result := FetchMissing([Id]) and TryHeadHere(Id, Kind, Size);
end;

function TObjectStore.Write(Kind: TObjectKind; const Data: TBytes): TOid;
begin
  Result := HashObject(Kind, Data);
  if not Exists(Result) then
    StoreLoose(Result, Kind, Data);
end;

function TObjectStore.WriteLoose(Kind: TObjectKind; const Data: TBytes): TOid;
begin
  Result := HashObject(Kind, Data);
  if not FileExists(LoosePath(Result)) then
    StoreLoose(Result, Kind, Data);
end;

procedure TObjectStore.StoreLoose(const Id: TOid; Kind: TObjectKind; const Data: TBytes);
begin
  var Path := LoosePath(Id);
  MakeDirectories(ParentOf(Path));
  var Target := TMemoryStream.Create;
  var Stream := TZCompressionStream.Create(TZCompressionLevel.zcDefault, Target);
  var Header := BytesOf(KindNames[Kind] + ' ' + Length(Data).ToString + #0);
  Stream.WriteBuffer(Header, 0, Length(Header));
  Stream.WriteBuffer(Data, 0, Length(Data));
  Stream.Close;
  WriteFile(Path, Target.ToBytes);
  SetReadOnly(Path);
  if FLoose.ContainsKey(Integer(Id.A shr 56)) then
    FLoose.Remove(Integer(Id.A shr 56));
end;

function TObjectStore.ReadLoose(const Id: TOid): TRawObject;
begin
  if not TryReadLoose(Id, Result) then
    raise EPit.CreateFmt('unable to read %s', [Id.ToHex]);
end;

function TObjectStore.ReadBlob(const Id: TOid): TBytes;
begin
  Result := ReadKind(Id, TObjectKind.Blob);
end;

function TObjectStore.ReadTree(const Id: TOid): TArray<TTreeEntry>;
begin
  if FTrees.TryGetValue(Id, Result) then
    Exit;
  Result := ParseTree(ReadKind(Id, TObjectKind.Tree));
  if FTrees.Count >= MaxTrees then
    FTrees.Clear;
  FTrees.Add(Id, Result);
end;

function TObjectStore.ReadCommit(const Id: TOid): TCommit;
begin
  if FCommits.TryGetValue(Id, Result) then
    Exit;
  Result := ParseCommit(Id, ReadKind(Id, TObjectKind.Commit));
  if (Length(Result.Parents) > 0) and IsShallow(Id) then
    Result.Parents := [];
  FCommits.Add(Id, Result);
end;

function TObjectStore.ReadTag(const Id: TOid): TTag;
begin
  Result := ParseTag(ReadKind(Id, TObjectKind.Tag));
end;

function TObjectStore.TryPeel(const Id: TOid; Kind: TObjectKind; out Peeled: TOid): Boolean;
begin
  Peeled := Id;
  Result := False;
  repeat
    var Actual: TObjectKind;
    var Size: Integer;
    if not TryHead(Peeled, Actual, Size) then
      Exit(False);
    if (Actual = Kind) or ((Kind = TObjectKind.Unknown) and (Actual <> TObjectKind.Tag)) then
      Exit(True);
    if Actual = TObjectKind.Tag then
      Peeled := ReadTag(Peeled).Target
    else if (Actual = TObjectKind.Commit) and (Kind = TObjectKind.Tree) then
      Peeled := ReadCommit(Peeled).Tree
    else
      Exit(False);
  until False;
end;

function TObjectStore.Peel(const Id: TOid; Kind: TObjectKind): TOid;
begin
  if not TryPeel(Id, Kind, Result) then
    raise EPit.CreateFmt('object %s cannot be read as a %s', [Id.ToHex, KindNames[Kind]]);
end;

function TObjectStore.FindByPrefix(const Prefix: string): TArray<TOid>;
begin
  Result := [];
  if (Length(Prefix) < 4) or (Length(Prefix) > HexSize) or not IsHex(Prefix) then
    Exit;
  var Wanted := Prefix.ToLower;
  var Folder := FDirectory + '/' + Copy(Wanted, 1, 2);
  if DirectoryExists(Folder) then
    for var Entry in TFileSystem.Host.ListDirectory(Folder) do
      if (Length(Entry.Name) = HexSize - 2) and Entry.Name.StartsWith(Copy(Wanted, 3, HexSize)) then
        Result := Result + [TOid.Parse(Copy(Wanted, 1, 2) + Entry.Name)];
  var Low := TOid.Parse(Wanted.PadRight(HexSize, '0'));
  for var Pack in GetPacks do
  begin
    var Position := Pack.LowerBound(Low);
    while (Position < Pack.Count) and Pack.IdAt(Position).ToHex.StartsWith(Wanted) do
    begin
      var Known := False;
      for var Other in Result do
        Known := Known or (Other = Pack.IdAt(Position));
      if not Known then
        Result := Result + [Pack.IdAt(Position)];
      Inc(Position);
    end;
  end;
  for var Store in GetAlternates do
    for var Id in Store.FindByPrefix(Prefix) do
      if not TArray.Contains<TOid>(Result, Id) then
        Result := Result + [Id];
end;

// How many digits two names have in common from the start
function CommonDigits(const X, Y: TOid): Integer;
begin
  Result := 0;
  var Difference := X.A xor Y.A;
  if Difference = 0 then
  begin
    Result := 16;
    Difference := X.B xor Y.B;
    if Difference = 0 then
    begin
      Result := 32;
      Difference := X.C xor Y.C;
      if Difference = 0 then
      begin
        Result := 48;
        Difference := X.D xor Y.D;
        if Difference = 0 then
          Exit(HexSize);
      end;
    end;
  end;
  while Difference shr 60 = 0 do
  begin
    Inc(Result);
    Difference := Difference shl 4;
  end;
end;

// The loose objects of one directory, read once
function TObjectStore.LooseNames(First: Integer): TArray<TOid>;
begin
  if FLoose.TryGetValue(First, Result) then
    Exit;
  Result := [];
  var Name := LowerCase(IntToHex(First, 2));
  var Folder := FDirectory + '/' + Name;
  if DirectoryExists(Folder) then
    for var Entry in TFileSystem.Host.ListDirectory(Folder) do
    begin
      var Id: TOid;
      if TOid.TryParse(Name + Entry.Name, Id) then
        Result := Result + [Id];
    end;
  FLoose.Add(First, Result);
end;

function TObjectStore.Abbreviate(const Id: TOid; MinDigits: Integer): string;
begin
  if MinDigits >= HexSize then
    Exit(Id.ToHex);
  var Digits := Max(MinDigits, 4);
  // In a pack only the neighbors can have more digits in common
  for var Pack in GetPacks do
  begin
    var Position := Pack.LowerBound(Id);
    if Position > 0 then
      Digits := Max(Digits, CommonDigits(Id, Pack.IdAt(Position - 1)) + 1);
    if (Position < Pack.Count) and (Pack.IdAt(Position) = Id) then
      Inc(Position);
    if Position < Pack.Count then
      Digits := Max(Digits, CommonDigits(Id, Pack.IdAt(Position)) + 1);
  end;
  for var Other in LooseNames(Integer(Id.A shr 56)) do
    if Other <> Id then
      Digits := Max(Digits, CommonDigits(Id, Other) + 1);
  for var Store in GetAlternates do
    Digits := Length(Store.Abbreviate(Id, Digits));
  Result := Copy(Id.ToHex, 1, Digits);
end;

function TObjectStore.LooseIds: TArray<TOid>;
begin
  var Ids := TVec<TOid>.Create;
  for var Folder in TFileSystem.Host.ListDirectory(FDirectory) do
    if (Length(Folder.Name) = 2) and IsHex(Folder.Name) then
      for var Entry in TFileSystem.Host.ListDirectory(FDirectory + '/' + Folder.Name) do
      begin
        var Id: TOid;
        if TOid.TryParse(Folder.Name + Entry.Name, Id) then
          Ids.Add(Id);
      end;
  Result := Ids.ToArray;
end;

end.
