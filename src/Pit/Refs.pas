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

  // What is stored under a name: an object, or the name of another reference
  TRefValue = record
    Id: TOid;
    Target: string;
  end;

  // Which references `pack-refs` moves
  TPackChoice = record
    // Otherwise only tags, and what has been packed before
    All: Boolean;
    // Leave the files where they are
    KeepLoose: Boolean;
    Includes, Excludes: TArray<string>;
    class function Everything: TPackChoice; static;
  end;

  // References and their logs. How they are kept is up to the class that comes from it.
  TRefStore = class(TRefObject)
  private
    // The names in lowercase, for file systems that do not tell them apart
    FFolded: TDictionary<string, string>;
    FIsPrepared: Boolean;
    procedure CheckCase(const Name: string);
  protected
    // Tell OnTransaction before and after a change. Raises EPit when it is refused
    procedure Announce(const Lines: string);
    function UpdateLines(
      const Name, Final: string;
      const OldId, NewId: TOid;
      MustMatch: Boolean
    ): string;
    procedure Confirm(const Lines: string); virtual;
    // Of this work tree, and the one all work trees share
    FDirectory: string;
    FCommon: string;
    FConfig: TConfig;
    FWho: TWhoAmI;
    // The directory of the repository that has the reference, and its name there
    procedure Locate(const Name: string; out Directory, Local: string);
    procedure CheckConflict(const Name: string);
    // Checks that a locked reference has the value, which is zero when it may not exist
    procedure Expect(const Name: string; const OldId: TOid);
    function ShouldLog(const Name: string): Boolean;
    // One reference without following it
    function ReadRaw(const Name: string; out Value: TRefValue): Boolean; virtual; abstract;
    // The full names that start with Prefix, in any order
    procedure CollectNames(const Prefix: string; const Names: THashSet<string>); virtual;
        abstract;
    procedure DoUpdate(
      const Name: string;
      const NewId: TOid;
      const Message: string;
      MustMatch: Boolean;
      const Expected: TOid
    ); virtual; abstract;
    procedure DoUpdateDirect(
      const Name: string;
      const NewId: TOid;
      const Message: string;
      MustMatch: Boolean;
      const Expected: TOid
    ); virtual; abstract;
    procedure DoDelete(const Name: string; MustMatch: Boolean; const Expected: TOid); virtual;
        abstract;
    procedure DoRename(const OldName, NewName: string; const Id: TOid; const Message: string);
        virtual; abstract;
  public
    OnTransaction: TRefTransaction;
    // Between the two, changes are told about once and together. The lines are those of all of them
    procedure Prepare(const Lines: string);
    procedure Finish(const Lines: string; IsDone: Boolean);
    // The target of an annotated tag, or zero. Set by whoever knows the objects.
    Peel: TFunc<TOid, TOid>;
    // A reference that gets a log in any case
    LoggedToo: string;
    // No logs are kept there by default
    IsBare: Boolean;
    // Common is the directory all work trees share
    constructor Create(
      const ADirectory, ACommon: string;
      const AConfig: TConfig;
      const AWho: TWhoAmI
    );
    destructor Destroy; override;
    // files or reftable
    function Format: string; virtual; abstract;
    // Between the two many changes can be stored with one write, which makes them faster. Others
    // may only see them at the end.
    procedure BeginBatch; virtual;
    procedure EndBatch; virtual;
    // The target of a symbolic reference, or an empty string
    function SymbolicTarget(const Name: string): string;
    // Follows symbolic references to the name that has, or would get, the object
    function FinalName(const Name: string): string;
    function TryRead(const Name: string; out Id: TOid): Boolean;
    function Exists(const Name: string): Boolean;
    // Also a reference that stands for one that does not exist
    function HasEntry(const Name: string): Boolean;
    // The references below Prefix in order, without HEAD
    function List(const Prefix: string = 'refs/'): TArray<TRef>;
    // Also those that stand for nothing
    function ListNames(const Prefix: string = 'refs/'): TArray<string>;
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
    procedure SetDirect(const Name: string; const NewId: TOid); virtual; abstract;
    procedure SetSymbolic(const Name, Target: string); virtual; abstract;
    procedure Delete(const Name: string);
    procedure DeleteFrom(const Name: string; const OldId: TOid);
    // Deletes a name such as CHERRY_PICK_HEAD if it is there
    procedure RemoveRoot(const Name: string); virtual; abstract;
    procedure Rename(const OldName, NewName, Message: string);
    function ReadLog(const Name: string): TArray<TReflogEntry>; virtual; abstract;
    function HasLog(const Name: string): Boolean; virtual; abstract;
    // The names that have a log, also of references that are gone
    function LogNames: TArray<string>; virtual; abstract;
    // Replaces the entries that were read before. Those that others have added since are kept.
    procedure RewriteLog(const Name: string; const OldEntries, NewEntries: TArray<TReflogEntry>);
        virtual; abstract;
    procedure LogOnly(const Name: string; const OldId, NewId: TOid; const Message: string);
        virtual; abstract;
    // Makes the storage compact
    procedure Pack(const Choice: TPackChoice); virtual; abstract;
    // Adds references without logs and with one write, for a new clone
    procedure StorePacked(const Items: TArray<TRef>); virtual; abstract;
    // As StorePacked, with symbolic references and logs, into an empty store
    procedure Import(
      const Names: TArray<string>;
      const Values: TArray<TRefValue>;
      const Logs: TArray<TArray<TReflogEntry>>
    ); virtual; abstract;
    // Reports what is wrong with the storage: a name of a file or reference, and the message
    procedure Verify(const Report: TProc<string, string>); virtual; abstract;
    // HEAD: the full name of the branch, or an empty string when it is detached
    function HeadBranch: string;
  end;

  // A file for each reference and each log, and packed-refs
  TFileRefStore = class(TRefStore)
  private
    FPacked: TDictionary<string, TOid>;
    FPeeled: TDictionary<string, TOid>;
    FPackedLoaded: Boolean;
    // Of packed-refs when it was read
    FPackedState: TFileState;
    // Reads packed-refs unless it is still as it was read last
    procedure LoadPacked;
    procedure SavePacked(const Lock: TLockFile);
    function PathOf(const Name: string): string;
    function LogPathOf(const Name: string): string;
    // What is read while the lock is held cannot be changed by others until it is given back.
    // Whoever needs both locks takes the one of the reference first.
    function LockRef(const Name: string): TLockFile;
    function LockPacked: TLockFile;
    // Writes a locked reference and gives its lock back
    procedure CommitRef(const Lock: TLockFile; const Name, Contents: string);
    function TryReadFile(const Name: string; out Text: string): Boolean;
    procedure Collect(const Directory, Name: string; const Names: THashSet<string>);
    // The reference has to be locked
    procedure WriteLog(const Name: string; const OldId, NewId: TOid; const Message: string);
    procedure SaveLog(const Name: string; const Entries: TArray<TReflogEntry>);
    procedure WriteLoose(const Name, Contents: string);
    procedure VerifyPacked(const Report: TProc<string, string>);
  protected
    function ReadRaw(const Name: string; out Value: TRefValue): Boolean; override;
    procedure CollectNames(const Prefix: string; const Names: THashSet<string>); override;
    procedure DoUpdate(
      const Name: string;
      const NewId: TOid;
      const Message: string;
      MustMatch: Boolean;
      const Expected: TOid
    ); override;
    procedure DoUpdateDirect(
      const Name: string;
      const NewId: TOid;
      const Message: string;
      MustMatch: Boolean;
      const Expected: TOid
    ); override;
    procedure DoDelete(const Name: string; MustMatch: Boolean; const Expected: TOid); override;
    procedure DoRename(const OldName, NewName: string; const Id: TOid; const Message: string);
        override;
  public
    constructor Create(
      const ADirectory, ACommon: string;
      const AConfig: TConfig;
      const AWho: TWhoAmI
    );
    destructor Destroy; override;
    function Format: string; override;
    procedure SetDirect(const Name: string; const NewId: TOid); override;
    procedure SetSymbolic(const Name, Target: string); override;
    procedure RemoveRoot(const Name: string); override;
    function ReadLog(const Name: string): TArray<TReflogEntry>; override;
    function HasLog(const Name: string): Boolean; override;
    function LogNames: TArray<string>; override;
    procedure RewriteLog(const Name: string; const OldEntries, NewEntries: TArray<TReflogEntry>);
        override;
    procedure LogOnly(const Name: string; const OldId, NewId: TOid; const Message: string);
        override;
    procedure Pack(const Choice: TPackChoice); override;
    procedure StorePacked(const Items: TArray<TRef>); override;
    procedure Import(
      const Names: TArray<string>;
      const Values: TArray<TRefValue>;
      const Logs: TArray<TArray<TReflogEntry>>
    ); override;
    procedure Verify(const Report: TProc<string, string>); override;
  end;

// References each work tree has for itself: HEAD and the like, refs/bisect/, refs/worktree/ and
// refs/rewritten/
function IsPerWorktree(const Name: string): Boolean;
// One space for each run of white space, and none at the ends
function SqueezeSpaces(const Text: string): string;
// The rules of git-check-ref-format
function IsValidRefName(const Name: string): Boolean;
// A name without refs/heads/, refs/tags/ or refs/remotes/
function ShortRefName(const Name: string): string;

implementation

uses
  Pit.Wild,
  System.Classes;

const
  PrivateFolders: array[0..2] of string = ('refs/bisect/', 'refs/worktree/', 'refs/rewritten/');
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

function IsPerWorktree(const Name: string): Boolean;
begin
  if not Name.StartsWith('refs/') then
    Exit(True);
  for var Folder in PrivateFolders do
    if Name.StartsWith(Folder) then
      Exit(True);
  Result := False;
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

{ TPackChoice }

class function TPackChoice.Everything: TPackChoice;
begin
  Result := Default(TPackChoice);
  Result.All := True;
end;

{ TRefStore }

constructor TRefStore.Create(
  const ADirectory, ACommon: string;
  const AConfig: TConfig;
  const AWho: TWhoAmI
);
begin
  inherited Create;
  FDirectory := ADirectory;
  FCommon := ACommon;
  FConfig := AConfig;
  FWho := AWho;
  IsBare := AConfig.GetBool('core.bare', False);
end;

destructor TRefStore.Destroy;
begin
  if FFolded <> nil then
    FFolded.Free;
  inherited Destroy;
end;

procedure TRefStore.Locate(const Name: string; out Directory, Local: string);
begin
  Directory := FDirectory;
  Local := Name;
  // The names under which the references of another work tree can be reached
  if Name.StartsWith('main-worktree/') then
  begin
    Directory := FCommon;
    Local := Name.Substring(Length('main-worktree/'));
  end
  else if Name.StartsWith('worktrees/') and (Name.IndexOf('/', 10) > 0) then
  begin
    var Slash := Name.IndexOf('/', 10);
    Directory := FCommon + '/' + Name.Substring(0, Slash);
    Local := Name.Substring(Slash + 1);
  end;
  if not IsPerWorktree(Local) then
    Directory := FCommon;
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

function TRefStore.SymbolicTarget(const Name: string): string;
begin
  Result := '';
  var Value: TRefValue;
  if ReadRaw(Name, Value) then
    Result := Value.Target;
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
  var Value: TRefValue;
  Result := ReadRaw(FinalName(Name), Value) and (Value.Target = '');
  if Result then
    Id := Value.Id;
end;

function TRefStore.Exists(const Name: string): Boolean;
begin
  var Id: TOid;
  Result := TryRead(Name, Id);
end;

function TRefStore.HasEntry(const Name: string): Boolean;
begin
  var Value: TRefValue;
  Result := ReadRaw(Name, Value);
end;

function TRefStore.ListNames(const Prefix: string): TArray<string>;
begin
  var Names := THashSet<string>.Create;
  try
    CollectNames(Prefix, Names);
    Result := Names.ToArray;
    TArray.Sort<string>(Result);
  finally
    Names.Free;
  end;
end;

function TRefStore.List(const Prefix: string): TArray<TRef>;
begin
  var Found := TVec<TRef>.Create;
  for var Name in ListNames(Prefix) do
  begin
    var Item := Default(TRef);
    Item.Name := Name;
    if TryRead(Name, Item.Id) then
      Found.Add(Item);
  end;
  Result := Found.ToArray;
end;

// Where the file system does not tell `A` from `a`, a file for the one would be the other too
procedure TRefStore.CheckCase(const Name: string);
begin
  if (Format <> 'files') or not FConfig.GetBool('core.ignorecase', False) then
    Exit;
  if FFolded = nil then
  begin
    FFolded := TDictionary<string, string>.Create;
    for var Known in ListNames do
      FFolded.AddOrSetValue(Known.ToLower, Known);
  end;
  var Other: string;
  if FFolded.TryGetValue(Name.ToLower, Other) and (Other <> Name) then
  begin
    // It may be gone since
    for var Known in ListNames(Copy(Other, 1, Other.LastIndexOf('/') + 1)) do
      if Known = Other then
        raise EPit.CreateFmt(
          'cannot lock ref ''%s'': ''%s'' exists, and this file system does not tell them apart',
          [Name, Other]
        );
  end;
  FFolded.AddOrSetValue(Name.ToLower, Name);
end;

procedure TRefStore.CheckConflict(const Name: string);
begin
  CheckCase(Name);
  if Exists(Name) then
    Exit;
  // A reference cannot be both a file and a directory
  var Parent := ParentOf(Name);
  while Pos('/', Parent) > 0 do
  begin
    if HasEntry(Parent) then
      raise EPit.CreateFmt(
        'cannot lock ref ''%s'': ''%s'' exists; cannot create ''%s''',
        [Name, Parent, Name]
      );
    Parent := ParentOf(Parent);
  end;
  for var Other in ListNames(Name + '/') do
    raise EPit.CreateFmt(
      'cannot lock ref ''%s'': ''%s'' exists; cannot create ''%s''',
      [Name, Other, Name]
    );
end;

// The lines for OnTransaction
function TRefStore.UpdateLines(
  const Name, Final: string;
  const OldId, NewId: TOid;
  MustMatch: Boolean
): string;
begin
  // The old value is only known to those who have asked for it
  Result := NewId.ToHex + ' ' + Final + NewLine;
  if MustMatch or (Final = 'ORIG_HEAD') or (Final = 'HEAD') then
    Result := OldId.ToHex + ' ' + Result
  else
    Result := TOid.Zero.ToHex + ' ' + Result;
  if (Name = 'HEAD') and (Final <> Name) then
    Result := Result.Replace(' ' + Final, ' HEAD') + Result
  else if (Name <> 'HEAD') and (FinalName('HEAD') = Final) then
    Result := Result + Result.Replace(' ' + Final, ' HEAD');
end;

// Before a change, with the locks taken
procedure TRefStore.Announce(const Lines: string);
begin
  if FIsPrepared or not Assigned(OnTransaction) or OnTransaction('prepared', Lines) then
    Exit;
  OnTransaction('aborted', Lines);
  raise EPit.Create('ref updates aborted by hook');
end;

procedure TRefStore.Confirm(const Lines: string);
begin
  if not FIsPrepared and Assigned(OnTransaction) then
    OnTransaction('committed', Lines);
end;

procedure TRefStore.Prepare(const Lines: string);
begin
  Announce(Lines);
  FIsPrepared := True;
end;

procedure TRefStore.Finish(const Lines: string; IsDone: Boolean);
begin
  FIsPrepared := False;
  if IsDone then
    Confirm(Lines)
  else if Assigned(OnTransaction) then
    OnTransaction('aborted', Lines);
end;

function TRefStore.ShouldLog(const Name: string): Boolean;
begin
  if (Name = LoggedToo) or HasLog(Name) then
    Exit(True);
  var Setting := FConfig.Get('core.logallrefupdates', '');
  if Setting = '' then
    Result := not IsBare
  else if Setting.ToLower = 'always' then
    Exit(True)
  else if not ParseConfigBool(Setting, Result) then
    Result := False;
  Result := Result and
      ((Name = 'HEAD') or Name.StartsWith('refs/heads/') or
      Name.StartsWith('refs/remotes/') or Name.StartsWith('refs/notes/'));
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
  DoRename(OldName, NewName, Id, Message);
end;

procedure TRefStore.BeginBatch;
begin
  // A file for each change
end;

procedure TRefStore.EndBatch;
begin
end;

function TRefStore.HeadBranch: string;
begin
  Result := SymbolicTarget('HEAD');
end;

{ TFileRefStore }

constructor TFileRefStore.Create(
  const ADirectory, ACommon: string;
  const AConfig: TConfig;
  const AWho: TWhoAmI
);
begin
  inherited Create(ADirectory, ACommon, AConfig, AWho);
  FPacked := TDictionary<string, TOid>.Create;
  FPeeled := TDictionary<string, TOid>.Create;
end;

destructor TFileRefStore.Destroy;
begin
  FPacked.Free;
  FPeeled.Free;
  inherited Destroy;
end;

function TFileRefStore.Format: string;
begin
  Result := 'files';
end;

function TFileRefStore.PathOf(const Name: string): string;
begin
  var Directory: string;
  var Local: string;
  Locate(Name, Directory, Local);
  Result := Directory + '/' + Local;
end;

function TFileRefStore.LogPathOf(const Name: string): string;
begin
  var Directory: string;
  var Local: string;
  Locate(Name, Directory, Local);
  Result := Directory + '/logs/' + Local;
end;

procedure TFileRefStore.LoadPacked;
begin
  var Path := FCommon + '/packed-refs';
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
    if (Length(Line) < HexSize + 1) or
        (Length(Line) < HexSize + 2) and not Line.StartsWith('^') then
      raise EPit.CreateFmt('unexpected line in %s: %s', [Path, Line]);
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

procedure TFileRefStore.SavePacked(const Lock: TLockFile);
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
    FPackedState := StateOf(FCommon + '/packed-refs');
  finally
    Target.Free;
  end;
end;

function TFileRefStore.LockRef(const Name: string): TLockFile;
begin
  // The defaults are those of git
  Result := TLockFile.Create(
    PathOf(Name),
    FConfig.GetInt('core.filesreflocktimeout', 100)
  );
end;

function TFileRefStore.LockPacked: TLockFile;
begin
  Result := TLockFile.Create(
    FCommon + '/packed-refs',
    FConfig.GetInt('core.packedrefstimeout', 1000)
  );
end;

// Another process can delete the file at any time, also to move it to packed-refs
function TFileRefStore.TryReadFile(const Name: string; out Text: string): Boolean;
begin
  Text := '';
  var Path := PathOf(Name);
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

procedure TFileRefStore.CommitRef(const Lock: TLockFile; const Name, Contents: string);
begin
  var Path := PathOf(Name);
  // Empty directories may be left where the file goes
  if DirectoryExists(Path) then
    RemoveEmptyTree(Path);
  Lock.Commit(BytesOf(Contents + NewLine));
end;

procedure TFileRefStore.WriteLoose(const Name, Contents: string);
begin
  CommitRef(LockRef(Name), Name, Contents);
end;

procedure TFileRefStore.WriteLog(
  const Name: string;
  const OldId, NewId: TOid;
  const Message: string
);
begin
  if not ShouldLog(Name) then
    Exit;
  var Line := OldId.ToHex + ' ' + NewId.ToHex + ' ' + FWho();
  var Text := SqueezeSpaces(Message);
  if Text <> '' then
    Line := Line + #9 + Text;
  var Path := LogPathOf(Name);
  if DirectoryExists(Path) then
    RemoveTree(Path);
  MakeDirectories(ParentOf(Path));
  AppendText(Path, Line + NewLine);
end;

procedure TFileRefStore.LogOnly(
  const Name: string;
  const OldId, NewId: TOid;
  const Message: string
);
begin
  var Lock := LockRef(Name);
  WriteLog(Name, OldId, NewId, Message);
  Lock.Release;
end;

procedure TFileRefStore.DoUpdate(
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
  var Lines := UpdateLines(Name, Final, OldId, NewId, MustMatch);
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
  Confirm(Lines);
end;

procedure TFileRefStore.DoUpdateDirect(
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
  var Lines := UpdateLines(Name, Name, OldId, NewId, MustMatch);
  Announce(Lines);
  if Message <> '' then
    WriteLog(Name, OldId, NewId, Message);
  CommitRef(Lock, Name, NewId.ToHex);
  Confirm(Lines);
end;

procedure TFileRefStore.SetDirect(const Name: string; const NewId: TOid);
begin
  WriteLoose(Name, NewId.ToHex);
end;

procedure TFileRefStore.SetSymbolic(const Name, Target: string);
begin
  WriteLoose(Name, 'ref: ' + Target);
end;

procedure TFileRefStore.RemoveRoot(const Name: string);
begin
  RemoveFile(PathOf(Name));
end;

procedure TFileRefStore.DoDelete(const Name: string; MustMatch: Boolean; const Expected: TOid);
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
  RemoveFile(PathOf(Name));
  PackedLock.Release;
  RemoveFile(LogPathOf(Name));
  Lock.Release;
  RemoveEmptyDirectories(ParentOf(PathOf(Name)), FCommon + '/refs/heads');
  RemoveEmptyDirectories(ParentOf(LogPathOf(Name)), FCommon + '/logs/refs/heads');
  Confirm(Lines);
end;

function TFileRefStore.HasLog(const Name: string): Boolean;
begin
  Result := FileExists(LogPathOf(Name));
end;

function TFileRefStore.ReadLog(const Name: string): TArray<TReflogEntry>;
begin
  var Path := LogPathOf(Name);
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

procedure TFileRefStore.SaveLog(const Name: string; const Entries: TArray<TReflogEntry>);
begin
  var Target := TByteBuilder.Create;
  for var Entry in Entries do
  begin
    Target.AddText(Entry.OldId.ToHex + ' ' + Entry.NewId.ToHex + ' ' + Entry.Who);
    if Entry.Message <> '' then
      Target.AddText(#9 + Entry.Message);
    Target.AddText(NewLine);
  end;
  var Path := LogPathOf(Name);
  MakeDirectories(ParentOf(Path));
  WriteFile(Path, Target.ToBytes);
end;

procedure TFileRefStore.RewriteLog(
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

procedure TFileRefStore.StorePacked(const Items: TArray<TRef>);
begin
  if Length(Items) = 0 then
    Exit;
  var Lock := LockPacked;
  LoadPacked;
  for var Item in Items do
  begin
    FPacked.AddOrSetValue(Item.Name, Item.Id);
    var Target := Peel(Item.Id);
    if Target.IsZero then
      FPeeled.Remove(Item.Name)
    else
      FPeeled.AddOrSetValue(Item.Name, Target);
  end;
  SavePacked(Lock);
  Lock.Release;
end;

function TFileRefStore.ReadRaw(const Name: string; out Value: TRefValue): Boolean;
begin
  Value := Default(TRefValue);
  var Text: string;
  if TryReadFile(Name, Text) then
  begin
    if Text.StartsWith('ref:') then
    begin
      Value.Target := Text.Substring(4).Trim;
      Exit(Value.Target <> '');
    end;
    Exit(TOid.TryParse(Copy(Text, 1, HexSize), Value.Id));
  end;
  // After the file: a reference that is being packed is in one of the two at any time
  LoadPacked;
  Result := FPacked.TryGetValue(Name, Value.Id);
end;

// Directory is the one of the repository
procedure TFileRefStore.Collect(const Directory, Name: string; const Names: THashSet<string>);
begin
  if not DirectoryExists(Directory + '/' + Name) then
    Exit;
  try
    for var Entry in TFileSystem.Host.ListDirectory(Directory + '/' + Name) do
      if Entry.Kind = TFileKind.fkDirectory then
        Collect(Directory, Name + '/' + Entry.Name, Names)
      else if not Entry.Name.EndsWith('.lock') then
        Names.Add(Name + '/' + Entry.Name);
  except
    on EInOutError do
      // Another process may have removed the directory because it was empty
      if DirectoryExists(Directory + '/' + Name) then
        raise;
  end;
end;

procedure TFileRefStore.CollectNames(const Prefix: string; const Names: THashSet<string>);
begin
  var Folder := Copy(Prefix, 1, Prefix.LastIndexOf('/'));
  if Folder = '' then
    Folder := 'refs';
  var Found := THashSet<string>.Create;
  try
    Collect(FCommon, Folder, Found);
    // After the files, as in ReadRaw
    LoadPacked;
    for var Name in FPacked.Keys do
      Found.Add(Name);
    for var Name in Found do
      if Name.StartsWith(Prefix) and ((FDirectory = FCommon) or not IsPerWorktree(Name)) then
        Names.Add(Name);
    if FDirectory = FCommon then
      Exit;
    Found.Clear;
    for var Private_ in PrivateFolders do
      Collect(FDirectory, Chomp(Private_).TrimRight(['/']), Found);
    for var Name in Found do
      if Name.StartsWith(Prefix) then
        Names.Add(Name);
  finally
    Found.Free;
  end;
end;

procedure TFileRefStore.DoRename(
  const OldName, NewName: string;
  const Id: TOid;
  const Message: string
);
begin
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

procedure CollectLogs(const Directory, Name: string; const Names: TVec<string>);
begin
  for var Entry in TFileSystem.Host.ListDirectory(Directory + '/logs/' + Name) do
  begin
    var Full := JoinPath(Name, Entry.Name);
    if Entry.Kind = TFileKind.fkDirectory then
      CollectLogs(Directory, Full, Names)
    else
      Names.Add(Full);
  end;
end;

function TFileRefStore.LogNames: TArray<string>;
begin
  var Names := TVec<string>.Create;
  if DirectoryExists(FCommon + '/logs') then
    CollectLogs(FCommon, '', Names);
  if FDirectory <> FCommon then
  begin
    var Shared := Names.ToArray;
    Names.Clear;
    for var Name in Shared do
      if not IsPerWorktree(Name) then
        Names.Add(Name);
    if DirectoryExists(FDirectory + '/logs') then
      CollectLogs(FDirectory, '', Names);
  end;
  Result := Names.ToArray;
  TArray.Sort<string>(Result);
end;

procedure TFileRefStore.Pack(const Choice: TPackChoice);
begin
  var Loose := TDictionary<string, TOid>.Create;
  var Names := THashSet<string>.Create;
  try
    var Lock := LockPacked;
    LoadPacked;
    Collect(FCommon, 'refs', Names);
    for var Name in Names do
    begin
      if IsPerWorktree(Name) then
        Continue;
      var Wanted := Choice.All;
      if not Wanted then
        if Length(Choice.Includes) = 0 then
          Wanted := FPacked.ContainsKey(Name) or Name.StartsWith('refs/tags/')
        else
          for var Pattern in Choice.Includes do
            Wanted := Wanted or WildMatch(Pattern, Name, False);
      for var Pattern in Choice.Excludes do
        Wanted := Wanted and not WildMatch(Pattern, Name, False);
      var Text: string;
      var Id: TOid;
      // Not a symbolic one
      if Wanted and IsValidRefName(Name) and TryReadFile(Name, Text) and
          TOid.TryParse(Text, Id) then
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
    // git makes the file also when there is nothing to put in it
    SavePacked(Lock);
    Lock.Release;
    if Choice.KeepLoose then
      Exit;
    for var Name in Loose.Keys do
    begin
      try
        var RefLock := LockRef(Name);
        // One that has changed since stays, and counts more than packed-refs
        var Text: string;
        if TryReadFile(Name, Text) and (Text = Loose[Name].ToHex) then
          RemoveFile(PathOf(Name));
        RefLock.Release;
      except
        // Another process is changing it
        on EPit do
          Continue;
      end;
      for var Top in ShortPrefixes do
        if Name.StartsWith(Top) then
          RemoveEmptyDirectories(ParentOf(PathOf(Name)), FCommon + '/' + ParentOf(Top));
    end;
  finally
    Loose.Free;
    Names.Free;
  end;
end;

procedure TFileRefStore.Import(
  const Names: TArray<string>;
  const Values: TArray<TRefValue>;
  const Logs: TArray<TArray<TReflogEntry>>
);
begin
  var Shared: TArray<TRef> := [];
  for var I := 0 to High(Names) do
  begin
    if Length(Logs[I]) > 0 then
      SaveLog(Names[I], Logs[I]);
    if Values[I].Target <> '' then
      SetSymbolic(Names[I], Values[I].Target)
    else if IsPerWorktree(Names[I]) then
      SetDirect(Names[I], Values[I].Id)
    else if not Values[I].Id.IsZero then
    begin
      var Item := Default(TRef);
      Item.Name := Names[I];
      Item.Id := Values[I].Id;
      Shared := Shared + [Item];
    end;
  end;
  StorePacked(Shared);
end;

procedure TFileRefStore.Verify(const Report: TProc<string, string>);
begin
  var Names := THashSet<string>.Create;
  try
    Collect(FCommon, 'refs', Names);
    if FDirectory <> FCommon then
      for var Private_ in PrivateFolders do
        Collect(FDirectory, Private_.TrimRight(['/']), Names);
    var Sorted := Names.ToArray;
    TArray.Sort<string>(Sorted);
    for var Name in ['HEAD'] + Sorted do
    begin
      var Problem: TProc<string, string> :=
          procedure(Severity, Text: string)
          begin
            Report(Severity, Name + ': ' + Text);
          end;
      if not IsValidRefName(Name) then
      begin
        Problem('error', 'badRefName: invalid refname format');
        Continue;
      end;
      var State := StateOf(PathOf(Name));
      if not State.Exists then
        Continue;
      if State.Kind = TFileKind.fkSymLink then
        Problem('warning', 'symlinkRef: use deprecated symbolic link for symref')
      else if State.Kind <> TFileKind.fkFile then
      begin
        Problem('error', 'badRefFiletype: unexpected file type');
        Continue;
      end;
      var Text := '';
      try
        Text := ReadText(PathOf(Name));
      except
        on EInOutError do
          Continue;
      end;
      if Text.StartsWith('ref:') then
      begin
        var Target := Text.Substring(4).TrimLeft;
        var Clean := Target.TrimRight;
        if not Target.EndsWith(NewLine) then
          Problem('warning', 'refMissingNewline: misses LF at the end')
        else if Chomp(Target) <> Clean then
          Problem('warning', 'trailingRefContent: has trailing whitespaces or newlines');
        if not IsValidRefName(Clean) or
            not Clean.StartsWith('refs/') and (Clean <> Clean.ToUpper) then
          Problem('error', 'badReferentName: points to invalid refname ''' + Clean + '''')
        else if not Clean.StartsWith('refs/') and not Clean.StartsWith('worktrees/') then
          Problem('warning', 'symrefTargetIsNotARef: points to non-ref target ''' + Clean + '''');
        Continue;
      end;
      var Id: TOid;
      var Rest := Copy(Text, HexSize + 1, Length(Text));
      if not TOid.TryParse(Copy(Text, 1, HexSize), Id) or
          (Rest <> '') and (Rest.TrimLeft = Rest) then
        Problem('error', 'badRefContent: ' + Text.Trim)
      else if Id.IsZero then
        Problem('error', 'badRefOid: points to invalid object ID ''' + Id.ToHex + '''')
      else if Rest = '' then
        Problem('warning', 'refMissingNewline: misses LF at the end')
      else if Rest <> NewLine then
        Problem('warning', 'trailingRefContent: has trailing garbage: ''' + Rest + '''');
    end;
  finally
    Names.Free;
  end;
  VerifyPacked(Report);
end;

procedure TFileRefStore.VerifyPacked(const Report: TProc<string, string>);
begin
  var Path := FCommon + '/packed-refs';
  var State := StateOf(Path);
  if not State.Exists then
    Exit;
  if State.Kind <> TFileKind.fkFile then
  begin
    Report('error', 'packed-refs: badRefFiletype: not a regular file');
    Exit;
  end;
  var Text := ReadText(Path);
  if Text = '' then
  begin
    Report('warning', 'packed-refs: emptyPackedRefsFile: file is empty');
    Exit;
  end;
  var Lines := Chomp(Text).Split([NewLine]);
  var Last := '';
  var IsSorted := False;
  for var I := 0 to High(Lines) do
  begin
    var Line := Lines[I];
    var Problem: TProc<string> :=
        procedure(Message: string)
        begin
          Report('error', 'packed-refs line ' + (I + 1).ToString + ': ' + Message);
        end;
    if (I = High(Lines)) and not Text.EndsWith(NewLine) then
    begin
      Problem('packedRefEntryNotTerminated: ''' + Line + ''' is not terminated with a newline');
      Continue;
    end;
    if (I = 0) and Line.StartsWith('#') then
    begin
      if not Line.StartsWith('# pack-refs with: ') then
        Report(
          'error',
          'packed-refs.header: badPackedRefHeader: ''' + Line +
              ''' does not start with ''# pack-refs with: '''
        );
      IsSorted := (Line + ' ').Contains(' sorted ');
      Continue;
    end;
    var Id: TOid;
    if Line.StartsWith('^') then
    begin
      if not TOid.TryParse(Line.Substring(1), Id) then
        Problem('badPackedRefEntry: ''' + Line + ''' has invalid oid');
      Continue;
    end;
    if not TOid.TryParse(Copy(Line, 1, HexSize), Id) then
    begin
      Problem('badPackedRefEntry: ''' + Line + ''' has invalid oid');
      Continue;
    end;
    var Name := Line.Substring(HexSize + 1);
    if (Length(Line) <= HexSize) or (Line[HexSize + 1] <> ' ') then
      Problem(
        'badPackedRefEntry: has no space after oid ''' + Id.ToHex + ''' but with ''' +
            Line.Substring(HexSize) + ''''
      )
    else if not IsValidRefName(Name) then
      Problem('badRefName: has bad refname ''' + Name + '''')
    else if IsSorted and (Last <> '') and (Name <= Last) then
      Problem(
        'packedRefUnsorted: refname ''' + Name +
            ''' is less than previous refname ''' + Last + ''''
      );
    Last := Name;
  end;
end;

end.
