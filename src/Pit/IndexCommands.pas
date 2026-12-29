unit Pit.IndexCommands;

// The commands for scripts that list and change the index and trees: ls-files, ls-tree,
// update-index, read-tree, checkout-index and write-tree.

interface

procedure RegisterIndexCommands;

implementation

uses
  Pit.Base,
  Pit.Changes,
  Pit.Checkout,
  Pit.Command,
  Pit.Convert,
  Pit.Diff,
  Pit.Files,
  Pit.Ignore,
  Pit.Index,
  Pit.Input,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.PatchText,
  Pit.PathSpec,
  Pit.Platform,
  Pit.Repo,
  Pit.Revisions,
  Pit.Submodules,
  Pit.WorkTree,
  System.Generics.Collections,
  System.Math,
  System.SysUtils;

{ Formats of a line }

type
  TFieldSource = reference to function(const Name: string): string;

// Replaces `%(name)` and `%xx`. The source raises for a name it does not know
function ExpandFields(const Template: string; const Source: TFieldSource): string;
begin
  Result := '';
  var I := 1;
  while I <= Length(Template) do
  begin
    if (Template[I] <> '%') or (I = Length(Template)) then
    begin
      Result := Result + Template[I];
      Inc(I);
      Continue;
    end;
    var Next := Template[I + 1];
    if Next = '(' then
    begin
      var Stop := Template.IndexOf(')', I) + 1;
      if Stop = 0 then
        raise EPit.CreateFmt(
          'bad format: element ''%s'' does not end in '')''',
          [Copy(Template, I, Length(Template))]
        );
      Result := Result + Source(Copy(Template, I + 2, Stop - I - 2));
      I := Stop + 1;
    end
    else if Next = '%' then
    begin
      Result := Result + '%';
      Inc(I, 2);
    end
    else if (Next = 'n') then
    begin
      Result := Result + NewLine;
      Inc(I, 2);
    end
    else if (Next = 'x') and (I + 3 <= Length(Template)) and (HexDigit(Template[I + 2]) >= 0) and
        (HexDigit(Template[I + 3]) >= 0) then
    begin
      Result := Result + Chr(HexDigit(Template[I + 2]) * 16 + HexDigit(Template[I + 3]));
      Inc(I, 4);
    end
    else
      raise EPit.CreateFmt(
        'bad format: element ''%s'' does not start with ''(''',
        [Copy(Template, I, Length(Template))]
      );
  end;
end;

// The value of --abbrev, or 0 for the usual one
function AbbrevDigits(const Args: TArgs): Integer;
begin
  Result := 0;
  if Args.Get('abbrev') <> '' then
    Result := Max(StrToIntDef(Args.Get('abbrev'), 7), 4);
end;

function KindOfMode(Mode: Integer): string;
begin
  if Mode = ModeTree then
    Result := 'tree'
  else if Mode = ModeSubmodule then
    Result := 'commit'
  else
    Result := 'blob';
end;

{ ls-tree }

procedure ListTree(
  const Repo: TRepo;
  const Tree: TOid;
  const Prefix: string;
  const Args: TArgs;
  const Paths: TArray<string>;
  const Show: TProc<TTreeEntry, string>
);
begin
  for var Entry in Repo.Objects.ReadTree(Tree) do
  begin
    var Path := Prefix + Entry.Name;
    var Wanted := Length(Paths) = 0;
    // A path below it is wanted, or its contents are
    var Below := False;
    for var Item in Paths do
    begin
      var Name := Item.TrimRight(['/']);
      Wanted := Wanted or (Name = '') or
          (Path = Name) and not (Item.EndsWith('/') and Entry.IsTree) or
          Path.StartsWith(Name + '/');
      Below := Below or Name.StartsWith(Path + '/') or (Item = Path + '/');
    end;
    if Entry.IsTree and (Below or Wanted and Args.Has('r')) then
    begin
      if Args.Has('t') or Args.Has('d') and Wanted then
        Show(Entry, Path);
      ListTree(Repo, Entry.Id, Path + '/', Args, Paths, Show);
      Continue;
    end;
    if Wanted and (Entry.IsTree or not Args.Has('d')) then
      Show(Entry, Path);
  end;
end;

function RunLsTree(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'r t d l|long z name-status|name-only object-only full-name full-tree abbrev=? format='
  );
  if Length(Args.Free) = 0 then
    raise EPit.CreateError('usage: pit ls-tree [<options>] <tree-ish> [<path>...]', 129);
  for var Name in ['name-only', 'object-only'] do
    if Args.Has(Name) and Args.Has('long') then
      raise EPit.CreateError('-l is incompatible with --' + Name, 129);
  if Args.Has('format') and
      (Args.Has('long') or Args.Has('name-only') or Args.Has('object-only')) then
    raise EPit.CreateError('--format can''t be combined with other format-altering options', 129);
  var Repo := Context.Repo;
  var Tree := ResolveKind(Repo, Args.Free[0], TObjectKind.Tree);
  var Prefix := Repo.Prefix;
  if Args.Has('full-tree') then
    Prefix := '';
  var Paths: TArray<string> := [];
  for var Item in Copy(Args.Free, 1, Length(Args.Free)) + Args.AfterDashes do
    if Args.Has('full-tree') then
      Paths := Paths + [Item]
    else
    begin
      var Path := RepoPath(Repo, Item);
      if Item.EndsWith('/') and (Path <> '') then
        Path := Path + '/';
      // The current directory stands for what is in it
      if (Path + '/' = Prefix) and (Path <> '') then
        Path := Prefix;
      Paths := Paths + [Path];
    end;
  if (Length(Paths) = 0) and (Prefix <> '') then
    Paths := [Prefix];
  var Template := '%(objectmode) %(objecttype) %(objectname)%x09%(path)';
  if Args.Has('long') then
    Template := '%(objectmode) %(objecttype) %(objectname) %(objectsize:padded)%x09%(path)'
  else if Args.Has('name-only') then
    Template := '%(path)'
  else if Args.Has('object-only') then
    Template := '%(objectname)';
  Template := Args.Get('format', Template);
  var Stop: string := NewLine;
  if Args.Has('z') then
    Stop := #0;
  ListTree(
    Repo,
    Tree,
    '',
    Args,
    Paths,
    procedure(Entry: TTreeEntry; Path: string)
    begin
      Emit(
        ExpandFields(
          Template,
          function(const Name: string): string
          begin
            case Name of
              'objectmode': Result := IntToOctal(Entry.Mode).PadLeft(6, '0');
              'objecttype': Result := KindOfMode(Entry.Mode);
              'objectname':
                if Args.Has('abbrev') then
                  Result := Repo.Objects.Abbreviate(
                    Entry.Id,
                    AbbrevDigits(Args)
                  )
                else
                  Result := Entry.Id.ToHex;
              'objectsize', 'objectsize:padded':
              begin
                Result := '-';
                var Kind: TObjectKind;
                var Size: Integer;
                if (KindOfMode(Entry.Mode) = 'blob') and
                    Repo.Objects.TryHead(Entry.Id, Kind, Size) then
                  Result := Size.ToString;
                if Name.EndsWith('padded') then
                  Result := Result.PadLeft(7);
              end;
              'path':
              begin
                Result := Path;
                if not Args.Has('full-name') and not Args.Has('full-tree') then
                  Result := RelativeTo(Prefix, Path);
                if not Args.Has('z') then
                  Result := QuotePath(Result);
              end;
            else
              raise EPit.CreateFmt('bad ls-tree format: %%(%s)', [Name]);
            end;
          end
        ) + Stop
      );
    end
  );
  Result := 0;
end;

{ ls-files }

type
  TPathTest = reference to function(const Path: string; IsDirectory: Boolean): Boolean;

  // Finds files that are not tracked
  TOtherFinder = class(TRefObject)
  private
    FRepo: TRepo;
    FIndex: TIndex;
    FIgnored: TPathTest;
    FFound: TVec<string>;
    function HasAny(const Directory: string): Boolean;
    procedure Walk(const Directory: string; AllIgnored: Boolean);
  public
    // The ignored ones instead of the others
    ShowIgnored: Boolean;
    // Directories without tracked files as one entry
    AsDirectories: Boolean;
    NoEmptyDirectories: Boolean;
    constructor Create(const ARepo: TRepo; const AIndex: TIndex; const AIgnored: TPathTest);
    function Run: TArray<string>;
  end;

constructor TOtherFinder.Create(
  const ARepo: TRepo;
  const AIndex: TIndex;
  const AIgnored: TPathTest
);
begin
  inherited Create;
  FRepo := ARepo;
  FIndex := AIndex;
  FIgnored := AIgnored;
  FFound := TVec<string>.Create;
end;

// Whether there is a file below that counts
function TOtherFinder.HasAny(const Directory: string): Boolean;
begin
  for var Entry in TFileSystem.Host.ListDirectory(FRepo.FullPath(Directory)) do
  begin
    var Path := Directory + '/' + Entry.Name;
    var IsFolder := Entry.Kind = TFileKind.fkDirectory;
    if Assigned(FIgnored) and FIgnored(Path, IsFolder) then
      Continue;
    if not IsFolder or HasAny(Path) then
      Exit(True);
  end;
  Result := False;
end;

procedure TOtherFinder.Walk(const Directory: string; AllIgnored: Boolean);
begin
  for var Entry in TFileSystem.Host.ListDirectory(FRepo.FullPath(Directory)) do
  begin
    if (Directory = '') and (Entry.Name.ToLower = '.git') then
      Continue;
    var Path := JoinPath(Directory, Entry.Name);
    var IsFolder := Entry.Kind = TFileKind.fkDirectory;
    var IsIgnored := AllIgnored or Assigned(FIgnored) and FIgnored(Path, IsFolder);
    if not IsFolder then
    begin
      if not FIndex.Contains(Path) and (IsIgnored = ShowIgnored) then
        FFound.Add(Path);
      Continue;
    end;
    if FIndex.HasBelow(Path) then
    begin
      Walk(Path, IsIgnored);
      Continue;
    end;
    // A submodule. A directory in the place of a tracked file is looked into, but it has no entry
    // of its own
    var Tracked: TIndexEntry;
    if FIndex.TryGet(Path, Tracked) and (AsDirectories or (Tracked.Mode = ModeSubmodule)) then
      Continue;
    if IsIgnored and not ShowIgnored then
      Continue;
    // Another repository is one entry
    if StateOf(FRepo.FullPath(Path + '/.git')).Exists then
    begin
      if IsIgnored = ShowIgnored then
        FFound.Add(Path + '/');
      Continue;
    end;
    if AsDirectories and (IsIgnored = ShowIgnored) then
    begin
      var IsEmpty := Length(TFileSystem.Host.ListDirectory(FRepo.FullPath(Path))) = 0;
      if IsEmpty and not NoEmptyDirectories or not IsEmpty and (ShowIgnored or HasAny(Path)) then
        FFound.Add(Path + '/');
      Continue;
    end;
    Walk(Path, IsIgnored);
  end;
end;

function TOtherFinder.Run: TArray<string>;
begin
  FFound.Clear;
  Walk('', False);
  Result := FFound.ToArray;
  TArray.Sort<string>(Result);
end;

// The rules of -x, -X and --exclude-per-directory, and the usual ones
function IgnoreTestFrom(
  const Context: TContext;
  const Args: TArgs
): TPathTest;
begin
  var Repo := Context.Repo;
  var Given: TArray<TIgnoreRule> := [];
  for var Name in Args.GetAll('X') do
  begin
    if not IsFile(Context.FullPath(Name)) then
      raise EPit.CreateFmt('cannot use %s as exclude file', [Name]);
    Given := Given + ParseIgnoreRules(ReadText(Context.FullPath(Name)));
  end;
  for var Pattern in Args.GetAll('x') do
    Given := Given + ParseIgnoreRules(Pattern + NewLine);
  var PerDirectory := Args.Get('exclude-per-directory');
  var Standard: TIgnore := nil;
  if Args.Has('exclude-standard') then
    Standard := TIgnore.Create(Repo);
  if (Length(Given) = 0) and (PerDirectory = '') and (Standard = nil) then
    Exit(nil);
  Result :=
      function(const Path: string; IsDirectory: Boolean): Boolean
      begin
        for var I := High(Given) downto 0 do
          if Given[I].Matches(Path, NameOf(Path), IsDirectory) then
            Exit(not Given[I].Negated);
        if PerDirectory <> '' then
        begin
          var Folder := ParentOf(Path);
          while True do
          begin
            var Source := Repo.FullPath(JoinPath(Folder, PerDirectory));
            if IsFile(Source) then
            begin
              var Rules := ParseIgnoreRules(ReadText(Source));
              var Relative := Path;
              if Folder <> '' then
                Relative := Path.Substring(Length(Folder) + 1);
              for var I := High(Rules) downto 0 do
                if Rules[I].Matches(Relative, NameOf(Path), IsDirectory) then
                  Exit(not Rules[I].Negated);
            end;
            if Folder = '' then
              Break;
            Folder := ParentOf(Folder);
          end;
        end;
        Result := (Standard <> nil) and Standard.IsIgnoredHere(Path, IsDirectory);
      end;
end;

// What the index remembers about the file, for --debug
procedure EmitState(const Entry: TIndexEntry);
const
  Second = 1000000000;
begin
  var Flags := Int64(Entry.Stage) shl 12;
  if Entry.AssumeValid then
    Flags := Flags or $8000;
  if Entry.IntentToAdd then
    Flags := Flags or $20004000;
  EmitLine(Format('  ctime: %d:%d', [Entry.ChangedSeconds, Entry.ChangedNanos]));
  EmitLine(Format('  mtime: %d:%d', [Entry.Modified div Second, Entry.Modified mod Second]));
  EmitLine(Format('  dev: %d'#9'ino: %d', [Entry.Device, Entry.Inode]));
  EmitLine(Format('  uid: %d'#9'gid: %d', [Entry.User, Entry.Group]));
  EmitLine(
    '  size: ' + Entry.Size.ToString + #9'flags: ' + IntToHex(Flags, 1).ToLower
  );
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
    's|stage c|cached o|others u|unmerged d|deleted m|modified i|ignored k|killed ' +
        'exclude-standard z t v directory no-empty-directory empty-directory error-unmatch ' +
        'full-name deduplicate eol abbrev=? exclude|x= exclude-from|X= exclude-per-directory= ' +
        'with-tree= format= sparse debug resolve-undo recurse-submodules no-recurse-submodules'
  );
  var Repo := Context.Repo;
  var Recurses := Args.Has('recurse-submodules') and not Args.Has('no-recurse-submodules');
  if Recurses then
  begin
    for var Text in [
      'others',
      'deleted',
      'modified',
      'unmerged',
      'ignored',
      'killed',
      'with-tree'
    ] do
      if Args.Has(Text) then
        raise EPit.Create('ls-files --recurse-submodules unsupported mode');
    if Args.Has('error-unmatch') then
      raise EPit.Create('ls-files --recurse-submodules does not support --error-unmatch');
  end;
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
  var Spec := TPathSpec.Create(Repo, Args.All);
  var Stop: string := NewLine;
  if Args.Has('z') then
    Stop := #0;
  if Args.Has('format') then
    for var Name in ['stage', 'others', 'killed', 't', 'v', 'eol', 'deduplicate', 'resolve-undo'] do
      if Args.Has(Name) and (Name <> 'deduplicate') then
        raise EPit.CreateError(
          '--format cannot be used with -s, -o, -k, -t, --resolve-undo, --deduplicate, --eol',
          129
        );
  if Args.Has('ignored') and not Args.Has('others') and not Args.Has('cached') then
    raise EPit.Create('ls-files -i must be used with either -o or -c');
  var IsIgnored := IgnoreTestFrom(Context, Args);
  if Args.Has('ignored') and not Assigned(IsIgnored) then
    raise EPit.Create('ls-files --ignored needs some exclude pattern');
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
        if not Args.Has('eol') then
          Exit('');
        var State := StateOf(Repo.FullPath(Path));
        var InTree := '';
        if State.Exists and (State.Kind = TFileKind.fkFile) then
          InTree := EolText(ReadFile(Repo.FullPath(Path)));
        Result := 'i/' + InIndex.PadRight(5) + ' w/' + InTree.PadRight(5) + ' attr/' +
            EolAttributeText(Repo, Path).PadRight(17) + #9;
      end;
  // Only the files below the current directory are listed without another path
  var OnlyBelow := True;
  for var Item in Spec.Items do
    OnlyBelow := OnlyBelow and Item.Excluded;
  var InScope: TFunc<string, Boolean> :=
      function(Path: string): Boolean
      begin
        Result := (not OnlyBelow or (Path + '/').StartsWith(Repo.Prefix)) and
            (Spec.IsEmpty or Spec.Matches(Path.TrimRight(['/'])));
      end;
  var ShowsTags := Args.Has('t') or Args.Has('v');
  var Tag: TFunc<string, string> :=
      function(Letter: string): string
      begin
        Result := '';
        if ShowsTags then
          Result := Letter + ' ';
      end;
  var ShowsStage := Args.Has('stage') or Args.Has('unmerged');

  if Args.Has('others') or Args.Has('killed') then
  begin
    Repo.NeedWorkTree;
    var Finder := TOtherFinder.Create(Repo, Index, IsIgnored);
    Finder.ShowIgnored := Args.Has('ignored');
    Finder.AsDirectories := Args.Has('directory');
    Finder.NoEmptyDirectories := Args.Has('no-empty-directory');
    var Found := Finder.Run;
    if Args.Has('others') then
      for var Path in Found do
        if InScope(Path) then
          Emit(Tag('?') + Eol(Path, '') + Name(Path) + Stop);
    if Args.Has('killed') then
      for var Path in Found do
      begin
        // It is in the way of a tracked file
        var IsKilled := Index.HasBelow(Path);
        var Parent := ParentOf(Path);
        while Parent <> '' do
        begin
          IsKilled := IsKilled or Index.Contains(Parent);
          Parent := ParentOf(Parent);
        end;
        if IsKilled and InScope(Path) then
          Emit(Tag('K') + Name(Path) + Stop);
      end;
  end;

  // The versions of files whose conflict is resolved, which come last
  var Undone := '';
  var ShowsAll := Args.Has('cached') or ShowsStage or
      not (Args.Has('others') or Args.Has('deleted') or Args.Has('modified') or
      Args.Has('killed') or Args.Has('resolve-undo'));
  if Args.Has('resolve-undo') then
    for var Undo in Index.UndoEntries do
      if InScope(Undo.Path) then
        for var I := 0 to 2 do
          if Undo.Modes[I] <> 0 then
            Undone := Undone + IntToOctal(Undo.Modes[I]) + ' ' + Undo.Ids[I].ToHex + ' ' +
                (I + 1).ToString + #9 + Name(Undo.Path) + Stop;
  if not ShowsAll and not Args.Has('deleted') and not Args.Has('modified') then
  begin
    Emit(Undone);
    if Args.Has('error-unmatch') then
      Spec.CheckAllMatched;
    Exit(0);
  end;
  var Entries := Index.Entries;
  if Recurses then
  begin
    var All := TVec<TIndexEntry>.Create;
    CollectEntries(Repo, '', All);
    Entries := All.ToArray;
  end;
  if Args.Has('with-tree') then
  begin
    // Also files that are only in the tree
    var Extra: TArray<TIndexEntry> := [];
    for var Item in FlattenTree(
      Repo.Objects,
      ResolveKind(Repo, Args.Get('with-tree'), TObjectKind.Tree)
    ) do
      if not Index.Contains(Item.Path) then
        Extra := Extra + [MakeEntry(Item.Path, Item.Mode, Item.Id)];
    if Length(Extra) > 0 then
    begin
      var Both := TIndex.Create('', '', False);
      for var Entry in Entries + Extra do
        Both.Put(Entry);
      Entries := Both.Entries;
    end;
  end;
  var Changed := TDictionary<string, string>.Create;
  var Tree: TWorkTree := nil;
  if Repo.WorkTree <> '' then
    Tree := TWorkTree.Create(Repo);
  try
    if Args.Has('deleted') or Args.Has('modified') then
    begin
      Repo.NeedWorkTree;
      for var Change in Tree.Changes(Index, nil, False) do
        Changed.AddOrSetValue(Change.Path, Change.Status);
    end;
    var LastShown := '';
    for var Entry in Entries do
    begin
      if Args.Has('unmerged') and (Entry.Stage = 0) or not InScope(Entry.Path) then
        Continue;
      if Args.Has('ignored') then
      begin
        var Fits := IsIgnored(Entry.Path, False);
        var Parent := ParentOf(Entry.Path);
        while not Fits and (Parent <> '') do
        begin
          Fits := IsIgnored(Parent, True);
          Parent := ParentOf(Parent);
        end;
        if not Fits then
          Continue;
      end;
      var Status := '';
      if not Changed.TryGetValue(Entry.Path, Status) then
        Status := '';
      // Each version of a conflict is compared with the file on its own
      if (Entry.Stage > 0) and (Args.Has('deleted') or Args.Has('modified')) then
      begin
        var State := StateOf(Repo.FullPath(Entry.Path));
        if not State.Exists then
          Status := 'D'
        else if (State.Kind = TFileKind.fkDirectory) or (Tree.ModeOf(State) <> Entry.Mode) or
            (HashObject(TObjectKind.Blob, Tree.ReadContents(Entry.Path, State)) <> Entry.Id) then
          Status := 'M';
      end;
      // An entry is listed once for each reason
      var Letters: TArray<string> := [];
      if ShowsAll then
      begin
        var Letter := 'H';
        if Entry.Stage > 0 then
          Letter := 'M'
        else if Entry.SkipWorktree then
          Letter := 'S';
        if Args.Has('v') and Entry.AssumeValid then
          Letters := [LowerCase(Letter)]
        else
          Letters := [Letter];
      end;
      // Where a directory has taken the place the file is not deleted but modified
      if Args.Has('deleted') and (Status = 'D') and
          not IsDirectory(Repo.FullPath(Entry.Path)) then
        Letters := Letters + ['R']
      else if Args.Has('deleted') and Entry.AssumeValid and not Entry.SkipWorktree and
          not StateOf(Repo.FullPath(Entry.Path)).Exists then
        // Also when changes are not looked for
        Letters := Letters + ['R'];
      if Args.Has('modified') and (Status <> '') then
        Letters := Letters + ['C'];
      for var Letter in Letters do
      begin
        if Args.Has('deduplicate') and not ShowsStage and not ShowsTags then
        begin
          if LastShown = Entry.Path then
            Continue;
          LastShown := Entry.Path;
        end;
        if Args.Has('format') then
        begin
          var Item := Entry;
          Emit(
            ExpandFields(
              Args.Get('format'),
              function(const Field: string): string
              begin
                case Field of
                  'objectmode': Result := IntToOctal(Item.Mode);
                  'objectname': Result := Item.Id.ToHex;
                  'objecttype': Result := KindOfMode(Item.Mode);
                  'objectsize', 'objectsize:padded':
                  begin
                    Result := '-';
                    var Kind: TObjectKind;
                    var Size: Integer;
                    if (Item.Mode <> ModeSubmodule) and
                        Repo.Objects.TryHead(Item.Id, Kind, Size) then
                      Result := Size.ToString;
                    if Field.EndsWith('padded') then
                      Result := Result.PadLeft(7);
                  end;
                  'stage': Result := Item.Stage.ToString;
                  'path': Result := Name(Item.Path);
                  'eolinfo:index':
                  begin
                    Result := '';
                    if (Item.Mode = ModeFile) or (Item.Mode = ModeExecutable) then
                      Result := EolText(Repo.Objects.ReadBlob(Item.Id));
                  end;
                  'eolinfo:worktree':
                  begin
                    Result := '';
                    var State := StateOf(Repo.FullPath(Item.Path));
                    if State.Exists and (State.Kind = TFileKind.fkFile) then
                      Result := EolText(ReadFile(Repo.FullPath(Item.Path)));
                  end;
                  'eolattr': Result := EolAttributeText(Repo, Item.Path);
                else
                  raise EPit.CreateFmt('bad ls-files format: %%(%s)', [Field]);
                end;
              end
            ) + Stop
          );
          if Args.Has('debug') then
            EmitState(Entry);
          Continue;
        end;
        var Line := Tag(Letter);
        if ShowsStage then
        begin
          var Id := Entry.Id.ToHex;
          if Args.Has('abbrev') then
            Id := Repo.Objects.Abbreviate(Entry.Id, AbbrevDigits(Args));
          Line := Line + IntToOctal(Entry.Mode) + ' ' + Id + ' ' + Entry.Stage.ToString + #9;
        end;
        if Args.Has('eol') then
        begin
          var InIndex := '';
          if (Entry.Mode = ModeFile) or (Entry.Mode = ModeExecutable) then
            InIndex := EolText(Repo.Objects.ReadBlob(Entry.Id));
          Line := Line + Eol(Entry.Path, InIndex);
        end;
        Emit(Line + Name(Entry.Path) + Stop);
        if Args.Has('debug') then
          EmitState(Entry);
      end;
    end;
  finally
    Changed.Free;
  end;
  Emit(Undone);
  if Args.Has('error-unmatch') then
    try
      Spec.CheckAllMatched;
    except
      on E: EPit do
        raise EPit.CreateError(E.Message + #10'Did you forget to ''git add''?', E.ExitCode);
    end;
  Result := 0;
end;

{ update-index }

type
  TIndexUpdater = class(TRefObject)
  private
    FContext: TContext;
    FRepo: TRepo;
    FIndex: TIndex;
    FTree: TWorkTree;
    FAdd, FRemove, FForceRemove, FReplace, FInfoOnly, FQuiet, FVerbose: Boolean;
    FIgnoreMissing, FUnmerged: Boolean;
    // 0 leaves the flag alone, 1 sets it, -1 takes it away
    FAssume, FSkip: Integer;
    FUnresolve: Boolean;
    // +x or -x for files without that bit in the file system
    FChangeMode: Char;
    FFailed: Boolean;
    procedure PutEntry(const Entry: TIndexEntry);
    procedure UpdatePath(const Path: string);
    procedure UseCacheInfo(const Mode, Name, Path: string);
    procedure ReadIndexInfo(WithZeros: Boolean);
    procedure Refresh(Really: Boolean);
  public
    constructor Create(const Context: TContext);
    function Run: Integer;
  end;

constructor TIndexUpdater.Create(const Context: TContext);
begin
  inherited Create;
  FContext := Context;
  FRepo := Context.Repo;
  FIndex := TIndex.Create(FRepo.IndexPath, FRepo.WorkTree, True);
  if FRepo.WorkTree <> '' then
    FTree := TWorkTree.Create(FRepo);
end;

// Puts an entry in when the options allow it
procedure TIndexUpdater.PutEntry(const Entry: TIndexEntry);
begin
  if not FIndex.Contains(Entry.Path) and not FAdd then
    raise EPit.CreateError(
      Entry.Path + ': cannot add to the index - missing --add option?',
      128
    );
  // A file and a directory of the same name can not both be there
  var IsBlocked := FIndex.HasBelow(Entry.Path);
  var Parent := ParentOf(Entry.Path);
  while Parent <> '' do
  begin
    IsBlocked := IsBlocked or FIndex.Contains(Parent);
    Parent := ParentOf(Parent);
  end;
  if IsBlocked and not FReplace then
  begin
    Note('error: ''' + Entry.Path + ''' appears as both a file and as a directory');
    raise EPit.CreateError(
      Entry.Path + ': cannot add to the index - missing --add option?',
      128
    );
  end;
  FIndex.MakeRoom([Entry.Path]);
  FIndex.Put(Entry);
end;

procedure TIndexUpdater.UpdatePath(const Path: string);
begin
  if not IsSafePath(Path) then
  begin
    Note('Ignoring path ' + Path);
    Exit;
  end;
  if FUnresolve then
  begin
    FIndex.Unresolve(Path);
    Exit;
  end;
  if FAssume + FSkip <> 0 then
  begin
    var Entry: TIndexEntry;
    if not FIndex.TryGet(Path, Entry) then
      raise EPit.CreateFmt('Unable to mark file %s', [Path]);
    if FAssume <> 0 then
      Entry.AssumeValid := FAssume > 0;
    if FSkip <> 0 then
      Entry.SkipWorktree := FSkip > 0;
    FIndex.Put(Entry);
    Exit;
  end;
  if FForceRemove then
  begin
    FIndex.Remove(Path);
    if FVerbose then
      EmitLine('remove ''' + Path + '''');
    Exit;
  end;
  FRepo.NeedWorkTree;
  var State := StateOf(FRepo.FullPath(Path));
  if State.Exists and (State.Kind = TFileKind.fkDirectory) then
  begin
    var Entry: TIndexEntry;
    // A submodule stays as it is
    if FIndex.TryGet(Path, Entry) and (Entry.Mode = ModeSubmodule) then
      Exit;
    if FRemove and FIndex.Contains(Path) then
    begin
      FIndex.Remove(Path);
      Exit;
    end;
    Note('error: ' + Path + ': is a directory - add individual files instead');
    raise EPit.Create('Unable to process path ' + Path);
  end;
  if not State.Exists then
  begin
    if not FRemove then
    begin
      Note('error: ' + Path + ': does not exist and --remove not passed');
      raise EPit.Create('Unable to process path ' + Path);
    end;
    FIndex.Remove(Path);
    if FVerbose then
      EmitLine('remove ''' + Path + '''');
    Exit;
  end;
  var KnownMode := 0;
  var Old: TIndexEntry;
  if FIndex.TryGet(Path, Old) then
    KnownMode := Old.Mode;
  if not FIndex.Contains(Path) and not FAdd then
  begin
    Note('error: ' + Path + ': cannot add to the index - missing --add option?');
    raise EPit.Create('Unable to process path ' + Path);
  end;
  var Entry := Default(TIndexEntry);
  if FInfoOnly then
  begin
    Entry := MakeEntry(
      Path,
      FTree.ModeOf(State, KnownMode),
      HashObject(TObjectKind.Blob, FTree.ReadContents(Path, State))
    );
    Entry.SetState(State);
  end
  else
    Entry := FTree.StoreFile(Path, KnownMode);
  PutEntry(Entry);
  if FVerbose then
    EmitLine('add ''' + Path + '''');
  if FChangeMode <> #0 then
  begin
    if (Entry.Mode <> ModeFile) and (Entry.Mode <> ModeExecutable) then
      raise EPit.CreateFmt(
        'git update-index: cannot chmod %sx ''%s''',
        [FChangeMode.ToString, Path]
      );
    Entry.Mode := ModeFile;
    if FChangeMode = '+' then
      Entry.Mode := ModeExecutable;
    FIndex.Put(Entry);
    if FVerbose then
      EmitLine('chmod ' + FChangeMode.ToString + 'x ''' + Path + '''');
  end;
end;

procedure TIndexUpdater.UseCacheInfo(const Mode, Name, Path: string);
begin
  var Id: TOid;
  if not TOid.TryParse(Name, Id) then
    raise EPit.CreateError('option ''cacheinfo'' expects <mode>,<sha1>,<path>', 129);
  if not IsSafePath(Path) then
  begin
    Note('error: Invalid path ''' + Path + '''');
    raise EPit.CreateFmt('git update-index: --cacheinfo cannot add %s', [Path]);
  end;
  try
    PutEntry(MakeEntry(Path, OctalToInt(Mode), Id));
  except
    on E: EPit do
    begin
      Note(E.Prefix + E.Message);
      raise EPit.CreateFmt('git update-index: --cacheinfo cannot add %s', [Path]);
    end;
  end;
  if FVerbose then
    EmitLine('add ''' + Path + '''');
end;

// Lines `mode SP id TAB path`, `mode SP type SP id TAB path` or `mode SP id SP stage TAB path`
procedure TIndexUpdater.ReadIndexInfo(WithZeros: Boolean);
begin
  for var Line in InputItems(WithZeros) do
  begin
    var Tab := Line.IndexOf(#9);
    var Words: TArray<string> := [];
    if Tab > 0 then
      Words := Line.Substring(0, Tab).Split([' ']);
    var Id := TOid.Zero;
    var Stage := 0;
    var IsGood := (Length(Words) = 2) and TOid.TryParse(Words[1], Id);
    if not IsGood and (Length(Words) = 3) then
      IsGood := TOid.TryParse(Words[2], Id) or
          TOid.TryParse(Words[1], Id) and TryStrToInt(Words[2], Stage) and (Stage in [0..3]);
    if not IsGood then
      raise EPit.CreateFmt('malformed index info %s', [Line]);
    var Path := Line.Substring(Tab + 1);
    if Path.StartsWith('"') and not WithZeros then
    begin
      var At := 1;
      Path := UnquoteName(Path, At);
    end;
    if not IsSafePath(Path) then
    begin
      Note('Ignoring path ' + Path);
      Continue;
    end;
    var Mode := OctalToInt(Words[0]);
    if Mode = 0 then
    begin
      FIndex.Remove(Path);
      Continue;
    end;
    FIndex.MakeRoom([Path]);
    if Stage = 0 then
      FIndex.Remove(Path)
    else
    begin
      // A conflict takes the place of a merged entry
      var Merged: TIndexEntry;
      if FIndex.TryGet(Path, Merged) then
        FIndex.Remove(Path);
    end;
    FIndex.Put(MakeEntry(Path, Mode, Id, Stage));
  end;
end;

procedure TIndexUpdater.Refresh(Really: Boolean);
begin
  FRepo.NeedWorkTree;
  if Really then
    for var Entry in FIndex.Entries do
      if Entry.AssumeValid then
      begin
        var Item := Entry;
        Item.AssumeValid := False;
        FIndex.Put(Item);
      end;
  for var Path in FIndex.UnmergedPaths do
    if not FUnmerged then
    begin
      if not FQuiet then
        EmitLine(Path + ': needs merge');
      FFailed := True;
    end;
  for var Change in FTree.Changes(FIndex, nil, False) do
  begin
    if (Change.Status = 'D') and FIgnoreMissing then
      Continue;
    if FQuiet then
      Continue;
    EmitLine(Change.Path + ': needs update');
    FFailed := True;
  end;
end;

function TIndexUpdater.Run: Integer;
begin
  var Arguments := FContext.Arguments;
  if (Length(Arguments) = 1) and (Arguments[0] = '-h') then
    TArgs.Create(
      Arguments,
      'add remove force-remove replace refresh really-refresh q unmerged ignore-missing ' +
          'cacheinfo index-info stdin z info-only assume-unchanged no-assume-unchanged chmod= ' +
          'g|again index-version= show-index-version skip-worktree no-skip-worktree unresolve ' +
          'clear-resolve-undo verbose'
    );
  var WithZeros := False;
  var FromInput := False;
  var AsPaths := False;
  var I := 0;
  while I < Length(Arguments) do
  begin
    var Text := Arguments[I];
    Inc(I);
    if AsPaths or not Text.StartsWith('-') then
    begin
      UpdatePath(RepoPath(FRepo, Text));
      Continue;
    end;
    if Text.StartsWith('--cacheinfo') then
    begin
      var Value := '';
      if Text.StartsWith('--cacheinfo=') then
        Value := Text.Substring(12)
      else if I < Length(Arguments) then
      begin
        Value := Arguments[I];
        Inc(I);
      end;
      if Value.Contains(',') then
      begin
        var Parts := Value.Split([',']);
        if Length(Parts) < 3 then
          raise EPit.CreateError('option ''cacheinfo'' expects <mode>,<sha1>,<path>', 129);
        UseCacheInfo(
          Parts[0],
          Parts[1],
          Value.Substring(Length(Parts[0]) + Length(Parts[1]) + 2)
        );
      end
      else
      begin
        if I + 1 >= Length(Arguments) then
          raise EPit.CreateError('option ''cacheinfo'' expects <mode>,<sha1>,<path>', 129);
        UseCacheInfo(Value, Arguments[I], Arguments[I + 1]);
        Inc(I, 2);
      end;
      Continue;
    end;
    case Text of
      '--': AsPaths := True;
      '--add': FAdd := True;
      '--no-add': FAdd := False;
      '--remove': FRemove := True;
      '--no-remove': FRemove := False;
      '--force-remove': FForceRemove := True;
      '--replace': FReplace := True;
      '--info-only': FInfoOnly := True;
      '--verbose': FVerbose := True;
      '-q': FQuiet := True;
      '-z': WithZeros := True;
      '--stdin': FromInput := True;
      '--ignore-missing': FIgnoreMissing := True;
      '--unmerged': FUnmerged := True;
      '--ignore-submodules', '--force-write-index': ;
      '--assume-unchanged', '--no-assume-unchanged':
      begin
        FAssume := 1;
        if Text.StartsWith('--no') then
          FAssume := -1;
        FSkip := 0;
      end;
      '--skip-worktree', '--no-skip-worktree':
      begin
        FSkip := 1;
        if Text.StartsWith('--no') then
          FSkip := -1;
        FAssume := 0;
      end;
      '--unresolve': FUnresolve := True;
      '--clear-resolve-undo': FIndex.ClearUndo;
      '--show-index-version': EmitLine(FIndex.Version.ToString);
      '--chmod=+x': FChangeMode := '+';
      '--chmod=-x': FChangeMode := '-';
      '--refresh': Refresh(False);
      '--really-refresh': Refresh(True);
      '--index-info':
      begin
        FAdd := True;
        FReplace := True;
        FRemove := True;
        ReadIndexInfo(WithZeros);
      end;
      '-g', '--again':
      begin
        // What was added before and has changed since
        for var Change in DiffTreeIndex(FRepo.Objects, FRepo.HeadTree, FIndex) do
          if Change.Status <> 'D' then
            UpdatePath(Change.Path);
      end;
    else
      if (Text = '--index-version') and (I < Length(Arguments)) or
          Text.StartsWith('--index-version=') then
      begin
        var Value := Text.Substring(Length('--index-version='));
        if Text = '--index-version' then
        begin
          Value := Arguments[I];
          Inc(I);
        end;
        var Version := StrToIntDef(Value, 0);
        if (Version < 2) or (Version > 4) then
          raise EPit.CreateFmt('index-version %d not in range: 2..4', [Version]);
        if FVerbose then
          EmitLine(
            'index-version: was ' + FIndex.Version.ToString + ', set to ' + Version.ToString
          );
        FIndex.Version := Version;
        Continue;
      end;
      raise EPit.CreateError('unknown option `' + Text.TrimLeft(['-']) + '''', 129);
    end;
  end;
  if FromInput then
    for var Item in InputItems(WithZeros) do
      UpdatePath(RepoPath(FRepo, Item));
  FIndex.Save;
  Result := Ord(FFailed);
end;

function RunUpdateIndex(const Context: TContext): Integer;
begin
  Result := TIndexUpdater.Create(Context).Run;
end;

{ read-tree }

type
  TFileMap = TDictionary<string, TFileEntry>;

function MapOf(const Repo: TRepo; const Tree: TOid): TFileMap;
begin
  Result := TFileMap.Create;
  for var Entry in FlattenTree(Repo.Objects, Tree) do
    Result.Add(Entry.Path, Entry);
end;

function Same(const X, Y: TFileEntry): Boolean;
begin
  Result := (X.Mode = Y.Mode) and (X.Id = Y.Id);
end;

// The result of a merge of three trees path by path, by the table of git-read-tree. Stages stay
// where the contents have to be merged, and without Aggressive also for files that were removed.
procedure ThreeWay(
  const Repo: TRepo;
  const Index: TIndex;
  const Trees: TArray<TOid>;
  Aggressive, Update: Boolean
);
begin
  var Base := MapOf(Repo, Trees[0]);
  var Ours := MapOf(Repo, Trees[1]);
  var Theirs := MapOf(Repo, Trees[2]);
  var Names := TDictionary<string, Boolean>.Create;
  var Tree: TWorkTree := nil;
  if Update then
    Tree := TWorkTree.Create(Repo);
  try
    for var Map in [Base, Ours, Theirs] do
      for var Path in Map.Keys.ToArray do
        Names.AddOrSetValue(Path, True);
    for var Entry in Index.Entries do
      Names.AddOrSetValue(Entry.Path, True);
    var Sorted := Names.Keys.ToArray;
    TArray.Sort<string>(Sorted);
    for var Path in Sorted do
    begin
      var O := Default(TFileEntry);
      var A := Default(TFileEntry);
      var B := Default(TFileEntry);
      if not Base.TryGetValue(Path, O) then
        O := Default(TFileEntry);
      if not Ours.TryGetValue(Path, A) then
        A := Default(TFileEntry);
      if not Theirs.TryGetValue(Path, B) then
        B := Default(TFileEntry);
      var HasO := O.Mode <> 0;
      var HasA := A.Mode <> 0;
      var HasB := B.Mode <> 0;
      var IsMerged := True;
      var Outcome := A;
      if HasA and HasB and Same(A, B) then
        Outcome := A
      else if not HasO and not HasB then
        Outcome := A
      else if not HasO and not HasA then
        Outcome := B
      else if HasO and HasA and HasB and Same(O, B) then
        Outcome := A
      else if HasO and HasA and HasB and Same(O, A) then
        Outcome := B
      else if Aggressive and HasO and
          (not HasA and not HasB or not HasB and Same(O, A) or
          not HasA and Same(O, B)) then
        Outcome := Default(TFileEntry)
      else
        IsMerged := False;
      // Nothing of the index may be lost
      var Held: TIndexEntry;
      if Index.TryGet(Path, Held) and not (HasA and (Held.Id = A.Id) and (Held.Mode = A.Mode)) and
          not (IsMerged and (Held.Id = Outcome.Id) and (Held.Mode = Outcome.Mode)) then
        raise EPit.CreateError(
          'Entry ''' + Path + ''' would be overwritten by merge. Cannot merge.',
          128
        );
      if IsMerged then
      begin
        if Outcome.Mode = 0 then
        begin
          Index.Remove(Path);
          if Update and HasA then
            Tree.Remove(Path);
          Continue;
        end;
        var Old: TIndexEntry;
        if Index.TryGet(Path, Old) and (Old.Id = Outcome.Id) and (Old.Mode = Outcome.Mode) then
          Continue;
        if Update then
          Index.Put(Tree.WriteEntry(Path, Outcome.Mode, Outcome.Id))
        else
          Index.Put(MakeEntry(Path, Outcome.Mode, Outcome.Id));
        Continue;
      end;
      Index.Remove(Path);
      if HasO then
        Index.Put(MakeEntry(Path, O.Mode, O.Id, 1));
      if HasA then
        Index.Put(MakeEntry(Path, A.Mode, A.Id, 2));
      if HasB then
        Index.Put(MakeEntry(Path, B.Mode, B.Id, 3));
    end;
  finally
    Base.Free;
    Ours.Free;
    Theirs.Free;
    Names.Free;
  end;
end;

// Moves the index from one tree to another by the table of two trees, without files
procedure TwoWay(const Repo: TRepo; const Index: TIndex; const OldTree, NewTree: TOid);
begin
  for var Change in DiffTrees(Repo.Objects, OldTree, NewTree) do
  begin
    var Entry: TIndexEntry;
    var IsThere := Index.TryGet(Change.Path, Entry);
    var IsOld := IsThere and (Entry.Id = Change.OldId) and (Entry.Mode = Change.OldMode) or
        not IsThere and (Change.OldMode = 0);
    var IsNew := IsThere and (Entry.Id = Change.NewId) and (Entry.Mode = Change.NewMode) or
        not IsThere and (Change.NewMode = 0);
    if IsNew then
      Continue;
    if not IsOld then
      raise EPit.CreateError(
        'Entry ''' + Change.Path + ''' would be overwritten by merge. Cannot merge.',
        128
      );
    if Change.NewMode = 0 then
      Index.Remove(Change.Path)
    else
    begin
      Index.MakeRoom([Change.Path]);
      Index.Put(MakeEntry(Change.Path, Change.NewMode, Change.NewId));
    end;
  end;
end;

// A changed file would not fit to the new entry any more
procedure CheckFilesFor(const Repo: TRepo; const Index: TIndex; const NewTree: TOid);
begin
  if Repo.WorkTree = '' then
    Exit;
  var Tree := TWorkTree.Create(Repo);
  var Wanted := MapOf(Repo, NewTree);
  try
    for var Item in Index.Entries do
    begin
      var New: TFileEntry;
      if Wanted.TryGetValue(Item.Path, New) and (New.Id = Item.Id) and (New.Mode = Item.Mode) then
        Continue;
      var Entry := Item;
      var Mode: Integer;
      var Id: TOid;
      var Refreshed: Boolean;
      if Tree.Check(Index, Entry, Mode, Id, Refreshed) in
          [TWorkState.Modified, TWorkState.TypeChanged] then
        raise EPit.CreateError(
          'Entry ''' + Item.Path + ''' not uptodate. Cannot merge.',
          128
        );
    end;
  finally
    Wanted.Free;
  end;
end;

function RunReadTree(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'm reset u i v n|dry-run trivial aggressive prefix= empty index-output= q|quiet ' +
        'no-sparse-checkout'
  );
  var Repo := Context.Repo;
  var Trees: TArray<TOid> := [];
  for var Name in Args.Free do
  begin
    var Id: TOid;
    if not TryResolve(Repo, Name, Id) then
      raise EPit.CreateFmt('Not a valid object name %s', [Name]);
    if not Repo.Objects.TryPeel(Id, TObjectKind.Tree, Id) then
      raise EPit.CreateFmt('failed to unpack tree object %s', [Name]);
    Trees := Trees + [Id];
  end;
  var Merges := Args.Has('m') or Args.Has('reset') or Args.Has('prefix');
  if Args.Has('m') and Args.Has('reset') or
      Args.Has('prefix') and
      (Args.Has('m') or Args.Has('reset')) then
    raise EPit.Create('Which one? -m, --reset, or --prefix?');
  if (Args.Has('u') or Args.Has('i')) and not Merges then
    raise EPit.CreateFmt(
      '%s is meaningless without -m, --reset, or --prefix',
      [IfThen(Args.Has('u'), '-u', '-i')]
    );
  if Merges and (Length(Trees) = 0) then
    raise EPit.Create('you must specify at least one tree to merge');
  if Args.Has('trivial') then
    raise EPit.CreateError('unknown option `trivial''', 129);
  if (Length(Trees) = 0) and not Args.Has('empty') then
    Note(
      'warning: read-tree: emptying the index with no arguments is deprecated; use --empty'
    );
  if (Length(Trees) > 0) and Args.Has('empty') then
    raise EPit.Create('passing trees as arguments contradicts --empty');
  if Args.Has('u') then
    Repo.NeedWorkTree;
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
  Result := 0;
  if Args.Has('m') and Index.HasConflicts then
  begin
    raise EPit.Create('You need to resolve your current index first');
  end;
  if Args.Has('prefix') then
  begin
    var Prefix := Args.Get('prefix');
    if Prefix.StartsWith('/') then
      raise EPit.Create('prefix cannot start with ''/''');
    Prefix := Prefix.TrimRight(['/']);
    if Prefix <> '' then
      Prefix := Prefix + '/';
    if Args.Has('dry-run') then
      Exit;
    var Tree := TWorkTree.Create(Repo);
    for var Item in FlattenTree(Repo.Objects, Trees[0]) do
    begin
      var Path := Prefix + Item.Path;
      if Index.Contains(Path) then
        raise EPit.CreateError(
          'Entry ''' + Path + ''' overlaps with ''' + Path + '''.  Cannot bind.',
          128
        );
      if Args.Has('u') then
        Index.Put(Tree.WriteEntry(Path, Item.Mode, Item.Id))
      else
        Index.Put(MakeEntry(Path, Item.Mode, Item.Id));
    end;
    Index.Save;
    Exit;
  end;
  if Args.Has('reset') then
  begin
    var Target := Trees[High(Trees)];
    if Args.Has('u') then
      TCheckout.Create(Repo, Index).Force(Target)
    else
      TCheckout.Create(Repo, Index).ResetIndex(Target);
  end
  else if Args.Has('m') then
    case Length(Trees) of
      1:
        if Args.Has('u') then
          try
            TCheckout.Create(Repo, Index).Move(WriteTreeOf(Index, Repo.Objects), Trees[0]);
          except
            on E: EPit do
            begin
              Note('error: ' + E.Message);
              Exit(128);
            end;
          end
        else
        begin
          if not Args.Has('i') then
            CheckFilesFor(Repo, Index, Trees[0]);
          TCheckout.Create(Repo, Index).ResetIndex(Trees[0]);
        end;
      2:
        if Args.Has('u') then
          try
            TCheckout.Create(Repo, Index).Move(Trees[0], Trees[1]);
          except
            on E: EPit do
            begin
              // Only the names, in the words of this command
              for var Line in E.Message.Split([NewLine]) do
                if Line.StartsWith(#9) then
                  Note(
                    'error: Entry ''' + Line.Substring(1) + ''' not uptodate. Cannot merge.'
                  );
              Exit(128);
            end;
          end
        else
        begin
          if not Args.Has('i') then
            CheckFilesFor(Repo, Index, Trees[1]);
          TwoWay(Repo, Index, Trees[0], Trees[1]);
        end;
      3: ThreeWay(Repo, Index, Trees, Args.Has('aggressive'), Args.Has('u'));
    else
      raise EPit.Create('merging more than three trees is not supported');
    end
  else
  begin
    Index.Clear;
    for var Tree in Trees do
      for var Item in FlattenTree(Repo.Objects, Tree) do
      begin
        Index.MakeRoom([Item.Path]);
        Index.Put(MakeEntry(Item.Path, Item.Mode, Item.Id));
      end;
  end;
  if Args.Has('dry-run') then
    Exit;
  if Args.Has('index-output') then
  begin
    var Output := TIndex.Create(Context.FullPath(Args.Get('index-output')), Repo.WorkTree, True);
    Output.Clear;
    for var Entry in Index.Entries do
      Output.Put(Entry);
    Output.Save;
    Exit;
  end;
  Index.Save;
end;

{ checkout-index }

function RunCheckoutIndex(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'a|all f|force q|quiet n|no-create u|index prefix= stage= temp stdin z ' +
        'ignore-skip-worktree-bits'
  );
  var Repo := Context.Repo;
  Repo.NeedWorkTree;
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, Args.Has('index'));
  var Tree := TWorkTree.Create(Repo);
  var ToTemp := Args.Has('temp');
  var Stage := 0;
  var AllStages := False;
  case Args.Get('stage') of
    '': ;
    'all':
    begin
      AllStages := True;
      ToTemp := True;
    end;
    '1', '2', '3': Stage := StrToInt(Args.Get('stage'));
  else
    raise EPit.Create('stage should be between 1 and 3 or all');
  end;
  if Args.Has('all') and (Length(Args.All) > 0) then
    raise EPit.Create('git checkout-index: don''t mix ''--all'' and explicit filenames');
  if Args.Has('stdin') and (Args.Has('all') or (Length(Args.All) > 0)) then
    raise EPit.Create('git checkout-index: don''t mix ''--stdin'' and explicit filenames');
  var Failed := False;
  var Stop: string := NewLine;
  if Args.Has('z') then
    Stop := #0;
  // Writes an entry to a file of its own and returns its name
  var WriteTemp: TFunc<TIndexEntry, string> :=
      function(Entry: TIndexEntry): string
      begin
        var Number := 0;
        repeat
          Inc(Number);
          Result := '.merge_file_' + PadNumber(Number, 6);
        until not StateOf(Repo.FullPath(Result)).Exists;
        WriteNewFile(Repo.FullPath(Result), Repo.Objects.ReadBlob(Entry.Id));
      end;
  var CheckOut: TProc<string> :=
      procedure(Path: string)
      begin
        if AllStages then
        begin
          var Names: TArray<string> := [];
          for var Number := 1 to 3 do
          begin
            var Entry: TIndexEntry;
            if Index.TryGetStage(Path, Number, Entry) then
              Names := Names + [WriteTemp(Entry)]
            else
              Names := Names + ['.'];
          end;
          if string.Join(' ', Names) <> '. . .' then
            Emit(string.Join(' ', Names) + #9 + Path + Stop);
          Exit;
        end;
        var Entry: TIndexEntry;
        if not Index.TryGetStage(Path, Stage, Entry) then
        begin
          if not Args.Has('quiet') then
            if not Index.Contains(Path) then
              Note('git checkout-index: ' + Path + ' is not in the cache')
            else if Stage > 0 then
              Note('git checkout-index: ' + Path + ' does not exist at stage ' + Stage.ToString)
            else
              Note('git checkout-index: ' + Path + ' is unmerged');
          Failed := True;
          Exit;
        end;
        if ToTemp then
        begin
          Emit(WriteTemp(Entry) + #9 + Path + Stop);
          Exit;
        end;
        if Args.Has('prefix') then
        begin
          // Next to the work tree or below it, with the prefix as it is
          var Full := Repo.FullPath(Args.Get('prefix') + Path);
          if StateOf(Full).Exists then
          begin
            if not Args.Has('force') then
            begin
              if not Args.Has('quiet') then
                Note(Args.Get('prefix') + Path + ' already exists, no checkout');
              Failed := True;
              Exit;
            end;
            RemoveFile(Full);
          end;
          if Args.Has('no-create') then
            Exit;
          MakeDirectories(ParentOf(Full));
          if (Entry.Mode = ModeLink) and not IsWindows then
            MakeLink(TextOf(Repo.Objects.ReadBlob(Entry.Id)), Full)
          else if Entry.Mode = ModeSubmodule then
            MakeDirectories(Full)
          else
          begin
            WriteNewFile(Full, Repo.Objects.ReadBlob(Entry.Id));
            if (Entry.Mode = ModeExecutable) and not IsWindows then
              SetExecutable(Full);
          end;
          Exit;
        end;
        var State := StateOf(Repo.FullPath(Path));
        if State.Exists then
        begin
          var Probe := Entry;
          var NewMode: Integer;
          var NewId: TOid;
          var Refreshed: Boolean;
          if Tree.Check(Index, Probe, NewMode, NewId, Refreshed) = TWorkState.Same then
          begin
            if Args.Has('index') then
              Index.Put(Probe);
            Exit;
          end;
          if not Args.Has('force') then
          begin
            if not Args.Has('quiet') then
              Note(Path + ' already exists, no checkout');
            Failed := True;
            Exit;
          end;
        end
        else if Args.Has('no-create') then
          Exit;
        var Blocker := Tree.FileAbove(Path);
        if (Blocker <> '') and not Args.Has('force') then
          raise EPit.CreateFmt('cannot create directory at ''%s'': File exists', [Blocker]);
        Tree.ClearWay(Path);
        var New := Tree.WriteEntry(Path, Entry.Mode, Entry.Id);
        if Args.Has('index') and (Stage = 0) then
          Index.Put(New);
      end;
  if Args.Has('all') then
  begin
    var Last := '';
    for var Entry in Index.Entries do
    begin
      if (Entry.Path = Last) or (Entry.Stage <> Stage) and not AllStages or
          Entry.SkipWorktree or not Entry.Path.StartsWith(Repo.Prefix) then
        Continue;
      Last := Entry.Path;
      CheckOut(Entry.Path);
    end;
  end
  else
  begin
    var Names := Args.All;
    if Args.Has('stdin') then
      Names := InputItems(Args.Has('z'));
    for var Name in Names do
    begin
      var Path := Name;
      CheckOut(RepoPath(Repo, Path));
    end;
  end;
  if Args.Has('index') then
    Index.Save;
  Result := Ord(Failed);
end;

{ write-tree }

function RunWriteTree(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'missing-ok prefix=');
  var Repo := Context.Repo;
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
  if Index.HasConflicts then
  begin
    for var Entry in Index.Entries do
      if Entry.Stage > 0 then
        Note(Entry.Path + ': unmerged (' + Entry.Id.ToHex + ')');
    Note('fatal: git-write-tree: error building trees');
    Exit(128);
  end;
  if not Args.Has('missing-ok') then
    for var Entry in Index.Entries do
      if (Entry.Mode <> ModeSubmodule) and not Entry.IntentToAdd and
          not Repo.Objects.Exists(Entry.Id) then
      begin
        Note(
          'error: invalid object ' + IntToOctal(Entry.Mode) + ' ' + Entry.Id.ToHex + ' for ''' +
              Entry.Path + ''''
        );
        Note('fatal: git-write-tree: error building trees');
        Exit(128);
      end;
  var Tree := WriteTreeOf(Index, Repo.Objects);
  // Keeps the names of the trees
  if Index.HasNewTrees then
    Index.SaveRefreshed;
  if Args.Get('prefix') <> '' then
  begin
    for var Part in Args.Get('prefix').TrimRight(['/']).Split(['/']) do
    begin
      var Found := False;
      for var Entry in Repo.Objects.ReadTree(Tree) do
        if (Entry.Name = Part) and Entry.IsTree then
        begin
          Tree := Entry.Id;
          Found := True;
          Break;
        end;
      if not Found then
        raise EPit.CreateFmt('git-write-tree: prefix %s not found', [Args.Get('prefix')]);
    end;
  end;
  EmitLine(Tree.ToHex);
  Result := 0;
end;

procedure RegisterIndexCommands;
begin
  RegisterCommand('ls-files', 'List the files of the index and the work tree', RunLsFiles);
  RegisterCommand('ls-tree', 'List a tree', RunLsTree);
  RegisterCommand('update-index', 'Change single entries of the index', RunUpdateIndex);
  RegisterCommand('read-tree', 'Read trees into the index', RunReadTree);
  RegisterCommand('checkout-index', 'Write files of the index to the work tree', RunCheckoutIndex);
  RegisterCommand('write-tree', 'Store the index as a tree', RunWriteTree);
end;

end.
