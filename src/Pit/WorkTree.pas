unit Pit.WorkTree;

// The files of the work tree: comparing them with the index, finding new ones, writing them.

interface

uses
  Pit.Base,
  Pit.Changes,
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

  TWorkTree = class(TRefObject)
  private
    FRepo: TRepo;
    FModes: THostModes;
    FFileMode: Boolean;
    FExecutables: TVec<string>;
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
    constructor Create(const ARepo: TRepo);
    // Forgets what is known about executable files and links
    procedure Refresh;
    function FullPath(const Path: string): string;
    // The mode git gives the file. Entry is used where the file system has no executable bit
    function ModeOf(const Path: string; const State: TFileState; KnownMode: Integer = 0): Integer;
    // The contents as they are stored: for a link its target
    function ReadContents(const Path: string; const State: TFileState): TBytes;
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
    // Writes a file, replacing one that is there, and returns its entry. FinishWrites must follow.
    function WriteEntry(const Path: string; Mode: Integer; const Id: TOid): TIndexEntry;
    function WriteContents(const Path: string; Mode: Integer; const Contents: TBytes): TFileState;
    // Sets the executable bits of the files written so far
    procedure FinishWrites;
    procedure Remove(const Path: string);
    // Deletes files that are in the way of Path: one instead of a parent directory, or what is in
    // a directory at Path
    procedure ClearWay(const Path: string);
    // Every file below a directory
    function FilesBelow(const Directory: string): TArray<string>;
  end;

implementation

uses
  Pit.Objects,
  Pit.Pack,
  System.Generics.Collections;

constructor TWorkTree.Create(const ARepo: TRepo);
begin
  inherited Create;
  FRepo := ARepo;
  FFileMode := ARepo.Config.GetBool('core.filemode', True);
  FExecutables := TVec<string>.Create;
end;

procedure TWorkTree.Refresh;
begin
  FModes := nil;
end;

function TWorkTree.FullPath(const Path: string): string;
begin
  Result := FRepo.FullPath(Path);
end;

function TWorkTree.ModeOf(const Path: string; const State: TFileState; KnownMode: Integer): Integer;
begin
  case State.Kind of
    TFileKind.fkSymLink: Exit(ModeLink);
    TFileKind.fkDirectory: Exit(ModeSubmodule);
  end;
  if not FFileMode then
  begin
    if (KnownMode = ModeExecutable) or (KnownMode = ModeFile) then
      Exit(KnownMode);
    Exit(ModeFile);
  end;
  if FModes = nil then
    FModes := ReadModes(FRepo.WorkTree, []);
  Result := ModeFile;
  if FModes.IsExecutable(Path) then
    Result := ModeExecutable;
end;

function TWorkTree.ReadContents(const Path: string; const State: TFileState): TBytes;
begin
  if State.Kind = TFileKind.fkSymLink then
  begin
    if FModes = nil then
      FModes := ReadModes(FRepo.WorkTree, []);
    Exit(BytesOf(FModes.LinkTarget(Path)));
  end;
  Result := ReadFile(FRepo.FullPath(Path));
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
  var State := StateOf(FRepo.FullPath(Entry.Path));
  if Entry.Mode = ModeSubmodule then
  begin
    // Submodules are not looked into
    if State.Exists and (State.Kind = TFileKind.fkDirectory) then
    begin
      NewMode := Entry.Mode;
      NewId := Entry.Id;
      Exit(TWorkState.Same);
    end;
    Exit(TWorkState.Deleted);
  end;
  if not State.Exists or (State.Kind = TFileKind.fkDirectory) or
      (State.Kind = TFileKind.fkOther) then
    Exit(TWorkState.Deleted);
  NewMode := ModeOf(Entry.Path, State, Entry.Mode);
  if (State.Size = Entry.Size) and (State.Modified = Entry.Modified) and
      not Index.IsRacy(Entry) and not Entry.IntentToAdd and
      ((NewMode and $F000) = (Entry.Mode and $F000)) then
  begin
    NewId := Entry.Id;
    if NewMode = Entry.Mode then
      Exit(TWorkState.Same);
    Exit(TWorkState.Modified);
  end;
  NewId := HashObject(TObjectKind.Blob, ReadContents(Entry.Path, State));
  if (NewMode and $F000) <> (Entry.Mode and $F000) then
    Exit(TWorkState.TypeChanged);
  if (NewId <> Entry.Id) or (NewMode <> Entry.Mode) or Entry.IntentToAdd then
    Exit(TWorkState.Modified);
  if (State.Size <> Entry.Size) or (State.Modified <> Entry.Modified) or
      Index.IsTouched(Entry.Path) then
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
    try
      Index.Save;
    except
      // Only a cache: another process may hold the lock, or the directory may be read-only
      on Exception do
        Fresh.Clear;
    end;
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
        if Index.TryGet(Path, Known) and (Known.Mode = ModeSubmodule) then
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
      if DirectoryExists(FRepo.FullPath(Path + '/.git')) then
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
  Result := MakeEntry(Path, ModeOf(Path, State, KnownMode), TOid.Zero);
  Result.Id := FRepo.Objects.Write(TObjectKind.Blob, ReadContents(Path, State));
  Result.SetState(State);
end;

function TWorkTree.WriteContents(
  const Path: string;
  Mode: Integer;
  const Contents: TBytes
): TFileState;
begin
  var Full := FRepo.FullPath(Path);
  // A new file gets the default mode, and a link is replaced instead of followed
  RemoveFile(Full);
  if IsDirectory(Full) then
    RemoveEmptyTree(Full);
  MakeDirectories(ParentOf(Full));
  if Mode = ModeLink then
    MakeLink(TextOf(Contents), Full)
  else
  begin
    WriteNewFile(Full, Contents);
    if (Mode = ModeExecutable) and FFileMode then
      FExecutables.Add(Path);
  end;
  Result := StateOf(Full);
end;

function TWorkTree.WriteEntry(const Path: string; Mode: Integer; const Id: TOid): TIndexEntry;
begin
  Result := MakeEntry(Path, Mode, Id);
  if Mode = ModeSubmodule then
  begin
    MakeDirectories(FRepo.FullPath(Path));
    Exit;
  end;
  Result.SetState(WriteContents(Path, Mode, FRepo.Objects.ReadBlob(Id)));
end;

procedure TWorkTree.FinishWrites;
begin
  if FExecutables.Count > 0 then
    SetExecutable(FRepo.WorkTree, FExecutables.ToArray, True);
  FExecutables.Clear;
  FModes := nil;
end;

procedure TWorkTree.Remove(const Path: string);
begin
  var Full := FRepo.FullPath(Path);
  if not IsDirectory(Full) or not FileExists(Full + '/.git') then
    RemoveFile(Full);
  RemoveEmptyDirectories(ParentOf(Full), FRepo.WorkTree);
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
  if State.Exists and (State.Kind = TFileKind.fkDirectory) then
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
