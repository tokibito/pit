unit Pit.WorkTree;

// The files of the work tree: comparing them with the index, finding new ones, writing them.

interface

uses
  Pit.Base,
  Pit.Changes,
  Pit.Convert,
  Pit.Files,
  Pit.Ignore,
  Pit.Index,
  Pit.Oid,
  Pit.PathSpec,
  Pit.Repo,
  System.SysUtils;

type
  TWorkState = (Same, Modified, TypeChanged, Deleted);

  TUntrackedMode = (
    // A directory without tracked files is shown as `dir/`
    Normal,
    All
  );

  // How the repository of a submodule stands
  TSubmoduleState = record
    // Otherwise there is none, or it is to be left alone
    IsKnown: Boolean;
    Head: TOid;
    IsModified, HasUntracked: Boolean;
  end;

  // Given and Default_ are none, untracked, dirty or all: what does not count as a change. What the
  // settings say comes between the two.
  TSubmoduleProbe = function(
    const Repo: TRepo;
    const Path, Given, Default_: string
  ): TSubmoduleState;

  TWorkTree = class(TRefObject)
  private
    FRepo: TRepo;
    FFileMode: Boolean;
    FLinks: Boolean;
    FConverter: TConverter;
    // Files that a filter has put off
    FPending: TVec<TIndexEntry>;
    // Of the submodule that was checked last, as in TChange
    FDirt: Integer;
    // The last directory whose parents were seen to be no links
    FSafeParent: string;
    // The last directory that IsBehindLink has looked at, and what it has found
    FSeenParent: string;
    FSeenLink: Boolean;
    procedure CheckParents(const Path: string);
    procedure Walk(
      const Directory: string;
      Inside: Boolean;
      const Index: TIndex;
      const Spec: TPathSpec;
      const Ignore: TIgnore;
      Mode: TUntrackedMode;
      const Found, Ignored: TVec<string>
    );
    function HasFilesBelow(const Directory: string; const Ignore: TIgnore): Boolean;
  public
    // How Check and Changes tell about line breaks
    StoreMode: TStoreMode;
    // Nobody looks at the new names of changed files: they are not always given
    OnlyStates: Boolean;
    // Which changes in submodules do not count, when the user or the command says so
    IgnoreInSubmodules: string;
    // The same for when nobody does
    DefaultIgnore: string;
    constructor Create(const ARepo: TRepo);
    function FullPath(const Path: string): string;
    // The mode git gives the file. KnownMode is used where the file system has no executable bit
    function ModeOf(const State: TFileState; KnownMode: Integer = 0): Integer;
    // The contents as they are stored: for a link its target
    function ReadContents(
      const Path: string;
      const State: TFileState;
      Mode: TStoreMode = TStoreMode.Quiet
    ): TBytes;
    // Compares a file with its entry. Refreshed is set when only the time was different, and
    // Entry has the new one then.
    function Check(
      const Index: TIndex;
      var Entry: TIndexEntry;
      out NewMode: Integer;
      out NewId: TOid;
      out Refreshed: Boolean
    ): TWorkState;
    // The changes in the work tree since the index. Saves new times to the index when Save is
    // set. Unmerged paths are left out.
    function Changes(const Index: TIndex; const Spec: TPathSpec; Save: Boolean): TArray<TChange>;
    // Files that are neither in the index nor ignored. Ignored gets the others unless it is nil.
    function Untracked(
      const Index: TIndex;
      const Spec: TPathSpec;
      Mode: TUntrackedMode;
      const Ignored: TVec<string> = nil
    ): TArray<string>;
    // Stores the file and returns its entry
    function StoreFile(const Path: string; KnownMode: Integer = 0): TIndexEntry;
    // Writes a file, replacing one that is there, and returns its entry. With MayDelay a filter can
    // put it off until FinishEntries.
    function WriteEntry(
      const Path: string;
      Mode: Integer;
      const Id: TOid;
      MayDelay: Boolean = False
    ): TIndexEntry;
    // Writes the files that were put off and brings their entries up to date
    procedure FinishEntries(const Index: TIndex);
    // Writes contents in the form in which they are stored
    function WriteStored(const Path: string; Mode: Integer; const Contents: TBytes): TFileState;
    // The contents are taken as they are
    function WriteContents(const Path: string; Mode: Integer; const Contents: TBytes): TFileState;
    procedure Remove(const Path: string);
    // Deletes files that are in the way of Path: one instead of a parent directory, or what is in
    // a directory at Path
    procedure ClearWay(const Path: string);
    // Whether the path goes through a link. What is there is not in the work tree
    function IsBehindLink(const Path: string): Boolean;
    // What is at the path, without following a link. fkOther when there is nothing
    function KindOf(const Path: string): TFileKind;
    // The first file, or link, that is where Path needs a directory, or an empty string
    function FileAbove(const Path: string): string;
    // Every file below a directory
    function FilesBelow(const Directory: string): TArray<string>;
  end;

var
  // Set by the unit that knows submodules
  ProbeSubmodule: TSubmoduleProbe;

// Whether a file of a repository may be written to the work tree
function IsSafePath(const Path: string): Boolean;

implementation

uses
  Pit.Attributes,
  Pit.Config,
  Pit.Objects,
  Pit.Output,
  Pit.Pack,
  Pit.Platform,
  System.Generics.Collections;

function IsSafePath(const Path: string): Boolean;
begin
  for var Part in Path.Split(['/']) do
  begin
    if (Part = '') or (Part = '.') or (Part = '..') then
      Exit(False);
    var Name := Part.ToLower;
    // Windows takes these for .git
    if Name.StartsWith('.git') and
        (Name.Substring(4).TrimLeft([' ', '.']) = '') or (Name = 'git~1') or
        Name.StartsWith('.git::') or Name.StartsWith('.git\') then
      Exit(False);
    if IsWindows and (Name.Contains('\') or Name.Contains(':')) then
      Exit(False);
  end;
  Result := True;
end;

var
  KnownTops: TArray<string>;

function IsKnownTop(const Top: string): Boolean;
begin
  Result := TArray.Contains<string>(KnownTops, Top);
  if not Result then
    KnownTops := KnownTops + [Top];
end;

constructor TWorkTree.Create(const ARepo: TRepo);
begin
  inherited Create;
  FRepo := ARepo;
  FFileMode := ARepo.Config.GetBool('core.filemode', not IsWindows);
  FLinks := ARepo.Config.GetBool('core.symlinks', not IsWindows);
  FConverter := ConverterOf(ARepo);
  FPending := TVec<TIndexEntry>.Create;
  DefaultIgnore := 'untracked';
  // The index only knows how files are stored when it is told
  if IsKnownTop(ARepo.WorkTree) then
    Exit;
  var Converter := FConverter;
  var Top := ARepo.WorkTree;
  var Others: THashStored := HashStored;
  HashStored :=
      function(const WorkTree, Path: string; const Data: TBytes): TOid
      begin
        if (WorkTree <> Top) and Assigned(Others) then
          Exit(Others(WorkTree, Path, Data));
        Result := HashObject(TObjectKind.Blob, Converter.ToStored(Path, Data));
      end;
end;

function TWorkTree.FullPath(const Path: string): string;
begin
  Result := FRepo.FullPath(Path);
end;

function TWorkTree.ModeOf(const State: TFileState; KnownMode: Integer): Integer;
begin
  case State.Kind of
    TFileKind.fkSymLink: Exit(ModeLink);
    TFileKind.fkDirectory: Exit(ModeSubmodule);
  end;
  // A link is a file with its target where there are no links
  if not FLinks and (KnownMode = ModeLink) then
    Exit(ModeLink);
  if not FFileMode then
  begin
    if (KnownMode = ModeExecutable) or (KnownMode = ModeFile) then
      Exit(KnownMode);
    Exit(ModeFile);
  end;
  Result := ModeFile;
  if State.Executable then
    Result := ModeExecutable;
end;

function TWorkTree.ReadContents(
  const Path: string;
  const State: TFileState;
  Mode: TStoreMode
): TBytes;
begin
  if State.Kind = TFileKind.fkSymLink then
    Exit(BytesOf(ReadLink(FRepo.FullPath(Path))));
  Result := FConverter.ToStored(Path, ReadFile(FRepo.FullPath(Path)), Mode);
end;

function TWorkTree.Check(
  const Index: TIndex;
  var Entry: TIndexEntry;
  out NewMode: Integer;
  out NewId: TOid;
  out Refreshed: Boolean
): TWorkState;
begin
  NewMode := 0;
  NewId := TOid.Zero;
  Refreshed := False;
  FDirt := 0;
  if Entry.SkipWorktree or Entry.AssumeValid then
  begin
    NewMode := Entry.Mode;
    NewId := Entry.Id;
    Exit(TWorkState.Same);
  end;
  if IsBehindLink(Entry.Path) then
    Exit(TWorkState.Deleted);
  var State := StateOf(FRepo.FullPath(Entry.Path));
  if Entry.Mode = ModeSubmodule then
  begin
    if not State.Exists or (State.Kind = TFileKind.fkOther) then
      Exit(TWorkState.Deleted);
    if State.Kind <> TFileKind.fkDirectory then
    begin
      NewMode := ModeOf(State);
      NewId := HashObject(TObjectKind.Blob, ReadContents(Entry.Path, State));
      Exit(TWorkState.TypeChanged);
    end;
    NewMode := Entry.Mode;
    NewId := Entry.Id;
    if not Assigned(ProbeSubmodule) then
      Exit(TWorkState.Same);
    var Inner := ProbeSubmodule(FRepo, Entry.Path, IgnoreInSubmodules, DefaultIgnore);
    if not Inner.IsKnown then
      Exit(TWorkState.Same);
    NewId := Inner.Head;
    if NewId <> Entry.Id then
      Inc(FDirt, DirtCommits);
    if Inner.IsModified then
      Inc(FDirt, DirtModified);
    if Inner.HasUntracked then
      Inc(FDirt, DirtUntracked);
    if FDirt = 0 then
      Exit(TWorkState.Same);
    Exit(TWorkState.Modified);
  end;
  if not State.Exists or (State.Kind = TFileKind.fkDirectory) or
      (State.Kind = TFileKind.fkOther) then
    Exit(TWorkState.Deleted);
  NewMode := ModeOf(State, Entry.Mode);
  if Entry.HasState(State) and not Index.IsRacy(Entry) and not Entry.IntentToAdd and
      ((NewMode and $F000) = (Entry.Mode and $F000)) then
  begin
    NewId := Entry.Id;
    if NewMode = Entry.Mode then
      Exit(TWorkState.Same);
    Exit(TWorkState.Modified);
  end;
  // git takes a file of another size for changed, also when it would be stored as the same
  if OnlyStates and (Entry.Size <> 0) and (Entry.Size <> State.Size) and
      ((NewMode and $F000) = (Entry.Mode and $F000)) then
    Exit(TWorkState.Modified);
  FConverter.UseIndex(Index);
  NewId := HashObject(TObjectKind.Blob, ReadContents(Entry.Path, State, StoreMode));
  if (NewMode and $F000) <> (Entry.Mode and $F000) then
    Exit(TWorkState.TypeChanged);
  if (NewId <> Entry.Id) or (NewMode <> Entry.Mode) or Entry.IntentToAdd then
    Exit(TWorkState.Modified);
  if (Entry.Size <> 0) and (Entry.Size <> State.Size) then
    Exit(TWorkState.Modified);
  // Written once more, an index that is newer than the file saves the comparison
  if not Entry.HasState(State) or
      Index.IsRacy(Entry) and (State.Modified div 1000000000 < TInstant.Now.ToUnixSeconds) and
      (State.Changed div 1000000000 < TInstant.Now.ToUnixSeconds) then
  begin
    Entry.SetState(State);
    Refreshed := True;
  end;
  Result := TWorkState.Same;
end;

function TWorkTree.Changes(const Index: TIndex; const Spec: TPathSpec; Save: Boolean): TArray<
  TChange
>;
begin
  var Found := TVec<TChange>.Create;
  var Fresh := TVec<TIndexEntry>.Create;
  for var Item in Index.Entries do
  begin
    if (Item.Stage > 0) or (Spec <> nil) and not Spec.Matches(Item.Path) then
      Continue;
    var Entry := Item;
    var Change := Default(TChange);
    var Refreshed: Boolean;
    var State := Check(Index, Entry, Change.NewMode, Change.NewId, Refreshed);
    if Refreshed then
      Fresh.Add(Entry);
    if State = TWorkState.Same then
      Continue;
    Change.Path := Entry.Path;
    Change.OldPath := Entry.Path;
    Change.OldMode := Entry.Mode;
    Change.OldId := Entry.Id;
    Change.Dirt := FDirt;
    if Entry.IntentToAdd then
    begin
      if State = TWorkState.Deleted then
        Change.Status := 'D'
      else
      begin
        Change.Status := 'A';
        Change.OldMode := 0;
        Change.OldId := TOid.Zero;
      end;
    end
    else
      case State of
        TWorkState.Modified: Change.Status := 'M';
        TWorkState.TypeChanged: Change.Status := 'T';
      else
        Change.Status := 'D';
      end;
    Found.Add(Change);
  end;
  if Save and (Fresh.Count > 0) then
  begin
    for var Entry in Fresh.ToArray do
      Index.Put(Entry);
    // Others can ask that commands that only look take no locks
    var MayLock := True;
    if not HasEnvVar('GIT_OPTIONAL_LOCKS') or
        not ParseConfigBool(EnvVar('GIT_OPTIONAL_LOCKS'), MayLock) or MayLock then
      Index.SaveRefreshed;
  end;
  Result := Found.ToArray;
end;

function TWorkTree.HasFilesBelow(const Directory: string; const Ignore: TIgnore): Boolean;
begin
  for var Entry in TFileSystem.Host.ListDirectory(FRepo.FullPath(Directory)) do
  begin
    var Path := Directory + '/' + Entry.Name;
    if Entry.Kind = TFileKind.fkDirectory then
    begin
      if not Ignore.IsIgnoredHere(Path, True) and HasFilesBelow(Path, Ignore) then
        Exit(True);
    end
    else if (Entry.Kind <> TFileKind.fkOther) and not Ignore.IsIgnoredHere(Path, False) then
      Exit(True);
  end;
  Result := False;
end;

procedure TWorkTree.Walk(
  const Directory: string;
  Inside: Boolean;
  const Index: TIndex;
  const Spec: TPathSpec;
  const Ignore: TIgnore;
  Mode: TUntrackedMode;
  const Found, Ignored: TVec<string>
);
begin
  for var Entry in TFileSystem.Host.ListDirectory(FRepo.FullPath(Directory)) do
  begin
    if Entry.Name = '.git' then
      Continue;
    var Path := JoinPath(Directory, Entry.Name);
    if Entry.Kind = TFileKind.fkDirectory then
    begin
      if (Spec <> nil) and not Spec.CanMatchBelow(Path) then
        Continue;
      if Index.Contains(Path) and not Index.HasBelow(Path) then
      begin
        var Known: TIndexEntry;
        if Index.TryGet(Path, Known) and (Known.Mode = ModeSubmodule) or
            Index.TryGetStage(Path, 2, Known) and (Known.Mode = ModeSubmodule) or
            Index.TryGetStage(Path, 3, Known) and (Known.Mode = ModeSubmodule) then
          Continue;
        // A directory where the index has a file is only looked into when all files are wanted
        if (Mode <> TUntrackedMode.All) and not Ignore.IsIgnoredHere(Path, True) then
          Continue;
      end;
      var IsIgnored := Inside or Ignore.IsIgnoredHere(Path, True);
      if Index.HasBelow(Path) then
      begin
        Walk(Path, IsIgnored, Index, Spec, Ignore, Mode, Found, Ignored);
        Continue;
      end;
      if IsIgnored then
      begin
        if Ignored <> nil then
          if Mode = TUntrackedMode.All then
            Ignored.AddRange(FilesBelow(Path))
          else
            Ignored.Add(Path + '/');
        Continue;
      end;
      if StateOf(FRepo.FullPath(Path + '/.git')).Exists then
        Found.Add(Path + '/')
      else if (Mode = TUntrackedMode.All) or
          (Spec <> nil) and not Spec.IsEmpty and not Spec.Matches(Path + '/') then
        // Not all of the directory was asked for
        Walk(Path, False, Index, Spec, Ignore, Mode, Found, Ignored)
      else if HasFilesBelow(Path, Ignore) then
      begin
        Found.Add(Path + '/');
        // Its ignored files are listed one by one
        if Ignored <> nil then
          Walk(Path, False, Index, Spec, Ignore, Mode, TVec<string>.Create, Ignored);
      end
      else if (Ignored <> nil) and (Length(FilesBelow(Path)) > 0) then
        // Only ignored files
        Ignored.Add(Path + '/');
      Continue;
    end;
    if (Entry.Kind = TFileKind.fkOther) or Index.Contains(Path) then
      Continue;
    var IsIgnored := Inside or Ignore.IsIgnoredHere(Path, False);
    // An argument that only matches ignored files has not matched
    if IsIgnored and (Ignored = nil) or (Spec <> nil) and not Spec.Matches(Path) then
      Continue;
    if IsIgnored then
      Ignored.Add(Path)
    else
      Found.Add(Path);
  end;
end;

function TWorkTree.Untracked(
  const Index: TIndex;
  const Spec: TPathSpec;
  Mode: TUntrackedMode;
  const Ignored: TVec<string>
): TArray<string>;
begin
  var Found := TVec<string>.Create;
  Walk('', False, Index, Spec, TIgnore.Create(FRepo), Mode, Found, Ignored);
  Result := Found.ToArray;
  TArray.Sort<string>(Result);
end;

function TWorkTree.StoreFile(const Path: string; KnownMode: Integer): TIndexEntry;
begin
  var State := StateOf(FRepo.FullPath(Path));
  Result := MakeEntry(Path, ModeOf(State, KnownMode), TOid.Zero);
  if State.Kind = TFileKind.fkDirectory then
  begin
    if Assigned(ProbeSubmodule) then
      Result.Id := ProbeSubmodule(FRepo, Path, 'dirty', '').Head;
    if Result.Id.IsZero then
    begin
      Note('error: ''' + Path + '/'' does not have a commit checked out');
      raise EPit.Create('adding files failed');
    end;
    Exit;
  end;
  Result.Id := FRepo.Objects.Write(TObjectKind.Blob, ReadContents(Path, State, TStoreMode.Checked));
  Result.SetState(State);
  if NameOf(Path) = '.gitattributes' then
    ResetAttributes(FRepo);
end;

// A tree of others must not reach the directory of the repository, or follow a link out of the
// work tree
function TWorkTree.IsBehindLink(const Path: string): Boolean;
begin
  var Parent := ParentOf(Path);
  if Parent = '' then
    Exit(False);
  if Parent <> FSeenParent then
  begin
    FSeenParent := Parent;
    FSeenLink := False;
    while (Parent <> '') and not FSeenLink do
    begin
      FSeenLink := StateOf(FRepo.FullPath(Parent)).Kind = TFileKind.fkSymLink;
      Parent := ParentOf(Parent);
    end;
  end;
  Result := FSeenLink;
end;

procedure TWorkTree.CheckParents(const Path: string);
begin
  if not IsSafePath(Path) then
    raise EPit.CreateFmt('invalid path ''%s''', [Path]);
  var Parent := ParentOf(Path);
  if (Parent = '') or (Parent = FSafeParent) then
    Exit;
  var Slash := 0;
  while Slash < Length(Parent) do
  begin
    Slash := Parent.IndexOf('/', Slash + 1);
    if Slash < 0 then
      Slash := Length(Parent);
    var Folder := FRepo.FullPath(Parent.Substring(0, Slash));
    if StateOf(Folder).Kind = TFileKind.fkSymLink then
      RemoveFile(Folder);
  end;
  FSafeParent := Parent;
end;

function TWorkTree.WriteContents(
  const Path: string;
  Mode: Integer;
  const Contents: TBytes
): TFileState;
begin
  CheckParents(Path);
  FSeenParent := '';
  var Full := FRepo.FullPath(Path);
  // A new file gets the default mode, and a link is replaced instead of followed
  RemoveFile(Full);
  if IsDirectory(Full) then
    RemoveEmptyTree(Full);
  MakeDirectories(ParentOf(Full));
  if (Mode = ModeLink) and FLinks then
    MakeLink(TextOf(Contents), Full)
  else
  begin
    WriteNewFile(Full, Contents);
    if (Mode = ModeExecutable) and FFileMode then
      SetExecutable(Full);
  end;
  Result := StateOf(Full);
end;

function TWorkTree.WriteStored(
  const Path: string;
  Mode: Integer;
  const Contents: TBytes
): TFileState;
begin
  if Mode = ModeLink then
    Exit(WriteContents(Path, Mode, Contents));
  Result := WriteContents(
    Path,
    Mode,
    FConverter.ToWork(Path, Contents, HashObject(TObjectKind.Blob, Contents))
  );
  if NameOf(Path) = '.gitattributes' then
    ResetAttributes(FRepo);
end;

function TWorkTree.WriteEntry(
  const Path: string;
  Mode: Integer;
  const Id: TOid;
  MayDelay: Boolean
): TIndexEntry;
begin
  Result := MakeEntry(Path, Mode, Id);
  if Mode = ModeSubmodule then
  begin
    MakeDirectories(FRepo.FullPath(Path));
    Exit;
  end;
  var Contents := FRepo.Objects.ReadBlob(Id);
  if Mode <> ModeLink then
    if not MayDelay then
      Contents := FConverter.ToWork(Path, Contents, Id)
    else if not FConverter.TryToWork(Path, Contents, Id, Contents) then
    begin
      FPending.Add(Result);
      Exit;
    end;
  Result.SetState(WriteContents(Path, Mode, Contents));
  if NameOf(Path) = '.gitattributes' then
    ResetAttributes(FRepo);
end;

procedure TWorkTree.FinishEntries(const Index: TIndex);
begin
  while FPending.Count > 0 do
  begin
    var Ready := FConverter.ReadyFiles;
    var Left := TVec<TIndexEntry>.Create;
    for var Item in FPending.ToArray do
    begin
      var Entry := Item;
      var Contents: TBytes;
      if TArray.Contains<string>(Ready, Entry.Path) and
          FConverter.TryToWork(Entry.Path, [], Entry.Id, Contents) then
      begin
        Entry.SetState(WriteContents(Entry.Path, Entry.Mode, Contents));
        Index.Put(Entry);
      end
      else
        Left.Add(Entry);
    end;
    if Length(Ready) = 0 then
    begin
      for var Entry in Left.ToArray do
        Note('error: ''' + Entry.Path + ''' was not filtered properly');
      Exit;
    end;
    FPending := Left;
  end;
end;

procedure TWorkTree.Remove(const Path: string);
begin
  if IsBehindLink(Path) then
    Exit;
  FSeenParent := '';
  var Full := FRepo.FullPath(Path);
  if not DirectoryExists(Full, False) then
    RemoveFile(Full)
  else if not RemoveDir(Full) and StateOf(Full + '/.git').Exists then
  begin
    // The files of a submodule are not ours to delete
    Note('warning: unable to rmdir ''' + Path + ''': Directory not empty');
    Exit;
  end;
  RemoveEmptyDirectories(ParentOf(Full), FRepo.WorkTree);
  if NameOf(Path) = '.gitattributes' then
    ResetAttributes(FRepo);
end;

function TWorkTree.KindOf(const Path: string): TFileKind;
begin
  Result := TFileKind.fkOther;
  if FileAbove(Path) <> '' then
    Exit;
  var State := StateOf(FRepo.FullPath(Path));
  if State.Exists then
    Result := State.Kind;
end;

function TWorkTree.FileAbove(const Path: string): string;
begin
  var Slash := Path.IndexOf('/');
  while Slash >= 0 do
  begin
    Result := Path.Substring(0, Slash);
    var State := StateOf(FRepo.FullPath(Result));
    if not State.Exists then
      Exit('');
    if State.Kind <> TFileKind.fkDirectory then
      Exit;
    Slash := Path.IndexOf('/', Slash + 1);
  end;
  Result := '';
end;

procedure TWorkTree.ClearWay(const Path: string);
begin
  var Slash := Path.IndexOf('/');
  while Slash >= 0 do
  begin
    var Parent := FRepo.FullPath(Path.Substring(0, Slash));
    var State := StateOf(Parent);
    if not State.Exists then
      Exit;
    if State.Kind <> TFileKind.fkDirectory then
    begin
      RemoveFile(Parent);
      Exit;
    end;
    Slash := Path.IndexOf('/', Slash + 1);
  end;
  var State := StateOf(FRepo.FullPath(Path));
  // Never another repository
  if State.Exists and (State.Kind = TFileKind.fkDirectory) and
      not StateOf(FRepo.FullPath(Path + '/.git')).Exists then
    RemoveTree(FRepo.FullPath(Path));
end;

function TWorkTree.FilesBelow(const Directory: string): TArray<string>;
begin
  var Found := TVec<string>.Create;
  var Pending := TVec<string>.Create;
  Pending.Add(Directory);
  while Pending.Count > 0 do
  begin
    var Current := Pending.Pop;
    for var Entry in TFileSystem.Host.ListDirectory(FRepo.FullPath(Current)) do
      if Entry.Kind = TFileKind.fkDirectory then
        Pending.Add(JoinPath(Current, Entry.Name))
      else
        Found.Add(JoinPath(Current, Entry.Name));
  end;
  Result := Found.ToArray;
end;

end.
