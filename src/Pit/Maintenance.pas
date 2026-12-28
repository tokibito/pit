unit Pit.Maintenance;

// The commands for the health of a repository: fsck, pack-refs, count-objects and the plumbing for
// packs that are there. What makes new packs is in Pit.Repacking.

interface

uses
  Pit.Oid,
  Pit.Repo,
  System.SysUtils;

// Every name from which objects have to be kept: references, their logs, the index, and what an
// operation in progress refers to
function RootsOf(const Repo: TRepo; WithLogs: Boolean): TArray<TOid>;
procedure PackRefs(const Repo: TRepo);
// Drops old entries of the logs: after 90 days, or after 30 days when the branch no longer has
// the commit (gc.reflogExpire and gc.reflogExpireUnreachable)
procedure ExpireLogs(const Repo: TRepo);
function ReadInput: TBytes;

procedure RegisterMaintenance;

implementation

uses
  Pit.Base,
  Pit.Command,
  Pit.Config,
  Pit.Files,
  Pit.History,
  Pit.Index,
  Pit.Objects,
  Pit.Output,
  Pit.Pack,
  Pit.PackWriter,
  Pit.Platform,
  Pit.Promisors,
  Pit.Refs,
  Pit.Revisions,
  Pit.Submodules,
  Pit.Worktrees,
  Puy.Console,
  System.Classes,
  System.Generics.Collections,
  System.ZLib;

const
  RebaseFiles: array[0..3] of string = ('git-rebase-todo', 'done', 'orig-head', 'onto');
  PackExtensions: array[0..1] of string = ('.idx', '.pack');

function RootsOf(const Repo: TRepo; WithLogs: Boolean): TArray<TOid>;
begin
  var Roots := TVec<TOid>.Create;
  var Seen := THashSet<TOid>.Create;
  try
    var Add: TProc<TOid> :=
        procedure(Id: TOid)
        begin
          if not Id.IsZero and Seen.Add(Id) and Repo.Objects.Exists(Id) then
            Roots.Add(Id);
        end;
    for var Item in Repo.Refs.List do
      Add(Item.Id);
    if WithLogs then
      for var Name in Repo.Refs.LogNames do
        for var Entry in Repo.Refs.ReadLog(Name) do
        begin
          Add(Entry.OldId);
          Add(Entry.NewId);
        end;
    var Special: TArray<string> := [
      'HEAD',
      'ORIG_HEAD',
      'CHERRY_PICK_HEAD',
      'REVERT_HEAD',
      'REBASE_HEAD',
      'BISECT_HEAD',
      'AUTO_MERGE'
    ];
    var Lists: TArray<string> := ['MERGE_HEAD', 'FETCH_HEAD', 'MERGE_AUTOSTASH'];
    for var Info in ListWorktrees(Repo) do
    begin
      var Refs := Repo.Refs;
      if not Info.IsCurrent then
      begin
        Refs := Repo.OpenRefs(Info.GitDir);
        for var Name in Refs.ListNames do
        begin
          var Id: TOid;
          if IsPerWorktree(Name) and Refs.TryRead(Name, Id) then
            Add(Id);
        end;
        if WithLogs then
          for var Name in Refs.LogNames do
            if IsPerWorktree(Name) then
              for var Entry in Refs.ReadLog(Name) do
              begin
                Add(Entry.OldId);
                Add(Entry.NewId);
              end;
      end;
      for var Name in Special do
      begin
        var Id: TOid;
        if Refs.TryRead(Name, Id) then
          Add(Id);
      end;
      for var Name in Lists do
        if IsFile(Info.GitDir + '/' + Name) then
          for var Line in ReadText(Info.GitDir + '/' + Name).Split([NewLine]) do
          begin
            var Id: TOid;
            if TOid.TryParse(Copy(Line, 1, HexSize), Id) then
              Add(Id);
          end;
      for var Name in RebaseFiles do
        if IsFile(Info.GitDir + '/rebase-merge/' + Name) then
          for var Word in ReadText(Info.GitDir + '/rebase-merge/' + Name)
              .Replace(NewLine, ' ')
              .Split([' ']) do
          begin
            var Id: TOid;
            if TOid.TryParse(Word, Id) then
              Add(Id);
          end;
      var IndexPath := Repo.IndexPathOf(Info.GitDir);
      if Info.IsCurrent then
        IndexPath := Repo.IndexPath;
      if IsFile(IndexPath) then
        for var Entry in TIndex.Create(IndexPath, '').Entries do
          if Entry.Mode <> ModeSubmodule then
            Add(Entry.Id);
    end;
  finally
    Seen.Free;
  end;
  Result := Roots.ToArray;
end;

procedure PackRefs(const Repo: TRepo);
begin
  Repo.Refs.Pack(TPackChoice.Everything);
end;

// Drops old entries of the logs: after 90 days, or after 30 days when the branch no longer has
// the commit (gc.reflogExpire and gc.reflogExpireUnreachable)
procedure ExpireLogsOf(const Repo: TRepo; const Refs: TRefStore; const Names: TArray<string>);
const
  Day = 86400;
begin
  var Now := TInstant.Now.ToUnixSeconds;
  for var Name in Names do
  begin
    if not Refs.HasLog(Name) then
      Continue;
    var Entries := Refs.ReadLog(Name);
    var Reached: THashSet<TOid> := nil;
    var Kept := TVec<TReflogEntry>.Create;
    try
      for var Entry in Entries do
      begin
        var Who: string;
        var Email: string;
        var Time: Int64;
        var Zone: string;
        SplitIdent(Entry.Who, Who, Email, Time, Zone);
        if Time < Now - 90 * Day then
          Continue;
        if Time < Now - 30 * Day then
        begin
          var Tip: TOid;
          if Reached = nil then
            if Refs.TryRead(Name, Tip) and
                Repo.Objects.TryPeel(Tip, TObjectKind.Commit, Tip) then
              Reached := Reachable(Repo.Objects, [Tip])
            else
              Reached := THashSet<TOid>.Create;
          if not Reached.Contains(Entry.NewId) then
            Continue;
        end;
        Kept.Add(Entry);
      end;
    finally
      if Reached <> nil then
        Reached.Free;
    end;
    if Kept.Count < Length(Entries) then
      Refs.RewriteLog(Name, Entries, Kept.ToArray);
  end;
end;

procedure ExpireLogs(const Repo: TRepo);
begin
  var Names: TArray<string> := ['HEAD'];
  for var Item in Repo.Refs.List do
    Names := Names + [Item.Name];
  ExpireLogsOf(Repo, Repo.Refs, Names);
  for var Info in ListWorktrees(Repo) do
  begin
    if Info.IsCurrent then
      Continue;
    var Refs := Repo.OpenRefs(Info.GitDir);
    Names := ['HEAD'];
    for var Name in Refs.ListNames do
      if IsPerWorktree(Name) then
        Names := Names + [Name];
    ExpireLogsOf(Repo, Refs, Names);
  end;
end;

function RunCountObjects(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'v|verbose');
  var Repo := Context.Repo;
  var Loose := Repo.Objects.LooseIds;
  var Size: Int64 := 0;
  // Of disk blocks, which Windows does not tell
  var Unit_ := 4096;
  if IsWindows then
    Unit_ := 1;
  for var Id in Loose do
    Inc(Size, (StateOf(Repo.Objects.PathOfLoose(Id)).Size + Unit_ - 1) div Unit_ * Unit_);
  Size := Size div 1024;
  Result := 0;
  if not Args.Has('verbose') then
  begin
    EmitLine(Length(Loose).ToString + ' objects, ' + Size.ToString + ' kilobytes');
    Exit;
  end;
  var Packed_ := 0;
  var PackSize: Int64 := 0;
  for var Pack in Repo.Objects.Packs do
  begin
    Inc(Packed_, Pack.Count);
    Inc(PackSize, StateOf(Pack.Path + '.pack').Size + StateOf(Pack.Path + '.idx').Size);
  end;
  var Both := 0;
  for var Id in Loose do
  begin
    var Pack: TPack;
    if Repo.Objects.FindPacked(Id, Pack) >= 0 then
      Inc(Both);
  end;
  EmitLine('count: ' + Length(Loose).ToString);
  EmitLine('size: ' + Size.ToString);
  EmitLine('in-pack: ' + Packed_.ToString);
  EmitLine('packs: ' + Length(Repo.Objects.Packs).ToString);
  EmitLine('size-pack: ' + (PackSize div 1024).ToString);
  EmitLine('prune-packable: ' + Both.ToString);
  EmitLine('garbage: 0');
  EmitLine('size-garbage: 0');
  for var Store in Repo.Objects.Alternates do
    EmitLine('alternate: ' + Store.Directory);
end;

{ Plumbing for packs }

function ReadInput: TBytes;
begin
  var Data := TMemoryStream.Create;
  var Buffer: TBytes;
  SetLength(Buffer, 65536);
  while True do
  begin
    var Count := TConsole.Input.Read(Buffer, Length(Buffer));
    if Count <= 0 then
      Break;
    Data.WriteBuffer(Buffer, Count);
  end;
  Result := Data.ToBytes;
end;

function RunIndexPack(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'stdin fix-thin o= v strict object-format=');
  Context.AdoptObjectFormat(Args.Get('object-format'));
  if Args.Has('stdin') then
  begin
    var Pack := IndexPack(Context.Repo.Objects, ReadInput);
    SavePack(Context.Repo.Objects, Pack);
    EmitLine('pack'#9 + Pack.Name);
    Exit(0);
  end;
  if Length(Args.All) <> 1 then
    raise EPit.CreateError('usage: pit index-pack [-o <index-file>] (<pack-file> | --stdin)', 129);
  var Path := Context.FullPath(Args.All[0]);
  var Pack := IndexPackFile(Path);
  var Target := Args.Get('o');
  if Target = '' then
  begin
    if not Path.EndsWith('.pack') then
      raise EPit.CreateFmt('packfile name ''%s'' does not end with ''.pack''', [Args.All[0]]);
    Target := Path.Substring(0, Length(Path) - 5) + '.idx';
  end
  else
    Target := Context.FullPath(Target);
  var WantsReverse := False;
  if Target.EndsWith('.idx') then
  begin
    try
      WantsReverse := Context.Repo.Config.GetBool('pack.writereverseindex', True);
    except
      // Without a repository nothing says that it is not wanted
      on EPit do
        WantsReverse := True;
    end;
  end;
  if WantsReverse then
    WriteFile(Target.Substring(0, Length(Target) - 4) + '.rev', Pack.Reverse);
  WriteFile(Target, Pack.Index);
  EmitLine(Pack.Name);
  Result := 0;
end;

function RunUnpackObjects(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'n q strict');
  var Repo := Context.Repo;
  var Pack := IndexPack(Repo.Objects, ReadInput);
  Result := 0;
  if Args.Has('n') then
    Exit;
  // Read back through a temporary index
  var Folder := Repo.GitPath('objects/pack/tmp-unpack');
  WriteFile(Folder + '.pack', Pack.Pack);
  WriteFile(Folder + '.idx', Pack.Index);
  try
    var Source := TPack.Create(Folder, Repo.Objects);
    for var I := 0 to Source.Count - 1 do
    begin
      var Item := Source.ReadAt(Source.OffsetAt(I));
      Repo.Objects.Write(Item.Kind, Item.Data);
    end;
    Source.Close;
  finally
    RemoveFile(Folder + '.idx');
    RemoveFile(Folder + '.pack');
  end;
end;

function RunVerifyPack(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'v|verbose object-format=');
  Context.AdoptObjectFormat(Args.Get('object-format'));
  Result := 0;
  for var Name in Args.All do
  begin
    var Path := Context.FullPath(Name);
    for var Extension in PackExtensions do
      if Path.EndsWith(Extension) then
        Path := Path.Substring(0, Length(Path) - Length(Extension));
    try
      var Rebuilt := IndexPackFile(Path + '.pack');
      if not TPack.Create(Path, nil).HasIndex(Rebuilt.Index) then
        raise EPit.CreateError('index does not match the pack');
      if not Args.Has('verbose') then
        Continue;
      var Pack := TPack.Create(Path, nil);
      var Order: TArray<Int64>;
      SetLength(Order, Pack.Count + 1);
      for var I := 0 to Pack.Count - 1 do
        Order[I] := Pack.OffsetAt(Pack.Order[I]);
      Order[Pack.Count] := Pack.Size - OidSize;
      var Depths := TDictionary<Int64, Integer>.Create;
      try
        var Chains: TArray<Integer> := [0];
        for var I := 0 to Pack.Count - 1 do
        begin
          var Entry := Pack.ReadEntry(Order[I]);
          var Item := Pack.ReadAt(Order[I]);
          var Line := Pack.IdAtOffset(Order[I]).ToHex + ' ' + KindNames[Item.Kind].PadRight(6) +
              ' ' + Entry.Size.ToString + ' ' + (Order[I + 1] - Order[I]).ToString + ' ' +
              Order[I].ToString;
          var Depth := 0;
          if Entry.EntryKind <> TPackEntryKind.Whole then
          begin
            var BaseOffset := Entry.BaseOffset;
            if Entry.EntryKind = TPackEntryKind.RefDelta then
              BaseOffset := Pack.OffsetAt(Pack.Find(Entry.BaseId));
            if not Depths.TryGetValue(BaseOffset, Depth) then
              Depth := 0;
            Inc(Depth);
            Line := Line + ' ' + Depth.ToString + ' ' + Pack.IdAtOffset(BaseOffset).ToHex;
          end;
          Depths.Add(Order[I], Depth);
          while Length(Chains) <= Depth do
            Chains := Chains + [0];
          Chains[Depth] := Chains[Depth] + 1;
          EmitLine(Line);
        end;
        for var I := 0 to High(Chains) do
          if Chains[I] > 0 then
          begin
            var Noun := ' objects';
            if Chains[I] = 1 then
              Noun := ' object';
            if I = 0 then
              EmitLine('non delta: ' + Chains[I].ToString + Noun)
            else
              EmitLine('chain length = ' + I.ToString + ': ' + Chains[I].ToString + Noun);
          end;
      finally
        Depths.Free;
      end;
      EmitLine(Path + '.pack: ok');
    except
      on E: EPit do
      begin
        Note('error: ' + E.Message);
        EmitLine(Name + ': bad');
        Result := 1;
      end;
    end;
  end;
end;

{ fsck }

type
  TChecker = class(TRefObject)
  private
    FRepo: TRepo;
    FErrors: Integer;
    // What each object refers to
    FLinks: TDictionary<TOid, TArray<TOid>>;
    FKinds: TDictionary<TOid, TObjectKind>;
    // The versions of .gitmodules
    FModules: TVec<TOid>;
    procedure Report(const Severity, Id, Text: string);
    procedure CheckTree(const Id: TOid; const Data: TBytes);
    procedure CheckCommit(const Id: TOid; const Data: TBytes);
    procedure CheckTag(const Id: TOid; const Data: TBytes);
    procedure CheckIdent(const Id: TOid; const Kind, Line, Prefix: string);
    procedure CheckObject(const Id: TOid; const Item: TRawObject; IsHashed: Boolean);
    procedure CheckStore(const Store: TObjectStore);
    procedure CheckLink(const Id: TOid; const Entry: TTreeEntry);
    procedure CheckModules;
  public
    Strict: Boolean;
    constructor Create(const ARepo: TRepo);
    destructor Destroy; override;
    function Run(ShowDangling, ShowUnreachable, WithLogs: Boolean): Integer;
  end;

constructor TChecker.Create(const ARepo: TRepo);
begin
  inherited Create;
  FRepo := ARepo;
  FLinks := TDictionary<TOid, TArray<TOid>>.Create;
  FKinds := TDictionary<TOid, TObjectKind>.Create;
  FModules := TVec<TOid>.Create;
end;

destructor TChecker.Destroy;
begin
  FLinks.Free;
  FKinds.Free;
  inherited Destroy;
end;

// Severity is error, warning, which --strict makes an error, or info, which is never one
procedure TChecker.Report(const Severity, Id, Text: string);
begin
  var Level := Severity;
  if Level = 'info' then
    Level := 'warning'
  else if Strict then
    Level := 'error';
  Note(Level + ' in ' + Id + ': ' + Text);
  if Level = 'error' then
    FErrors := FErrors or 1;
end;

// The files that git itself reads
procedure TChecker.CheckLink(const Id: TOid; const Entry: TTreeEntry);
begin
  var Name := 'tree ' + Id.ToHex;
  var IsLink := Entry.Mode = ModeLink;
  // Also as Windows takes it
  case Entry.Name.ToLower.TrimRight(['.', ' ']) of
    '.gitmodules', 'gitmod~1', 'gitmod~2', 'gitmod~3', 'gitmod~4':
      if IsLink then
        Report('error', Name, 'gitmodulesSymlink: .gitmodules is a symbolic link')
      else if not TArray.Contains<TOid>(FModules.ToArray, Entry.Id) then
        FModules.Add(Entry.Id);
    '.gitattributes':
      if IsLink then
        Report('info', Name, 'gitattributesSymlink: .gitattributes is a symlink');
    '.gitignore':
      if IsLink then
        Report('info', Name, 'gitignoreSymlink: .gitignore is a symlink');
    '.mailmap':
      if IsLink then
        Report('info', Name, 'mailmapSymlink: .mailmap is a symlink');
  end;
end;

procedure TChecker.CheckModules;
begin
  for var Id in FModules.ToArray do
  begin
    var Item: TRawObject;
    if not FKinds.ContainsKey(Id) or not FRepo.Objects.TryRead(Id, Item) then
      Continue;
    if Item.Kind <> TObjectKind.Blob then
    begin
      Report(
        'error',
        KindNames[Item.Kind] + ' ' + Id.ToHex,
        'gitmodulesBlob: non-blob found at .gitmodules'
      );
      Continue;
    end;
    for var Problem in ProblemsOfModules(TextOf(Item.Data)) do
      Report(
        IfThen(Problem.StartsWith('gitmodulesParse'), 'info', 'error'),
        'blob ' + Id.ToHex,
        Problem
      );
  end;
end;

procedure TChecker.CheckTree(const Id: TOid; const Data: TBytes);
begin
  var Links := TVec<TOid>.Create;
  var Name := 'tree ' + Id.ToHex;
  var Last := '';
  var At := 0;
  var Entries := ParseTree(Data);
  for var Number := 0 to High(Entries) do
  begin
    var Entry := Entries[Number];
    if Data[At] = 48 then
      Report('warning', Name, 'zeroPaddedFilemode: contains zero-padded file modes');
    At := IndexOfByte(Data, 0, At) + 1 + OidSize;
    case Entry.Mode of
      ModeFile, ModeExecutable, ModeLink, ModeTree, ModeSubmodule, $81B4: ;
    else
      Report('warning', Name, 'badFilemode: contains bad file modes');
    end;
    if Entry.Name = '' then
      Report('warning', Name, 'emptyName: contains empty pathname')
    else if Entry.Name.Contains('/') then
      Report('warning', Name, 'fullPathname: contains full pathnames')
    else if Entry.Name = '.' then
      Report('warning', Name, 'hasDot: contains ''.''')
    else if Entry.Name = '..' then
      Report('warning', Name, 'hasDotdot: contains ''..''')
    else if (Entry.Name[1] = '.') and (Entry.Name.ToLower = '.git') then
      Report('warning', Name, 'hasDotgit: contains ''.git''');
    // The names that matter have a dot or `~`
    if (Entry.Name <> '') and ((Entry.Name[1] = '.') or Entry.Name.Contains('~')) then
      CheckLink(Id, Entry);
    if Entry.Id.IsZero then
      Report('warning', Name, 'nullSha1: contains entries pointing to null sha1');
    // What is between a file and a directory of the same name starts with it too
    var Other := Number - 1;
    while (Other >= 0) and Entries[Other].Name.StartsWith(Entry.Name) do
    begin
      if Length(Entries[Other].Name) = Length(Entry.Name) then
      begin
        Report('error', Name, 'duplicateEntries: contains duplicate file entries');
        Break;
      end;
      Dec(Other);
    end;
    var Key := Entry.Name;
    if Entry.IsTree then
      Key := Key + '/';
    if Key < Last then
      Report('error', Name, 'treeNotSorted: not properly sorted');
    Last := Key;
    if Entry.Mode <> ModeSubmodule then
      Links.Add(Entry.Id);
  end;
  FLinks.Add(Id, Links.ToArray);
end;

procedure TChecker.CheckIdent(const Id: TOid; const Kind, Line, Prefix: string);
begin
  var Name := Kind + ' ' + Id.ToHex;
  var Text := Line.Substring(Length(Prefix));
  var Open := Text.IndexOf('<');
  var Close := Text.IndexOf('>');
  if Open < 0 then
    Report('error', Name, 'missingEmail: invalid author/committer line - missing email')
  else if Close < Open then
    Report('error', Name, 'badEmail: invalid author/committer line - bad email')
  else if (Open > 0) and (Text[Open] <> ' ') then
    Report(
      'error',
      Name,
      'missingSpaceBeforeEmail: invalid author/committer line - missing space before email'
    )
  else
  begin
    var Rest := Text.Substring(Close + 1).Split([' ']);
    if (Length(Rest) <> 3) or (Rest[0] <> '') or not IsDigits(Rest[1]) then
      Report('error', Name, 'badDate: invalid author/committer line - bad date')
    else if (Length(Rest[2]) <> 5) or not IsDigits(Rest[2].Substring(1)) then
      Report('error', Name, 'badTimezone: invalid author/committer line - bad time zone');
  end;
end;

procedure TChecker.CheckCommit(const Id: TOid; const Data: TBytes);
begin
  var Name := 'commit ' + Id.ToHex;
  var Links: TArray<TOid> := [];
  var Lines := TextOf(Data).Split([NewLine]);
  var At := 0;
  var Target: TOid;
  if (Length(Lines) > 0) and Lines[0].StartsWith('tree ') and
      TOid.TryParse(Lines[0].Substring(5), Target) then
  begin
    Links := [Target];
    Inc(At);
  end
  else
    Report('error', Name, 'missingTree: invalid format - expected ''tree'' line');
  // The parents of the boundary of a shallow history are not here
  var IsBoundary := FRepo.Objects.IsShallow(Id);
  while (At < Length(Lines)) and Lines[At].StartsWith('parent ') do
  begin
    if TOid.TryParse(Lines[At].Substring(7), Target) then
    begin
      if not IsBoundary then
        Links := Links + [Target];
    end
    else
      Report('error', Name, 'badParentSha1: invalid ''parent'' line format - bad sha1');
    Inc(At);
  end;
  if (At < Length(Lines)) and Lines[At].StartsWith('author ') then
  begin
    CheckIdent(Id, 'commit', Lines[At], 'author ');
    Inc(At);
  end
  else
    Report('error', Name, 'missingAuthor: invalid format - expected ''author'' line');
  if (At < Length(Lines)) and Lines[At].StartsWith('committer ') then
    CheckIdent(Id, 'commit', Lines[At], 'committer ')
  else
    Report('error', Name, 'missingCommitter: invalid format - expected ''committer'' line');
  if IndexOfByte(Data, 0, 0) >= 0 then
    Report('warning', Name, 'nulInCommit: NUL byte in the commit object body');
  FLinks.Add(Id, Links);
end;

procedure TChecker.CheckTag(const Id: TOid; const Data: TBytes);
begin
  var Name := 'tag ' + Id.ToHex;
  var Tag := ParseTag(Data);
  if Tag.Target.IsZero then
    Report('error', Name, 'missingObject: invalid format - expected ''object'' line');
  if Tag.Kind = TObjectKind.Unknown then
    Report('error', Name, 'missingTypeEntry: invalid format - expected ''type'' line');
  if Tag.Name = '' then
    Report('error', Name, 'missingTagEntry: invalid format - expected ''tag'' line');
  if Tag.Tagger = '' then
    Report('warning', Name, 'missingTaggerEntry: invalid format - expected ''tagger'' line')
  else
    CheckIdent(Id, 'tag', 'tagger ' + Tag.Tagger, 'tagger ');
  FLinks.Add(Id, [Tag.Target]);
end;

procedure TChecker.CheckObject(const Id: TOid; const Item: TRawObject; IsHashed: Boolean);
begin
  if FKinds.ContainsKey(Id) then
    Exit;
  if not IsHashed and (HashObject(Item.Kind, Item.Data) <> Id) then
  begin
    Note('error: ' + Id.ToHex + ': hash-path mismatch, found contents of another object');
    FErrors := FErrors or 1;
    Exit;
  end;
  FKinds.Add(Id, Item.Kind);
  try
    case Item.Kind of
      TObjectKind.Tree: CheckTree(Id, Item.Data);
      TObjectKind.Commit: CheckCommit(Id, Item.Data);
      TObjectKind.Tag: CheckTag(Id, Item.Data);
    end;
  except
    on E: EPit do
    begin
      Report('error', KindNames[Item.Kind] + ' ' + Id.ToHex, E.Message);
      if not FLinks.ContainsKey(Id) then
        FLinks.Add(Id, []);
    end;
    on E: ERangeError do
    begin
      Report('error', KindNames[Item.Kind] + ' ' + Id.ToHex, 'badTree: cannot be parsed');
      if not FLinks.ContainsKey(Id) then
        FLinks.Add(Id, []);
    end;
  end;
end;

procedure TChecker.CheckStore(const Store: TObjectStore);
begin
  for var Id in Store.LooseIds do
    try
      CheckObject(Id, Store.ReadLoose(Id), False);
    except
      on E: EPit do
      begin
        Note('error: ' + Id.ToHex + ': object corrupt or missing: ' + E.Message);
        FErrors := FErrors or 1;
      end;
    end;
  for var Pack in Store.Packs do
    try
      // One pass over the pack, in which every object is made once
      var Rebuilt := IndexPackFile(
        Pack.FileName,
        procedure(const Id: TOid; const Item: TRawObject)
        begin
          CheckObject(Id, Item, True);
        end
      );
      if not Pack.HasIndex(Rebuilt.Index) then
        raise EPit.Create('the index does not match');
    except
      on E: EPit do
      begin
        Note('error: ' + Pack.Path + '.pack: ' + E.Message);
        FErrors := FErrors or 1;
      end;
    end;
end;

function TChecker.Run(ShowDangling, ShowUnreachable, WithLogs: Boolean): Integer;
begin
  CheckStore(FRepo.Objects);
  for var Store in FRepo.Objects.Alternates do
    CheckStore(Store);
  CheckModules;
  var Promised: THashSet<TOid> := nil;
  if IsPartial(FRepo) then
    Promised := PromisedObjects(FRepo, True);

  if FRepo.HeadCommit.IsZero then
    if FRepo.Refs.HeadBranch <> '' then
      Note(
        'notice: HEAD points to an unborn branch (' + ShortRefName(FRepo.Refs.HeadBranch) + ')'
      );
  var Pending := TVec<TOid>.Create;
  var Reached := THashSet<TOid>.Create;
  var Missing := THashSet<TOid>.Create;
  var Referred := THashSet<TOid>.Create;
  try
    // Whether a promisor has the object that is not here
    var IsPromised: TFunc<TOid, Boolean> :=
        function(Id: TOid): Boolean
        begin
          Result := (Promised <> nil) and Promised.Contains(Id);
        end;
    var AddRoot: TProc<TOid, string> :=
        procedure(Id: TOid; Name: string)
        begin
          if FKinds.ContainsKey(Id) then
            Pending.Add(Id)
          else if not IsPromised(Id) then
          begin
            Note('error: ' + Name + ': invalid sha1 pointer ' + Id.ToHex);
            FErrors := FErrors or 2;
          end;
        end;
    var Names: TArray<string> := ['HEAD'];
    for var Item in FRepo.Refs.List do
    begin
      AddRoot(Item.Id, Item.Name);
      Names := Names + [Item.Name];
    end;
    if not FRepo.HeadCommit.IsZero then
      AddRoot(FRepo.HeadCommit, 'HEAD');
    // References that stand for nothing
    for var Name in FRepo.Refs.ListNames do
      if not FRepo.Refs.Exists(Name) then
        AddRoot(TOid.Zero, Name);
    if WithLogs then
      for var Name in Names do
        for var Entry in FRepo.Refs.ReadLog(Name) do
        begin
          if not Entry.OldId.IsZero then
            AddRoot(Entry.OldId, Name);
          if not Entry.NewId.IsZero then
            AddRoot(Entry.NewId, Name);
        end;
    for var Info in ListWorktrees(FRepo) do
    begin
      var IndexPath := FRepo.IndexPathOf(Info.GitDir);
      if Info.IsCurrent then
        IndexPath := FRepo.IndexPath
      else
      begin
        if not Info.Head.IsZero then
          AddRoot(Info.Head, Info.RefName('HEAD'));
        var Refs := FRepo.OpenRefs(Info.GitDir);
        for var Name in Refs.ListNames do
        begin
          var Id: TOid;
          if IsPerWorktree(Name) and Refs.TryRead(Name, Id) then
            AddRoot(Id, Info.RefName(Name));
        end;
        if WithLogs then
          for var Name in Refs.LogNames do
            if IsPerWorktree(Name) then
              for var Entry in Refs.ReadLog(Name) do
                for var Id in [Entry.OldId, Entry.NewId] do
                  if not Id.IsZero then
                    AddRoot(Id, Info.RefName(Name));
      end;
      if IsFile(IndexPath) then
        for var Entry in TIndex.Create(IndexPath, '').Entries do
          if (Entry.Mode <> ModeSubmodule) and not Entry.IntentToAdd then
            if FKinds.ContainsKey(Entry.Id) then
              Pending.Add(Entry.Id)
            else if not IsPromised(Entry.Id) then
              Missing.Add(Entry.Id);
    end;
    while Pending.Count > 0 do
    begin
      var Id := Pending.Pop;
      if not Reached.Add(Id) then
        Continue;
      var Links: TArray<TOid>;
      if not FLinks.TryGetValue(Id, Links) then
        Continue;
      for var Link in Links do
        if FKinds.ContainsKey(Link) then
          Pending.Add(Link)
        else if (Link <> EmptyTree) and not IsPromised(Link) and Missing.Add(Link) then
        begin
          EmitLine('broken link from ' + KindNames[FKinds[Id]].PadLeft(7) + ' ' + Id.ToHex);
          EmitLine('              to unknown ' + Link.ToHex);
        end;
    end;
    for var Id in Missing.ToArray do
    begin
      EmitLine('missing object ' + Id.ToHex);
      FErrors := FErrors or 2;
    end;
    if ShowDangling or ShowUnreachable then
    begin
      for var Links in FLinks.Values do
        for var Link in Links do
          Referred.Add(Link);
      for var Pair in FKinds do
        if not Reached.Contains(Pair.Key) then
          if ShowUnreachable then
            EmitLine('unreachable ' + KindNames[Pair.Value] + ' ' + Pair.Key.ToHex)
          else if not Referred.Contains(Pair.Key) then
            EmitLine('dangling ' + KindNames[Pair.Value] + ' ' + Pair.Key.ToHex);
    end;
  finally
    Reached.Free;
    Missing.Free;
    Referred.Free;
    if Promised <> nil then
      Promised.Free;
  end;
  Result := FErrors;
end;

function RunFsck(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'strict full dangling unreachable reflogs progress v|verbose'
  );
  Context.Repo.Objects.IgnoresReplacements := True;
  var Checker := TChecker.Create(Context.Repo);
  Checker.Strict := Args.Has('strict');
  var NoDangling := False;
  var NoLogs := False;
  for var Text in Context.Arguments do
  begin
    NoDangling := NoDangling or (Text = '--no-dangling');
    NoLogs := NoLogs or (Text = '--no-reflogs');
  end;
  Result := Checker.Run(not NoDangling, Args.Has('unreachable'), not NoLogs);
end;

procedure RegisterMaintenance;
begin
  RegisterCommand('fsck', 'Check the objects and what they refer to', RunFsck);
  RegisterCommand('count-objects', 'Count the loose and packed objects', RunCountObjects);
  RegisterCommand('index-pack', 'Make the index of a pack', RunIndexPack);
  RegisterCommand('unpack-objects', 'Store the objects of a pack one by one', RunUnpackObjects);
  RegisterCommand('verify-pack', 'Check a pack and its index', RunVerifyPack);
end;

end.
