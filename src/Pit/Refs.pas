unit Pit.Refs;

// References, packed-refs and the reflog (gitrepository-layout, git-pack-refs, git-reflog).

interface

uses
  Pit.Base,
  Pit.Config,
  Pit.Files,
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

  // Told about each change of references: State is `prepared` or `committed`, and Lines are
  // `OLD NEW NAME`. The change is not made when it returns False for `prepared`.
  TRefTransaction = reference to function(const State, Lines: string): Boolean;

  TRefStore = class(TRefObject)
  private
    FDirectory: string;
    FConfig: TConfig;
    FWho: TWhoAmI;
    FPacked: TDictionary<string, TOid>;
    FPeeled: TDictionary<string, TOid>;
    FPackedLoaded: Boolean;
    // Of packed-refs when it was read
    FPackedState: TFileState;
    // Reads packed-refs unless it is still as it was read last
    procedure LoadPacked;
    procedure SavePacked(const Lock: TLockFile);
    // What is read while the lock is held cannot be changed by others until it is given back.
    // Whoever needs both locks takes the one of the reference first.
    function LockRef(const Name: string): TLockFile;
    function LockPacked: TLockFile;
    // Checks that a locked reference has the value, which is zero when it may not exist
    procedure Expect(const Name: string; const OldId: TOid);
    // Writes a locked reference and gives its lock back
    procedure CommitRef(const Lock: TLockFile; const Name, Contents: string);
    function TryReadFile(const Name: string; out Text: string): Boolean;
    procedure DoUpdate(
      const Name: string;
      const NewId: TOid;
      const Message: string;
      MustMatch: Boolean;
      const Expected: TOid
    );
    procedure DoUpdateDirect(
      const Name: string;
      const NewId: TOid;
      const Message: string;
      MustMatch: Boolean;
      const Expected: TOid
    );
    procedure DoDelete(const Name: string; MustMatch: Boolean; const Expected: TOid);
    procedure Collect(const Name: string; const Names: THashSet<string>);
    procedure CheckConflict(const Name: string);
    // The reference has to be locked
    procedure WriteLog(const Name: string; const OldId, NewId: TOid; const Message: string);
    procedure SaveLog(const Name: string; const Entries: TArray<TReflogEntry>);
    function ShouldLog(const Name: string): Boolean;
    procedure WriteLoose(const Name, Contents: string);
    procedure Announce(const Lines: string);
  public
    OnTransaction: TRefTransaction;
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
    // The methods with From only make the change when the reference still has the value OldId, or
    // still does not exist when that is zero. They are for changes that are based on the value.

    // Sets Name, or what it stands for, and writes the logs
    procedure Update(const Name: string; const NewId: TOid; const Message: string);
    procedure UpdateFrom(const Name: string; const OldId, NewId: TOid; const Message: string);
    // As Update, for a symbolic reference itself (a detached HEAD)
    procedure UpdateDirect(const Name: string; const NewId: TOid; const Message: string);
    procedure UpdateDirectFrom(
      const Name: string;
      const OldId, NewId: TOid;
      const Message: string
    );
    // Only writes the value
    procedure SetDirect(const Name: string; const NewId: TOid);
    procedure SetSymbolic(const Name, Target: string);
    procedure Delete(const Name: string);
    procedure DeleteFrom(const Name: string; const OldId: TOid);
    procedure Rename(const OldName, NewName, Message: string);
    function ReadLog(const Name: string): TArray<TReflogEntry>;
    function HasLog(const Name: string): Boolean;
    // Replaces the entries that were read before. Those that others have added since are kept.
    procedure RewriteLog(const Name: string; const OldEntries, NewEntries: TArray<TReflogEntry>);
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
  var Path := FDirectory + '/packed-refs';
  var State := StateOf(Path);
  if FPackedLoaded and (State.Exists = FPackedState.Exists) and
      (State.Inode = FPackedState.Inode) and (State.Size = FPackedState.Size) and
      (State.Modified = FPackedState.Modified) then
    Exit;
  FPackedLoaded := True;
  FPackedState := State;
  FPacked.Clear;
  FPeeled.Clear;
  if not State.Exists then
    Exit;
  var Last := '';
  for var Line in Chomp(ReadText(Path)).Split([NewLine]) do
  begin
    if (Line = '') or Line.StartsWith('#') then
      Continue;
    if Line.StartsWith('^') then
    begin
      if Last <> '' then
        FPeeled.AddOrSetValue(Last, TOid.Parse(Line.Substring(1, HexSize)));
      Continue;
    end;
    Last := Line.Substring(HexSize + 1);
    FPacked.AddOrSetValue(Last, TOid.Parse(Line.Substring(0, HexSize)));
  end;
end;

procedure TRefStore.SavePacked(const Lock: TLockFile);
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
    Lock.Replace(BytesOf(Target.ToString));
    FPackedState := StateOf(FDirectory + '/packed-refs');
  finally
    Target.Free;
  end;
end;

function TRefStore.LockRef(const Name: string): TLockFile;
begin
  // The defaults are those of git
  Result := TLockFile.Create(
    FDirectory + '/' + Name,
    FConfig.GetInt('core.filesreflocktimeout', 100)
  );
end;

function TRefStore.LockPacked: TLockFile;
begin
  Result := TLockFile.Create(
    FDirectory + '/packed-refs',
    FConfig.GetInt('core.packedrefstimeout', 1000)
  );
end;

procedure TRefStore.Expect(const Name: string; const OldId: TOid);
begin
  var Current: TOid;
  if not TryRead(Name, Current) then
    Current := TOid.Zero;
  if Current = OldId then
    Exit;
  if OldId.IsZero then
    raise EPit.CreateFmt('cannot lock ref ''%s'': reference already exists', [Name]);
  if Current.IsZero then
    raise EPit.CreateFmt(
      'cannot lock ref ''%s'': unable to resolve reference ''%s''',
      [Name, Name]
    );
  raise EPit.CreateFmt(
    'cannot lock ref ''%s'': is at %s but expected %s',
    [Name, Current.ToHex, OldId.ToHex]
  );
end;

// Another process can delete the file at any time, also to move it to packed-refs
function TRefStore.TryReadFile(const Name: string; out Text: string): Boolean;
begin
  Text := '';
  var Path := FDirectory + '/' + Name;
  if not FileExists(Path) then
    Exit(False);
  try
    Text := ReadText(Path).Trim;
  except
    on E: EInOutError do
    begin
      if FileExists(Path) then
        raise;
      Exit(False);
    end;
  end;
  Result := True;
end;

function TRefStore.SymbolicTarget(const Name: string): string;
begin
  Result := '';
  var Text: string;
  if TryReadFile(Name, Text) and Text.StartsWith('ref:') then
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
  var Text: string;
  if TryReadFile(Final, Text) then
    Exit(TOid.TryParse(Text, Id));
  // After the file: a reference that is being packed is in one of the two at any time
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
  try
    for var Entry in TFileSystem.Host.ListDirectory(FDirectory + '/' + Name) do
      if Entry.Kind = TFileKind.fkDirectory then
        Collect(Name + '/' + Entry.Name, Names)
      else if not Entry.Name.EndsWith('.lock') then
        Names.Add(Name + '/' + Entry.Name);
  except
    on EInOutError do
      // Another process may have removed the directory because it was empty
      if DirectoryExists(FDirectory + '/' + Name) then
        raise;
  end;
end;

function TRefStore.List(const Prefix: string): TArray<TRef>;
begin
  var Names := THashSet<string>.Create;
  var Found := TVec<TRef>.Create;
  try
    var Folder := Copy(Prefix, 1, Prefix.LastIndexOf('/'));
    if DirectoryExists(FDirectory + '/' + Folder) then
      Collect(Folder, Names);
    // After the files, as in TryRead
    LoadPacked;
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

procedure TRefStore.CommitRef(const Lock: TLockFile; const Name, Contents: string);
begin
  var Path := FDirectory + '/' + Name;
  // Empty directories may be left where the file goes
  if DirectoryExists(Path) then
    RemoveEmptyTree(Path);
  Lock.Commit(BytesOf(Contents + NewLine));
end;

// Before a change, with the locks taken
procedure TRefStore.Announce(const Lines: string);
begin
  if Assigned(OnTransaction) and not OnTransaction('prepared', Lines) then
  begin
    OnTransaction('aborted', Lines);
    raise EPit.Create('ref updates aborted by hook');
  end;
end;

procedure TRefStore.WriteLoose(const Name, Contents: string);
begin
  CommitRef(LockRef(Name), Name, Contents);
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
  var Lock := LockRef(Name);
  WriteLog(Name, OldId, NewId, Message);
  Lock.Release;
end;

procedure TRefStore.DoUpdate(
  const Name: string;
  const NewId: TOid;
  const Message: string;
  MustMatch: Boolean;
  const Expected: TOid
);
begin
  var Final := FinalName(Name);
  CheckConflict(Final);
  var Lock := LockRef(Final);
  // HEAD gets an entry too when its branch moves
  var Other := '';
  if Final <> Name then
    Other := Name
  else if (Name <> 'HEAD') and (FinalName('HEAD') = Final) then
    Other := 'HEAD';
  // Both locks before the first change
  var OtherLock: TLockFile := nil;
  if Other <> '' then
    OtherLock := LockRef(Other);
  if FinalName(Name) <> Final then
    raise EPit.CreateFmt('cannot lock ref ''%s'': it no longer stands for ''%s''', [Name, Final]);
  if MustMatch then
    Expect(Name, Expected);
  var OldId: TOid;
  if not TryRead(Final, OldId) then
    OldId := TOid.Zero;
  // The old value is only known to those who have asked for it
  var Lines := NewId.ToHex + ' ' + Final + NewLine;
  if MustMatch then
    Lines := OldId.ToHex + ' ' + Lines
  else
    Lines := TOid.Zero.ToHex + ' ' + Lines;
  if (Name = 'HEAD') and (Final <> Name) then
    Lines := Lines.Replace(' ' + Final, ' HEAD') + Lines;
  Announce(Lines);
  // The logs first, so that their entries are in the order of the changes
  if OldId <> NewId then
    WriteLog(Final, OldId, NewId, Message);
  if Other <> '' then
  begin
    WriteLog(Other, OldId, NewId, Message);
    OtherLock.Release;
  end;
  if OldId <> NewId then
    CommitRef(Lock, Final, NewId.ToHex)
  else
    Lock.Release;
  if Assigned(OnTransaction) then
    OnTransaction('committed', Lines);
end;

procedure TRefStore.Update(const Name: string; const NewId: TOid; const Message: string);
begin
  DoUpdate(Name, NewId, Message, False, TOid.Zero);
end;

procedure TRefStore.UpdateFrom(
  const Name: string;
  const OldId, NewId: TOid;
  const Message: string
);
begin
  DoUpdate(Name, NewId, Message, True, OldId);
end;

procedure TRefStore.DoUpdateDirect(
  const Name: string;
  const NewId: TOid;
  const Message: string;
  MustMatch: Boolean;
  const Expected: TOid
);
begin
  var Lock := LockRef(Name);
  if MustMatch then
    Expect(Name, Expected);
  var OldId: TOid;
  if not TryRead(Name, OldId) then
    OldId := TOid.Zero;
  var Lines := NewId.ToHex + ' ' + Name + NewLine;
  if MustMatch or (Name = 'ORIG_HEAD') or (Name = 'HEAD') then
    Lines := OldId.ToHex + ' ' + Lines
  else
    Lines := TOid.Zero.ToHex + ' ' + Lines;
  Announce(Lines);
  if Message <> '' then
    WriteLog(Name, OldId, NewId, Message);
  CommitRef(Lock, Name, NewId.ToHex);
  if Assigned(OnTransaction) then
    OnTransaction('committed', Lines);
end;

procedure TRefStore.UpdateDirect(const Name: string; const NewId: TOid; const Message: string);
begin
  DoUpdateDirect(Name, NewId, Message, False, TOid.Zero);
end;

procedure TRefStore.UpdateDirectFrom(
  const Name: string;
  const OldId, NewId: TOid;
  const Message: string
);
begin
  DoUpdateDirect(Name, NewId, Message, True, OldId);
end;

procedure TRefStore.SetDirect(const Name: string; const NewId: TOid);
begin
  WriteLoose(Name, NewId.ToHex);
end;

procedure TRefStore.SetSymbolic(const Name, Target: string);
begin
  WriteLoose(Name, 'ref: ' + Target);
end;

procedure TRefStore.DoDelete(const Name: string; MustMatch: Boolean; const Expected: TOid);
begin
  var Lock := LockRef(Name);
  if MustMatch then
    Expect(Name, Expected);
  var Lines := Expected.ToHex + ' ' + TOid.Zero.ToHex + ' ' + Name + NewLine;
  Announce(Lines);
  // Held until the file is gone too, or `pack-refs` could bring the reference back
  var PackedLock := LockPacked;
  LoadPacked;
  if FPacked.ContainsKey(Name) then
  begin
    FPacked.Remove(Name);
    FPeeled.Remove(Name);
    SavePacked(PackedLock);
  end;
  RemoveFile(FDirectory + '/' + Name);
  PackedLock.Release;
  RemoveFile(FDirectory + '/logs/' + Name);
  Lock.Release;
  RemoveEmptyDirectories(ParentOf(FDirectory + '/' + Name), FDirectory + '/refs/heads');
  RemoveEmptyDirectories(ParentOf(FDirectory + '/logs/' + Name), FDirectory + '/logs/refs/heads');
  if Assigned(OnTransaction) then
    OnTransaction('committed', Lines);
end;

procedure TRefStore.Delete(const Name: string);
begin
  DoDelete(Name, False, TOid.Zero);
end;

procedure TRefStore.DeleteFrom(const Name: string; const OldId: TOid);
begin
  DoDelete(Name, True, OldId);
end;

procedure TRefStore.Rename(const OldName, NewName, Message: string);
begin
  var Id: TOid;
  if not TryRead(OldName, Id) then
    raise EPit.CreateFmt('no such ref: %s', [OldName]);
  var Entries := ReadLog(OldName);
  var HadLog := HasLog(OldName);
  DeleteFrom(OldName, Id);
  CheckConflict(NewName);
  var Lock := LockRef(NewName);
  Expect(NewName, TOid.Zero);
  if HadLog then
    SaveLog(NewName, Entries);
  WriteLog(NewName, Id, Id, Message);
  CommitRef(Lock, NewName, Id.ToHex);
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
    if Length(Line) < 2 * HexSize + 2 then
      Continue;
    var Entry := Default(TReflogEntry);
    Entry.OldId := TOid.Parse(Line.Substring(0, HexSize));
    Entry.NewId := TOid.Parse(Line.Substring(HexSize + 1, HexSize));
    var Rest := Line.Substring(2 * HexSize + 2);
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

procedure TRefStore.SaveLog(const Name: string; const Entries: TArray<TReflogEntry>);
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

procedure TRefStore.RewriteLog(
  const Name: string;
  const OldEntries, NewEntries: TArray<TReflogEntry>
);
begin
  var Lock := LockRef(Name);
  var Current := ReadLog(Name);
  var Count := Length(OldEntries);
  // Entries are only added at the end, unless another process has rewritten the log
  if (Length(Current) < Count) or
      (Count > 0) and
      ((Current[Count - 1].NewId <> OldEntries[Count - 1].NewId) or
      (Current[Count - 1].Who <> OldEntries[Count - 1].Who)) then
    raise EPit.CreateFmt('the log of ''%s'' was changed by another process', [Name]);
  SaveLog(Name, NewEntries + Copy(Current, Count, Length(Current)));
  Lock.Release;
end;

procedure TRefStore.PackAll(const Peel: TFunc<TOid, TOid>);
begin
  var Loose := TDictionary<string, TOid>.Create;
  var Names := THashSet<string>.Create;
  try
    var Lock := LockPacked;
    LoadPacked;
    if DirectoryExists(FDirectory + '/refs') then
      Collect('refs', Names);
    for var Name in Names do
    begin
      var Text: string;
      var Id: TOid;
      // Not a symbolic one
      if TryReadFile(Name, Text) and TOid.TryParse(Text, Id) then
      begin
        Loose.Add(Name, Id);
        FPacked.AddOrSetValue(Name, Id);
      end;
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
      SavePacked(Lock);
    Lock.Release;
    for var Name in Loose.Keys do
    begin
      try
        var RefLock := LockRef(Name);
        // One that has changed since stays, and counts more than packed-refs
        var Text: string;
        if TryReadFile(Name, Text) and (Text = Loose[Name].ToHex) then
          RemoveFile(FDirectory + '/' + Name);
        RefLock.Release;
      except
        // Another process is changing it
        on EPit do
          Continue;
      end;
      for var Top in ShortPrefixes do
        if Name.StartsWith(Top) then
          RemoveEmptyDirectories(
            ParentOf(FDirectory + '/' + Name),
            FDirectory + '/' + ParentOf(Top)
          );
    end;
  finally
    Loose.Free;
    Names.Free;
  end;
end;

procedure TRefStore.StorePacked(const Items: TArray<TRef>);
begin
  if Length(Items) = 0 then
    Exit;
  var Lock := LockPacked;
  LoadPacked;
  for var Item in Items do
    FPacked.AddOrSetValue(Item.Name, Item.Id);
  SavePacked(Lock);
  Lock.Release;
end;

function TRefStore.HeadBranch: string;
begin
  Result := SymbolicTarget('HEAD');
end;

end.
