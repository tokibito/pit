unit Pit.Refs;

// References, packed-refs and the reflog (gitrepository-layout, git-pack-refs, git-reflog).

interface

uses
  Pit.Base,
  Pit.Config,
  Pit.Oid,
  System.Generics.Collections,
  System.SysUtils;

type
  TRef = record
    Name: string;
    Id: TOid;
  end;

  TReflogEntry = record
    OldId: TOid;
    NewId: TOid;
    // `Name <email> seconds zone`
    Who: string;
    Message: string;
  end;

  // The identity written to the reflog
  TWhoAmI = reference to function: string;

  TRefStore = class(TRefObject)
  private
    FDirectory: string;
    FConfig: TConfig;
    FWho: TWhoAmI;
    FPacked: TDictionary<string, TOid>;
    FPeeled: TDictionary<string, TOid>;
    FPackedLoaded: Boolean;
    procedure LoadPacked;
    procedure SavePacked;
    procedure Collect(const Name: string; const Names: THashSet<string>);
    procedure CheckConflict(const Name: string);
    procedure WriteLog(const Name: string; const OldId, NewId: TOid; const Message: string);
    function ShouldLog(const Name: string): Boolean;
    procedure WriteLoose(const Name, Contents: string);
  public
    constructor Create(const ADirectory: string; const AConfig: TConfig; const AWho: TWhoAmI);
    destructor Destroy; override;
    // The target of a symbolic reference, or an empty string
    function SymbolicTarget(const Name: string): string;
    // Follows symbolic references to the name that has, or would get, the object
    function FinalName(const Name: string): string;
    function TryRead(const Name: string; out Id: TOid): Boolean;
    function Exists(const Name: string): Boolean;
    // The references below Prefix in order, without HEAD
    function List(const Prefix: string = 'refs/'): TArray<TRef>;
    // Sets Name, or what it stands for, and writes the logs
    procedure Update(const Name: string; const NewId: TOid; const Message: string);
    // As Update, for a symbolic reference itself (a detached HEAD)
    procedure UpdateDirect(const Name: string; const NewId: TOid; const Message: string);
    // Only writes the value
    procedure SetDirect(const Name: string; const NewId: TOid);
    procedure SetSymbolic(const Name, Target: string);
    procedure Delete(const Name: string);
    procedure Rename(const OldName, NewName, Message: string);
    function ReadLog(const Name: string): TArray<TReflogEntry>;
    function HasLog(const Name: string): Boolean;
    procedure RewriteLog(const Name: string; const Entries: TArray<TReflogEntry>);
    procedure LogOnly(const Name: string; const OldId, NewId: TOid; const Message: string);
    // Moves all loose references to packed-refs. Peel gives the target of a tag, or zero
    procedure PackAll(const Peel: TFunc<TOid, TOid>);
    // Adds references to packed-refs without logs, for a new clone
    procedure StorePacked(const Items: TArray<TRef>);
    // HEAD: the full name of the branch, or an empty string when it is detached
    function HeadBranch: string;
  end;

// The rules of git-check-ref-format
function IsValidRefName(const Name: string): Boolean;
// A name without refs/heads/, refs/tags/ or refs/remotes/
function ShortRefName(const Name: string): string;

implementation

uses
  Pit.Files,
  System.Classes;

const
  ShortPrefixes: array[0..2] of string = ('refs/heads/', 'refs/tags/', 'refs/remotes/');

function IsValidRefName(const Name: string): Boolean;
begin
  Result := False;
  if (Name = '') or (Name = '@') or Name.EndsWith('/') or Name.EndsWith('.') or
      Name.Contains('..') or Name.Contains('@{') or Name.Contains('//') then
    Exit;
  for var C in Name do
    if (C <= ' ') or (C = #127) or (Pos(C, '~^:?*[\') > 0) then
      Exit;
  for var Part in Name.Split(['/']) do
    if (Part = '') or Part.StartsWith('.') or Part.EndsWith('.lock') then
      Exit;
  Result := True;
end;

function ShortRefName(const Name: string): string;
begin
  for var Prefix in ShortPrefixes do
    if Name.StartsWith(Prefix) then
      Exit(Name.Substring(Length(Prefix)));
  Result := Name;
end;

// One space for each run of white space, and none at the ends
function SqueezeSpaces(const Text: string): string;
begin
  Result := '';
  for var Word in Text.Replace(NewLine, ' ').Replace(#9, ' ').Split([' ']) do
    if Word <> '' then
    begin
      if Result <> '' then
        Result := Result + ' ';
      Result := Result + Word;
    end;
end;

{ TRefStore }

constructor TRefStore.Create(const ADirectory: string; const AConfig: TConfig; const AWho: TWhoAmI);
begin
  inherited Create;
  FDirectory := ADirectory;
  FConfig := AConfig;
  FWho := AWho;
  FPacked := TDictionary<string, TOid>.Create;
  FPeeled := TDictionary<string, TOid>.Create;
end;

destructor TRefStore.Destroy;
begin
  FPacked.Free;
  FPeeled.Free;
  inherited Destroy;
end;

procedure TRefStore.LoadPacked;
begin
  if FPackedLoaded then
    Exit;
  FPackedLoaded := True;
  FPacked.Clear;
  FPeeled.Clear;
  var Path := FDirectory + '/packed-refs';
  if not FileExists(Path) then
    Exit;
  var Last := '';
  for var Line in Chomp(ReadText(Path)).Split([NewLine]) do
  begin
    if (Line = '') or Line.StartsWith('#') then
      Continue;
    if Line.StartsWith('^') then
    begin
      if Last <> '' then
        FPeeled.AddOrSetValue(Last, TOid.Parse(Line.Substring(1, 40)));
      Continue;
    end;
    Last := Line.Substring(41);
    FPacked.AddOrSetValue(Last, TOid.Parse(Line.Substring(0, 40)));
  end;
end;

procedure TRefStore.SavePacked;
begin
  var Names := FPacked.Keys.ToArray;
  TArray.Sort<string>(Names);
  var Target := TStringBuilder.Create;
  try
    Target.Append('# pack-refs with: peeled fully-peeled sorted ' + NewLine);
    for var Name in Names do
    begin
      Target.Append(FPacked[Name].ToHex + ' ' + Name + NewLine);
      var Peeled: TOid;
      if FPeeled.TryGetValue(Name, Peeled) then
        Target.Append('^' + Peeled.ToHex + NewLine);
    end;
    TLockFile.Create(FDirectory + '/packed-refs').Commit(BytesOf(Target.ToString));
  finally
    Target.Free;
  end;
end;

function TRefStore.SymbolicTarget(const Name: string): string;
begin
  Result := '';
  var Path := FDirectory + '/' + Name;
  if not FileExists(Path) then
    Exit;
  var Text := ReadText(Path).Trim;
  if Text.StartsWith('ref:') then
    Result := Text.Substring(4).Trim;
end;

function TRefStore.FinalName(const Name: string): string;
begin
  Result := Name;
  for var Depth := 1 to 5 do
  begin
    var Target := SymbolicTarget(Result);
    if Target = '' then
      Exit;
    Result := Target;
  end;
  raise EPit.CreateFmt('too many levels of symbolic references: %s', [Name]);
end;

function TRefStore.TryRead(const Name: string; out Id: TOid): Boolean;
begin
  Id := TOid.Zero;
  var Final := FinalName(Name);
  var Path := FDirectory + '/' + Final;
  if FileExists(Path) then
    Exit(TOid.TryParse(ReadText(Path).Trim, Id));
  LoadPacked;
  Result := FPacked.TryGetValue(Final, Id);
end;

function TRefStore.Exists(const Name: string): Boolean;
begin
  var Id: TOid;
  Result := TryRead(Name, Id);
end;

procedure TRefStore.Collect(const Name: string; const Names: THashSet<string>);
begin
  for var Entry in TFileSystem.Host.ListDirectory(FDirectory + '/' + Name) do
    if Entry.Kind = TFileKind.fkDirectory then
      Collect(Name + '/' + Entry.Name, Names)
    else if not Entry.Name.EndsWith('.lock') then
      Names.Add(Name + '/' + Entry.Name);
end;

function TRefStore.List(const Prefix: string): TArray<TRef>;
begin
  LoadPacked;
  var Names := THashSet<string>.Create;
  var Found := TVec<TRef>.Create;
  try
    var Folder := Copy(Prefix, 1, Prefix.LastIndexOf('/'));
    if DirectoryExists(FDirectory + '/' + Folder) then
      Collect(Folder, Names);
    for var Name in FPacked.Keys do
      Names.Add(Name);
    var Sorted := Names.ToArray;
    TArray.Sort<string>(Sorted);
    for var Name in Sorted do
    begin
      var Item := Default(TRef);
      Item.Name := Name;
      if Name.StartsWith(Prefix) and TryRead(Name, Item.Id) then
        Found.Add(Item);
    end;
  finally
    Names.Free;
  end;
  Result := Found.ToArray;
end;

procedure TRefStore.CheckConflict(const Name: string);
begin
  if Exists(Name) then
    Exit;
  // A reference cannot be both a file and a directory
  var Parent := ParentOf(Name);
  while Pos('/', Parent) > 0 do
  begin
    if Exists(Parent) then
      raise EPit.CreateFmt(
        'cannot lock ref ''%s'': ''%s'' exists; cannot create ''%s''',
        [Name, Parent, Name]
      );
    Parent := ParentOf(Parent);
  end;
  for var Other in List(Name + '/') do
    raise EPit.CreateFmt(
      'cannot lock ref ''%s'': ''%s'' exists; cannot create ''%s''',
      [Name, Other.Name, Name]
    );
end;

procedure TRefStore.WriteLoose(const Name, Contents: string);
begin
  var Path := FDirectory + '/' + Name;
  // Empty directories may be left where the file goes
  if DirectoryExists(Path) then
    RemoveTree(Path);
  TLockFile.Create(Path).Commit(BytesOf(Contents + NewLine));
end;

function TRefStore.ShouldLog(const Name: string): Boolean;
begin
  if FileExists(FDirectory + '/logs/' + Name) then
    Exit(True);
  var Setting := FConfig.Get('core.logallrefupdates', '');
  if Setting = '' then
    Result := not FConfig.GetBool('core.bare', False)
  else if Setting.ToLower = 'always' then
    Exit(True)
  else if not ParseConfigBool(Setting, Result) then
    Result := False;
  Result := Result and
      ((Name = 'HEAD') or Name.StartsWith('refs/heads/') or
      Name.StartsWith('refs/remotes/') or Name.StartsWith('refs/notes/'));
end;

procedure TRefStore.WriteLog(const Name: string; const OldId, NewId: TOid; const Message: string);
begin
  if not ShouldLog(Name) then
    Exit;
  var Line := OldId.ToHex + ' ' + NewId.ToHex + ' ' + FWho();
  var Text := SqueezeSpaces(Message);
  if Text <> '' then
    Line := Line + #9 + Text;
  var Path := FDirectory + '/logs/' + Name;
  if DirectoryExists(Path) then
    RemoveTree(Path);
  MakeDirectories(ParentOf(Path));
  AppendText(Path, Line + NewLine);
end;

procedure TRefStore.LogOnly(const Name: string; const OldId, NewId: TOid; const Message: string);
begin
  WriteLog(Name, OldId, NewId, Message);
end;

procedure TRefStore.Update(const Name: string; const NewId: TOid; const Message: string);
begin
  var Final := FinalName(Name);
  var OldId: TOid;
  if not TryRead(Final, OldId) then
    OldId := TOid.Zero;
  CheckConflict(Final);
  if OldId <> NewId then
    WriteLoose(Final, NewId.ToHex);
  // HEAD gets an entry too when its branch moves
  if (Final <> Name) or (FinalName('HEAD') = Final) and (Name <> 'HEAD') then
  begin
    if OldId <> NewId then
      WriteLog(Final, OldId, NewId, Message);
    if Final <> Name then
      WriteLog(Name, OldId, NewId, Message)
    else
      WriteLog('HEAD', OldId, NewId, Message);
  end
  else if OldId <> NewId then
    WriteLog(Final, OldId, NewId, Message);
end;

procedure TRefStore.UpdateDirect(const Name: string; const NewId: TOid; const Message: string);
begin
  var OldId: TOid;
  if not TryRead(Name, OldId) then
    OldId := TOid.Zero;
  WriteLoose(Name, NewId.ToHex);
  if Message <> '' then
    WriteLog(Name, OldId, NewId, Message);
end;

procedure TRefStore.SetDirect(const Name: string; const NewId: TOid);
begin
  WriteLoose(Name, NewId.ToHex);
end;

procedure TRefStore.SetSymbolic(const Name, Target: string);
begin
  WriteLoose(Name, 'ref: ' + Target);
end;

procedure TRefStore.Delete(const Name: string);
begin
  LoadPacked;
  if FPacked.ContainsKey(Name) then
  begin
    FPacked.Remove(Name);
    FPeeled.Remove(Name);
    SavePacked;
  end;
  RemoveFile(FDirectory + '/' + Name);
  RemoveEmptyDirectories(ParentOf(FDirectory + '/' + Name), FDirectory + '/refs/heads');
  RemoveFile(FDirectory + '/logs/' + Name);
  RemoveEmptyDirectories(ParentOf(FDirectory + '/logs/' + Name), FDirectory + '/logs/refs/heads');
end;

procedure TRefStore.Rename(const OldName, NewName, Message: string);
begin
  var Id: TOid;
  if not TryRead(OldName, Id) then
    raise EPit.CreateFmt('no such ref: %s', [OldName]);
  var Entries := ReadLog(OldName);
  var HadLog := HasLog(OldName);
  Delete(OldName);
  CheckConflict(NewName);
  WriteLoose(NewName, Id.ToHex);
  if HadLog then
    RewriteLog(NewName, Entries);
  WriteLog(NewName, Id, Id, Message);
end;

function TRefStore.HasLog(const Name: string): Boolean;
begin
  Result := FileExists(FDirectory + '/logs/' + Name);
end;

function TRefStore.ReadLog(const Name: string): TArray<TReflogEntry>;
begin
  var Path := FDirectory + '/logs/' + Name;
  if not FileExists(Path) then
    Exit([]);
  var Entries := TVec<TReflogEntry>.Create;
  for var Line in Chomp(ReadText(Path)).Split([NewLine]) do
  begin
    if Length(Line) < 82 then
      Continue;
    var Entry := Default(TReflogEntry);
    Entry.OldId := TOid.Parse(Line.Substring(0, 40));
    Entry.NewId := TOid.Parse(Line.Substring(41, 40));
    var Rest := Line.Substring(82);
    var Tab := Rest.IndexOf(#9);
    if Tab >= 0 then
    begin
      Entry.Who := Rest.Substring(0, Tab);
      Entry.Message := Rest.Substring(Tab + 1);
    end
    else
      Entry.Who := Rest;
    Entries.Add(Entry);
  end;
  Result := Entries.ToArray;
end;

procedure TRefStore.RewriteLog(const Name: string; const Entries: TArray<TReflogEntry>);
begin
  var Target := TByteBuilder.Create;
  for var Entry in Entries do
  begin
    Target.AddText(Entry.OldId.ToHex + ' ' + Entry.NewId.ToHex + ' ' + Entry.Who);
    if Entry.Message <> '' then
      Target.AddText(#9 + Entry.Message);
    Target.AddText(NewLine);
  end;
  var Path := FDirectory + '/logs/' + Name;
  MakeDirectories(ParentOf(Path));
  WriteFile(Path, Target.ToBytes);
end;

procedure TRefStore.PackAll(const Peel: TFunc<TOid, TOid>);
begin
  LoadPacked;
  var Loose := THashSet<string>.Create;
  try
    if DirectoryExists(FDirectory + '/refs') then
      Collect('refs', Loose);
    for var Name in Loose.ToArray do
    begin
      var Id: TOid;
      if (SymbolicTarget(Name) <> '') or not TryRead(Name, Id) then
        Loose.Remove(Name)
      else
        FPacked.AddOrSetValue(Name, Id);
    end;
    for var Name in FPacked.Keys.ToArray do
    begin
      var Target := Peel(FPacked[Name]);
      if Target.IsZero then
        FPeeled.Remove(Name)
      else
        FPeeled.AddOrSetValue(Name, Target);
    end;
    if FPacked.Count > 0 then
      SavePacked;
    for var Name in Loose do
    begin
      RemoveFile(FDirectory + '/' + Name);
      for var Top in ShortPrefixes do
        if Name.StartsWith(Top) then
          RemoveEmptyDirectories(
            ParentOf(FDirectory + '/' + Name),
            FDirectory + '/' + ParentOf(Top)
          );
    end;
  finally
    Loose.Free;
  end;
end;

procedure TRefStore.StorePacked(const Items: TArray<TRef>);
begin
  LoadPacked;
  for var Item in Items do
    FPacked.AddOrSetValue(Item.Name, Item.Id);
  if Length(Items) > 0 then
    SavePacked;
end;

function TRefStore.HeadBranch: string;
begin
  Result := SymbolicTarget('HEAD');
end;

end.
