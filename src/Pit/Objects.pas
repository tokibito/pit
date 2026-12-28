unit Pit.Objects;

// The object database: loose objects and packs, and the parsed forms of trees, commits and tags.

interface

uses
  Pit.Base,
  Pit.CommitGraph,
  Pit.MultiPack,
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

  // Goes over the entries of a tree without making records of all of them
  TTreeCursor = record
  private
    FData: TBytes;
    FStart, FNameEnd, FNext: Integer;
  public
    class function Create(const Data: TBytes): TTreeCursor; static;
    // Goes to the entry that starts there
    procedure MoveTo(Start: Integer);
    // Moves to the next entry. Returns False after the last one
    function Next: Boolean;
    function IsTree: Boolean;
    function IsSubmodule: Boolean;
    function Mode: Integer;
    function Name: string;
    function Id: TOid;
  end;

  TObjectStore = class;

  // The texts of a commit that comes from the commit graph are read when they are asked for
  TCommit = class(TRefObject)
  private
    [weak]
    FStore: TObjectStore;
    // Where Position counts; the store may have forgotten it. Nil for a commit that was read
    FGraph: TCommitGraph;
    FParents: TArray<TOid>;
    FParentsKnown: Boolean;
    FTextsKnown: Boolean;
    FAuthor, FCommitter, FExtra, FMessage: string;
    // What comes after the parents. The parts are taken out when they are asked for
    FText: string;
    FHeadersKnown, FMessageKnown: Boolean;
    procedure Load;
    procedure SplitHeaders;
    function GetParents: TArray<TOid>;
    procedure SetParents(const Value: TArray<TOid>);
    procedure Parse(const Data: TBytes);
    function GetAuthor: string;
    function GetCommitter: string;
    function GetExtra: string;
    function GetMessage: string;
  public
    Id: TOid;
    Tree: TOid;
    // Seconds of the committer
    Time: Int64;
    // Counts the commits of the store, so that walks can keep notes in arrays
    Number: Integer;
    // In the commit graph, or -1
    Position: Integer;
    // Larger than the one of every parent, or 0 while it is not known
    Generation: Int64;
    function Subject: string;
    function FirstParent: TOid;
    // The number of the parents, without looking up their names
    function ParentCount: Integer;
    property Parents: TArray<TOid> read GetParents write SetParents;
    // `Name <email> seconds zone`
    property Author: string read GetAuthor;
    property Committer: string read GetCommitter;
    // The other headers with their line breaks
    property Extra: string read GetExtra;
    property Message: string read GetMessage;
  end;

  TTag = record
    Target: TOid;
    Kind: TObjectKind;
    Name: string;
    Tagger: string;
    Message: string;
  end;

  // An entry that was looked up, or that is not there when its mode is 0
  TTreeLookup = record
    Tree: TOid;
    Entry: TTreeEntry;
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
    FMulti: TMultiPack;
    // The packs by their numbers in the multi-pack-index, and those that are not in it
    FMultiPacks: TArray<TPack>;
    FOtherPacks: TArray<TPack>;
    FIgnoresMulti: Boolean;
    FCommits: TDictionary<TOid, TCommit>;
    FCommitCount: Integer;
    FGraph: TCommitGraph;
    FUsualDigits: Integer;
    FGraphLoaded: Boolean;
    // By the position in the graph
    FGraphCommits: TArray<TCommit>;
    FGraphTest: TFunc<Boolean>;
    // The last entries that were looked up in trees, by the tree
    FLookups: TArray<TTreeLookup>;
    FTrees: TDictionary<TOid, TArray<TTreeEntry>>;
    FLoose: TDictionary<Integer, TArray<TOid>>;
    // What was written since KeepInMemory, or nil
    FMemory: TDictionary<TOid, TRawObject>;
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
    procedure LoadPacks;
    function GetGraph: TCommitGraph;
    function UsualDigits: Integer;
    function CommitAt(Position: Integer): TCommit;
  public
    // Asked for the replacements before the first object is read
    LoadReplacements: TFunc<TReplacements>;
    // Set for a partial clone
    Promisor: TPromisor;
    constructor Create(const ADirectory: string);
    destructor Destroy; override;
    // From now on objects are not stored, but this object can read them
    procedure KeepInMemory;
    // Forgets which packs there are
    procedure Reload;
    // Where the object is in Pack, or -1
    function FindPacked(const Id: TOid; out Pack: TPack): Int64;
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
    // One entry of a tree, or one below it for a path with `/`. Faster than ReadTree
    function FindInTree(const Tree: TOid; const Path: string; out Entry: TTreeEntry): Boolean;
    // Always the same object for a name
    function ReadCommit(const Id: TOid): TCommit;
    function ReadParents(const Commit: TCommit): TArray<TCommit>;
    // Forgets the commits, whose parents may have changed (shallow or replaced ones)
    procedure ForgetCommits;
    function ReadTag(const Id: TOid): TTag;
    // Follows tags to an object of the kind; any kind when it is Unknown
    function Peel(const Id: TOid; Kind: TObjectKind): TOid;
    function TryPeel(const Id: TOid; Kind: TObjectKind; out Peeled: TOid): Boolean;
    function FindByPrefix(const Prefix: string): TArray<TOid>;
    // The shortest unique name of at least 7 digits
    // 0 for as many digits as core.abbrev says or the number of objects asks for
    function Abbreviate(const Id: TOid; MinDigits: Integer = 0): string;
    // What core.abbrev says, or 0
    ShortDigits: Integer;
    function LooseIds: TArray<TOid>;
    // Fetches in one go what is going to be read, when this is a partial clone
    procedure Prefetch(const Ids: TArray<TOid>);
    function IsShallow(const Id: TOid): Boolean;
    function ShallowIds: TArray<TOid>;
    // Changes the file `shallow`, which goes away when nothing is left
    procedure UpdateShallow(const Added, Removed: TArray<TOid>);
    function PathOfLoose(const Id: TOid): string;
    // How much the object takes: of its file, or of its part of a pack
    function DiskSize(const Id: TOid): Int64;
    // The object a packed one is stored as a difference to, or zero
    function DeltaBase(const Id: TOid): TOid;
    // Whether some objects are replaced, also while that is ignored
    function HasReplacements: Boolean;
    // While this is set every object is what is stored under its name: for packs and checks
    property IgnoresReplacements: Boolean read GetIgnores write SetIgnores;
    property Directory: string read FDirectory;
    // Without those of the alternates
    property Packs: TArray<TPack> read GetPacks;
    // Whether the multi-pack-index is left alone (core.multiPackIndex)
    property IgnoresMulti: Boolean read FIgnoresMulti write FIgnoresMulti;
    // Nil when there is none
    property Multi: TMultiPack read FMulti;
    // Nil when there is none
    property Graph: TCommitGraph read GetGraph;
    // Whether the commit graph may be used: it has what the commits say, not what a shallow
    // repository makes of them. Without a test it is not used, and never with replacements.
    property GraphTest: TFunc<Boolean> write FGraphTest;
    // How many commits were read
    property CommitCount: Integer read FCommitCount;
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
// Only the time of an identity
procedure SplitTime(const Ident: string; out Time: Int64; out Zone: string);

implementation

uses
  Pit.Files,
  Pit.Platform,
  Pit.Zlib,
  Puy.Bytes,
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
  // The lines up to the first empty one, joined. Mostly there is only one
  var Text := GetMessage;
  var Stop := Text.IndexOf(NewLine);
  if Stop < 0 then
    Stop := Length(Text);
  if (Stop > 0) and ((Stop >= Length(Text) - 1) or (Text[Stop + 2] = NewLine)) then
  begin
    Result := Text.Substring(0, Stop).TrimRight;
    if Result.Trim <> '' then
      Exit;
  end;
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

{ TTreeCursor }

class function TTreeCursor.Create(const Data: TBytes): TTreeCursor;
begin
  Result := Default(TTreeCursor);
  Result.FData := Data;
end;

procedure TTreeCursor.MoveTo(Start: Integer);
begin
  FNext := Start;
  Next;
end;

function TTreeCursor.Next: Boolean;
begin
  FStart := FNext;
  if FStart >= Length(FData) then
    Exit(False);
  FNameEnd := IndexOfByte(FData, 0, FStart);
  FNext := FNameEnd + 1 + OidSize;
  if (FNameEnd < 0) or (FNext > Length(FData)) then
    raise EPit.Create('too-short tree object');
  Result := True;
end;

// The mode is 40000 for a tree, 160000 for a submodule, and starts with 10 or 12 for the others
function TTreeCursor.IsTree: Boolean;
begin
  Result := (FData[FStart] = 52) or (FData[FStart] = 48);
end;

function TTreeCursor.IsSubmodule: Boolean;
begin
  Result := (FData[FStart] = 49) and (FData[FStart + 1] = 54);
end;

function TTreeCursor.Mode: Integer;
begin
  Result := 0;
  var At := FStart;
  while FData[At] <> 32 do
  begin
    if (FData[At] < 48) or (FData[At] > 55) then
      raise EPit.Create('malformed mode in tree entry');
    Result := Result * 8 + FData[At] - 48;
    Inc(At);
  end;
end;

function TTreeCursor.Name: string;
begin
  // The mode has five digits or six
  var At := FStart + 5;
  while FData[At] <> 32 do
    Inc(At);
  Result := TextOf(FData, At + 1, FNameEnd - At - 1);
end;

function TTreeCursor.Id: TOid;
begin
  Result := TOid.FromBytes(FData, FNameEnd + 1);
end;

function ParseTree(const Data: TBytes): TArray<TTreeEntry>;
begin
  // No entry is shorter than its name of one byte and the shortest mode
  SetLength(Result, Length(Data) div (OidSize + 4) + 1);
  var Count := 0;
  var At := 0;
  var Size := Length(Data);
  while At < Size do
  begin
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
    At := IndexOfByte(Data, 0, At);
    if (At < 0) or (At + OidSize >= Size) then
      raise EPit.Create('too-short tree object');
    if Count = Length(Result) then
      SetLength(Result, 2 * Count);
    Result[Count].Mode := Mode;
    Result[Count].Name := TextOf(Data, Start, At - Start);
    Result[Count].Id := TOid.FromBytes(Data, At + 1);
    Inc(Count);
    Inc(At, 1 + OidSize);
  end;
  SetLength(Result, Count);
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

// What comes after the place of the `>`: seconds and the zone
procedure ParseTime(const Ident: string; Close: Integer; out Time: Int64; out Zone: string);
begin
  Zone := '+0000';
  var Digits := Ident.Substring(Close).Trim;
  var Space := Digits.IndexOf(' ');
  if Space >= 0 then
  begin
    Zone := Digits.Substring(Space + 1);
    Digits := Digits.Substring(0, Space);
    Space := Zone.IndexOf(' ');
    if Space >= 0 then
      Zone := Zone.Substring(0, Space);
  end;
  if not Int64.TryParse(Digits, Time) then
    Time := 0;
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
  ParseTime(Ident, Close, Time, Zone);
end;

procedure SplitTime(const Ident: string; out Time: Int64; out Zone: string);
begin
  Time := 0;
  Zone := '+0000';
  var Close := Ident.LastIndexOf('>') + 1;
  if (Close > 0) and (Ident.IndexOf('<') >= 0) and (Ident.IndexOf('<') < Close) then
    ParseTime(Ident, Close, Time, Zone);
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
  Result.Position := -1;
  Result.Parse(Data);
end;

function ParentsAt(const Graph: TCommitGraph; Position: Integer): TArray<TOid>;
begin
  var Parent := Graph.OnlyParentAt(Position);
  if Parent >= 0 then
    Exit([Graph.IdAt(Parent)]);
  var Positions := Graph.ParentsAt(Position);
  SetLength(Result, Length(Positions));
  for var I := 0 to High(Positions) do
    Result[I] := Graph.IdAt(Positions[I]);
end;

procedure TCommit.Load;
begin
  if FTextsKnown or (FStore = nil) then
    Exit;
  FTextsKnown := True;
  // What the graph has is not looked at again
  var Data := FStore.ReadKind(Id, TObjectKind.Commit);
  var Start := 6 + HexSize + ParentCount * (8 + HexSize);
  FText := TextOf(Data, Start, Length(Data) - Start);
end;

function TCommit.ParentCount: Integer;
begin
  if not FParentsKnown and (FGraph <> nil) then
    case FGraph.OnlyParentAt(Position) of
      -1: Exit(0);
      -2: ;
    else
      Exit(1);
    end;
  Result := Length(GetParents);
end;

function TCommit.GetParents: TArray<TOid>;
begin
  if not FParentsKnown then
  begin
    FParentsKnown := True;
    if FGraph <> nil then
      FParents := ParentsAt(FGraph, Position);
  end;
  Result := FParents;
end;

procedure TCommit.SetParents(const Value: TArray<TOid>);
begin
  FParentsKnown := True;
  FParents := Value;
end;

function TCommit.GetAuthor: string;
begin
  Load;
  if not FHeadersKnown and (FText.IndexOf('author ', 0, 7) = 0) then
  begin
    // The log needs no other header
    var Stop := FText.IndexOf(NewLine);
    if Stop > 0 then
      Exit(FText.Substring(7, Stop - 7));
  end;
  SplitHeaders;
  Result := FAuthor;
end;

function TCommit.GetCommitter: string;
begin
  SplitHeaders;
  Result := FCommitter;
end;

function TCommit.GetExtra: string;
begin
  SplitHeaders;
  Result := FExtra;
end;

function TCommit.GetMessage: string;
begin
  Load;
  if not FMessageKnown then
  begin
    // It starts after the first empty line
    FMessageKnown := True;
    if FText.StartsWith(NewLine) then
      FMessage := FText.Substring(1)
    else
    begin
      var Stop := FText.IndexOf(NewLine + NewLine);
      if Stop >= 0 then
        FMessage := FText.Substring(Stop + 2);
    end;
  end;
  Result := FMessage;
end;

procedure TCommit.Parse(const Data: TBytes);
begin
  FParentsKnown := True;
  FParents := nil;
  // The fixed part from the bytes, without making text of the names
  var At := 0;
  if StartsAt(Data, 0, 'tree ') then
  begin
    Tree := TOid.FromHexBytes(Data, 5);
    At := 6 + HexSize;
  end;
  while StartsAt(Data, At, 'parent ') do
  begin
    FParents := FParents + [TOid.FromHexBytes(Data, At + 7)];
    Inc(At, 8 + HexSize);
  end;
  FTextsKnown := True;
  FText := TextOf(Data, At, Length(Data) - At);
  Time := TimeOf(Committer);
end;

procedure TCommit.SplitHeaders;
begin
  Load;
  if FHeadersKnown then
    Exit;
  FHeadersKnown := True;
  var At := 0;
  while At < Length(FText) do
  begin
    var Stop := FText.IndexOf(NewLine, At);
    if Stop < 0 then
      Stop := Length(FText);
    if Stop = At then
      Break;
    if FText.IndexOf('author ', At, 7) = At then
      FAuthor := FText.Substring(At + 7, Stop - At - 7)
    else if FText.IndexOf('committer ', At, 10) = At then
      FCommitter := FText.Substring(At + 10, Stop - At - 10)
    else
      FExtra := FExtra + FText.Substring(At, Stop - At) + NewLine;
    At := Stop + 1;
  end;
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
  FMemory.Free;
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
  for var Pack in FPacks do
    Pack.Close;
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
  ForgetCommits;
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

function TObjectStore.DiskSize(const Id: TOid): Int64;
begin
  var Pack: TPack;
  var Position := FindPacked(Id, Pack);
  if Position < 0 then
    Exit(StateOf(LoosePath(Id)).Size);
  // Up to the next object, or to the checksum at the end
  var Offset := Pack.OffsetAt(Position);
  var Next := Integer(Length(Pack.Bytes) - OidSize);
  for var I := 0 to Pack.Count - 1 do
    if (Pack.OffsetAt(I) > Offset) and (Pack.OffsetAt(I) < Next) then
      Next := Pack.OffsetAt(I);
  Result := Next - Offset;
end;

function TObjectStore.DeltaBase(const Id: TOid): TOid;
begin
  Result := TOid.Zero;
  var Pack: TPack;
  var Position := FindPacked(Id, Pack);
  if Position < 0 then
    Exit;
  var Entry := Pack.ReadEntry(Pack.OffsetAt(Position));
  case Entry.EntryKind of
    TPackEntryKind.OffsetDelta: Result := Pack.IdAtOffset(Entry.BaseOffset);
    TPackEntryKind.RefDelta: Result := Entry.BaseId;
  end;
end;

function TObjectStore.PathOfLoose(const Id: TOid): string;
begin
  Result := LoosePath(Id);
end;

procedure TObjectStore.LoadPacks;
begin
  if FPacksLoaded then
    Exit;
  FPacksLoaded := True;
  FPacks := [];
  FOtherPacks := [];
  FMultiPacks := [];
  FMulti := nil;
  var Folder := FDirectory + '/pack';
  if not DirectoryExists(Folder) then
    Exit;
  var ByName := TDictionary<string, TPack>.Create;
  try
    var Entries := TFileSystem.Host.ListDirectory(Folder);
    var HasMulti := False;
    for var Entry in Entries do
      if Entry.Name.EndsWith('.pack') then
        ByName.Add(Entry.Name.Substring(0, Length(Entry.Name) - 5), nil)
      else if Entry.Name = 'multi-pack-index' then
        HasMulti := not FIgnoresMulti;
    for var Entry in Entries do
      if Entry.Name.EndsWith('.idx') then
      begin
        var Name := Entry.Name.Substring(0, Length(Entry.Name) - 4);
        if ByName.ContainsKey(Name) then
        begin
          var Pack := TPack.Create(Folder + '/' + Name, Self);
          FPacks := FPacks + [Pack];
          ByName[Name] := Pack;
        end;
      end;
    if HasMulti then
      try
        FMulti := TMultiPack.Create(Folder + '/multi-pack-index');
      except
        // The indexes of the packs have it all
        on E: EPit do
          WriteLn(ErrOutput, E.Prefix, E.Message);
      end;
    if FMulti = nil then
    begin
      FOtherPacks := FPacks;
      Exit;
    end;
    for var Name in FMulti.PackNames do
    begin
      var Pack: TPack;
      if not ByName.TryGetValue(Name, Pack) then
        Pack := nil;
      FMultiPacks := FMultiPacks + [Pack];
      if Pack <> nil then
        ByName[Name] := nil;
    end;
    for var Pack in ByName.Values do
      if Pack <> nil then
        FOtherPacks := FOtherPacks + [Pack];
  finally
    ByName.Free;
  end;
end;

function TObjectStore.GetPacks: TArray<TPack>;
begin
  LoadPacks;
  Result := FPacks;
end;

function TObjectStore.FindPacked(const Id: TOid; out Pack: TPack): Int64;
begin
  LoadPacks;
  if FMulti <> nil then
  begin
    var Position := FMulti.Find(Id);
    if Position >= 0 then
    begin
      var Number: Integer;
      FMulti.LocationOf(Position, Number, Result);
      Pack := FMultiPacks[Number];
      if Pack <> nil then
        Exit;
    end;
  end;
  for var I := 0 to High(FOtherPacks) do
  begin
    var Position := FOtherPacks[I].Find(Id);
    if Position < 0 then
      Continue;
    Pack := FOtherPacks[I];
    // The next one is probably in the same pack
    if I > 0 then
      Exchange(FOtherPacks, 0, I);
    Exit(Pack.OffsetAt(Position));
  end;
  Pack := nil;
  Result := -1;
end;

procedure TObjectStore.KeepInMemory;
begin
  if FMemory = nil then
    FMemory := TDictionary<TOid, TRawObject>.Create;
end;

function TObjectStore.ExistsHere(const Id: TOid): Boolean;
begin
  if (FMemory <> nil) and FMemory.ContainsKey(Id) then
    Exit(True);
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
  if (FMemory <> nil) and FMemory.TryGetValue(Id, Item) then
    Exit(True);
  var Pack: TPack;
  var Offset := FindPacked(Id, Pack);
  if Offset >= 0 then
  begin
    Item := Pack.ReadAt(Offset);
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
  ForgetCommits;
  FTrees.Clear;
  FLookups := nil;
end;

function TObjectStore.HasReplacements: Boolean;
begin
  if not FReplacementsLoaded then
  begin
    FReplacementsLoaded := True;
    if Assigned(LoadReplacements) then
      FReplacements := LoadReplacements();
  end;
  Result := FReplacements <> nil;
end;

function TObjectStore.Replaced(const Id: TOid): TOid;
begin
  Result := Id;
  if FIgnores then
    Exit;
  if not HasReplacements then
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
  if TryRead(Id, Result) then
    Exit;
  // Another process may have packed the objects since the packs were looked at
  Reload;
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
  var Item: TRawObject;
  if (FMemory <> nil) and FMemory.TryGetValue(Id, Item) then
  begin
    Kind := Item.Kind;
    Size := Length(Item.Data);
    Exit(True);
  end;
  var Pack: TPack;
  var Offset := FindPacked(Id, Pack);
  if Offset >= 0 then
  begin
    Kind := Pack.HeadAt(Offset, Size);
    Exit(True);
  end;
  var Path := LoosePath(Id);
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
  if Exists(Result) then
    Exit;
  if FMemory = nil then
  begin
    StoreLoose(Result, Kind, Data);
    Exit;
  end;
  var Item := Default(TRawObject);
  Item.Kind := Kind;
  Item.Data := Data;
  FMemory.Add(Result, Item);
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
  WriteFile(Path, Deflate(BytesOf(KindNames[Kind] + ' ' + Length(Data).ToString + #0) + Data));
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

// Looks for a name without making an array of all entries
function FindEntry(const Data: TBytes; const Name: string): TTreeEntry;
begin
  Result := Default(TTreeEntry);
  Result.Name := Name;
  // The name with the space before it and the zero after it. An object name could have the same
  // bytes, so that the mode in front has to be there too.
  var Wanted := BytesOf(' ' + Name + #0);
  var At := BytesIndexOf(Data, Wanted, 0);
  while At >= 0 do
  begin
    if At >= 5 then
    begin
      var First := At - 5;
      if (Data[First] <> 52) and (At >= 6) then
        Dec(First);
      var Mode := 0;
      for var I := First to At - 1 do
        if (Data[I] < 48) or (Data[I] > 55) then
        begin
          Mode := 0;
          Break;
        end
        else
          Mode := Mode * 8 + Data[I] - 48;
      case Mode of
        ModeTree, ModeFile, ModeExecutable, ModeLink, ModeSubmodule:
        begin
          Result.Mode := Mode;
          Result.Id := TOid.FromBytes(Data, At + Length(Wanted));
          Exit;
        end;
      end;
    end;
    At := BytesIndexOf(Data, Wanted, At + 1);
  end;
end;

function TObjectStore.FindInTree(
  const Tree: TOid;
  const Path: string;
  out Entry: TTreeEntry
): Boolean;
const
  LookupCount = 1024;
begin
  Result := False;
  Entry := Default(TTreeEntry);
  if FLookups = nil then
    SetLength(FLookups, LookupCount);
  var Current := Tree;
  var Start := 0;
  while True do
  begin
    var Slash := Path.IndexOf('/', Start);
    var Stop := Slash;
    if Slash < 0 then
      Stop := Length(Path);
    var Name := Path.Substring(Start, Stop - Start);
    // The tree of a commit is looked at again for the next one
    var Slot := Integer(Current.A and (LookupCount - 1));
    if (FLookups[Slot].Tree = Current) and (FLookups[Slot].Entry.Name = Name) then
      Entry := FLookups[Slot].Entry
    else
    begin
      Entry := FindEntry(ReadKind(Current, TObjectKind.Tree), Name);
      FLookups[Slot].Tree := Current;
      FLookups[Slot].Entry := Entry;
    end;
    if Entry.Mode = 0 then
      Exit(False);
    if Slash < 0 then
      Exit(True);
    if Entry.Mode <> ModeTree then
    begin
      Entry := Default(TTreeEntry);
      Exit(False);
    end;
    Current := Entry.Id;
    Start := Slash + 1;
  end;
end;

function TObjectStore.GetGraph: TCommitGraph;
begin
  if not FGraphLoaded then
  begin
    FGraphLoaded := True;
    // It has what the commits say themselves
    if (FIgnores or not HasReplacements) and Assigned(FGraphTest) and FGraphTest() then
      FGraph := LoadCommitGraph(FDirectory);
    if FGraph <> nil then
      SetLength(FGraphCommits, FGraph.Count);
  end;
  Result := FGraph;
end;

function TObjectStore.CommitAt(Position: Integer): TCommit;
begin
  Result := FGraphCommits[Position];
  if Result <> nil then
    Exit;
  Result := TCommit.Create;
  Result.FStore := Self;
  Result.FGraph := FGraph;
  Result.Position := Position;
  Result.Number := FCommitCount;
  FGraph.LoadAt(Position, Result.Id, Result.Tree, Result.Time, Result.Generation);
  Inc(FCommitCount);
  FGraphCommits[Position] := Result;
end;

function TObjectStore.ReadCommit(const Id: TOid): TCommit;
begin
  if FCommits.TryGetValue(Id, Result) then
    Exit;
  if GetGraph <> nil then
  begin
    var Position := FGraph.Find(Id);
    if Position >= 0 then
      Exit(CommitAt(Position));
  end;
  Result := ParseCommit(Id, ReadKind(Id, TObjectKind.Commit));
  Result.Number := FCommitCount;
  Inc(FCommitCount);
  if (Length(Result.Parents) > 0) and IsShallow(Id) then
    Result.Parents := [];
  FCommits.Add(Id, Result);
end;

function TObjectStore.ReadParents(const Commit: TCommit): TArray<TCommit>;
begin
  if (Commit.FGraph <> nil) and (Commit.FGraph = FGraph) then
  begin
    var Parent := FGraph.OnlyParentAt(Commit.Position);
    if Parent >= 0 then
      Exit([CommitAt(Parent)]);
    if Parent = -1 then
      Exit([]);
    var Positions := FGraph.ParentsAt(Commit.Position);
    SetLength(Result, Length(Positions));
    for var I := 0 to High(Positions) do
      Result[I] := CommitAt(Positions[I]);
    Exit;
  end;
  SetLength(Result, Length(Commit.Parents));
  for var I := 0 to High(Result) do
    Result[I] := ReadCommit(Commit.Parents[I]);
end;

procedure TObjectStore.ForgetCommits;
begin
  FCommits.Clear;
  FGraph := nil;
  FGraphCommits := nil;
  FGraphLoaded := False;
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

function TObjectStore.UsualDigits: Integer;
begin
  if ShortDigits > 0 then
    Exit(ShortDigits);
  if FUsualDigits = 0 then
  begin
    // Half of the bits that count the objects in packs, so that two of them hardly get the same
    var Count: Int64 := 0;
    for var Pack in GetPacks do
      Inc(Count, Pack.Count);
    var Bits := 0;
    while Count > 0 do
    begin
      Inc(Bits);
      Count := Count shr 1;
    end;
    FUsualDigits := Max(7, (Bits + 1) div 2);
  end;
  Result := FUsualDigits;
end;

function TObjectStore.Abbreviate(const Id: TOid; MinDigits: Integer): string;
begin
  if MinDigits <= 0 then
    MinDigits := UsualDigits;
  if MinDigits >= HexSize then
    Exit(Id.ToHex);
  var Digits := Max(MinDigits, 4);
  // In a pack only the neighbors can have more digits in common
  for var Pack in GetPacks do
  begin
    var Position := Pack.LowerBound(Id);
    if (Digits >= 7) and not Pack.HasAlike(Position, Id) then
      Continue;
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
