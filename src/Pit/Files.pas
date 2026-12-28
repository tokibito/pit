unit Pit.Files;

// Files, their state as the index keeps it, and lock files.

interface

uses
  Pit.Base,
  System.SysUtils;

type
  TFileState = record
    Exists: Boolean;
    Kind: TFileKind;
    Size: Int64;
    // Nanoseconds since 1970
    Modified: Int64;
    // When the contents or the attributes last changed (ctime). No program can set it.
    Changed: Int64;
    // The low 32 bits, which is what the index has room for
    Device, Inode, User, Group: Cardinal;
    // The bit of the owner, which is the one git looks at
    Executable: Boolean;
  end;

function JoinPath(const Directory, Name: string): string;
// The directory of a path with `/`, or an empty string
function ParentOf(const Path: string): string;
function NameOf(const Path: string): string;

function StateOf(const Path: string): TFileState;
function IsDirectory(const Path: string): Boolean;
function IsFile(const Path: string): Boolean;

function ReadFile(const Path: string): TBytes;
function ReadText(const Path: string): string;
// Writes next to the file and renames over it, so that no reader sees a part of the contents
procedure WriteFile(const Path: string; const Contents: TBytes);
procedure WriteText(const Path, Contents: string);
// Writes a file that is not there yet, without the detour over another name
procedure WriteNewFile(const Path: string; const Contents: TBytes);
procedure AppendText(const Path, Contents: string);
procedure MakeDirectories(const Path: string);
procedure RemoveFile(const Path: string);
procedure RemoveTree(const Path: string);
// For files whose name tells their contents
procedure SetReadOnly(const Path: string);
// Removes a directory that has only directories in it; raises an exception otherwise
procedure RemoveEmptyTree(const Path: string);
// Removes Directory and its parents as long as they are empty, up to but without Top
procedure RemoveEmptyDirectories(const Directory, Top: string);

// Lets everyone execute the file who can read it, which respects the umask of its creation
procedure SetExecutable(const Path: string);
procedure MakeLink(const Target, Path: string);
// What a link points to, as it is stored
function ReadLink(const Path: string): string;

type
  // Holds PATH.lock, as git does. What the new contents of the file are based on has to be read
  // while the lock is held: what another process writes between the two would be lost.
  TLockFile = class(TRefObject)
  private
    FPath: string;
    FHeld: Boolean;
  public
    // Tries again for Timeout milliseconds while another process has the lock; without end when
    // it is negative
    constructor Create(const Path: string; Timeout: Integer = 0);
    destructor Destroy; override;
    // Replaces the file, which gives the lock back. Returns the state of the new file, whose ctime
    // still changes.
    function Commit(const Contents: TBytes): TFileState;
    // Replaces the file and keeps the lock
    procedure Replace(const Contents: TBytes);
    procedure Release;
  end;

implementation

uses
  Pit.Platform,
  Puy.OS,
  Puy.Random,
  System.Classes,
  System.IOUtils;

var
  TempCounter: Integer;

function JoinPath(const Directory, Name: string): string;
begin
  if (Directory = '') or IsRooted(Name) then
    Result := Name
  else if Name = '' then
    Result := Directory
  else if Directory.EndsWith('/') then
    Result := Directory + Name
  else
    Result := Directory + '/' + Name;
end;

// Several times faster than LastIndexOf for names of this length
function LastSlash(const Path: string): Integer;
begin
  Result := Length(Path);
  while (Result > 0) and (Path[Result] <> '/') do
    Dec(Result);
end;

function ParentOf(const Path: string): string;
begin
  Result := Copy(Path, 1, LastSlash(Path) - 1);
end;

function NameOf(const Path: string): string;
begin
  Result := Path.Substring(LastSlash(Path));
end;

function StateOf(const Path: string): TFileState;
begin
  Result := Default(TFileState);
  try
    var Info := TFileSystem.Host.GetInfo(Path, False);
    Result.Exists := True;
    Result.Kind := Info.Kind;
    Result.Size := Info.Size;
    Result.Modified := Info.Modified;
    if Info.HasStatusChanged then
      Result.Changed := Info.StatusChanged;
    if Info.HasIdentity then
    begin
      Result.Device := Cardinal(Info.Device and $FFFFFFFF);
      Result.Inode := Cardinal(Info.Inode and $FFFFFFFF);
    end;
    if Info.HasOwner then
    begin
      Result.User := Info.UserId;
      Result.Group := Info.GroupId;
    end;
    // git keeps the time of the creation there on Windows
    if IsWindows and Info.HasCreated then
      Result.Changed := Info.Created;
    Result.Executable := Info.HasPermissions and
        (TFilePermission.fpOwnerExecute in Info.Permissions);
  except
    // Also a parent that is a file
    on EInOutError do
      Result.Exists := False;
  end;
end;

function IsDirectory(const Path: string): Boolean;
begin
  Result := DirectoryExists(Path);
end;

function IsFile(const Path: string): Boolean;
begin
  Result := FileExists(Path);
end;

function ReadFile(const Path: string): TBytes;
begin
  Result := TFile.ReadAllBytes(Path);
end;

function ReadText(const Path: string): string;
begin
  Result := TextOf(TFile.ReadAllBytes(Path));
end;

// Windows refuses for a moment what another process has open, or a name that is being deleted
function IsBusy(const Error: EInOutError): Boolean;
begin
  Result := IsWindows and (Error.ErrorKind <> TIOErrorKind.ekNotFound) and
      (Error.ErrorKind <> TIOErrorKind.ekAlreadyExists);
end;

procedure RenameOver(const Source, Target: string);
const
  MaxTries = 50;
begin
  for var Try_ := 1 to MaxTries do
  begin
    try
      TFileSystem.Host.Rename(Source, Target);
      Exit;
    except
      on E: EInOutError do
        if (Try_ = MaxTries) or not IsBusy(E) then
          raise;
    end;
    // Nor does it replace a file that is read-only
    if FileExists(Target, False) then
      TFileSystem.Host.SetReadOnly(Target, False);
    Sleep(10);
  end;
end;

procedure WriteFile(const Path: string; const Contents: TBytes);
begin
  Inc(TempCounter);
  var Temp := JoinPath(
    ParentOf(Path),
    Format('.pit-%d-%d.tmp', [Int64(GetProcessId), TempCounter])
  );
  if (ParentOf(Path) = '') and Path.StartsWith('/') then
    Temp := '/' + Temp;
  try
    TFile.WriteAllBytes(Temp, Contents);
    RenameOver(Temp, Path);
  except
    DeleteFile(Temp);
    raise;
  end;
end;

procedure WriteText(const Path, Contents: string);
begin
  WriteFile(Path, BytesOf(Contents));
end;

procedure WriteNewFile(const Path: string; const Contents: TBytes);
begin
  TFile.WriteAllBytes(Path, Contents);
end;

procedure AppendText(const Path, Contents: string);
begin
  TFile.AppendAllText(Path, Contents);
end;

procedure MakeDirectories(const Path: string);
begin
  if (Path <> '') and not DirectoryExists(Path) then
    ForceDirectories(Path);
end;

procedure RemoveFile(const Path: string);
begin
  if DeleteFile(Path) or not IsWindows then
    Exit;
  // Windows does not delete a file that is read-only
  if StateOf(Path).Exists then
  begin
    TFileSystem.Host.SetReadOnly(Path, False);
    DeleteFile(Path);
  end;
end;

procedure MakeWritable(const Directory: string);
begin
  for var Entry in TFileSystem.Host.ListDirectory(Directory) do
    if Entry.Kind = TFileKind.fkDirectory then
      MakeWritable(Directory + '/' + Entry.Name)
    else if Entry.Kind = TFileKind.fkFile then
      TFileSystem.Host.SetReadOnly(Directory + '/' + Entry.Name, False);
end;

procedure RemoveTree(const Path: string);
begin
  if not DirectoryExists(Path, False) then
    Exit;
  if IsWindows then
    MakeWritable(Path);
  TDirectory.Delete(Path, True);
end;

procedure SetReadOnly(const Path: string);
begin
  TFileSystem.Host.SetReadOnly(Path, True);
end;

procedure RemoveEmptyTree(const Path: string);
begin
  for var Entry in TFileSystem.Host.ListDirectory(Path) do
    if Entry.Kind = TFileKind.fkDirectory then
      RemoveEmptyTree(Path + '/' + Entry.Name);
  if not RemoveDir(Path) then
    raise EPit.CreateError('unable to unlink old ''' + Path + ''': Directory not empty');
end;

procedure RemoveEmptyDirectories(const Directory, Top: string);
begin
  var Current := Directory;
  while (Length(Current) > Length(Top)) and Current.StartsWith(Top) do
  begin
    // RemoveDir fails for a directory that is not empty
    if not RemoveDir(Current) then
      Exit;
    Current := ParentOf(Current);
  end;
end;

procedure SetExecutable(const Path: string);
begin
  var Permissions := TFile.GetPermissions(Path);
  if TFilePermission.fpOwnerRead in Permissions then
    Include(Permissions, TFilePermission.fpOwnerExecute);
  if TFilePermission.fpGroupRead in Permissions then
    Include(Permissions, TFilePermission.fpGroupExecute);
  if TFilePermission.fpOtherRead in Permissions then
    Include(Permissions, TFilePermission.fpOtherExecute);
  TFile.SetPermissions(Path, Permissions);
end;

procedure MakeLink(const Target, Path: string);
begin
  TFile.CreateSymLink(Path, Target);
end;

function ReadLink(const Path: string): string;
begin
  Result := TFile.GetSymLinkTarget(Path);
end;

{ TLockFile }

constructor TLockFile.Create(const Path: string; Timeout: Integer);
const
  MaxMissing = 10;
begin
  inherited Create;
  FPath := Path;
  var Waited := 0;
  var Missing := 0;
  var Random: TRandom := nil;
  while not FHeld do
  begin
    MakeDirectories(ParentOf(Path));
    try
      // One step with the check, so that only one process gets the lock
      TFile.Open(Path + '.lock', TFileMode.fmCreateNew).Close;
      FHeld := True;
    except
      on E: EInOutError do
        if (E.ErrorKind = TIOErrorKind.ekAlreadyExists) or
            IsBusy(E) and FileExists(Path + '.lock', False) then
        begin
          if (Timeout >= 0) and (Waited >= Timeout) then
            raise EPit.CreateFmt('Unable to create ''%s.lock'': File exists.', [Path]);
        end
        else
        begin
          // Another process may have removed the directory while it was empty
          Inc(Missing);
          if (E.ErrorKind <> TIOErrorKind.ekNotFound) and not IsBusy(E) or
              (Missing > MaxMissing) then
            raise;
        end;
    end;
    if FHeld then
      Break;
    // Different times, so that processes that wait do not stay in step
    if Random = nil then
      Random := TRandom.Create;
    var Pause := Random.Next(1, 10);
    Sleep(Cardinal(Pause));
    if Timeout >= 0 then
      Inc(Waited, Pause);
  end;
end;

destructor TLockFile.Destroy;
begin
  Release;
  inherited Destroy;
end;

function TLockFile.Commit(const Contents: TBytes): TFileState;
begin
  TFile.WriteAllBytes(FPath + '.lock', Contents);
  // Once it has its name, another process can already have replaced it
  Result := StateOf(FPath + '.lock');
  RenameOver(FPath + '.lock', FPath);
  FHeld := False;
end;

procedure TLockFile.Replace(const Contents: TBytes);
begin
  WriteFile(FPath, Contents);
end;

procedure TLockFile.Release;
begin
  if FHeld then
    DeleteFile(FPath + '.lock');
  FHeld := False;
end;

initialization
  TempCounter := 0;
end.
