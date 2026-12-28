unit Pit.Plumbing;

// The commands for objects, trees, references and the configuration.

interface

procedure RegisterPlumbing;

implementation

uses
  Pit.Base,
  Pit.Command,
  Pit.Config,
  Pit.Convert,
  Pit.Drivers,
  Pit.Files,
  Pit.Format,
  Pit.History,
  Pit.Ignore,
  Pit.Index,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.PathSpec,
  Pit.Platform,
  Pit.RefList,
  Pit.Refs,
  Pit.Repo,
  Pit.Revisions,
  Pit.Submodules,
  Pit.WorkTree,
  Pit.Worktrees,
  Puy.Console,
  System.Classes,
  System.Generics.Collections,
  System.SysUtils;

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

function InputLines: TArray<string>;
begin
  var Text := Chomp(TextOf(ReadInput));
  if Text = '' then
    Exit([]);
  Result := Text.Split([NewLine]);
end;

function RunInit(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'bare q|quiet b|initial-branch= object-format= ref-format='
  );
  var Directory := Context.Directory;
  if Length(Args.Free) > 0 then
    Directory := AbsolutePath(Context.FullPath(Args.Free[0]));
  MakeDirectories(Directory);
  var GitDir := Directory;
  if not Args.Has('bare') then
    GitDir := JoinPath(Directory, '.git');
  var Shown := GitDir;
  if FileExists(GitDir) then
  begin
    Shown := ReadGitFile(GitDir);
    GitDir := CommonDirOf(Shown);
  end;
  var Config := TConfig.Create;
  Config.LoadAll('');
  var Branch := Args.Get('initial-branch', Config.Get('init.defaultbranch', 'master'));
  if not IsValidRefName('refs/heads/' + Branch) then
    raise EPit.CreateFmt('invalid initial branch name: ''%s''', [Branch]);
  var Format := Args.Get('object-format', EnvVar('GIT_DEFAULT_HASH'));
  if Format <> '' then
    UseObjectFormat(Format);
  var IsNew := not FileExists(GitDir + '/HEAD', False);
  if IsNew then
    InitRepo(
      GitDir,
      Args.Has('bare'),
      Branch,
      ChooseRefFormat(Args.Get('ref-format'), Config)
    )
  else
  begin
    // The settings tell what is there
    var Wanted := ObjectFormat;
    var Known := TRepo.Create(CommonDirOf(GitDir), Directory, '', []);
    if (Format <> '') and (Wanted <> ObjectFormat) then
      raise EPit.Create('attempt to reinitialize repository with different hash');
    if Args.Has('ref-format') and
        (ChooseRefFormat(Args.Get('ref-format'), Config) <> Known.Refs.Format) then
      raise EPit.Create(
        'attempt to reinitialize repository with different reference storage format'
      );
    InitRepo(GitDir, Args.Has('bare'), Branch, Known.Refs.Format);
  end;
  if not Args.Has('quiet') then
    if IsNew then
      EmitLine('Initialized empty Git repository in ' + GitDir + '/')
    else
      EmitLine('Reinitialized existing Git repository in ' + Shown + '/');
  Result := 0;
end;

function RunHashObject(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'w stdin t= path= no-filters stdin-paths');
  if Args.Has('path') and (Args.Has('no-filters') or Args.Has('stdin-paths')) then
  begin
    var Other := '--no-filters';
    if Args.Has('stdin-paths') then
      Other := '--stdin-paths';
    var Text := 'Can''t use --path with ' + Other;
    if Other = '--stdin-paths' then
      Text := 'Can''t use --stdin-paths with --path';
    raise EPit.CreateError(
      Text + #10'usage: pit hash-object [-t <type>] [-w] [--path=<file> | --no-filters]',
      129
    );
  end;
  Context.AdoptObjectFormat;
  var Kind := KindFromName(Args.Get('t', 'blob'));
  if Kind = TObjectKind.Unknown then
    raise EPit.CreateFmt('invalid object type "%s"', [Args.Get('t')]);
  var Show: TProc<TBytes> :=
      procedure(Data: TBytes)
      begin
        // The parsers raise an exception for malformed contents
        case Kind of
          TObjectKind.Tree: ParseTree(Data);
          TObjectKind.Commit: ParseCommit(TOid.Zero, Data);
        end;
        if Args.Has('w') then
          EmitLine(Context.Repo.Objects.Write(Kind, Data).ToHex)
        else
          EmitLine(HashObject(Kind, Data).ToHex);
      end;
  // As the file would be stored at the path
  var Convert: TFunc<string, TBytes, TBytes> :=
      function(Path: string; Data: TBytes): TBytes
      begin
        Result := Data;
        if Args.Has('no-filters') or (Kind <> TObjectKind.Blob) then
          Exit;
        // Without a repository there are no attributes
        var Repo: TRepo := nil;
        try
          Repo := Context.Repo;
        except
          on EPit do
            Exit;
        end;
        if Args.Has('path') then
          Path := Args.Get('path');
        Path := Repo.Prefix + SlashPath(Path);
        if IsRooted(Path) then
          Path := Path.Substring(Path.LastIndexOf('/') + 1);
        Result := ConverterOf(Repo).ToStored(Path, Data, TStoreMode.Checked);
      end;
  if Args.Has('stdin') then
    if Args.Has('path') then
      Show(Convert('', ReadInput))
    else
      Show(ReadInput);
  var Paths := Args.All;
  if Args.Has('stdin-paths') then
    Paths := Paths + InputLines;
  for var Path in Paths do
  begin
    if not IsFile(Context.FullPath(Path)) then
      raise EPit.CreateFmt('could not open ''%s'' for reading: No such file or directory', [Path]);
    Show(Convert(Path, ReadFile(Context.FullPath(Path))));
  end;
  Result := 0;
end;

function TreeLine(const Entry: TTreeEntry; const Name: string): string;
begin
  var Kind := 'blob';
  if Entry.IsTree then
    Kind := 'tree'
  else if Entry.Mode = ModeSubmodule then
    Kind := 'commit';
  Result := IntToOctal(Entry.Mode).PadLeft(6, '0') + ' ' + Kind + ' ' + Entry.Id.ToHex + #9 +
      QuotePath(Name);
end;

// The contents as they would be in the work tree, or as the program of `diff` shows them
function FilteredBlob(
  const Repo: TRepo;
  const Path: string;
  const Id: TOid;
  AsText: Boolean
): TBytes;
begin
  Result := Repo.Objects.ReadBlob(Id);
  if AsText then
    Result := ConvertToText(Repo, DiffDriverOf(Repo, Path), Result, Id)
  else
    Result := ConverterOf(Repo).ToWork(Path, Result, Id);
end;

procedure ShowBatch(
  const Repo: TRepo;
  const Given: string;
  WithContents, Filters, AsText: Boolean
);
begin
  var Name := Given;
  var Path := '';
  if Filters or AsText then
  begin
    // `OBJECT PATH`
    var Space := Given.IndexOf(' ');
    if Space >= 0 then
    begin
      Name := Given.Substring(0, Space);
      Path := Given.Substring(Space + 1);
    end;
  end;
  var Id: TOid;
  var Item: TRawObject;
  if not TryResolve(Repo, Name, Id) or not Repo.Objects.TryRead(Id, Item) then
  begin
    EmitLine(Name + ' missing');
    Exit;
  end;
  EmitLine(Id.ToHex + ' ' + KindNames[Item.Kind] + ' ' + Length(Item.Data).ToString);
  if WithContents then
  begin
    if (Filters or AsText) and (Item.Kind = TObjectKind.Blob) then
    begin
      if Path = '' then
        raise EPit.CreateFmt('missing path for ''%s''', [Id.ToHex]);
      Item.Data := FilteredBlob(Repo, Path, Id, AsText);
    end;
    EmitBytes(Item.Data);
    EmitLine('');
  end;
end;

// Every object once, in the order of the names
function AllObjects(const Objects: TObjectStore): TArray<TOid>;
begin
  var Names := TStringList.Create;
  try
    Names.Sorted := True;
    Names.Duplicates := TDuplicates.dupIgnore;
    for var Id in Objects.LooseIds do
      Names.Add(Id.ToHex);
    for var Pack in Objects.Packs do
      for var I := 0 to Pack.Count - 1 do
        Names.Add(Pack.IdAt(I).ToHex);
    SetLength(Result, Names.Count);
    for var I := 0 to Names.Count - 1 do
      Result[I] := TOid.Parse(Names[I]);
  finally
    Names.Free;
  end;
end;

function RunCatFile(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    't s p e batch batch-check batch-all-objects filters textconv path='
  );
  var Repo := Context.Repo;
  Result := 0;
  if Args.Has('batch') or Args.Has('batch-check') then
  begin
    if Args.Has('batch-all-objects') then
      for var Id in AllObjects(Repo.Objects) do
        ShowBatch(Repo, Id.ToHex, Args.Has('batch'), False, False)
    else
      for var Line in InputLines do
        ShowBatch(
          Repo,
          Line,
          Args.Has('batch'),
          Args.Has('filters'),
          Args.Has('textconv')
        );
    Exit;
  end;
  var Names := Args.All;
  if (Length(Names) = 0) or (Length(Names) > 2) then
    raise EPit.CreateError('usage: pit cat-file (-t | -s | -e | -p | <type>) <object>', 129);
  if Args.Has('path') and not Args.Has('filters') and not Args.Has('textconv') then
    raise EPit.CreateError(
      '''--path=<path|tree-ish>'' needs ''--filters'' or ''--textconv''',
      129
    );
  var Id := Resolve(Repo, Names[High(Names)]);
  if Args.Has('filters') or Args.Has('textconv') then
  begin
    var Path := Args.Get('path');
    var Colon := Names[0].IndexOf(':');
    if (Path = '') and (Colon >= 0) then
      Path := Names[0].Substring(Colon + 1);
    if Path = '' then
      raise EPit.CreateFmt(
        '<object>:<path> required, only <object> ''%s'' given',
        [Names[0]]
      );
    if Repo.Objects.Read(Id).Kind = TObjectKind.Blob then
      EmitBytes(FilteredBlob(Repo, Path, Id, Args.Has('textconv')))
    else
      EmitBytes(Repo.Objects.Read(Id).Data);
    Exit;
  end;
  if Length(Names) = 2 then
  begin
    var Kind := KindFromName(Names[0]);
    if Kind = TObjectKind.Unknown then
      raise EPit.CreateFmt('invalid object type "%s"', [Names[0]]);
    if not Repo.Objects.TryPeel(Id, Kind, Id) then
      raise EPit.CreateFmt('pit cat-file %s: bad file', [Names[1]]);
    EmitBytes(Repo.Objects.Read(Id).Data);
    Exit;
  end;
  if Args.Has('e') then
  begin
    // In a partial clone this gets it
    var Kind: TObjectKind;
    var Size: Integer;
    if not Repo.Objects.TryHead(Id, Kind, Size) then
      Exit(1);
    Exit;
  end;
  var Item: TRawObject;
  if not Repo.Objects.TryRead(Id, Item) then
    raise EPit.CreateFmt('Not a valid object name %s', [Names[0]]);
  if Args.Has('t') then
    EmitLine(KindNames[Item.Kind])
  else if Args.Has('s') then
    EmitLine(Length(Item.Data).ToString)
  else if Item.Kind = TObjectKind.Tree then
    for var Entry in ParseTree(Item.Data) do
      EmitLine(TreeLine(Entry, Entry.Name))
  else
    EmitBytes(Item.Data);
end;

function RunWriteTree(const Context: TContext): Integer;
begin
  var Index := TIndex.Create(Context.Repo.IndexPath, Context.Repo.WorkTree);
  EmitLine(WriteTreeOf(Index, Context.Repo.Objects).ToHex);
  // Keeps the names of the trees
  if Index.HasNewTrees then
    Index.SaveRefreshed;
  Result := 0;
end;

function RunReadTree(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'empty');
  var Repo := Context.Repo;
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
  Index.Clear;
  for var Name in Args.Free do
  begin
    var Pending := TVec<string>.Create;
    var Trees := TVec<TOid>.Create;
    Pending.Add('');
    Trees.Add(ResolveKind(Repo, Name, TObjectKind.Tree));
    while Pending.Count > 0 do
    begin
      var Prefix := Pending.Pop;
      for var Entry in Repo.Objects.ReadTree(Trees.Pop) do
        if Entry.IsTree then
        begin
          Pending.Add(Prefix + Entry.Name + '/');
          Trees.Add(Entry.Id);
        end
        else
          Index.Put(MakeEntry(Prefix + Entry.Name, Entry.Mode, Entry.Id));
    end;
  end;
  Index.Save;
  Result := 0;
end;

function RunCommitTree(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'p= m= F=');
  var Repo := Context.Repo;
  if Length(Args.Free) <> 1 then
    raise EPit.CreateError('must give exactly one tree', 128);
  var Tree := ResolveKind(Repo, Args.Free[0], TObjectKind.Tree);
  var Parents: TArray<TOid> := [];
  for var Name in Args.GetAll('p') do
  begin
    var Id := ResolveCommit(Repo, Name);
    var Known := False;
    for var Parent in Parents do
      Known := Known or (Parent = Id);
    if Known then
      Note('error: duplicate parent ' + Id.ToHex + ' ignored')
    else
      Parents := Parents + [Id];
  end;
  var Message := '';
  for var Text in Args.GetAll('m') do
  begin
    if Message <> '' then
      Message := Message + NewLine;
    Message := Message + Chomp(Text) + NewLine;
  end;
  if Args.Has('F') then
    if Args.Get('F') = '-' then
      Message := Message + TextOf(ReadInput)
    else
      Message := Message + ReadText(Context.FullPath(Args.Get('F')))
  else if not Args.Has('m') then
    Message := TextOf(ReadInput);
  var Data := BuildCommit(Tree, Parents, Repo.AuthorIdent, Repo.CommitterIdent, Message);
  EmitLine(Repo.Objects.Write(TObjectKind.Commit, Data).ToHex);
  Result := 0;
end;

procedure ListTree(
  const Repo: TRepo;
  const Tree: TOid;
  const Prefix: string;
  const Args: TArgs;
  const Paths: TArray<string>
);
begin
  for var Entry in Repo.Objects.ReadTree(Tree) do
  begin
    var Path := Prefix + Entry.Name;
    var Wanted := Length(Paths) = 0;
    var Below := False;
    for var Item in Paths do
    begin
      var Name := Item;
      if Name.EndsWith('/') then
        Name := Name.Substring(0, Length(Name) - 1);
      Wanted := Wanted or ((Path = Name) and not (Item.EndsWith('/') and Entry.IsTree)) or
          Path.StartsWith(Name + '/');
      Below := Below or Name.StartsWith(Path + '/') or (Item = Path + '/');
    end;
    if Entry.IsTree and (Below or (Wanted and Args.Has('r'))) then
    begin
      if Args.Has('t') then
        EmitLine(TreeLine(Entry, Path));
      ListTree(Repo, Entry.Id, Path + '/', Args, Paths);
      Continue;
    end;
    if not Wanted or (Args.Has('d') and not Entry.IsTree) then
      Continue;
    if Args.Has('name-only') then
      EmitLine(QuotePath(Path))
    else
      EmitLine(TreeLine(Entry, Path));
  end;
end;

function RunLsTree(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'r t d name-status|name-only');
  if Length(Args.Free) = 0 then
    raise EPit.CreateError('usage: pit ls-tree [-r] [-t] [-d] <tree-ish> [<path>...]', 129);
  var Repo := Context.Repo;
  var Tree := ResolveKind(Repo, Args.Free[0], TObjectKind.Tree);
  ListTree(Repo, Tree, '', Args, Copy(Args.Free, 1, Length(Args.Free)) + Args.AfterDashes);
  Result := 0;
end;

// The entries of an index, and in place of submodules those of theirs
procedure CollectEntries(const Repo: TRepo; const Prefix: string; const Found: TVec<TIndexEntry>);
begin
  var Modules := TSubmodules.Create(Repo);
  for var Entry in TIndex.Create(Repo.IndexPath, Repo.WorkTree).Entries do
  begin
    var Module: TSubmodule;
    if (Entry.Mode = ModeSubmodule) and Modules.TryFind(Entry.Path, Module) and
        IsActive(Repo, Module) and IsPopulated(Repo, Entry.Path) then
      CollectEntries(OpenSubmodule(Repo, Entry.Path), Prefix + Entry.Path + '/', Found)
    else
    begin
      var Item := Entry;
      Item.Path := Prefix + Entry.Path;
      Found.Add(Item);
    end;
  end;
end;

function RunLsFiles(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    's|stage c|cached o|others u|unmerged d|deleted m|modified i|ignored exclude-standard z ' +
        'error-unmatch full-name eol t v resolve-undo recurse-submodules no-recurse-submodules'
  );
  var Repo := Context.Repo;
  var Recurses := Args.Has('recurse-submodules') and not Args.Has('no-recurse-submodules');
  if Recurses then
  begin
    var Unsupported: TArray<string> := ['others', 'deleted', 'modified', 'unmerged', 'ignored'];
    for var Text in Unsupported do
      if Args.Has(Text) then
        raise EPit.Create('ls-files --recurse-submodules unsupported mode');
    if Args.Has('error-unmatch') then
      raise EPit.Create('ls-files --recurse-submodules does not support --error-unmatch');
  end;
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
  var Spec := TPathSpec.Create(Repo, Args.All);
  var Stop := NewLine;
  if Args.Has('z') then
    Stop := #0;
  var Name: TFunc<string, string> :=
      function(Path: string): string
      begin
        Result := Path;
        if not Args.Has('full-name') then
          Result := RelativeTo(Repo.Prefix, Path);
        if not Args.Has('z') then
          Result := QuotePath(Result);
      end;
  // The line breaks in the index and in the work tree, and the attributes about them
  var Eol: TFunc<string, string, string> :=
      function(Path, InIndex: string): string
      begin
        Result := '';
        if not Args.Has('eol') then
          Exit;
        var State := StateOf(Repo.FullPath(Path));
        var InFile := '';
        if State.Exists and (State.Kind = TFileKind.fkFile) then
          InFile := EolText(ReadFile(Repo.FullPath(Path)));
        Result := 'i/' + InIndex.PadRight(5) + ' w/' + InFile.PadRight(5) + ' attr/' +
            EolAttributeText(Repo, Path).PadRight(17) + #9;
      end;
  // Without a path only the files below the current directory are listed
  var InScope: TFunc<string, Boolean> :=
      function(Path: string): Boolean
      begin
        if Spec.IsEmpty then
          Result := Path.StartsWith(Repo.Prefix)
        else
          Result := Spec.Matches(Path);
      end;
  if Args.Has('others') then
  begin
    Repo.NeedWorkTree;
    var Tree := TWorkTree.Create(Repo);
    var Ignored := TVec<string>.Create;
    var Found := Tree.Untracked(Index, nil, TUntrackedMode.All, Ignored);
    if Args.Has('ignored') then
      Found := Ignored.ToArray
    else if not Args.Has('exclude-standard') then
      Found := Found + Ignored.ToArray;
    TArray.Sort<string>(Found);
    for var Path in Found do
      if InScope(Path) then
      begin
        if Args.Has('t') or Args.Has('v') then
          Emit('? ');
        Emit(Eol(Path, '') + Name(Path) + Stop);
      end;
  end;
  // H for cached, S for one that is not in the work tree, M for unmerged, and with -v in lowercase
  // when changes are not looked for. A changed file has C, and a deleted one R.
  var Tag: TFunc<TIndexEntry, string, string> :=
      function(Entry: TIndexEntry; Letter: string): string
      begin
        if not (Args.Has('t') or Args.Has('v')) then
          Exit('');
        Result := Letter;
        if (Letter = 'H') and Entry.SkipWorktree then
          Result := 'S';
        if (Entry.Stage > 0) and (Letter = 'H') then
          Result := 'M';
        if Args.Has('v') and Entry.AssumeValid then
          Result := Result.ToLower;
        Result := Result + ' ';
      end;
  // An entry is listed once for each reason
  var ShowsStage := Args.Has('stage') or Args.Has('unmerged');
  var ShowsAll := Args.Has('cached') or ShowsStage or
      not (Args.Has('others') or Args.Has('deleted') or Args.Has('modified') or
      Args.Has('resolve-undo'));
  var Changed := TDictionary<string, string>.Create;
  var Tree: TWorkTree := nil;
  try
    if Args.Has('deleted') or Args.Has('modified') then
    begin
      Repo.NeedWorkTree;
      Tree := TWorkTree.Create(Repo);
      for var Change in Tree.Changes(Index, nil, False) do
        Changed.AddOrSetValue(Change.Path, Change.Status);
    end;
    var Entries := Index.Entries;
    if Recurses then
    begin
      var Found := TVec<TIndexEntry>.Create;
      CollectEntries(Repo, '', Found);
      Entries := Found.ToArray;
    end;
    for var Entry in Entries do
    begin
      if Args.Has('unmerged') and (Entry.Stage = 0) or not InScope(Entry.Path) then
        Continue;
      var Status := '';
      if not Changed.TryGetValue(Entry.Path, Status) then
        Status := '';
      // Each version of a conflict is compared with the file on its own
      if (Entry.Stage > 0) and (Args.Has('deleted') or Args.Has('modified')) then
      begin
        var State := StateOf(Repo.FullPath(Entry.Path));
        if not State.Exists then
          Status := 'D'
        else if (State.Kind = TFileKind.fkDirectory) or
            (Tree.ModeOf(State) <> Entry.Mode) or
            (HashObject(TObjectKind.Blob, Tree.ReadContents(Entry.Path, State)) <> Entry.Id) then
          Status := 'M';
      end;
      var Letters := '';
      if ShowsAll then
        Letters := 'H';
      // Where a directory has taken the place the file is not deleted but modified
      if Args.Has('deleted') and (Status = 'D') and
          not IsDirectory(Repo.FullPath(Entry.Path)) then
        Letters := Letters + 'R'
      else if Args.Has('deleted') and Entry.AssumeValid and not Entry.SkipWorktree and
          not StateOf(Repo.FullPath(Entry.Path)).Exists then
        // Also when changes are not looked for
        Letters := Letters + 'R';
      if Args.Has('modified') and (Status <> '') then
        Letters := Letters + 'C';
      for var Letter in Letters do
      begin
        Emit(Tag(Entry, Letter));
        if ShowsStage then
          Emit(
            IntToOctal(Entry.Mode) + ' ' + Entry.Id.ToHex + ' ' + Entry.Stage.ToString + #9
          );
        var InIndex := '';
        if Args.Has('eol') and ((Entry.Mode = ModeFile) or (Entry.Mode = ModeExecutable)) then
          InIndex := EolText(Repo.Objects.ReadBlob(Entry.Id));
        Emit(Eol(Entry.Path, InIndex) + Name(Entry.Path) + Stop);
      end;
    end;
  finally
    Changed.Free;
  end;
  if Args.Has('resolve-undo') then
    for var Undo in Index.UndoEntries do
      if InScope(Undo.Path) then
        for var I := 0 to 2 do
          if Undo.Modes[I] <> 0 then
            Emit(
              IntToOctal(Undo.Modes[I]) + ' ' + Undo.Ids[I].ToHex + ' ' + (I + 1).ToString + #9 +
                  Name(Undo.Path) + Stop
            );
  if Args.Has('error-unmatch') then
    Spec.CheckAllMatched;
  Result := 0;
end;

function RunUpdateIndex(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'add remove cacheinfo refresh force-remove q really-refresh index-version= ' +
        'show-index-version skip-worktree no-skip-worktree assume-unchanged no-assume-unchanged ' +
        'unresolve clear-resolve-undo'
  );
  var Repo := Context.Repo;
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
  var Names := Args.All;
  if Args.Has('cacheinfo') then
  begin
    var Parts: TArray<string> := Names;
    if (Length(Names) = 1) and Names[0].Contains(',') then
    begin
      var First := Names[0].IndexOf(',');
      Parts := [
        Names[0].Substring(0, First),
        Names[0].Substring(First + 1, HexSize),
        Names[0].Substring(First + 2 + HexSize)
      ];
    end;
    if Length(Parts) <> 3 then
      raise EPit.CreateError('option ''cacheinfo'' expects <mode>,<sha1>,<path>', 129);
    if not Args.Has('add') and not Index.Contains(Parts[2]) then
      raise EPit.Create(
        Parts[2] + ': cannot add to the index - missing --add option?'
      );
    Index.MakeRoom([Parts[2]]);
    Index.Put(MakeEntry(Parts[2], OctalToInt(Parts[0]), TOid.Parse(Parts[1])));
    Index.Save;
    Exit(0);
  end;
  if Args.Has('index-version') then
  begin
    var Version := Args.GetInt('index-version', 0);
    if (Version < 2) or (Version > 4) then
      raise EPit.CreateFmt('index-version %d not in range: 2..4', [Version]);
    Index.Version := Version;
  end;
  if Args.Has('show-index-version') then
    EmitLine(Index.Version.ToString);
  if Args.Has('clear-resolve-undo') then
    Index.ClearUndo;
  Repo.NeedWorkTree;
  var Tree := TWorkTree.Create(Repo);
  Result := 0;
  for var Name in Names do
  begin
    var Path := RepoPath(Repo, Name);
    if Args.Has('unresolve') then
    begin
      Index.Unresolve(Path);
      Continue;
    end;
    if Args.Has('skip-worktree') or Args.Has('no-skip-worktree') or
        Args.Has('assume-unchanged') or Args.Has('no-assume-unchanged') then
    begin
      var Entry: TIndexEntry;
      if not Index.TryGet(Path, Entry) then
        raise EPit.Create('Unable to mark file ' + Path);
      if Args.Has('skip-worktree') or Args.Has('no-skip-worktree') then
        Entry.SkipWorktree := Args.Has('skip-worktree');
      if Args.Has('assume-unchanged') or Args.Has('no-assume-unchanged') then
        Entry.AssumeValid := Args.Has('assume-unchanged');
      Index.Put(Entry);
      Continue;
    end;
    if Args.Has('force-remove') then
    begin
      Index.Remove(Path);
      Continue;
    end;
    var State := StateOf(Repo.FullPath(Path));
    if not State.Exists then
    begin
      if not Args.Has('remove') then
        raise EPit.CreateError(Path + ': does not exist and --remove not passed', 128);
      Index.Remove(Path);
      Continue;
    end;
    if not Index.Contains(Path) and not Args.Has('add') then
      raise EPit.CreateError(Path + ': cannot add to the index - missing --add option?', 128);
    Index.Put(Tree.StoreFile(Path));
  end;
  if Args.Has('really-refresh') then
    for var Entry in Index.Entries do
      if Entry.AssumeValid then
      begin
        var Looked := Entry;
        Looked.AssumeValid := False;
        Index.Put(Looked);
      end;
  if Args.Has('refresh') or Args.Has('really-refresh') then
    for var Change in Tree.Changes(Index, nil, False) do
    begin
      EmitLine(Change.Path + ': needs update');
      Result := 1;
    end;
  Index.Save;
end;

function RunRevParse(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'verify q|quiet short=? abbrev-ref symbolic-full-name git-dir show-toplevel ' +
        'is-bare-repository is-inside-work-tree show-prefix absolute-git-dir all ' +
        'git-common-dir git-path= is-inside-git-dir show-cdup path-format= show-ref-format ' +
        'show-superproject-working-tree is-shallow-repository'
  );
  var Repo := Context.Repo;
  Result := 0;
  // A path as the user would write it from here, or as a whole
  var Show: TProc<string, string> :=
      procedure(Path, Short: string)
      begin
        if Args.Get('path-format') = 'absolute' then
          EmitLine(Path)
        else if Args.Get('path-format') = 'relative' then
          EmitLine(RelativePath(Context.Directory, Path))
        else
          EmitLine(Short);
      end;
  // git moves to the top of the work tree first, and shows the directory from there
  var IsNear := (Repo.WorkTree <> '') and (Repo.GitDir = Repo.WorkTree + '/.git') or
      (Repo.GitDir = Context.Directory);
  if Args.Has('git-dir') then
    if Repo.GitDir = Context.Directory then
      Show(Repo.GitDir, '.')
    else if IsNear and (Repo.Prefix = '') then
      Show(Repo.GitDir, '.git')
    else
      Show(Repo.GitDir, Repo.GitDir);
  if Args.Has('git-common-dir') then
    if Repo.IsLinked then
      Show(Repo.CommonDir, Repo.CommonDir)
    else if IsNear then
      Show(Repo.CommonDir, RelativePath(Context.Directory, Repo.CommonDir))
    else
      Show(Repo.CommonDir, Repo.CommonDir);
  for var Name in Args.GetAll('git-path') do
  begin
    var Path := Repo.GitPath(Name);
    if IsNear and not HasEnvVar('GIT_OBJECT_DIRECTORY') then
      Show(Path, RelativePath(Context.Directory, Path))
    else
      Show(Path, Path);
  end;
  if Args.Has('is-inside-git-dir') then
    EmitLine(
      LowerCase((Context.Directory + '/').StartsWith(Repo.GitDir + '/').ToString)
    );
  if Args.Has('show-cdup') then
  begin
    var Up := '';
    for var Part in Repo.Prefix.Split(['/']) do
      if Part <> '' then
        Up := Up + '../';
    EmitLine(Up);
  end;
  if Args.Has('show-ref-format') then
    EmitLine(Repo.Refs.Format);
  if Args.Has('show-superproject-working-tree') then
  begin
    var Outer := SuperprojectOf(Repo);
    if Outer <> '' then
      EmitLine(Outer);
  end;
  if Args.Has('absolute-git-dir') then
    EmitLine(Repo.GitDir);
  if Args.Has('show-toplevel') then
  begin
    Repo.NeedWorkTree;
    EmitLine(Repo.WorkTree);
  end;
  if Args.Has('show-prefix') then
    EmitLine(Repo.Prefix);
  if Args.Has('is-bare-repository') then
    EmitLine(LowerCase(Repo.Bare.ToString));
  if Args.Has('is-shallow-repository') then
    EmitLine(LowerCase((Length(Repo.Objects.ShallowIds) > 0).ToString));
  if Args.Has('is-inside-work-tree') then
    EmitLine(
      LowerCase(
        (not Repo.Bare and (Repo.WorkTree <> '') and
            (Context.Directory + '/').StartsWith(Repo.WorkTree.TrimRight(['/']) + '/')).ToString
      )
    );
  if Args.Has('all') then
    for var Item in Repo.Refs.List do
      EmitLine(Item.Id.ToHex);
  if Args.Has('verify') and (Length(Args.All) <> 1) then
  begin
    if Args.Has('quiet') then
      Exit(1);
    raise EPit.Create('Needed a single revision');
  end;
  for var Name in Args.All do
  begin
    var Id: TOid;
    if Args.Has('abbrev-ref') or Args.Has('symbolic-full-name') then
    begin
      var Full := FullRefName(Repo, Name);
      if (Name.ToLower.EndsWith('@{u}') or Name.ToLower.EndsWith('@{upstream}')) then
      begin
        var Branch := Name.Substring(0, Name.IndexOf('@{'));
        if Branch = '' then
          Branch := ShortRefName(Repo.Refs.HeadBranch);
        Full := UpstreamOf(Repo, Branch);
      end;
      if Full = '' then
        raise UnknownRevision(Name);
      Full := Repo.Refs.FinalName(Full);
      if Args.Has('abbrev-ref') then
        Full := ShortRefName(Full);
      EmitLine(Full);
      Continue;
    end;
    if Name.Contains('..') and not Args.Has('verify') then
    begin
      var Revisions := Default(TRevisionSet);
      if TryAddRevision(Repo, Name, Revisions) then
      begin
        // The right side comes first
        for var I := High(Revisions.Shown) downto 0 do
          EmitLine(Revisions.Shown[I].ToHex);
        for var Item in Revisions.Hidden do
          EmitLine('^' + Item.ToHex);
        Continue;
      end;
    end;
    var Text := Name;
    var Mark := '';
    if Name.StartsWith('^') then
    begin
      Text := Name.Substring(1);
      Mark := '^';
    end;
    if not TryResolve(Repo, Text, Id) then
    begin
      if Args.Has('quiet') then
        Exit(1);
      if Args.Has('verify') then
        raise EPit.Create('Needed a single revision');
      EmitLine(Name);
      raise UnknownRevision(Name);
    end;
    if Args.Has('short') then
    begin
      var Digits := 7;
      if Args.Get('short') <> '' then
        Digits := Args.GetInt('short', 7);
      EmitLine(Mark + Repo.Objects.Abbreviate(Id, Digits));
    end
    else
      EmitLine(Mark + Id.ToHex);
  end;
end;

function RunUpdateRef(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'd m= no-deref');
  var Repo := Context.Repo;
  var Names := Args.All;
  if Length(Names) = 0 then
    raise EPit.CreateError('usage: pit update-ref [-d] [-m <reason>] <ref> <new> [<old>]', 129);
  var Name := Names[0];
  if (Name <> 'HEAD') and not (Name.StartsWith('refs/') and IsValidRefName(Name)) and
      (Name <> Name.ToUpper) then
    raise EPit.CreateFmt(
      'update_ref failed for ref ''%s'': refusing to update ref with bad name ''%s''',
      [Name, Name]
    );
  var Current: TOid;
  if not Repo.Refs.TryRead(Name, Current) then
    Current := TOid.Zero;
  var OldAt := 2;
  if Args.Has('d') then
    OldAt := 1;
  var HasExpected := Length(Names) > OldAt;
  var Expected := TOid.Zero;
  if HasExpected then
  begin
    if (Names[OldAt] <> '') and (Names[OldAt] <> TOid.Zero.ToHex) and
        not TryResolve(Repo, Names[OldAt], Expected) then
      raise EPit.CreateFmt('%s: not a valid old SHA1', [Names[OldAt]]);
    if Expected <> Current then
      raise EPit.CreateFmt(
        'update_ref failed for ref ''%s'': cannot lock ref ''%s'': is at %s but expected %s',
        [Name, Name, Current.ToHex, Expected.ToHex]
      );
  end;
  // The value is checked again once the reference is locked
  if Args.Has('d') then
    if HasExpected then
      Repo.Refs.DeleteFrom(Repo.Refs.FinalName(Name), Expected)
    else
      Repo.Refs.Delete(Repo.Refs.FinalName(Name))
  else if HasExpected then
    if Args.Has('no-deref') then
      Repo.Refs.UpdateDirectFrom(Name, Expected, Resolve(Repo, Names[1]), Args.Get('m'))
    else
      Repo.Refs.UpdateFrom(Name, Expected, Resolve(Repo, Names[1]), Args.Get('m'))
  else if Args.Has('no-deref') then
    Repo.Refs.UpdateDirect(Name, Resolve(Repo, Names[1]), Args.Get('m'))
  else
    Repo.Refs.Update(Name, Resolve(Repo, Names[1]), Args.Get('m'));
  Result := 0;
end;

function RunForEachRef(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'format= count=' + RefListFlags);
  var Repo := Context.Repo;
  var Template := Args.Get('format', '%(objectname) %(objecttype)'#9'%(refname)');
  var Shown := 0;
  for var Item in SelectRefs(Repo, Args, Repo.Refs.List) do
  begin
    var Wanted := Length(Args.All) = 0;
    for var Name in Args.All do
      Wanted := Wanted or (Item.Name = Name) or Item.Name.StartsWith(Chomp(Name) + '/') or
          Name.EndsWith('/') and Item.Name.StartsWith(Name);
    if not Wanted then
      Continue;
    if Args.Has('count') and (Shown >= Args.GetInt('count', 0)) then
      Break;
    Inc(Shown);
    var Kind: TObjectKind;
    var Size: Integer;
    Repo.Objects.TryHead(Item.Id, Kind, Size);
    var Text := Template.Replace('%(objectname:short)', Repo.Objects.Abbreviate(Item.Id));
    Text := Text.Replace('%(objectname)', Item.Id.ToHex);
    Text := Text.Replace('%(objecttype)', KindNames[Kind]);
    Text := Text.Replace('%(refname:short)', ShortRefName(Item.Name));
    Text := Text.Replace('%(refname)', Item.Name);
    Text := Text.Replace('%(symref)', Repo.Refs.SymbolicTarget(Item.Name));
    if Text.Contains('%(subject)') then
      Text := Text.Replace(
        '%(subject)',
        Repo.Objects.ReadCommit(Repo.Objects.Peel(Item.Id, TObjectKind.Commit)).Subject
      );
    if Text.Contains('%(*objectname)') then
    begin
      var Peeled := '';
      if Kind = TObjectKind.Tag then
        Peeled := Repo.Objects.Peel(Item.Id, TObjectKind.Unknown).ToHex;
      Text := Text.Replace('%(*objectname)', Peeled);
    end;
    EmitLine(Text);
  end;
  Result := 0;
end;

function RunMergeBase(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'a|all is-ancestor');
  var Repo := Context.Repo;
  var Names := Args.All;
  if Length(Names) <> 2 then
    raise EPit.CreateError('usage: pit merge-base [-a] <commit> <commit>', 129);
  var A := ResolveCommit(Repo, Names[0]);
  var B := ResolveCommit(Repo, Names[1]);
  if Args.Has('is-ancestor') then
  begin
    if IsAncestor(Repo.Objects, A, B) then
      Exit(0);
    Exit(1);
  end;
  var Bases := MergeBases(Repo.Objects, A, B);
  if Length(Bases) = 0 then
    Exit(1);
  if not Args.Has('all') then
    SetLength(Bases, 1);
  for var Id in Bases do
    EmitLine(Id.ToHex);
  Result := 0;
end;

function ConfigFile(const Context: TContext; const Args: TArgs): string;
begin
  if Args.Has('file') then
    Exit(Context.FullPath(Args.Get('file')));
  if Args.Has('global') then
    Exit(GlobalConfigPath);
  if Args.Has('worktree') then
  begin
    var Repo := Context.Repo;
    if Repo.Config.GetBool('extensions.worktreeconfig', False) then
      Exit(Repo.GitPath('config.worktree'));
    if Length(ListWorktrees(Repo)) > 1 then
      raise EPit.Create(
        '--worktree cannot be used with multiple working trees unless the config'#10 +
            'extension worktreeConfig is enabled. Please read "CONFIGURATION FILE"'#10 +
            'section in "git help worktree" for details'
      );
  end;
  Result := Context.Repo.GitPath('config');
end;

function RunConfig(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'get get-all add unset l|list global local worktree f|file= bool remove-section rename-section'
  );
  var Names := Args.All;
  Result := 0;
  // The newer form with verbs
  var Verb := '';
  if Length(Names) > 0 then
    case Names[0] of
      'get', 'set', 'unset', 'list':
      begin
        Verb := Names[0];
        Names := Copy(Names, 1, Length(Names));
      end;
    end;
  if Args.Has('remove-section') then
  begin
    if not RemoveConfigSection(ConfigFile(Context, Args), Names[0]) then
      raise EPit.CreateFmt('no such section: %s', [Names[0]]);
    Exit;
  end;
  if Args.Has('rename-section') then
  begin
    if not RenameConfigSection(ConfigFile(Context, Args), Names[0], Names[1]) then
      raise EPit.CreateFmt('no such section: %s', [Names[0]]);
    Exit;
  end;
  if Args.Has('unset') or (Verb = 'unset') then
  begin
    if not UnsetConfigValue(ConfigFile(Context, Args), Names[0]) then
      Exit(5);
    Exit;
  end;
  if (Length(Names) = 2) and not Args.Has('get') then
  begin
    SetConfigValue(ConfigFile(Context, Args), Names[0], Names[1], Args.Has('add'));
    Exit;
  end;
  var Config := TConfig.Create;
  if Args.Has('global') or Args.Has('file') or Args.Has('local') or Args.Has('worktree') then
    Config.LoadFile(ConfigFile(Context, Args))
  else
  begin
    // Also outside of a repository
    try
      Config := Context.Repo.Config;
    except
      on EPit do
        Config.LoadAll('');
    end;
  end;
  if Args.Has('list') or (Verb = 'list') then
  begin
    for var Entry in Config.Entries do
      if Entry.Bare then
        EmitLine(Entry.Key)
      else
        EmitLine(Entry.Key + '=' + Entry.Value);
    Exit;
  end;
  if Length(Names) <> 1 then
    raise EPit.CreateError('usage: pit config [<options>] <name> [<value>]', 129);
  if Args.Has('get-all') then
  begin
    var Values := Config.GetAll(Names[0]);
    for var Value in Values do
      EmitLine(Value);
    if Length(Values) = 0 then
      Exit(1);
    Exit;
  end;
  var Value: string;
  if not Config.TryGet(Names[0], Value) then
    Exit(1);
  if Args.Has('bool') then
    EmitLine(LowerCase(Config.GetBool(Names[0], False).ToString))
  else
    EmitLine(Value);
end;

function RunCheckIgnore(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'q|quiet stdin no-index');
  var Repo := Context.Repo;
  Repo.NeedWorkTree;
  var Ignore := TIgnore.Create(Repo);
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
  Result := 1;
  var Names := Args.All;
  if Args.Has('stdin') then
    Names := Names + InputLines;
  for var Name in Names do
  begin
    var Path := RepoPath(Repo, Name);
    if not Args.Has('no-index') and (Index.Contains(Path) or Index.HasBelow(Path)) then
      Continue;
    if Ignore.IsIgnored(Path, IsDirectory(Repo.FullPath(Path)) or Name.EndsWith('/')) then
    begin
      Result := 0;
      if not Args.Has('quiet') then
        EmitLine(QuotePath(Name));
    end;
  end;
end;

procedure RegisterPlumbing;
begin
  RegisterCommand('init', 'Make a repository', RunInit);
  RegisterCommand('config', 'Show and change settings', RunConfig);
  RegisterCommand('hash-object', 'Name, and store, the contents of files', RunHashObject);
  RegisterCommand('cat-file', 'Show objects', RunCatFile);
  RegisterCommand('write-tree', 'Store the index as a tree', RunWriteTree);
  RegisterCommand('read-tree', 'Read trees into the index', RunReadTree);
  RegisterCommand('commit-tree', 'Store a commit of a tree', RunCommitTree);
  RegisterCommand('ls-tree', 'List a tree', RunLsTree);
  RegisterCommand('ls-files', 'List the files of the index and the work tree', RunLsFiles);
  RegisterCommand('update-index', 'Change single entries of the index', RunUpdateIndex);
  RegisterCommand('rev-parse', 'Find the names of objects', RunRevParse);
  RegisterCommand('update-ref', 'Change a reference', RunUpdateRef);
  RegisterCommand('for-each-ref', 'List references in a format', RunForEachRef);
  RegisterCommand('merge-base', 'Find common ancestors', RunMergeBase);
  RegisterCommand('check-ignore', 'Tell which paths are ignored', RunCheckIgnore);
end;

end.
