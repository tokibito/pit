unit Pit.Files;

// Files and what the standard library has no API for: the executable bit and the target of a
// symbolic link. Those go through find, chmod and ln (FRICTION.md F-01).

interface

uses
  Pit.Base,
  System.Generics.Collections,
  System.SysUtils;

type
  TFileState = record
    Exists: Boolean;
    Kind: TFileKind;
    Size: Int64;
    // Nanoseconds since 1970
    Modified: Int64;
  end;

  // What find says about the files below some directories
  THostModes = class(TRefObject)
  private
    FExecutable: THashSet<string>;
    FLinks: TDictionary<string, string>;
  public
    constructor Create;
    destructor Destroy; override;
    function IsExecutable(const Path: string): Boolean;
    function LinkTarget(const Path: string): string;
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
// Removes a directory that has only directories in it; raises an exception otherwise
procedure RemoveEmptyTree(const Path: string);
// Removes Directory and its parents as long as they are empty, up to but without Top
procedure RemoveEmptyDirectories(const Directory, Top: string);

// The executable files and the links below the given paths of Root (all when there are none).
// The keys are paths from Root.
function ReadModes(const Root: string; const Paths: TArray<string>): THostModes;
// The files below Root whose contents, mode or time was changed (their ctime) after the file
// Reference was written
function ChangedSince(const Root, Reference: string): TArray<string>;
procedure SetExecutable(const Root: string; const Paths: TArray<string>; Executable: Boolean);
procedure MakeLink(const Target, Path: string);

type
  // Holds PATH.lock while a file is replaced, as git does
  TLockFile = class(TRefObject)
  private
    FPath: string;
    FHeld: Boolean;
  public
    constructor Create(const Path: string);
    destructor Destroy; override;
    procedure Commit(const Contents: TBytes);
    procedure Release;
  end;

implementation

uses
  Puy.OS,
  Puy.Process,
  System.Classes,
  System.IOUtils;

const
  // Arguments handed to one command
  BatchSize = 500;

var
  TempCounter: Integer;

{ THostModes }

constructor THostModes.Create;
begin
  inherited Create;
  FExecutable := THashSet<string>.Create;
  FLinks := TDictionary<string, string>.Create;
end;

destructor THostModes.Destroy;
begin
  FExecutable.Free;
  FLinks.Free;
  inherited Destroy;
end;

function THostModes.IsExecutable(const Path: string): Boolean;
begin
  Result := FExecutable.Contains(Path);
end;

function THostModes.LinkTarget(const Path: string): string;
begin
  if not FLinks.TryGetValue(Path, Result) then
    Result := '';
end;

function JoinPath(const Directory, Name: string): string;
begin
  if (Directory = '') or Name.StartsWith('/') then
    Result := Name
  else if Name = '' then
    Result := Directory
  else if Directory.EndsWith('/') then
    Result := Directory + Name
  else
    Result := Directory + '/' + Name;
end;

function ParentOf(const Path: string): string;
begin
  Result := Copy(Path, 1, Path.LastIndexOf('/'));
end;

function NameOf(const Path: string): string;
begin
  Result := Path.Substring(Path.LastIndexOf('/') + 1);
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
    TFileSystem.Host.Rename(Temp, Path);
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
  DeleteFile(Path);
end;

procedure RemoveTree(const Path: string);
begin
  if IsDirectory(Path) then
    TDirectory.Delete(Path, True);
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

function RunTool(const Name, Directory: string; const Args: TArray<string>): TProcessOutput;
begin
  try
    var Command := TCommand.Create(Name).Args(Args);
    if Directory <> '' then
      Command := Command.Dir(Directory);
    Result := Command.Output(False);
  except
    on E: Exception do
      raise EPit.CreateFmt('cannot run ''%s'': %s', [Name, E.Message]);
  end;
end;

function ReadModes(const Root: string; const Paths: TArray<string>): THostModes;
begin
  Result := THostModes.Create;
  var Start := 0;
  repeat
    var Args: TArray<string> := ['.'];
    if Length(Paths) > 0 then
    begin
      Args := [];
      for var Path in Copy(Paths, Start, BatchSize) do
        Args := Args + [JoinPath('.', Path)];
    end;
    Args := Args +
        [
          '-name',
          '.git',
          '-prune',
          '-o',
          '-type',
          'f',
          '-perm',
          '-u+x',
          '-printf',
          'x%p\0\0',
          '-o',
          '-type',
          'l',
          '-printf',
          'l%p\0%l\0'
        ];
    // A path that is gone is not an error
    var Parts := TextOf(RunTool('find', Root, Args).Stdout).Split([#0]);
    var I := 0;
    while I + 1 < Length(Parts) do
    begin
      var Path := Parts[I].Substring(1);
      if Path.StartsWith('./') then
        Path := Path.Substring(2);
      if Parts[I].StartsWith('x') then
        Result.FExecutable.Add(Path)
      else
        Result.FLinks.AddOrSetValue(Path, Parts[I + 1]);
      Inc(I, 2);
    end;
    Inc(Start, BatchSize);
  until Start >= Length(Paths);
end;

function ChangedSince(const Root, Reference: string): TArray<string>;
begin
  var Args: TArray<string> := [
    '.',
    '-name',
    '.git',
    '-prune',
    '-o',
    '-not',
    '-type',
    'd',
    '-cnewer',
    Reference,
    '-printf',
    '%P\0'
  ];
  Result := TextOf(RunTool('find', Root, Args).Stdout).Split([#0]);
end;

procedure SetExecutable(const Root: string; const Paths: TArray<string>; Executable: Boolean);
begin
  var Mode := '-x';
  if Executable then
    Mode := '+x';
  var Start := 0;
  while Start < Length(Paths) do
  begin
    var Args: TArray<string> := [Mode, '--'];
    var Output := RunTool('chmod', Root, Args + Copy(Paths, Start, BatchSize));
    if not Output.Status.Success then
      raise EPit.Create(Output.StderrText.Trim);
    Inc(Start, BatchSize);
  end;
end;

procedure MakeLink(const Target, Path: string);
begin
  var Output := RunTool('ln', '', ['-s', '--', Target, Path]);
  if not Output.Status.Success then
    raise EPit.Create(Output.StderrText.Trim);
end;

{ TLockFile }

constructor TLockFile.Create(const Path: string);
begin
  inherited Create;
  FPath := Path;
  MakeDirectories(ParentOf(Path));
  if FileExists(Path + '.lock') then
    raise EPit.CreateFmt('Unable to create ''%s.lock'': File exists.', [Path]);
  // Not atomic: the library has no exclusive creation (FRICTION.md F-02)
  TFile.Open(Path + '.lock', TFileMode.fmCreateNew).Close;
  FHeld := True;
end;

destructor TLockFile.Destroy;
begin
  Release;
  inherited Destroy;
end;

procedure TLockFile.Commit(const Contents: TBytes);
begin
  TFile.WriteAllBytes(FPath + '.lock', Contents);
  TFileSystem.Host.Rename(FPath + '.lock', FPath);
  FHeld := False;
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
