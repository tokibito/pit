unit Pit.DiffCommands;

// The commands diff, diff-tree, diff-index and diff-files.

interface

procedure RegisterDiff;

implementation

uses
  Pit.Base,
  Pit.Changes,
  Pit.Combined,
  Pit.Command,
  Pit.Convert,
  Pit.DiffOptions,
  Pit.Files,
  Pit.Format,
  Pit.History,
  Pit.Index,
  Pit.Input,
  Pit.Log,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.Pager,
  Pit.Patch,
  Pit.PathSpec,
  Pit.Repo,
  Pit.RevArgs,
  Pit.Revisions,
  Pit.WorkTree,
  System.Generics.Collections,
  System.SysUtils;

// The tracked files as they are in the work tree
function WorkTreeFiles(
  const Repo: TRepo;
  const Index: TIndex;
  const Tree: TWorkTree;
  // Of the work tree since the index
  const Changes: TArray<TChange>
): TArray<TFileEntry>;
begin
  var Changed := TDictionary<string, TChange>.Create;
  try
    for var Change in Changes do
      Changed.Add(Change.Path, Change);
    var Files := TVec<TFileEntry>.Create;
    for var Entry in Index.Entries do
    begin
      var Item := Default(TFileEntry);
      Item.Path := Entry.Path;
      if Entry.Stage > 0 then
      begin
        // The file of a conflict counts as it is, whatever the index has
        var State := StateOf(Repo.FullPath(Entry.Path));
        if (Files.Count > 0) and (Files.Last.Path = Entry.Path) or not State.Exists or
            (State.Kind = TFileKind.fkDirectory) then
          Continue;
        Item.Mode := Tree.ModeOf(State);
        Item.Id := HashObject(TObjectKind.Blob, Tree.ReadContents(Entry.Path, State));
        Files.Add(Item);
        Continue;
      end;
      Item.Mode := Entry.Mode;
      Item.Id := Entry.Id;
      var Change: TChange;
      if Changed.TryGetValue(Entry.Path, Change) then
      begin
        if Change.Status = 'D' then
          Continue;
        Item.Mode := Change.NewMode;
        Item.Id := Change.NewId;
      end;
      Files.Add(Item);
    end;
    Result := Files.ToArray;
  finally
    Changed.Free;
  end;
end;

// An unmerged path in a list: U, and how the file differs from our version
function UnmergedChanges(
  const Repo: TRepo;
  const Index: TIndex;
  const Tree: TWorkTree;
  const Path: string
): TArray<TChange>;
begin
  var Change := Default(TChange);
  Change.Status := 'U';
  Change.Path := Path;
  var State := StateOf(Repo.FullPath(Path));
  var IsThere := State.Exists and (State.Kind <> TFileKind.fkDirectory);
  if IsThere then
    Change.NewMode := Tree.ModeOf(State);
  Result := [Change];
  var Ours: TIndexEntry;
  if not Index.TryGetStage(Path, 2, Ours) then
    Exit;
  Change.OldPath := Path;
  Change.OldMode := Ours.Mode;
  Change.OldId := Ours.Id;
  Change.NewMode := 0;
  if not IsThere then
    Change.Status := 'D'
  else
  begin
    Change.NewMode := Tree.ModeOf(State, Ours.Mode);
    Change.NewId := HashObject(TObjectKind.Blob, Tree.ReadContents(Path, State));
    if (Change.NewId = Ours.Id) and (Change.NewMode = Ours.Mode) then
      Exit;
    Change.Status := 'M';
    if (Change.NewMode and $F000) <> (Ours.Mode and $F000) then
      Change.Status := 'T';
  end;
  Result := Result + [Change];
end;

// The patch of an unmerged path: against both sides when there are two
// Shows how the file differs from both sides. False when one of the three is missing.
function ShowUnmerged(
  const Repo: TRepo;
  const Index: TIndex;
  const Tree: TWorkTree;
  const Path: string;
  const Options: TShowOptions
): Boolean;
begin
  var Parents: TArray<TParentFile> := [];
  for var Stage := 2 to 3 do
  begin
    var Entry: TIndexEntry;
    if not Index.TryGetStage(Path, Stage, Entry) then
      Exit(False);
    if Entry.Mode = ModeSubmodule then
    begin
      // Without its commit there is nothing to compare
      EmitLine(Options.Paint('diff.meta', 'diff --cc ' + QuotePath(Path)));
      var Other: TIndexEntry;
      Index.TryGetStage(Path, 3, Other);
      EmitLine(
        Options.Paint(
          'diff.meta',
          'index ' + ShownId(Repo, Options, Entry.Id) + ',' + ShownId(Repo, Options, Other.Id) +
              '..' + ShownId(Repo, Options, TOid.Zero)
        )
      );
      EmitLine(Options.Paint('diff.meta', '--- ' + QuotePath(Options.OldPrefix + Path)));
      EmitLine(Options.Paint('diff.meta', '+++ ' + QuotePath(Options.NewPrefix + Path)));
      Exit(True);
    end;
    var Parent := Default(TParentFile);
    Parent.Mode := Entry.Mode;
    Parent.Id := Entry.Id;
    Parent.Data := Repo.Objects.ReadBlob(Entry.Id);
    Parents := Parents + [Parent];
  end;
  var State := StateOf(Repo.FullPath(Path));
  if not State.Exists or (State.Kind = TFileKind.fkDirectory) then
    Exit(False);
  Result := True;
  ShowCombined(
    Repo,
    Path,
    Parents,
    Tree.ModeOf(State),
    TOid.Zero,
    Tree.ReadContents(Path, State),
    Options
  );
end;

// How the file differs from one of the versions of a conflict (`--ours`): U, and the change
function ChangesFromStage(
  const Repo: TRepo;
  const Index: TIndex;
  const Tree: TWorkTree;
  const Path: string;
  Stage: Integer;
  // Also when the file is as in that version
  Always: Boolean = False
): TArray<TChange>;
begin
  var Change := Default(TChange);
  Change.Status := 'U';
  Change.Path := Path;
  var State := StateOf(Repo.FullPath(Path));
  var IsThere := State.Exists and (State.Kind <> TFileKind.fkDirectory);
  if IsThere then
    Change.NewMode := Tree.ModeOf(State);
  Result := [Change];
  var Entry: TIndexEntry;
  if not Index.TryGetStage(Path, Stage, Entry) then
    Exit;
  Change.OldPath := Path;
  Change.OldMode := Entry.Mode;
  Change.OldId := Entry.Id;
  Change.Status := 'D';
  if IsThere then
  begin
    Change.NewMode := Tree.ModeOf(State, Entry.Mode);
    Change.NewId := HashObject(TObjectKind.Blob, Tree.ReadContents(Path, State));
    Change.Status := StatusOf(Change.OldMode, Change.NewMode);
    if (Change.NewId = Entry.Id) and (Change.NewMode = Entry.Mode) and not Always then
      Exit;
    // The commands that only look at the state of files do not know that it is the same
    if Change.NewId = Entry.Id then
      Change.NewId := TOid.Zero;
  end;
  Result := Result + [Change];
end;

// Without the files that would be stored as they are in the index
function WithContents(const Changes: TArray<TChange>): TArray<TChange>;
begin
  var Kept := TVec<TChange>.Create;
  for var Change in Changes do
    if (Change.OldId <> Change.NewId) or (Change.OldMode <> Change.NewMode) or
        (Change.Dirt <> 0) then
      Kept.Add(Change);
  Result := Kept.ToArray;
end;

// The exit code: 1 when there are differences and the user asked for it, and with --check 2 more
// for errors of white space
function ExitCodeOf(const Args: TArgs; HasChanges, HasErrors: Boolean): Integer;
begin
  Result := 0;
  if (Args.Has('quiet') or Args.Has('exit-code')) and HasChanges then
    Result := 1;
  if HasErrors then
    Inc(Result, 2);
end;

// Whether lines are left when some differences do not count (`-w`)
function HasLines(
  const Repo: TRepo;
  const Changes: TArray<TChange>;
  const Options: TShowOptions;
  const ReadNew: TContentReader
): Boolean;
begin
  if not Options.Settings.IgnoresAny then
    Exit(Length(Changes) > 0);
  var Tried := Options;
  Tried.Patch := True;
  Tried.Stat := False;
  Tried.ShortStat := False;
  Tried.NumStat := False;
  Tried.Summary := False;
  Tried.NameOnly := False;
  Tried.NameStatus := False;
  Tried.Raw := False;
  Tried.DirStat := False;
  Result := Length(
    Capture(
      procedure
      begin
        ShowChanges(Repo, Changes, Tried, ReadNew);
      end
    )
  ) >
      0;
end;

// Shows the changes in the way of the options and returns the exit code
function Finish(
  const Repo: TRepo;
  const Args: TArgs;
  const Changes: TArray<TChange>;
  const Options: TShowOptions;
  const Reader: TContentReader = nil;
  const Combined: TProc<TChange> = nil
): Integer;
begin
  if Options.Check then
    Exit(
      ExitCodeOf(Args, Length(Changes) > 0, CheckChanges(Repo, Changes, Options, Reader))
    );
  if not Options.Quiet then
    ShowChanges(Repo, Changes, Options, Reader, Combined);
  Result := 0;
  if Args.Has('quiet') or Args.Has('exit-code') then
    Result := ExitCodeOf(Args, HasLines(Repo, Changes, Options, Reader), False);
end;

{ Files that are not in the repository }

procedure CollectFiles(const Root, Path: string; const Found: TVec<string>);
begin
  for var Item in TFileSystem.Host.ListDirectory(JoinPath(Root, Path)) do
  begin
    var Name := Item.Name;
    if Path <> '' then
      Name := Path + '/' + Item.Name;
    if IsDirectory(JoinPath(Root, Name)) then
      CollectFiles(Root, Name, Found)
    else
      Found.Add(Name);
  end;
end;

function FilesIn(const Root: string): TArray<string>;
begin
  var Found := TVec<string>.Create;
  CollectFiles(Root, '', Found);
  Result := Found.ToArray;
  TArray.Sort<string>(Result);
end;

function DiffNoIndex(const Context: TContext; const Args: TArgs; const Repo: TRepo): Integer;
begin
  var Paths := Args.All;
  if Length(Paths) <> 2 then
    raise EPit.CreateError('usage: git diff --no-index [<options>] <path> <path>', 129);
  var Options := ParseShowOptions(Repo, Args);
  if not Options.HasAny and not Args.Has('no-patch') then
    Options.Patch := True;
  var InputData: TBytes := [];
  if (Paths[0] = '-') or (Paths[1] = '-') then
    InputData := ReadInput;
  var Disk: TFunc<string, string> :=
      function(Path: string): string
      begin
        Result := Context.FullPath(Path);
      end;
  for var Path in Paths do
    if (Path <> '-') and (Path <> '/dev/null') and not StateOf(Disk(Path)).Exists then
      raise EPit.CreateError('Could not access ''' + Path + '''');
  var Load: TFunc<string, TBytes> :=
      function(Path: string): TBytes
      begin
        if Path = '-' then
          Exit(InputData);
        if Path = '/dev/null' then
          Exit([]);
        var State := StateOf(Disk(Path));
        if State.Kind = TFileKind.fkSymLink then
          Result := BytesOf(ReadLink(Disk(Path)))
        else
          Result := ReadFile(Disk(Path));
      end;
  var ModeOf: TFunc<string, Integer> :=
      function(Path: string): Integer
      begin
        if Path = '/dev/null' then
          Exit(0);
        if Path = '-' then
          Exit(ModeFile);
        var State := StateOf(Disk(Path));
        if State.Kind = TFileKind.fkSymLink then
          Result := ModeLink
        else if State.Executable then
          Result := ModeExecutable
        else
          Result := ModeFile;
      end;
  var Changes: TArray<TChange> := [];
  var Compare: TProc<string, string> :=
      procedure(Old, New: string)
      begin
        var Change := Default(TChange);
        Change.OldPath := Old;
        Change.Path := New;
        if Old <> '' then
          Change.OldMode := ModeOf(Old);
        if New <> '' then
          Change.NewMode := ModeOf(New);
        if Change.OldMode <> 0 then
          Change.OldId := HashObject(TObjectKind.Blob, Load(Old));
        if Change.NewMode <> 0 then
          Change.NewId := HashObject(TObjectKind.Blob, Load(New));
        if (Change.OldId = Change.NewId) and (Change.OldMode = Change.NewMode) then
          Exit;
        Change.Status := StatusOf(Change.OldMode, Change.NewMode);
        if Change.OldMode = 0 then
        begin
          Change.Status := 'A';
          Change.OldPath := New;
        end
        else if Change.NewMode = 0 then
        begin
          Change.Status := 'D';
          Change.Path := Old;
        end;
        Changes := Changes + [Change];
      end;
  var IsOldFolder := IsDirectory(Disk(Paths[0]));
  var IsNewFolder := IsDirectory(Disk(Paths[1]));
  if IsOldFolder and IsNewFolder then
  begin
    var Olds := FilesIn(Disk(Paths[0]));
    var News := FilesIn(Disk(Paths[1]));
    var OldTop := Paths[0].TrimRight(['/']);
    var NewTop := Paths[1].TrimRight(['/']);
    var I := 0;
    var J := 0;
    while (I < Length(Olds)) or (J < Length(News)) do
      if (J = Length(News)) or (I < Length(Olds)) and (Olds[I] < News[J]) then
      begin
        Compare(OldTop + '/' + Olds[I], '');
        Inc(I);
      end
      else if (I = Length(Olds)) or (Olds[I] > News[J]) then
      begin
        Compare('', NewTop + '/' + News[J]);
        Inc(J);
      end
      else
      begin
        Compare(OldTop + '/' + Olds[I], NewTop + '/' + News[J]);
        Inc(I);
        Inc(J);
      end;
  end
  else if IsOldFolder then
    Compare(Paths[0].TrimRight(['/']) + '/' + NameOf(Paths[1]), Paths[1])
  else if IsNewFolder then
    Compare(Paths[0], Paths[1].TrimRight(['/']) + '/' + NameOf(Paths[0]))
  else
    Compare(Paths[0], Paths[1]);
  Options.Outside := True;
  Options.ReadOld :=
      function(const Change: TChange): TBytes
      begin
        Result := Load(Change.OldPath);
      end;
  var Reader: TContentReader :=
      function(const Change: TChange): TBytes
      begin
        Result := Load(Change.Path);
      end;
  if not Options.Quiet then
    ShowChanges(Repo, Changes, Options, Reader);
  Result := Ord(HasLines(Repo, Changes, Options, Reader));
end;

{ Lists of changes }

// The changes of the index since a tree, with the unmerged paths
function ChangesOfIndex(const Repo: TRepo; const Index: TIndex; const Tree: TOid): TArray<TChange>;
begin
  Result := DiffTreeIndex(Repo.Objects, Tree, Index);
  var Unmerged := Index.UnmergedPaths;
  if Length(Unmerged) > 0 then
  begin
    var Known := TDictionary<string, TFileEntry>.Create;
    try
      for var Item in FlattenTree(Repo.Objects, Tree) do
        Known.Add(Item.Path, Item);
      for var Path in Unmerged do
      begin
        var Change := Default(TChange);
        Change.Status := 'U';
        Change.Path := Path;
        var Old: TFileEntry;
        if Known.TryGetValue(Path, Old) then
        begin
          Change.OldMode := Old.Mode;
          Change.OldId := Old.Id;
        end;
        Result := Result + [Change];
      end;
    finally
      Known.Free;
    end;
  end;
  SortChanges(Result);
end;

function ReaderFor(
  const Repo: TRepo;
  const Tree: TWorkTree;
  const Index: TIndex = nil
): TContentReader;
begin
  Result :=
      function(const Change: TChange): TBytes
      begin
        // One that is left out of the work tree counts as unchanged
        var Entry: TIndexEntry;
        if (Index <> nil) and Index.TryGet(Change.Path, Entry) and Entry.SkipWorktree then
          Exit(Repo.Objects.ReadBlob(Entry.Id));
        Result := Tree.ReadContents(Change.Path, StateOf(Repo.FullPath(Change.Path)));
      end;
end;

// The mode of a file in a tree or, without a name of one, in the index
function ModeOfPath(const Repo: TRepo; const Tree, Path: string): Integer;
begin
  Result := ModeFile;
  if Tree = '' then
  begin
    var Entry: TIndexEntry;
    if TIndex.Create(Repo.IndexPath, Repo.WorkTree).TryGet(Path, Entry) then
      Result := Entry.Mode;
    Exit;
  end;
  var Folder := Tree + ':' + ParentOf(Path);
  var Id: TOid;
  if TryResolve(Repo, Folder, Id) then
    for var Entry in Repo.Objects.ReadTree(Repo.Objects.Peel(Id, TObjectKind.Tree)) do
      if Entry.Name = NameOf(Path) then
        Exit(Entry.Mode);
end;

// Files that are named by their contents
function DiffBlobs(
  const Repo: TRepo;
  const Args: TArgs;
  const Options: TShowOptions;
  const Names, Paths: TArray<string>
): Integer;
begin
  var Change := Default(TChange);
  Change.Status := 'M';
  var Sides: TArray<TFileEntry> := [];
  for var Name in Names do
  begin
    var Item := Default(TFileEntry);
    Item.Id := ResolveKind(Repo, Name, TObjectKind.Blob);
    Item.Path := Name;
    Item.Mode := ModeFile;
    var Colon := Name.IndexOf(':');
    if Colon >= 0 then
    begin
      Item.Path := Name.Substring(Colon + 1);
      if (Colon = 0) and (Length(Item.Path) > 2) and (Item.Path[2] = ':') then
        Item.Path := Item.Path.Substring(2);
      Item.Mode := ModeOfPath(Repo, Name.Substring(0, Colon), Item.Path);
    end;
    Sides := Sides + [Item];
  end;
  var Tree: TWorkTree := nil;
  var Reader: TContentReader := nil;
  var Shown := Options;
  if Length(Sides) = 1 then
  begin
    // A file of the work tree
    Tree := TWorkTree.Create(Repo);
    var Item := Default(TFileEntry);
    Item.Path := RepoPath(Repo, Paths[0]);
    var State := StateOf(Repo.FullPath(Item.Path));
    Item.Mode := Tree.ModeOf(State);
    Item.Id := HashObject(TObjectKind.Blob, Tree.ReadContents(Item.Path, State));
    Sides := Sides + [Item];
    Reader := ReaderFor(Repo, Tree);
  end;
  Change.OldPath := Sides[0].Path;
  Change.OldId := Sides[0].Id;
  Change.OldMode := Sides[0].Mode;
  Change.Path := Sides[1].Path;
  Change.NewId := Sides[1].Id;
  Change.NewMode := Sides[1].Mode;
  var Changes: TArray<TChange> := [Change];
  if (Change.OldId = Change.NewId) and (Change.OldMode = Change.NewMode) then
    Changes := [];
  if Odd(Length(Args.GetAll('R'))) then
  begin
    Changes := ReverseChanges(Changes);
    if Assigned(Reader) then
    begin
      var Text := Reader(Change);
      Shown.ReadOld :=
          function(const Turned: TChange): TBytes
          begin
            Result := Text;
          end;
      Reader := nil;
    end;
  end;
  Result := Finish(Repo, Args, Changes, Shown, Reader);
end;

// What is different in the work tree since a tree. KnownId tells which files are as in the index, so
// that the names of their objects are known
function ChangesSince(
  const Repo: TRepo;
  const OldFiles: TArray<TFileEntry>;
  const Index: TIndex;
  const Tree: TWorkTree;
  out KnownId: TFunc<string, Boolean>
): TArray<TChange>;
begin
  var Changes := Tree.Changes(Index, nil, False);
  var Files := WorkTreeFiles(Repo, Index, Tree, Changes);
  Result := DiffFiles(OldFiles, Files);
  var Dirty := THashSet<string>.Create;
  for var Path in Index.UnmergedPaths do
    Dirty.Add(Path);
  for var Item in Changes do
  begin
    Dirty.Add(Item.Path);
    if Item.Dirt = 0 then
      Continue;
    // A submodule with changes of its own, which can have the commit the tree has
    var IsKnown := False;
    for var I := 0 to High(Result) do
      if Result[I].Path = Item.Path then
      begin
        Result[I].Dirt := Item.Dirt;
        IsKnown := True;
      end;
    if not IsKnown then
      Result := Result + [Item];
  end;
  SortChanges(Result);
  KnownId :=
      function(Path: string): Boolean
      begin
        Result := not Dirty.Contains(Path);
      end;
end;

// diff.mnemonicPrefix names the sides after what they are
procedure NameSides(
  const Repo: TRepo;
  const Args: TArgs;
  var Options: TShowOptions;
  const Old, New: string
);
begin
  if Repo.Config.GetBool('diff.mnemonicprefix', False) and
      (Args.LastOf('no-prefix default-prefix') = '') and
      not Repo.Config.GetBool('diff.noprefix', False) then
  begin
    if not Args.Has('src-prefix') then
      Options.OldPrefix := Old;
    if not Args.Has('dst-prefix') then
      Options.NewPrefix := New;
  end;
end;

function RunDiff(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    DiffFlags + ' cached staged merge-base no-index regexp-ignore-case ' +
        '0 1|base 2|ours 3|theirs'
  );
  var HasRepo := False;
  try
    HasRepo := Context.Repo <> nil;
  except
    on EPit do
    begin
    end;
  end;
  if Args.Has('no-index') or not HasRepo then
  begin
    var Repo: TRepo;
    if HasRepo then
      Repo := Context.Repo
    else
      Repo := TRepo.Create(JoinPath(Context.Directory, '.git'), '', '', Context.Overrides);
    if not HasRepo and not Args.Has('no-index') and (Length(Args.All) <> 2) then
    begin
      Note(
        'warning: Not a git repository. Use --no-index to compare two paths outside a ' +
            'working tree'
      );
      raise EPit.CreateError(
        'usage: git diff --no-index [<options>] <path> <path>',
        129
      );
    end;
    if not Args.Has('output') then
      StartPager(Repo.Config, 'diff');
    Exit(DiffNoIndex(Context, Args, Repo));
  end;
  var Repo := Context.Repo;
  if not Args.Has('output') then
    StartPager(Repo.Config, 'diff');
  var Options := ParseShowOptions(Repo, Args);
  Options.ExternalDiff := not Args.Has('no-ext-diff');
  Options.AllCombined := Args.LastOf('c cc') = 'c';
  var Filter := TChangeFilter.Create(Repo, Args, Options);
  if not Options.HasAny and not Args.Has('no-patch') then
    Options.Patch := True;
  var Names: TArray<string>;
  var Paths: TArray<string>;
  SplitArguments(Repo, Args, Names, Paths);
  var Cached := Args.Has('cached') or Args.Has('staged');

  // Two files as they are named, such as `HEAD~1:a HEAD:a`
  if (Length(Names) >= 1) and (Length(Names) + Length(Paths) = 2) and not Cached then
  begin
    var First: TOid;
    if TryResolve(Repo, Names[0], First) and not Names[0].Contains('..') and
        (Repo.Objects.Read(First).Kind = TObjectKind.Blob) then
    begin
      SwapPrefixes(Options, Args);
      Exit(DiffBlobs(Repo, Args, Options, Names, Paths));
    end;
  end;

  var Trees: TArray<TOid> := [];
  var Hidden: TArray<TOid> := [];
  var IsRange := False;
  for var Name in Names do
  begin
    if Name.StartsWith('^') then
    begin
      Hidden := Hidden + [ResolveKind(Repo, Name.Substring(1), TObjectKind.Tree)];
      Continue;
    end;
    if Name.Contains('..') then
    begin
      IsRange := True;
      var Revisions := Default(TRevisionSet);
      TryAddRevision(Repo, Name, Revisions);
      if Length(Revisions.Hidden) = 0 then
        raise EPit.CreateFmt('%s: no merge base', [Name]);
      // `A..B` compares A and B, `A...B` their common ancestor and B
      Trees := Trees +
          [
            Repo.Objects.Peel(Revisions.Hidden[0], TObjectKind.Tree),
            Repo.Objects.Peel(Revisions.Shown[High(Revisions.Shown)], TObjectKind.Tree)
          ];
    end
    else
      Trees := Trees + [ResolveKind(Repo, Name, TObjectKind.Tree)];
  end;
  if (Length(Hidden) = 1) and (Length(Trees) = 1) then
    Trees := Hidden + Trees;
  if Args.Has('merge-base') then
  begin
    if IsRange or (Length(Names) = 0) or (Length(Names) > 2) then
      raise EPit.Create('--merge-base does not work with ranges');
    var Other := 'HEAD';
    if Length(Names) = 2 then
      Other := Names[1];
    var Bases := MergeBases(
      Repo.Objects,
      ResolveCommit(Repo, Names[0]),
      ResolveCommit(Repo, Other)
    );
    if Length(Bases) = 0 then
      raise EPit.Create('no merge base found');
    if Length(Bases) > 1 then
      raise EPit.Create('multiple merge bases found');
    Trees[0] := Repo.Objects.ReadCommit(Bases[0]).Tree;
  end;
  if Cached and (Length(Trees) > 1) then
    raise EPit.CreateError('usage: git diff --cached [<options>] [<commit>] [--] [<path>...]', 129);

  var Spec := TPathSpec.Create(Repo, Paths);
  if Length(Trees) > 2 then
  begin
    // The first is compared with all the others
    var Joined := TCommit.Create;
    Joined.Tree := Trees[0];
    for var I := 1 to High(Trees) do
      Joined.Parents := Joined.Parents + [ResolveCommit(Repo, Names[I])];
    ShowMergeCombined(Repo, Joined, Spec, Options);
    Exit(0);
  end;
  if Length(Trees) = 2 then
  begin
    NameSides(Repo, Args, Options, 'c/', 'c/');
    SwapPrefixes(Options, Args);
    Exit(
      Finish(
        Repo,
        Args,
        Filter.Apply(
          FilterChanges(DiffTrees(Repo.Objects, Trees[0], Trees[1]), Spec),
          Trees[0]
        ),
        Options
      )
    );
  end;
  if Cached then
  begin
    var Tree := Repo.HeadTree;
    if Length(Trees) = 1 then
      Tree := Trees[0];
    var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
    NameSides(Repo, Args, Options, 'c/', 'i/');
    SwapPrefixes(Options, Args);
    Exit(
      Finish(
        Repo,
        Args,
        Filter.Apply(FilterChanges(ChangesOfIndex(Repo, Index, Tree), Spec), Tree),
        Options
      )
    );
  end;

  Repo.NeedWorkTree;
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
  var Tree := TWorkTree.Create(Repo);
  Tree.StoreMode := TStoreMode.Warns;
  Tree.IgnoreInSubmodules := IgnoreInSubmodules(Args);
  var Reader := ReaderFor(Repo, Tree, Index);
  var Changes: TArray<TChange>;
  var OldTree := TOid.Zero;
  var Combined: TProc<TChange> := nil;
  var Shown := False;
  if Length(Trees) = 1 then
  begin
    OldTree := Trees[0];
    var IsKnown: TFunc<string, Boolean>;
    Changes := ChangesSince(Repo, FlattenTree(Repo.Objects, OldTree), Index, Tree, IsKnown);
    Options.KnownId := IsKnown;
    NameSides(Repo, Args, Options, 'c/', 'w/');
  end
  else
  begin
    NameSides(Repo, Args, Options, 'i/', 'w/');
    Changes := WithContents(Tree.Changes(Index, nil, True));
    var Stage := 0;
    if Args.Has('base') then
      Stage := 1
    else if Args.Has('ours') then
      Stage := 2
    else if Args.Has('theirs') then
      Stage := 3;
    // The combined patches come before everything else
    for var Path in Index.UnmergedPaths do
      if Stage > 0 then
        Changes := Changes + ChangesFromStage(Repo, Index, Tree, Path, Stage)
      else if not Options.Patch or not Spec.IsEmpty and not Spec.Matches(Path) or
          Options.Quiet or not ShowUnmerged(Repo, Index, Tree, Path, Options) then
        Changes := Changes + UnmergedChanges(Repo, Index, Tree, Path)
      else
        Shown := True;
    SortChanges(Changes);
    Combined :=
        procedure(Change: TChange)
        begin
          EmitLine('* Unmerged path ' + Options.NameText(Change.Path));
        end;
  end;
  // Against one side both the mark and the patch are shown
  if Args.Has('base') or Args.Has('ours') or Args.Has('theirs') then
    Combined := nil;
  SwapPrefixes(Options, Args);
  if Filter.Reversed then
  begin
    Options.ReadOld :=
        function(const Change: TChange): TBytes
        begin
          Result := Tree.ReadContents(Change.OldPath, StateOf(Repo.FullPath(Change.OldPath)));
        end;
    Reader := nil;
    Filter.UseOptions(Options);
  end;
  Changes := Filter.Apply(FilterChanges(Changes, Spec), OldTree, Reader);
  Result := Finish(Repo, Args, Changes, Options, Reader, Combined);
  if Shown and (Args.Has('quiet') or Args.Has('exit-code')) then
    Result := Result or 1;
end;

{ Plumbing }

function HasChange(const Changes: TArray<TChange>; const Path: string): Boolean;
begin
  Result := False;
  for var Change in Changes do
    Result := Result or (Change.Path = Path);
end;

// One level of two trees, where directories are entries too. With Deeper also what is below, and
// WithTrees keeps the directories then.
procedure CompareLevel(
  const Repo: TRepo;
  const OldTree, NewTree: TOid;
  const Prefix: string;
  const Spec: TPathSpec;
  Deeper, WithTrees: Boolean;
  const Found: TVec<TChange>
);
begin
  if OldTree = NewTree then
    Exit;
  var Old: TArray<TFileEntry> := [];
  var New: TArray<TFileEntry> := [];
  var Load: TFunc<TOid, TArray<TFileEntry>> :=
      function(Id: TOid): TArray<TFileEntry>
      begin
        Result := [];
        if Id.IsZero then
          Exit;
        for var Entry in Repo.Objects.ReadTree(Id) do
        begin
          var Item := Default(TFileEntry);
          Item.Path := Entry.Name;
          // Directories have their place as if the name ended with a slash
          if Entry.IsTree then
            Item.Path := Entry.Name + '/';
          Item.Mode := Entry.Mode;
          Item.Id := Entry.Id;
          Result := Result + [Item];
        end;
      end;
  Old := Load(OldTree);
  New := Load(NewTree);
  for var Item in DiffFiles(Old, New) do
  begin
    var Change := Item;
    var IsFolder := Change.Path.EndsWith('/');
    Change.Path := Prefix + Change.Path.TrimRight(['/']);
    Change.OldPath := Change.Path;
    if not Spec.IsEmpty then
      if IsFolder and not Spec.CanMatchBelow(Change.Path) or
          not IsFolder and not Spec.Matches(Change.Path) then
        Continue;
    if not IsFolder or not Deeper or WithTrees then
      Found.Add(Change);
    if IsFolder and Deeper then
      CompareLevel(
        Repo,
        Change.OldId,
        Change.NewId,
        Change.Path + '/',
        Spec,
        Deeper,
        WithTrees,
        Found
      );
  end;
end;

const
  PlumbingFlags = DiffFlags + ' regexp-ignore-case ';

procedure PreparePlumbing(const Repo: TRepo; const Args: TArgs; var Options: TShowOptions);
begin
  // The configuration does not say what these commands do
  if not Args.Has('find-renames') and not Args.Has('find-copies') and
      not Args.Has('find-copies-harder') then
  begin
    Options.RenameScore := 0;
    Options.CopyScore := 0;
  end;
  Options.RawFull := not Args.Has('abbrev');
  if not Options.HasAny and not Args.Has('no-patch') then
    Options.Raw := True;
end;

function RunDiffTree(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    PlumbingFlags + FormatFlags + ' stdin m v no-commit-id commit-id root t r merge-base always'
  );
  var Repo := Context.Repo;
  var Names: TArray<string>;
  var Paths: TArray<string>;
  SplitArguments(Repo, Args, Names, Paths);
  if (Length(Names) = 0) and not Args.Has('stdin') or (Length(Names) > 2) then
    raise EPit.CreateError(
      'usage: git diff-tree [--stdin] [-m] [-s] [-v] [--no-commit-id] [--pretty]'#10 +
          '              [-t] [-r] [-c | --cc] [--combined-all-paths] [--root] [--merge-base]'#10 +
          '              [<common-diff-options>] <tree-ish> [<tree-ish>] [<path>...]',
      129
    );
  var Options := ParseShowOptions(Repo, Args);
  if Args.Has('cc') and not Options.HasAny then
    Options.Patch := True;
  PreparePlumbing(Repo, Args, Options);
  var Spec := TPathSpec.Create(Repo, Paths);
  var Filter := TChangeFilter.Create(Repo, Args, Options);
  SwapPrefixes(Options, Args);
  var Deeper := Args.Has('r') or Args.Has('t') or Options.Patch or Options.Stat or
      Options.NumStat or Options.ShortStat or Options.DirStat or Options.Check or Filter.IsSearch;
  var HasChanges := False;
  var HasErrors := False;
  var CompareTrees: TFunc<TOid, TOid, TArray<TChange>> :=
      function(Old, New: TOid): TArray<TChange>
      begin
        var Found := TVec<TChange>.Create;
        CompareLevel(Repo, Old, New, '', Spec, Deeper, Args.Has('t'), Found);
        Result := Filter.Apply(Found.ToArray, Old);
        if Length(Result) > 0 then
          HasChanges := True;
      end;
  var ShowList: TProc<TArray<TChange>> :=
      procedure(Changes: TArray<TChange>)
      begin
        if Options.Check then
          HasErrors := CheckChanges(Repo, Changes, Options) or HasErrors
        else if not Options.Quiet and Options.HasAny then
          ShowChanges(Repo, Changes, Options);
      end;
  var Format: TCommitFormat := nil;
  if (Args.LastOf('oneline pretty format') <> '') or Args.Has('v') then
    Format := FormatFrom(Repo, Args, Options, 'medium');
  var IsFirst := True;
  var ShowHeader: TProc<TCommit, TOid> :=
      procedure(Commit: TCommit; From: TOid)
      begin
        if Args.Has('no-commit-id') and (Format = nil) then
          Exit;
        if Format = nil then
        begin
          if Options.Zeros then
            Emit(Commit.Id.ToHex + #0)
          else
            EmitLine(Commit.Id.ToHex);
          Exit;
        end;
        if not IsFirst and (Format.IsLong or Format.Separated) then
          EmitLine('');
        IsFirst := False;
        var Details := TCommitContext.None;
        Details.From := From;
        Emit(Format.Show(Commit, Details));
        if Options.HasAny then
          if Format.IsLong and Options.Patch and Options.Stat then
            EmitLine('---')
          else if not Format.IsOneLine then
            EmitLine('');
      end;
  var Merges := MergeStyleOf(Repo, Args, TMergeStyle.None);
  var ShowCommit: TProc<TOid, TArray<TOid>> :=
      procedure(Id: TOid; GivenParents: TArray<TOid>)
      begin
        var Commit := Repo.Objects.ReadCommit(Id);
        var Parents := Commit.Parents;
        if Length(GivenParents) > 0 then
          Parents := GivenParents;
        if (Length(Parents) > 1) and
            (Merges in [TMergeStyle.Combined, TMergeStyle.Dense]) then
        begin
          var Joined := TCommit.Create;
          Joined.Id := Commit.Id;
          Joined.Tree := Commit.Tree;
          Joined.Parents := Parents;
          var Merged := Options;
          Merged.AllCombined := Merges = TMergeStyle.Combined;
          ShowHeader(Commit, TOid.Zero);
          if Options.Stat or Options.NumStat or Options.ShortStat or Options.Summary then
          begin
            var Numbers := Options;
            Numbers.Patch := False;
            Numbers.Raw := False;
            ShowChanges(
              Repo,
              CompareTrees(Repo.Objects.ReadCommit(Parents[0]).Tree, Commit.Tree),
              Numbers
            );
            if Options.Patch then
              EmitLine('');
          end;
          ShowMergeCombined(Repo, Joined, Spec, Merged);
          Exit;
        end;
        if (Length(Parents) > 1) and (Merges = TMergeStyle.None) then
          Exit;
        if (Length(Parents) = 0) and not Args.Has('root') then
          Exit;
        if Length(Parents) = 0 then
          Parents := [TOid.Zero];
        for var Parent in Parents do
        begin
          var OldTree := TOid.Zero;
          if not Parent.IsZero then
            OldTree := Repo.Objects.ReadCommit(Parent).Tree;
          var Changes := CompareTrees(OldTree, Commit.Tree);
          if (Length(Changes) > 0) or Args.Has('always') then
          begin
            if (Length(Parents) > 1) and (Format <> nil) then
              ShowHeader(Commit, Parent)
            else
              ShowHeader(Commit, TOid.Zero);
            ShowList(Changes);
          end;
          if Merges = TMergeStyle.FirstParent then
            Break;
        end;
      end;
  if Args.Has('stdin') then
    for var Line in TextOf(ReadInput).Split([NewLine]) do
    begin
      if Line.Trim = '' then
        Continue;
      var Words := Line.Trim.Split([' ']);
      var Id: TOid;
      if not TOid.TryParse(Words[0], Id) or not Repo.Objects.Exists(Id) then
      begin
        EmitLine(Line);
        Continue;
      end;
      var Others: TArray<TOid> := [];
      for var I := 1 to High(Words) do
        Others := Others + [Resolve(Repo, Words[I])];
      if Repo.Objects.Read(Id).Kind = TObjectKind.Commit then
        ShowCommit(Id, Others)
      else if Length(Others) = 1 then
      begin
        EmitLine(Id.ToHex + ' ' + Others[0].ToHex);
        ShowList(CompareTrees(Id, Others[0]));
      end;
    end
  else if (Length(Names) = 1) and not Names[0].Contains('..') then
  begin
    var Id: TOid;
    if not TryResolveCommit(Repo, Names[0], Id) then
      raise EPit.CreateError(
        'Object ' + Resolve(Repo, Names[0]).ToHex + ' is a tree, not a commit'
      );
    ShowCommit(Id, []);
  end
  else
  begin
    var Trees: TArray<TOid> := [];
    if Length(Names) = 1 then
    begin
      var Revisions := Default(TRevisionSet);
      TryAddRevision(Repo, Names[0], Revisions);
      Trees := [
        Repo.Objects.ReadCommit(Revisions.Hidden[0]).Tree,
        Repo.Objects.ReadCommit(Revisions.Shown[High(Revisions.Shown)]).Tree
      ];
    end
    else
      Trees := [
        ResolveKind(Repo, Names[0], TObjectKind.Tree),
        ResolveKind(Repo, Names[1], TObjectKind.Tree)
      ];
    if Args.Has('merge-base') then
    begin
      var Bases := MergeBases(
        Repo.Objects,
        ResolveCommit(Repo, Names[0]),
        ResolveCommit(Repo, Names[1])
      );
      if Length(Bases) <> 1 then
        raise EPit.Create('no merge base found');
      Trees[0] := Repo.Objects.ReadCommit(Bases[0]).Tree;
    end;
    ShowList(CompareTrees(Trees[0], Trees[1]));
  end;
  Result := ExitCodeOf(Args, HasChanges, HasErrors);
end;

function RunDiffIndex(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, PlumbingFlags + ' cached m merge-base');
  var Repo := Context.Repo;
  var Names: TArray<string>;
  var Paths: TArray<string>;
  SplitArguments(Repo, Args, Names, Paths);
  if Length(Names) <> 1 then
    raise EPit.CreateError(
      'usage: git diff-index [-m] [--cached] [--merge-base] [<common-diff-options>] ' +
          '<tree-ish> [<path>...]',
      129
    );
  var Options := ParseShowOptions(Repo, Args);
  PreparePlumbing(Repo, Args, Options);
  var Filter := TChangeFilter.Create(Repo, Args, Options);
  SwapPrefixes(Options, Args);
  var Spec := TPathSpec.Create(Repo, Paths);
  var OldTree := ResolveKind(Repo, Names[0], TObjectKind.Tree);
  if Args.Has('merge-base') then
  begin
    var Bases := MergeBases(Repo.Objects, ResolveCommit(Repo, Names[0]), Repo.HeadCommit);
    if Length(Bases) <> 1 then
      raise EPit.Create('no merge base found');
    OldTree := Repo.Objects.ReadCommit(Bases[0]).Tree;
  end;
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
  if Args.Has('cached') then
    Exit(
      Finish(
        Repo,
        Args,
        Filter.Apply(FilterChanges(ChangesOfIndex(Repo, Index, OldTree), Spec), OldTree),
        Options
      )
    );
  Repo.NeedWorkTree;
  var Tree := TWorkTree.Create(Repo);
  Tree.IgnoreInSubmodules := IgnoreInSubmodules(Args);
  var Reader := ReaderFor(Repo, Tree, Index);
  var OldFiles := FlattenTree(Repo.Objects, OldTree);
  var IsKnown: TFunc<string, Boolean>;
  var Changes := ChangesSince(Repo, OldFiles, Index, Tree, IsKnown);
  Options.KnownId := IsKnown;
  if Options.Raw then
    for var Path in Index.UnmergedPaths do
      for var Item in OldFiles do
        if (Item.Path = Path) and not HasChange(Changes, Path) then
        begin
          // It is not known that the file is as in the tree
          var Change := Default(TChange);
          Change.Status := 'M';
          Change.Path := Path;
          Change.OldPath := Path;
          Change.OldMode := Item.Mode;
          Change.NewMode := Item.Mode;
          Change.OldId := Item.Id;
          Changes := Changes + [Change];
        end;
  SortChanges(Changes);
  Changes := FilterChanges(Changes, Spec);
  if Filter.Reversed then
  begin
    Options.ReadOld :=
        function(const Change: TChange): TBytes
        begin
          Result := Tree.ReadContents(Change.OldPath, StateOf(Repo.FullPath(Change.OldPath)));
        end;
    Reader := nil;
    Filter.UseOptions(Options);
  end;
  Result := Finish(Repo, Args, Filter.Apply(Changes, OldTree, Reader), Options, Reader);
end;

function RunDiffFiles(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    PlumbingFlags + ' q 0 base|1 ours|2 theirs|3'
  );
  var Repo := Context.Repo;
  Repo.NeedWorkTree;
  var Options := ParseShowOptions(Repo, Args);
  if (Args.LastOf('c cc') <> '') and not Options.HasAny then
    Options.Patch := True;
  Options.AllCombined := Args.LastOf('c cc') = 'c';
  PreparePlumbing(Repo, Args, Options);
  var Filter := TChangeFilter.Create(Repo, Args, Options);
  SwapPrefixes(Options, Args);
  var Spec := TPathSpec.Create(Repo, Args.All);
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
  var Tree := TWorkTree.Create(Repo);
  Tree.IgnoreInSubmodules := IgnoreInSubmodules(Args);
  var Reader := ReaderFor(Repo, Tree, Index);
  var Changes := WithContents(Tree.Changes(Index, nil, False));
  var Shown := False;
  var Stage := 0;
  if Args.Has('1') then
    Stage := 1
  else if Args.Has('2') then
    Stage := 2
  else if Args.Has('3') then
    Stage := 3;
  for var Path in Index.UnmergedPaths do
    if (Stage > 0) or not Options.Patch then
      Changes := Changes +
          ChangesFromStage(Repo, Index, Tree, Path, Stage + 2 * Ord(Stage = 0), True)
    else if not ShowUnmerged(Repo, Index, Tree, Path, Options) then
      Changes := Changes + Copy(UnmergedChanges(Repo, Index, Tree, Path), 0, 1)
    else
      Shown := True;
  SortChanges(Changes);
  if Filter.Reversed then
  begin
    Options.ReadOld :=
        function(const Change: TChange): TBytes
        begin
          Result := Tree.ReadContents(Change.OldPath, StateOf(Repo.FullPath(Change.OldPath)));
        end;
    Reader := nil;
    Filter.UseOptions(Options);
  end;
  Result := Finish(
    Repo,
    Args,
    Filter.Apply(FilterChanges(Changes, Spec), TOid.Zero, Reader),
    Options,
    Reader
  );
  if Shown and (Args.Has('quiet') or Args.Has('exit-code')) then
    Result := 1;
end;

procedure RegisterDiff;
begin
  RegisterCommand('diff', 'Show differences', RunDiff);
  RegisterCommand('diff-tree', 'Compare trees', RunDiffTree);
  RegisterCommand('diff-index', 'Compare a tree with the index or the work tree', RunDiffIndex);
  RegisterCommand('diff-files', 'Compare the work tree with the index', RunDiffFiles);
end;

end.
