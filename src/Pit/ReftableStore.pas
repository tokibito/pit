unit Pit.ReftableStore;

// References in a stack of tables (the reftable format of the documentation of git): a table for
// each change, of which the newest counts, and which are joined from time to time.

interface

uses
  Pit.Base,
  Pit.Config,
  Pit.Files,
  Pit.Oid,
  Pit.Refs,
  Pit.Reftable,
  System.Generics.Collections,
  System.SysUtils;

type
  // The tables of one directory
  TTableStack = class(TRefObject)
  private
    FDirectory: string;
    FConfig: TConfig;
    FTables: TArray<TReftable>;
    // Of tables.list when it was read
    FState: TFileState;
    FLoaded: Boolean;
    // All references of the tables together, once they were asked for
    FAll: TDictionary<string, TRefValue>;
    FLock: TLockFile;
    // Changes that wait to be written, with their update indexes, of which there are FPending
    FNewRefs: TDictionary<string, TTableRef>;
    FNewLogs: TVec<TTableLog>;
    FPending: Int64;
    procedure Load;
    procedure Forget;
    function ReadList: TArray<string>;
    procedure WriteList(const Names: TArray<string>);
    function AddFile(const MinIndex, MaxIndex: Int64; const Contents: TBytes): string;
    function Options: TTableOptions;
    // Joins the tables from First on. The oldest one of the stack has nothing to hide
    procedure Join(First: Integer);
    function MaxIndex: Int64;
    procedure RemoveUnused;
  public
    constructor Create(const ADirectory: string; const AConfig: TConfig);
    destructor Destroy; override;
    // Keeps changes until WritePending
    IsWaiting: Boolean;
    procedure Lock;
    procedure Release;
    procedure WritePending;
    function TryFind(const Name: string; out Value: TRefValue): Boolean;
    procedure CollectNames(const Prefix: string; const Names: THashSet<string>);
    // The entries of a log that count, the newest first, also the one that only marks it
    function Log(const Name: string): TArray<TTableLog>;
    function LogNames: TArray<string>;
    // Adds a table while the lock is held. The update indexes count from 0 on
    procedure Append(const Refs: TArray<TTableRef>; const Logs: TArray<TTableLog>);
    // Joins all tables, or with Auto only those that are too small
    procedure Compact(Auto: Boolean);
    procedure Verify(const Report: TProc<string, string>);
  end;

  TReftableStore = class(TRefStore)
  private
    // The stack of this work tree, the shared one, and those of others that were asked for
    FStacks: TDictionary<string, TTableStack>;
    // How many batches are open
    FBatches: Integer;
    // What OnTransaction is told when the batch is written
    FWaiting: TArray<string>;
    FIsSilent: Boolean;
    function StackIn(const Directory: string): TTableStack;
    function StackOf(const Name: string; out Local: string): TTableStack;
    // Locks the stacks of the names and reads them again
    procedure LockFor(const Names: TArray<string>);
    procedure ReleaseAll;
    function MakeLog(
      const Name: string;
      const OldId, NewId: TOid;
      const Message: string;
      UpdateIndex: Integer = 0
    ): TTableLog;
    // Puts each change into the stack it belongs to
    procedure Write(const Refs: TArray<TTableRef>; const Logs: TArray<TTableLog>);
    function MakeRef(const Name: string; const Id: TOid; const Target: string = ''): TTableRef;
    // The records that take a whole log away
    function LogGone(const Name: string): TArray<TTableLog>;
  protected
    procedure Confirm(const Lines: string); override;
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
    procedure BeginBatch; override;
    procedure EndBatch; override;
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

implementation

uses
  Pit.Platform,
  Puy.Random,
  System.Generics.Defaults;

procedure SortRefs(var Refs: TArray<TTableRef>);
begin
  TArray.Sort<TTableRef>(
    Refs,
    TComparer<TTableRef>.Construct(
      function(const X, Y: TTableRef): Integer
      begin
        if X.Name < Y.Name then
          Exit(-1);
        Result := Ord(X.Name > Y.Name);
      end
    )
  );
end;

procedure SortLogs(var Logs: TArray<TTableLog>);
begin
  TArray.Sort<TTableLog>(Logs, TComparer<TTableLog>.Construct(CompareLogs));
end;

{ TTableStack }

constructor TTableStack.Create(const ADirectory: string; const AConfig: TConfig);
begin
  inherited Create;
  FDirectory := ADirectory + '/reftable';
  FConfig := AConfig;
  FNewRefs := TDictionary<string, TTableRef>.Create;
  FNewLogs := TVec<TTableLog>.Create;
end;

destructor TTableStack.Destroy;
begin
  Release;
  Forget;
  FNewRefs.Free;
  inherited Destroy;
end;

procedure TTableStack.Forget;
begin
  if FAll <> nil then
    FAll.Free;
  FAll := nil;
end;

function TTableStack.Options: TTableOptions;
begin
  Result := TTableOptions.Default;
  var Size := FConfig.GetInt('reftable.blocksize', 0);
  if (Size < 0) or (Size > 16777215) then
    raise EPit.Create('reftable block size cannot exceed 16MB');
  if Size > 0 then
    Result.BlockSize := Size;
  var Interval := FConfig.GetInt('reftable.restartinterval', 0);
  if (Interval > 0) and (Interval <= 65535) then
    Result.RestartInterval := Interval;
  Result.IndexObjects := FConfig.GetBool('reftable.indexobjects', True);
end;

function TTableStack.ReadList: TArray<string>;
begin
  Result := [];
  if not FileExists(FDirectory + '/tables.list') then
    Exit;
  for var Line in ReadText(FDirectory + '/tables.list').Split([NewLine]) do
    if Line <> '' then
      Result := Result + [Line];
end;

// Reads the tables again when others have changed the list
procedure TTableStack.Load;
const
  MaxTries = 20;
begin
  for var Try_ := 1 to MaxTries do
  begin
    var State := StateOf(FDirectory + '/tables.list');
    if FLoaded and (State.Exists = FState.Exists) and (State.Inode = FState.Inode) and
        (State.Size = FState.Size) and (State.Modified = FState.Modified) and
        (State.Changed = FState.Changed) then
      Exit;
    var Tables: TArray<TReftable> := [];
    var Missing := '';
    for var Name in ReadList do
    begin
      // The name tells one table from all others
      var Known: TReftable := nil;
      for var Table in FTables do
        if NameOf(Table.Path) = Name then
          Known := Table;
      try
        if Known = nil then
          Known := TReftable.Create(FDirectory + '/' + Name);
      except
        on E: EInOutError do
          Missing := E.Message;
      end;
      if Missing <> '' then
        Break;
      Tables := Tables + [Known];
    end;
    if Missing = '' then
    begin
      FTables := Tables;
      FState := State;
      FLoaded := True;
      Forget;
      Exit;
    end;
    // Another process has joined tables since the list was read
    if Try_ = MaxTries then
      raise EPit.CreateFmt('cannot read the tables of %s: %s', [FDirectory, Missing]);
    Sleep(Cardinal(Try_));
  end;
end;

procedure TTableStack.Lock;
begin
  if FLock <> nil then
    Exit;
  try
    FLock := TLockFile.Create(
      FDirectory + '/tables.list',
      // git waits for 100 ms only, but there is one lock for all references
      FConfig.GetInt('reftable.locktimeout', 1000)
    );
  except
    on E: EPit do
      raise EPit.CreateFmt('cannot lock references: %s', [E.Message]);
  end;
  FLoaded := False;
  Load;
end;

procedure TTableStack.Release;
begin
  if FLock <> nil then
    FLock.Release;
  FLock := nil;
end;

function TTableStack.TryFind(const Name: string; out Value: TRefValue): Boolean;
begin
  Value := Default(TRefValue);
  Load;
  var New: TTableRef;
  if FNewRefs.TryGetValue(Name, New) then
  begin
    Value := New.Value;
    Exit(not New.IsDeleted);
  end;
  if FAll <> nil then
    Exit(FAll.TryGetValue(Name, Value));
  for var I := High(FTables) downto 0 do
  begin
    var Item: TTableRef;
    if FTables[I].TryFind(Name, Item) then
    begin
      Value := Item.Value;
      Exit(not Item.IsDeleted);
    end;
  end;
  Result := False;
end;

procedure TTableStack.CollectNames(const Prefix: string; const Names: THashSet<string>);
begin
  Load;
  if FAll = nil then
  begin
    var All := TDictionary<string, TRefValue>.Create;
    for var Table in FTables do
      for var Item in Table.Refs do
        if Item.IsDeleted then
          All.Remove(Item.Name)
        else
          All.AddOrSetValue(Item.Name, Item.Value);
    FAll := All;
  end;
  for var Name in FAll.Keys do
    if Name.StartsWith(Prefix) then
      Names.Add(Name);
  for var Item in FNewRefs.Values do
    if Item.IsDeleted then
      Names.Remove(Item.Name)
    else if Item.Name.StartsWith(Prefix) then
      Names.Add(Item.Name);
end;

// Newer tables hide the records of older ones with the same update index
function JoinLogs(const Lists: TArray<TArray<TTableLog>>; KeepDeleted: Boolean): TArray<TTableLog>;
begin
  // From the newest table to the oldest: a stable order puts the one that counts first
  var All: TArray<TTableLog> := [];
  var Ranks := TDictionary<string, Integer>.Create;
  try
    var Found := TVec<TTableLog>.Create;
    for var I := High(Lists) downto 0 do
      for var Item in Lists[I] do
      begin
        var Key := Item.Name + #0 + Item.UpdateIndex.ToString;
        if Ranks.ContainsKey(Key) then
          Continue;
        Ranks.Add(Key, I);
        if KeepDeleted or not Item.IsDeleted then
          Found.Add(Item);
      end;
    All := Found.ToArray;
  finally
    Ranks.Free;
  end;
  SortLogs(All);
  Result := All;
end;

function TTableStack.Log(const Name: string): TArray<TTableLog>;
begin
  Load;
  var Lists: TArray<TArray<TTableLog>> := [];
  for var Table in FTables do
    Lists := Lists + [Table.Log(Name)];
  var New: TArray<TTableLog> := [];
  for var Item in FNewLogs.ToArray do
    if Item.Name = Name then
      New := [Item] + New;
  Result := JoinLogs(Lists + [New], False);
end;

function TTableStack.LogNames: TArray<string>;
begin
  Load;
  var Lists: TArray<TArray<TTableLog>> := [];
  for var Table in FTables do
    Lists := Lists + [Table.Logs];
  Result := [];
  var Last := '';
  for var Item in JoinLogs(Lists, False) do
  begin
    if Item.Name <> Last then
      Result := Result + [Item.Name];
    Last := Item.Name;
  end;
end;

function TTableStack.MaxIndex: Int64;
begin
  Result := 0;
  if Length(FTables) > 0 then
    Result := FTables[High(FTables)].MaxIndex;
end;

function TTableStack.AddFile(const MinIndex, MaxIndex: Int64; const Contents: TBytes): string;
begin
  Result := '0x' + IntToHex(MinIndex, 12).ToLower + '-0x' + IntToHex(MaxIndex, 12).ToLower + '-' +
      IntToHex(TRandom.Create.NextInt64(Int64($100000000)), 8).ToLower + '.ref';
  WriteFile(FDirectory + '/' + Result, Contents);
end;

procedure TTableStack.WriteList(const Names: TArray<string>);
begin
  var Text := '';
  for var Name in Names do
    Text := Text + Name + NewLine;
  FLock.Replace(BytesOf(Text));
  FLoaded := False;
  Load;
end;

procedure TTableStack.WritePending;
begin
  if FPending = 0 then
    Exit;
  var Refs := FNewRefs.Values.ToArray;
  // A later record with the same key counts more
  var Logs := FNewLogs.ToArray;
  var Lists: TArray<TArray<TTableLog>> := [];
  for var Item in Logs do
    if Item.IsDeleted or Item.IsKnown then
    begin
      for var Other in Logs do
        Lists := Lists + [[Other]];
      Break;
    end;
  if Length(Lists) > 0 then
    Logs := JoinLogs(Lists, True)
  else
    SortLogs(Logs);
  SortRefs(Refs);
  var First := MaxIndex + 1;
  var Last := MaxIndex + FPending;
  FPending := 0;
  FNewRefs.Clear;
  FNewLogs.Clear;
  var Name := AddFile(First, Last, BuildTable(First, Last, Refs, Logs, Options));
  WriteList(ReadList + [Name]);
end;

procedure TTableStack.Append(const Refs: TArray<TTableRef>; const Logs: TArray<TTableLog>);
begin
  if (Length(Refs) = 0) and (Length(Logs) = 0) then
    Exit;
  var First := MaxIndex + FPending + 1;
  var Last := First;
  for var Item in Refs do
  begin
    var New := Item;
    New.UpdateIndex := First + New.UpdateIndex;
    if New.UpdateIndex > Last then
      Last := New.UpdateIndex;
    FNewRefs.AddOrSetValue(New.Name, New);
  end;
  for var Item in Logs do
  begin
    var New := Item;
    // The record of an older entry has the index of that one
    if not New.IsDeleted and not New.IsKnown then
    begin
      New.UpdateIndex := First + New.UpdateIndex;
      if New.UpdateIndex > Last then
        Last := New.UpdateIndex;
    end;
    FNewLogs.Add(New);
  end;
  FPending := Last - MaxIndex;
  if not IsWaiting then
    WritePending;
end;

procedure TTableStack.Join(First: Integer);
begin
  var Old := Copy(FTables, First, Length(FTables));
  // Another process may be joining some of them without the lock of the list
  var Locks: TArray<TLockFile> := [];
  for var Table in Old do
    try
      Locks := Locks + [TLockFile.Create(Table.Path)];
    except
      on EPit do
        Exit;
    end;
  var IsBase := First = 0;
  var Refs := TDictionary<string, TTableRef>.Create;
  var Lists: TArray<TArray<TTableLog>> := [];
  var Items: TArray<TTableRef> := [];
  try
    for var Table in Old do
    begin
      for var Item in Table.Refs do
        if IsBase and Item.IsDeleted then
          Refs.Remove(Item.Name)
        else
          Refs.AddOrSetValue(Item.Name, Item);
      Lists := Lists + [Table.Logs];
    end;
    Items := Refs.Values.ToArray;
  finally
    Refs.Free;
  end;
  SortRefs(Items);
  var Logs := JoinLogs(Lists, not IsBase);
  var Names: TArray<string> := [];
  for var I := 0 to First - 1 do
    Names := Names + [NameOf(FTables[I].Path)];
  if (Length(Items) > 0) or (Length(Logs) > 0) then
  begin
    var Low := Old[0].MinIndex;
    var High_ := Old[High(Old)].MaxIndex;
    Names := Names + [AddFile(Low, High_, BuildTable(Low, High_, Items, Logs, Options))];
  end;
  var Paths: TArray<string> := [];
  for var Table in Old do
    Paths := Paths + [Table.Path];
  WriteList(Names);
  for var Path in Paths do
    RemoveFile(Path);
  for var Item in Locks do
    Item.Release;
end;

procedure TTableStack.Compact(Auto: Boolean);
begin
  if Length(FTables) < 2 then
  begin
    if not Auto then
      RemoveUnused;
    Exit;
  end;
  if not Auto then
  begin
    Join(0);
    RemoveUnused;
    Exit;
  end;
  // Each table has to be at least as many times larger than all after it together
  var Factor := FConfig.GetInt('reftable.geometricfactor', 2);
  if (Factor < 2) or (Factor > 256) then
    Factor := 2;
  var First := High(FTables);
  var Sum: Int64 := 0;
  for var I := High(FTables) downto 0 do
  begin
    var Size := StateOf(FTables[I].Path).Size;
    if (I < High(FTables)) and (Size < Factor * Sum) then
      First := I;
    Inc(Sum, Size);
  end;
  if First < High(FTables) then
    Join(First);
end;

// Tables that a process has left behind when it was stopped, or that were open on Windows
procedure TTableStack.RemoveUnused;
begin
  var Names := ReadList;
  for var Entry in TFileSystem.Host.ListDirectory(FDirectory) do
  begin
    var Used := not Entry.Name.EndsWith('.ref') and not Entry.Name.EndsWith('.log');
    for var Name in Names do
      Used := Used or (Name = Entry.Name);
    if Used then
      Continue;
    try
      if TReftable.Create(FDirectory + '/' + Entry.Name).MaxIndex <= MaxIndex then
        RemoveFile(FDirectory + '/' + Entry.Name);
    except
      on EPit do
        Continue;
    end;
  end;
end;

procedure TTableStack.Verify(const Report: TProc<string, string>);
begin
  try
    Load;
  except
    on E: EPit do
    begin
      Report('error', 'reftable: ' + E.Message);
      Exit;
    end;
  end;
  var Last: Int64 := 0;
  for var Table in FTables do
  begin
    var Name := NameOf(Table.Path);
    // 0x and 12 digits twice, a random part and the extension
    var Parts := Name.Split(['-']);
    if (Length(Parts) <> 3) or not Parts[0].StartsWith('0x') or not Parts[1].StartsWith('0x') or
        not IsHex(Parts[0].Substring(2)) or not IsHex(Parts[1].Substring(2)) or
        not (Name.EndsWith('.ref') or Name.EndsWith('.log')) then
      Report('warning', Name + ': badReftableTableName: invalid reftable table name');
    try
      Table.Verify;
      if Table.MinIndex <= Last then
        Report('error', Name + ': its update indexes do not follow those of the table before');
      Last := Table.MaxIndex;
    except
      on E: EPit do
        Report('error', E.Message);
      on E: ERangeError do
        Report('error', Name + ': ' + E.Message);
    end;
  end;
end;

{ TReftableStore }

constructor TReftableStore.Create(
  const ADirectory, ACommon: string;
  const AConfig: TConfig;
  const AWho: TWhoAmI
);
begin
  inherited Create(ADirectory, ACommon, AConfig, AWho);
  FStacks := TDictionary<string, TTableStack>.Create;
end;

destructor TReftableStore.Destroy;
begin
  FStacks.Free;
  inherited Destroy;
end;

function TReftableStore.Format: string;
begin
  Result := 'reftable';
end;

function TReftableStore.StackIn(const Directory: string): TTableStack;
begin
  if FStacks.TryGetValue(Directory, Result) then
    Exit;
  Result := TTableStack.Create(Directory, FConfig);
  FStacks.Add(Directory, Result);
end;

function TReftableStore.StackOf(const Name: string; out Local: string): TTableStack;
begin
  var Directory: string;
  Locate(Name, Directory, Local);
  Result := StackIn(Directory);
end;

procedure TReftableStore.BeginBatch;
begin
  Inc(FBatches);
end;

procedure TReftableStore.Confirm(const Lines: string);
begin
  if FBatches > 0 then
    FWaiting := FWaiting + [Lines]
  else
    inherited Confirm(Lines);
end;

procedure TReftableStore.EndBatch;
begin
  Dec(FBatches);
  if FBatches > 0 then
    Exit;
  var Lines := FWaiting;
  FWaiting := [];
  try
    for var Stack in FStacks.Values do
      if Stack.IsWaiting then
      begin
        Stack.IsWaiting := False;
        Stack.WritePending;
        Stack.Compact(True);
      end;
  finally
    ReleaseAll;
  end;
  for var Item in Lines do
    Confirm(Item);
end;

procedure TReftableStore.LockFor(const Names: TArray<string>);
begin
  // The shared stack first: always in the same order
  var Directories: TArray<string> := [];
  for var Name in Names do
  begin
    var Directory: string;
    var Local: string;
    Locate(Name, Directory, Local);
    if Directory = FCommon then
      Directories := [Directory] + Directories
    else
      Directories := Directories + [Directory];
  end;
  for var Directory in Directories do
  begin
    StackIn(Directory).Lock;
    StackIn(Directory).IsWaiting := FBatches > 0;
  end;
end;

procedure TReftableStore.ReleaseAll;
begin
  if FBatches > 0 then
    Exit;
  for var Stack in FStacks.Values do
    Stack.Release;
end;

function TReftableStore.MakeRef(
  const Name: string;
  const Id: TOid;
  const Target: string
): TTableRef;
begin
  Result := Default(TTableRef);
  Result.Name := Name;
  Result.Value.Id := Id;
  Result.Value.Target := Target;
  if (Target = '') and Assigned(Peel) then
    Result.Peeled := Peel(Id);
end;

function TReftableStore.MakeLog(
  const Name: string;
  const OldId, NewId: TOid;
  const Message: string;
  UpdateIndex: Integer
): TTableLog;
begin
  Result := Default(TTableLog);
  Result.Name := Name;
  Result.UpdateIndex := UpdateIndex;
  Result.Entry.OldId := OldId;
  Result.Entry.NewId := NewId;
  Result.Entry.Who := FWho();
  Result.Entry.Message := SqueezeSpaces(Message);
end;

function TReftableStore.LogGone(const Name: string): TArray<TTableLog>;
begin
  var Local: string;
  Result := StackOf(Name, Local).Log(Local);
  for var I := 0 to High(Result) do
  begin
    Result[I].Name := Name;
    Result[I].IsDeleted := True;
  end;
end;

procedure TReftableStore.Write(const Refs: TArray<TTableRef>; const Logs: TArray<TTableLog>);
begin
  var Stacks: TArray<TTableStack> := [];
  var StackRefs: TArray<TArray<TTableRef>> := [];
  var StackLogs: TArray<TArray<TTableLog>> := [];
  var PlaceOf: TFunc<TTableStack, Integer> :=
      function(Stack: TTableStack): Integer
      begin
        for var I := 0 to High(Stacks) do
          if Stacks[I] = Stack then
            Exit(I);
        Stacks := Stacks + [Stack];
        StackRefs := StackRefs + [[]];
        StackLogs := StackLogs + [[]];
        Result := High(Stacks);
      end;
  for var Item in Refs do
  begin
    var Local: string;
    var Place := PlaceOf(StackOf(Item.Name, Local));
    var Ref := Item;
    Ref.Name := Local;
    StackRefs[Place] := StackRefs[Place] + [Ref];
  end;
  for var Item in Logs do
  begin
    var Local: string;
    var Place := PlaceOf(StackOf(Item.Name, Local));
    var Log := Item;
    Log.Name := Local;
    StackLogs[Place] := StackLogs[Place] + [Log];
  end;
  for var I := 0 to High(Stacks) do
    Stacks[I].Append(StackRefs[I], StackLogs[I]);
  if FBatches = 0 then
    for var Stack in Stacks do
      Stack.Compact(True);
  ReleaseAll;
end;

function TReftableStore.ReadRaw(const Name: string; out Value: TRefValue): Boolean;
begin
  var Local: string;
  Result := StackOf(Name, Local).TryFind(Local, Value);
  if Result or Name.StartsWith('refs/') then
    Exit;
  // MERGE_HEAD and FETCH_HEAD are files in every format
  var Directory: string;
  Locate(Name, Directory, Local);
  if (Local <> 'HEAD') and not Local.Contains('/') and FileExists(Directory + '/' + Local) then
    Result := TOid.TryParse(Copy(ReadText(Directory + '/' + Local), 1, HexSize), Value.Id);
end;

procedure TReftableStore.CollectNames(const Prefix: string; const Names: THashSet<string>);
begin
  var Found := THashSet<string>.Create;
  try
    StackIn(FCommon).CollectNames(Prefix, Found);
    for var Name in Found do
      if Name.StartsWith('refs/') and ((FDirectory = FCommon) or not IsPerWorktree(Name)) then
        Names.Add(Name);
    if FDirectory = FCommon then
      Exit;
    Found.Clear;
    StackIn(FDirectory).CollectNames(Prefix, Found);
    for var Name in Found do
      if Name.StartsWith('refs/') then
        Names.Add(Name);
  finally
    Found.Free;
  end;
end;

procedure TReftableStore.DoUpdate(
  const Name: string;
  const NewId: TOid;
  const Message: string;
  MustMatch: Boolean;
  const Expected: TOid
);
begin
  try
    LockFor([Name, 'HEAD', FinalName(Name)]);
    var Final := FinalName(Name);
    LockFor([Final]);
    CheckConflict(Final);
    if MustMatch then
      Expect(Name, Expected);
    var OldId: TOid;
    if not TryRead(Final, OldId) then
      OldId := TOid.Zero;
    var Lines := UpdateLines(Name, Final, OldId, NewId, MustMatch);
    Announce(Lines);
    // HEAD gets an entry too when its branch moves
    var Other := '';
    if Final <> Name then
      Other := Name
    else if (Name <> 'HEAD') and (FinalName('HEAD') = Final) then
      Other := 'HEAD';
    var Refs: TArray<TTableRef> := [];
    var Logs: TArray<TTableLog> := [];
    if OldId <> NewId then
    begin
      Refs := [MakeRef(Final, NewId)];
      if ShouldLog(Final) then
        Logs := [MakeLog(Final, OldId, NewId, Message)];
    end;
    if (Other <> '') and ShouldLog(Other) then
      Logs := Logs + [MakeLog(Other, OldId, NewId, Message)];
    Write(Refs, Logs);
    Confirm(Lines);
  finally
    ReleaseAll;
  end;
end;

procedure TReftableStore.DoUpdateDirect(
  const Name: string;
  const NewId: TOid;
  const Message: string;
  MustMatch: Boolean;
  const Expected: TOid
);
begin
  try
    LockFor([Name]);
    if MustMatch then
      Expect(Name, Expected);
    CheckConflict(Name);
    var OldId: TOid;
    if not TryRead(Name, OldId) then
      OldId := TOid.Zero;
    var Lines := UpdateLines(Name, Name, OldId, NewId, MustMatch);
    if not FIsSilent then
      Announce(Lines);
    var Logs: TArray<TTableLog> := [];
    if (Message <> '') and ShouldLog(Name) then
      Logs := [MakeLog(Name, OldId, NewId, Message)];
    Write([MakeRef(Name, NewId)], Logs);
    if not FIsSilent then
      Confirm(Lines);
  finally
    ReleaseAll;
  end;
end;

procedure TReftableStore.SetDirect(const Name: string; const NewId: TOid);
begin
  // As with files, this does not count as a transaction
  FIsSilent := True;
  try
    DoUpdateDirect(Name, NewId, '', False, TOid.Zero);
  finally
    FIsSilent := False;
  end;
end;

procedure TReftableStore.SetSymbolic(const Name, Target: string);
begin
  try
    LockFor([Name]);
    CheckConflict(Name);
    Write([MakeRef(Name, TOid.Zero, Target)], []);
  finally
    ReleaseAll;
  end;
end;

procedure TReftableStore.RemoveRoot(const Name: string);
begin
  if HasEntry(Name) then
    DoDelete(Name, False, TOid.Zero);
end;

procedure TReftableStore.DoDelete(
  const Name: string;
  MustMatch: Boolean;
  const Expected: TOid
);
begin
  try
    LockFor([Name]);
    if MustMatch then
      Expect(Name, Expected);
    var Lines := Expected.ToHex + ' ' + TOid.Zero.ToHex + ' ' + Name + NewLine;
    var IsRoot := not Name.Contains('/');
    if not IsRoot then
      Announce(Lines);
    var Local: string;
    var Value: TRefValue;
    var Refs: TArray<TTableRef> := [];
    if StackOf(Name, Local).TryFind(Local, Value) then
    begin
      var Item := Default(TTableRef);
      Item.Name := Name;
      Item.IsDeleted := True;
      Refs := [Item];
    end;
    Write(Refs, LogGone(Name));
    if not IsRoot then
      Confirm(Lines);
    // One that is only a file
    if not Name.Contains('/') and (Name <> 'HEAD') then
      RemoveFile(FDirectory + '/' + Name);
  finally
    ReleaseAll;
  end;
end;

procedure TReftableStore.DoRename(
  const OldName, NewName: string;
  const Id: TOid;
  const Message: string
);
begin
  try
    LockFor([OldName, NewName]);
    Expect(OldName, Id);
    // `a` can become `a/b`
    for var Other in ListNames(NewName + '/') do
      if Other <> OldName then
        CheckConflict(NewName);
    if not NewName.StartsWith(OldName + '/') then
      CheckConflict(NewName);
    if OldName <> NewName then
      Expect(NewName, TOid.Zero);
    var Gone := Default(TTableRef);
    Gone.Name := OldName;
    Gone.IsDeleted := True;
    var Refs: TArray<TTableRef> := [];
    if OldName <> NewName then
      Refs := [Gone];
    var Old := LogGone(OldName);
    // Each entry gets an update index of its own again, in the same order
    var Logs: TArray<TTableLog> := [];
    var Local: string;
    var Entries := StackOf(OldName, Local).Log(Local);
    var Count := 0;
    if OldName <> NewName then
    begin
      for var I := High(Entries) downto 0 do
      begin
        if Entries[I].IsMarker then
          Continue;
        var Entry := Entries[I];
        Entry.Name := NewName;
        Entry.UpdateIndex := Count;
        Logs := Logs + [Entry];
        Inc(Count);
      end;
      Logs := Logs + LogGone(NewName) + Old;
    end;
    if (Length(Entries) > 0) or ShouldLog(NewName) then
      Logs := Logs + [MakeLog(NewName, Id, Id, Message, Count)];
    var New := MakeRef(NewName, Id);
    New.UpdateIndex := Count;
    Write(Refs + [New], Logs);
  finally
    ReleaseAll;
  end;
end;

function TReftableStore.HasLog(const Name: string): Boolean;
begin
  var Local: string;
  Result := Length(StackOf(Name, Local).Log(Local)) > 0;
end;

function TReftableStore.ReadLog(const Name: string): TArray<TReflogEntry>;
begin
  var Local: string;
  var Found := TVec<TReflogEntry>.Create;
  var Records := StackOf(Name, Local).Log(Local);
  for var I := High(Records) downto 0 do
    if not Records[I].IsMarker then
      Found.Add(Records[I].Entry);
  Result := Found.ToArray;
end;

function TReftableStore.LogNames: TArray<string>;
begin
  var Found := TVec<string>.Create;
  for var Name in StackIn(FCommon).LogNames do
    if (FDirectory = FCommon) or not IsPerWorktree(Name) then
      Found.Add(Name);
  if FDirectory <> FCommon then
    Found.AddRange(StackIn(FDirectory).LogNames);
  Result := Found.ToArray;
  TArray.Sort<string>(Result);
end;

procedure TReftableStore.RewriteLog(
  const Name: string;
  const OldEntries, NewEntries: TArray<TReflogEntry>
);
begin
  try
    LockFor([Name]);
    var Local: string;
    var Records := StackOf(Name, Local).Log(Local);
    // The newest first, without the entries others have added since
    var Current: TArray<TTableLog> := [];
    for var Item in Records do
      if not Item.IsMarker then
        Current := Current + [Item];
    var Count := Length(OldEntries);
    if Length(Current) < Count then
      raise EPit.CreateFmt('the log of ''%s'' was changed by another process', [Name]);
    var Logs: TArray<TTableLog> := [];
    // Entries that stay keep their update index
    var At := Length(NewEntries) - 1;
    for var I := Length(Current) - Count to High(Current) do
    begin
      var Entry := Current[I].Entry;
      if (At >= 0) and (Entry.NewId = NewEntries[At].NewId) and (Entry.Who = NewEntries[At].Who) and
          (Entry.Message = NewEntries[At].Message) then
      begin
        if Entry.OldId <> NewEntries[At].OldId then
        begin
          // With `reflog delete --rewrite` it follows another one now
          var Changed := Current[I];
          Changed.Name := Name;
          Changed.IsKnown := True;
          Changed.Entry := NewEntries[At];
          Logs := Logs + [Changed];
        end;
        Dec(At);
        Continue;
      end;
      var Gone := Current[I];
      Gone.Name := Name;
      Gone.IsDeleted := True;
      Logs := Logs + [Gone];
    end;
    if At >= 0 then
      raise EPit.CreateFmt('the log of ''%s'' was changed by another process', [Name]);
    if (Length(NewEntries) = 0) and (Length(Current) = Count) then
    begin
      var Marker := Default(TTableLog);
      Marker.Name := Name;
      Logs := Logs + [Marker];
    end;
    Write([], Logs);
  finally
    ReleaseAll;
  end;
end;

procedure TReftableStore.LogOnly(
  const Name: string;
  const OldId, NewId: TOid;
  const Message: string
);
begin
  if not ShouldLog(Name) then
    Exit;
  try
    LockFor([Name]);
    Write([], [MakeLog(Name, OldId, NewId, Message)]);
  finally
    ReleaseAll;
  end;
end;

procedure TReftableStore.Pack(const Choice: TPackChoice);
begin
  try
    LockFor(['HEAD', 'refs/heads/x']);
    StackIn(FCommon).Compact(False);
    if FDirectory <> FCommon then
      StackIn(FDirectory).Compact(False);
  finally
    ReleaseAll;
  end;
end;

procedure TReftableStore.StorePacked(const Items: TArray<TRef>);
begin
  var Refs: TArray<TTableRef>;
  SetLength(Refs, Length(Items));
  for var I := 0 to High(Items) do
    Refs[I] := MakeRef(Items[I].Name, Items[I].Id);
  try
    LockFor(['refs/heads/x']);
    Write(Refs, []);
  finally
    ReleaseAll;
  end;
end;

procedure TReftableStore.Import(
  const Names: TArray<string>;
  const Values: TArray<TRefValue>;
  const Logs: TArray<TArray<TReflogEntry>>
);
begin
  var Refs := TVec<TTableRef>.Create;
  var Records := TVec<TTableLog>.Create;
  // The entries of all logs by their time, and those of one log in their order
  var Next := 0;
  for var I := 0 to High(Names) do
  begin
    if not Values[I].Id.IsZero or (Values[I].Target <> '') then
      Refs.Add(MakeRef(Names[I], Values[I].Id, Values[I].Target));
    for var J := 0 to High(Logs[I]) do
    begin
      var Item := Default(TTableLog);
      Item.Name := Names[I];
      Item.UpdateIndex := J;
      Item.Entry := Logs[I][J];
      Records.Add(Item);
      if J > Next then
        Next := J;
    end;
  end;
  try
    LockFor(['HEAD', 'refs/heads/x']);
    Write(Refs.ToArray, Records.ToArray);
  finally
    ReleaseAll;
  end;
end;

procedure TReftableStore.Verify(const Report: TProc<string, string>);
begin
  StackIn(FCommon).Verify(Report);
  if FDirectory <> FCommon then
    StackIn(FDirectory).Verify(Report);
  for var Name in ['HEAD'] + ListNames do
  begin
    var Value: TRefValue;
    if not ReadRaw(Name, Value) then
      Continue;
    if (Value.Target <> '') and not IsValidRefName(Value.Target) then
      Report(
        'error',
        Name + ': badReferentName: points to invalid refname ''' + Value.Target + ''''
      )
    else if (Value.Target = '') and Value.Id.IsZero then
      Report(
        'error',
        Name + ': badRefOid: points to invalid object ID ''' + Value.Id.ToHex + ''''
      );
  end;
end;

end.
