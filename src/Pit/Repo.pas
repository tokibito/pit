unit Pit.Repo;

// A repository: where it is, its configuration, objects and references, and the identity.

interface

uses
  Pit.Base,
  Pit.Config,
  Pit.Files,
  Pit.Index,
  Pit.Objects,
  Pit.Oid,
  Pit.Refs,
  System.IOUtils,
  System.Math,
  System.SysUtils;

type
  TRepo = class(TRefObject)
  private
    FGitDir: string;
    // What all work trees share; the same as FGitDir except in a linked work tree
    FCommonDir: string;
    FWorkTree: string;
    FPrefix: string;
    FConfig: TConfig;
    FObjects: TObjectStore;
    FRefs: TRefStore;
    FBare: Boolean;
    FIndexSettings: TIndexSettings;
    function IndexSettings: TIndexSettings;
    FWho: TWhoAmI;
    procedure CheckFormat;
  public
    // Prefix is the current directory from the top of the work tree, with `/` at its end
    constructor Create(const AGitDir, AWorkTree, APrefix: string; const Overrides: TArray<string>);
    function IndexPath: string;
    // The one of another work tree, whose directory below worktrees/ is given
    function IndexPathOf(const Directory: string): string;
    // Where a file of the repository is: in the directory of this work tree, or in the shared one
    // (gitrepository-layout)
    function GitPath(const Name: string): string;
    function IsLinked: Boolean;
    // The references as another work tree sees them. Directory is the one it has below worktrees/
    function OpenRefs(const Directory: string): TRefStore;
    // Reads the references again after their storage has been replaced
    procedure ReloadRefs(const Format: string);
    // A path of the work tree on the disk
    function FullPath(const Path: string): string;
    // `Name <email> seconds zone`
    function AuthorIdent: string;
    function CommitterIdent: string;
    procedure NeedWorkTree;
    // The commit of HEAD, or zero before the first commit
    function HeadCommit: TOid;
    function HeadTree: TOid;
    // Where relative URLs of the configuration start
    function StartDirectory: string;
    property GitDir: string read FGitDir;
    property CommonDir: string read FCommonDir;
    // The identity for logs
    property Who: TWhoAmI read FWho;
    property WorkTree: string read FWorkTree;
    property Prefix: string read FPrefix;
    property Bare: Boolean read FBare;
    property Config: TConfig read FConfig;
    property Objects: TObjectStore read FObjects;
    property Refs: TRefStore read FRefs;
  end;

var
  // Set by the unit for partial clones, which depends on this one
  OnOpen: procedure(const Repo: TRepo);

// The settings of `-c name=value`
procedure ApplyOverrides(const Config: TConfig; const Overrides: TArray<string>);
// Refuses the repository of another user, whose hooks and settings could run programs
procedure CheckOwner(const Shown: string; const Paths, Overrides: TArray<string>);
// Looks for the repository from the directory upwards
function FindRepo(const Directory: string; const Overrides: TArray<string>): TRepo;
// Makes the files of a new repository, whose objects have the names of UseObjectFormat. Existing ones are kept. Returns whether it is new.
// RefFormat is files or reftable.
function InitRepo(
  const GitDir: string;
  Bare: Boolean;
  const Branch: string;
  const RefFormat: string = 'files'
): Boolean;
// Where `replace` keeps its references
function ReplaceBase: string;
// The files a directory needs besides its references so that older programs take it for a
// repository, and the ones the other format leaves behind
procedure MarkRefFormat(const Directory, RefFormat: string);
function OpenRefStore(
  const Format, Directory, Common: string;
  const Config: TConfig;
  const Who: TWhoAmI;
  const Objects: TObjectStore
): TRefStore;
function LooksLikeGitDir(const Path: string): Boolean;
// The directory all work trees share, which can be the directory itself
function CommonDirOf(const GitDir: string): string;
// The repository a `.git` file or directory stands for, or an empty string when it is none
function ReadGitFile(const Path: string): string;
// The format of references for new repositories: Given, GIT_DEFAULT_REF_FORMAT or the settings
function ChooseRefFormat(const Given: string; const Config: TConfig): string;

implementation

uses
  Pit.Dates,
  Pit.Pack,
  Pit.Platform,
  Pit.ReftableStore,
  Puy.OS,
  Puy.Paths;

// Without the characters that would end a part of the identity
function CleanIdent(const Text: string): string;
begin
  Result := Text.Replace('<', '').Replace('>', '').Replace(NewLine, '').Trim;
end;

// Role is AUTHOR or COMMITTER
function IdentOf(const Config: TConfig; const Role: string; Strict: Boolean): string;
begin
  var Name := EnvVar('GIT_' + Role + '_NAME');
  if Name = '' then
    Name := Config.Get(Role.ToLower + '.name', Config.Get('user.name'));
  var Email := EnvVar('GIT_' + Role + '_EMAIL');
  if Email = '' then
    Email := Config.Get(Role.ToLower + '.email', Config.Get('user.email', EnvVar('EMAIL')));
  if Strict and ((Name = '') or (Email = '')) then
    raise EPit.Create(
      'unable to auto-detect email address: set user.name and user.email with `pit config`'
    );
  if Name = '' then
    Name := EnvVar('USER');
  Result := CleanIdent(Name) + ' <' + CleanIdent(Email) + '> ' + DateFrom('GIT_' + Role + '_DATE');
end;

function OpenRefStore(
  const Format, Directory, Common: string;
  const Config: TConfig;
  const Who: TWhoAmI;
  const Objects: TObjectStore
): TRefStore;
begin
  case Format of
    'files': Result := TFileRefStore.Create(Directory, Common, Config, Who);
    'reftable': Result := TReftableStore.Create(Directory, Common, Config, Who);
  else
    raise EPit.CreateFmt('invalid value for ''extensions.refstorage'': ''%s''', [Format]);
  end;
  if Objects = nil then
    Exit;
  Result.Peel := function(Id: TOid): TOid
  begin
    Result := TOid.Zero;
    var Kind: TObjectKind;
    var Size: Integer;
    if Objects.TryHead(Id, Kind, Size) and (Kind = TObjectKind.Tag) then
      Result := Objects.Peel(Id, TObjectKind.Unknown);
  end;
end;

function ReplaceBase: string;
begin
  Result := EnvVar('GIT_REPLACE_REF_BASE');
  if Result = '' then
    Result := 'refs/replace/'
  else if not Result.EndsWith('/') then
    Result := Result + '/';
end;

function ReadReplacements(const Refs: TArray<TRef>): TReplacements;
begin
  Result := nil;
  for var Item in Refs do
  begin
    var Id: TOid;
    if not TOid.TryParse(NameOf(Item.Name), Id) then
      Continue;
    if Result = nil then
      Result := TReplacements.Create;
    Result.AddOrSetValue(Id, Item.Id);
  end;
end;

procedure ApplyOverrides(const Config: TConfig; const Overrides: TArray<string>);
begin
  for var Item in Overrides do
  begin
    var Equal := Pos('=', Item);
    if Equal = 0 then
      Config.Override(Item, 'true')
    else
      Config.Override(Copy(Item, 1, Equal - 1), Copy(Item, Equal + 1, Length(Item)));
  end;
end;

{ TRepo }

constructor TRepo.Create(
  const AGitDir, AWorkTree, APrefix: string;
  const Overrides: TArray<string>
);
begin
  inherited Create;
  FGitDir := AGitDir;
  FCommonDir := CommonDirOf(AGitDir);
  FWorkTree := AWorkTree;
  FPrefix := APrefix;
  FConfig := TConfig.Create;
  FConfig.LoadAll(FCommonDir + '/config', FGitDir);
  // The shared configuration speaks of the main work tree
  if IsLinked then
    FBare := False
  else
    FBare := FConfig.GetBool('core.bare', AWorkTree = '');
  if FConfig.GetBool('extensions.worktreeconfig', False) then
  begin
    var Own := TConfig.Create;
    Own.LoadFile(FGitDir + '/config.worktree');
    FBare := Own.GetBool('core.bare', FBare);
  end;
  var Top := '';
  if not IsLinked then
    Top := FConfig.Get('core.worktree');
  if HasEnvVar('GIT_WORK_TREE') and (EnvVar('GIT_WORK_TREE') <> '') or (Top <> '') then
  begin
    // The files are somewhere else than next to the repository
    var Current := JoinPath(AWorkTree, APrefix).TrimRight(['/']);
    if AWorkTree = '' then
      Current := CurrentDirectory;
    if EnvVar('GIT_WORK_TREE') <> '' then
      FWorkTree := AbsolutePath(JoinPath(Current, SlashPath(EnvVar('GIT_WORK_TREE'))))
    else
      FWorkTree := AbsolutePath(JoinPath(FGitDir, SlashPath(Top)));
    FBare := False;
    FPrefix := '';
    if Current.StartsWith(FWorkTree.TrimRight(['/']) + '/') then
      FPrefix := Current.Substring(Length(FWorkTree.TrimRight(['/'])) + 1) + '/';
  end;
  CheckFormat;
  var RefFormat := FConfig.Get('extensions.refstorage', 'files').ToLower;
  ApplyOverrides(FConfig, Overrides);
  var ObjectPath := EnvVar('GIT_OBJECT_DIRECTORY');
  if ObjectPath = '' then
    ObjectPath := FCommonDir + '/objects';
  FObjects := TObjectStore.Create(AbsolutePath(ObjectPath));
  FObjects.ShallowPath := FCommonDir + '/shallow';
  var Digits := FConfig.Get('core.abbrev', 'auto').ToLower;
  if (Digits = 'no') or (Digits = 'off') or (Digits = 'false') then
    FObjects.ShortDigits := HexSize
  else if TryStrToInt(Digits, FObjects.ShortDigits) then
    FObjects.ShortDigits := EnsureRange(FObjects.ShortDigits, 4, HexSize);
  FObjects.IgnoresMulti := not FConfig.GetBool('core.multipackindex', True);
  var Settings := FConfig;
  var Boundary := FObjects.ShallowPath;
  FObjects.GraphTest := function: Boolean
  begin
    Result := Settings.GetBool('core.commitgraph', True) and not IsFile(Boundary);
  end;
  // The repository has the references: a strong reference back would keep both alive
  var Config := FConfig;
  FWho := function: string
  begin
    Result := IdentOf(Config, 'COMMITTER', False);
  end;
  ReloadRefs(RefFormat);
  if Assigned(OnOpen) then
    OnOpen(Self);
  if HasEnvVar('GIT_NO_REPLACE_OBJECTS') or not FConfig.GetBool('core.usereplacerefs', True) then
    Exit;
  var Directory := FGitDir;
  var Common := FCommonDir;
  FObjects.LoadReplacements := function: TReplacements
  begin
    Result := ReadReplacements(
      OpenRefStore(RefFormat, Directory, Common, Config, nil, nil).List(ReplaceBase)
    );
  end;
end;

// The rules of `core.repositoryFormatVersion`
procedure TRepo.CheckFormat;
begin
  var Version := FConfig.GetInt('core.repositoryformatversion', 0);
  if Version > 1 then
    raise EPit.CreateFmt('Expected git repo version <= 1, found %d', [Version]);
  var Unknown := '';
  var TooNew := '';
  for var Entry in FConfig.Entries do
    if Entry.Key.StartsWith('extensions.') then
    begin
      var Name := Entry.Key.Substring(Length('extensions.'));
      case Name of
        'noop', 'partialclone', 'preciousobjects', 'worktreeconfig': ;
        'objectformat', 'refstorage', 'noop-v1', 'relativeworktrees':
          if Version = 0 then
            TooNew := TooNew + #10#9 + Name;
      else
        if Version > 0 then
          Unknown := Unknown + #10#9 + Name;
      end;
    end;
  if Unknown <> '' then
    raise EPit.Create('unknown repository extension found:' + Unknown);
  if TooNew <> '' then
    raise EPit.Create('repo version is 0, but v1-only extension found:' + TooNew);
  FixObjectFormat(FConfig.Get('extensions.objectformat', 'sha1'));
end;

procedure TRepo.ReloadRefs(const Format: string);
begin
  FRefs := OpenRefStore(Format, FGitDir, FCommonDir, FConfig, FWho, FObjects);
  FRefs.IsBare := FBare;
end;

function TRepo.OpenRefs(const Directory: string): TRefStore;
begin
  Result := OpenRefStore(FRefs.Format, Directory, FCommonDir, FConfig, FWho, FObjects);
end;

function TRepo.IndexSettings: TIndexSettings;
begin
  if FIndexSettings = nil then
  begin
    FIndexSettings := TIndexSettings.Create;
    FIndexSettings.Objects := FObjects;
    var IsLarge := FConfig.GetBool('feature.manyfiles', False);
    FIndexSettings.SkipHash := FConfig.GetBool('index.skiphash', IsLarge);
    if IsLarge then
      FIndexSettings.Version := 4;
    if FConfig.Get('index.version') <> '' then
      FIndexSettings.Version := FConfig.GetInt('index.version', 2);
    if EnvVar('GIT_INDEX_VERSION') <> '' then
      FIndexSettings.Version := StrToIntDef(EnvVar('GIT_INDEX_VERSION'), 2);
    FIndexSettings.FindsSkipped := FConfig.GetBool('core.sparsecheckout', False) and
        not FConfig.GetBool('sparse.expectfilesoutsideofpatterns', False);
  end;
  Result := FIndexSettings;
end;

function TRepo.IndexPathOf(const Directory: string): string;
begin
  // Without looking for the files of the other one
  NextIndexSettings := IndexSettings;
  Result := Directory + '/index';
end;

function TRepo.IndexPath: string;
begin
  // Whoever asks opens the index next
  NextIndexSettings := IndexSettings;
  Result := EnvVar('GIT_INDEX_FILE');
  if Result = '' then
    Result := FGitDir + '/index';
end;

function TRepo.IsLinked: Boolean;
begin
  Result := FCommonDir <> FGitDir;
end;

function TRepo.GitPath(const Name: string): string;
const
  Shared: array[0..12] of string = (
    'refs',
    'logs',
    'info',
    'config',
    'packed-refs',
    'hooks',
    'shallow',
    'worktrees',
    'branches',
    'remotes',
    'common',
    'rr-cache',
    'lost-found'
  );
begin
  if (Name = 'objects') or Name.StartsWith('objects/') then
    Exit(FObjects.Directory + Name.Substring(Length('objects')));
  if not IsLinked then
    Exit(FGitDir + '/' + Name);
  var Folder := Name;
  if Name.Contains('/') then
    Folder := Name.Substring(0, Name.IndexOf('/'));
  var IsShared := (Folder = 'svn') or (Name = 'gc.pid');
  for var Item in Shared do
    IsShared := IsShared or (Item = Folder);
  if Name.StartsWith('refs/') then
    IsShared := not IsPerWorktree(Name + '/')
  else if Name.StartsWith('logs/') then
    IsShared := not IsPerWorktree(Name.Substring(5) + '/')
  else if Name = 'info/sparse-checkout' then
    IsShared := False;
  if IsShared then
    Result := FCommonDir + '/' + Name
  else
    Result := FGitDir + '/' + Name;
end;

function TRepo.FullPath(const Path: string): string;
begin
  Result := JoinPath(FWorkTree, Path);
end;

function TRepo.AuthorIdent: string;
begin
  Result := IdentOf(FConfig, 'AUTHOR', True);
end;

function TRepo.CommitterIdent: string;
begin
  Result := IdentOf(FConfig, 'COMMITTER', True);
end;

function TRepo.StartDirectory: string;
begin
  Result := FWorkTree;
  if Result = '' then
    Result := FGitDir;
end;

procedure TRepo.NeedWorkTree;
begin
  if FBare or (FWorkTree = '') then
    raise EPit.Create('this operation must be run in a work tree');
end;

function TRepo.HeadCommit: TOid;
begin
  if not FRefs.TryRead('HEAD', Result) then
    Result := TOid.Zero;
end;

function TRepo.HeadTree: TOid;
begin
  var Head := HeadCommit;
  if Head.IsZero then
    Exit(EmptyTree);
  Result := FObjects.ReadCommit(Head).Tree;
end;

function CommonDirOf(const GitDir: string): string;
begin
  Result := SlashPath(EnvVar('GIT_COMMON_DIR'));
  if Result <> '' then
    Exit(AbsolutePath(Result));
  Result := GitDir;
  if not FileExists(GitDir + '/commondir') then
    Exit;
  Result := SlashPath(ReadText(GitDir + '/commondir').Trim);
  if Result = '' then
    Result := GitDir
  else
    Result := AbsolutePath(JoinPath(GitDir, Result));
end;

function LooksLikeGitDir(const Path: string): Boolean;
begin
  if not FileExists(Path + '/HEAD', False) then
    Exit(False);
  var Common := CommonDirOf(Path);
  var Objects := EnvVar('GIT_OBJECT_DIRECTORY');
  if Objects = '' then
    Objects := Common + '/objects';
  Result := DirectoryExists(Objects) and DirectoryExists(Common + '/refs');
end;

function ReadGitFile(const Path: string): string;
begin
  if DirectoryExists(Path) then
    Result := Path
  else if FileExists(Path) then
  begin
    Result := ReadText(Path).Trim;
    if not Result.StartsWith('gitdir: ') then
      raise EPit.CreateFmt('invalid gitfile format: %s', [Path]);
    // As in a submodule and in a linked work tree
    Result := AbsolutePath(JoinPath(ParentOf(Path), SlashPath(Result.Substring(8))));
    if not LooksLikeGitDir(Result) then
      raise EPit.CreateFmt('not a git repository: %s', [Result]);
  end
  else
    Exit('');
  if not LooksLikeGitDir(Result) then
    Result := '';
end;

// The settings a repository cannot change: safe.*
function ProtectedConfig(const Overrides: TArray<string>): TConfig;
begin
  Result := TConfig.Create;
  Result.LoadAll('');
  ApplyOverrides(Result, Overrides);
end;

// Whether the user, or who has called sudo, has the file. Unknown on Windows
function IsOurs(const Path: string): Boolean;
begin
  if IsWindows then
    Exit(True);
  var State := StateOf(Path);
  var User := GetCurrentUser.UserId;
  Result := not State.Exists or (Int64(State.User) = User) or
      (User = 0) and (EnvVar('SUDO_UID') = State.User.ToString);
end;

procedure CheckOwner(const Shown: string; const Paths, Overrides: TArray<string>);
begin
  var Trusted := True;
  for var Path in Paths do
    Trusted := Trusted and IsOurs(Path);
  if Trusted then
    Exit;
  for var Item in ProtectedConfig(Overrides).GetAll('safe.directory') do
    if Item = '' then
      Trusted := False
    else if (Item = '*') or (ExpandHome(SlashPath(Item)).TrimRight(['/']) = Shown) then
      Trusted := True;
  if not Trusted then
    raise EPit.CreateFmt(
      'detected dubious ownership in repository at ''%s'''#10 +
          'To add an exception for this directory, call:'#10#10 +
          #9'git config --global --add safe.directory %s',
      [Shown, Shown]
    );
end;

procedure CheckBare(const Path: string; const Overrides: TArray<string>);
begin
  if ProtectedConfig(Overrides).Get('safe.barerepository', 'all').ToLower = 'explicit' then
    raise EPit.CreateFmt(
      'cannot use bare repository ''%s'' (safe.bareRepository is ''explicit'')',
      [Path]
    );
end;

// The part of the path where the search upwards ends, with GIT_CEILING_DIRECTORIES
function CeilingOf(const Directory: string): Integer;
begin
  Result := -1;
  for var Item in EnvVar('GIT_CEILING_DIRECTORIES').Split([IfThen(IsWindows, ';', ':')]) do
  begin
    var Path := SlashPath(Item);
    if not IsRooted(Path) then
      Continue;
    // The current directory has no links in it
    try
      Path := SlashPath(TFilePath(Path).Resolve.ToString);
    except
      on EInOutError do
        // Not there: no directory is below it
        Continue;
    end;
    Path := Path.TrimRight(['/']);
    if Directory.StartsWith(Path + '/') and (Length(Path) > Result) then
      Result := Length(Path);
  end;
end;

// Opens a repository with the work tree GivenTree, the one of core.worktree or DefaultTree
function OpenWithTree(
  const GitDir, GivenTree, DefaultTree, Directory: string;
  const Overrides: TArray<string>
): TRepo;
begin
  var Tree := GivenTree;
  var IsBare := False;
  if Tree = '' then
  begin
    var Config := TConfig.Create;
    Config.LoadAll(CommonDirOf(GitDir) + '/config', GitDir);
    if Config.Get('core.worktree') <> '' then
    begin
      Tree := AbsolutePath(JoinPath(GitDir, SlashPath(Config.Get('core.worktree'))));
      if not IsDirectory(Tree) then
        raise EPit.CreateFmt(
          'cannot chdir to ''%s'': No such file or directory',
          [Config.Get('core.worktree')]
        );
    end
    else if Config.GetBool('core.bare', False) then
      IsBare := True
    else
      Tree := DefaultTree;
  end;
  if IsBare or (Tree = '') then
    Exit(TRepo.Create(GitDir, '', '', Overrides));
  // Outside of the tree there is no path from its top
  var Prefix := '';
  if Directory.StartsWith(Tree + '/') then
    Prefix := Directory.Substring(Length(Tree) + 1) + '/';
  Result := TRepo.Create(GitDir, Tree, Prefix, Overrides);
  if GivenTree <> '' then
    Result.FBare := False;
end;

function FindRepo(const Directory: string; const Overrides: TArray<string>): TRepo;
begin
  var Given := SlashPath(EnvVar('GIT_DIR'));
  if Given <> '' then
  begin
    var Path := JoinPath(Directory, Given);
    if FileExists(Path) then
      Path := ReadGitFile(Path);
    if not LooksLikeGitDir(Path) then
      raise EPit.CreateFmt('not a git repository: ''%s''', [Given]);
    Result := TRepo.Create(AbsolutePath(Path), Directory, '', Overrides);
    Exit;
  end;
  var Ceilings := SlashPath(EnvVar('GIT_CEILING_DIRECTORIES')).Split([TPath.PathSeparator]);
  var Current := Directory;
  var Ceiling := CeilingOf(Directory);
  var Device := StateOf(Directory).Device;
  while True do
  begin
    var DotGit := JoinPath(Current, '.git');
    var Path := ReadGitFile(DotGit);
    if Path <> '' then
    begin
      var Prefix := Directory.Substring(Length(Current));
      if Prefix.StartsWith('/') then
        Prefix := Prefix.Substring(1);
      if Prefix <> '' then
        Prefix := Prefix + '/';
      CheckOwner(Current, [Current, DotGit, Path], Overrides);
      Exit(TRepo.Create(Path, Current, Prefix, Overrides));
    end;
    if LooksLikeGitDir(Current) then
    begin
      CheckBare(Current, Overrides);
      CheckOwner(Current, [Current], Overrides);
      Exit(TRepo.Create(Current, '', '', Overrides));
    end;
    var Parent := ParentOf(Current);
    if Parent = '' then
      Parent := '/';
    if (Current = '/') or (ParentOf(Current) = Current) or (Length(Parent) <= Ceiling) then
      raise EPit.Create('not a git repository (or any of the parent directories): .git');
    if (StateOf(Parent).Device <> Device) and
        (EnvVar('GIT_DISCOVERY_ACROSS_FILESYSTEM').ToLower <> 'true') and
        (EnvVar('GIT_DISCOVERY_ACROSS_FILESYSTEM') <> '1') then
      raise EPit.CreateFmt(
        'not a git repository (or any parent up to mount point %s)'#10 +
            'Stopping at filesystem boundary (GIT_DISCOVERY_ACROSS_FILESYSTEM not set).',
        [Current]
      );
    Current := Parent;
  end;
  Result := nil;
end;

function ChooseRefFormat(const Given: string; const Config: TConfig): string;
begin
  Result := Given;
  if Result = '' then
    Result := EnvVar('GIT_DEFAULT_REF_FORMAT');
  if Result = '' then
    Result := Config.Get('init.defaultrefformat');
  if Result = '' then
    if Config.GetBool('feature.experimental', False) then
      Result := 'reftable'
    else
      Result := 'files';
  if (Result <> 'files') and (Result <> 'reftable') then
    raise EPit.CreateFmt('unknown ref storage format ''%s''', [Result]);
end;

procedure MarkRefFormat(const Directory, RefFormat: string);
begin
  if RefFormat <> 'reftable' then
    Exit;
  WriteText(Directory + '/HEAD', 'ref: refs/heads/.invalid'#10);
  MakeDirectories(Directory + '/refs');
  WriteText(Directory + '/refs/heads', 'this repository uses the reftable format'#10);
  MakeDirectories(Directory + '/reftable');
  if not FileExists(Directory + '/reftable/tables.list') then
    WriteText(Directory + '/reftable/tables.list', '');
end;

function InitRepo(
  const GitDir: string;
  Bare: Boolean;
  const Branch: string;
  const RefFormat: string
): Boolean;
begin
  Result := not FileExists(GitDir + '/HEAD', False);
  var Folders: TArray<string> := [
    'objects/info',
    'objects/pack',
    'refs',
    'info',
    'hooks'
  ];
  for var Name in Folders do
    MakeDirectories(GitDir + '/' + Name);
  if not FileExists(GitDir + '/refs/heads') then
  begin
    MakeDirectories(GitDir + '/refs/heads');
    MakeDirectories(GitDir + '/refs/tags');
  end;
  if not Result then
    Exit;
  WriteText(GitDir + '/HEAD', 'ref: refs/heads/' + Branch + NewLine);
  var Format := 0;
  if (ObjectFormat <> 'sha1') or (RefFormat <> 'files') then
    Format := 1;
  var Text := '[core]'#10#9'repositoryformatversion = ' + Format.ToString + #10;
  if IsWindows then
    Text := Text + #9'filemode = false'#10
  else
    Text := Text + #9'filemode = true'#10;
  if Bare then
    Text := Text + #9'bare = true'#10
  else
    Text := Text + #9'bare = false'#10#9'logallrefupdates = true'#10;
  if IsWindows then
    Text := Text + #9'symlinks = false'#10;
  if IsWindows or IsMacOS then
    Text := Text + #9'ignorecase = true'#10;
  if IsMacOS then
    Text := Text + #9'precomposeunicode = true'#10;
  if Format = 1 then
  begin
    var Extensions := '[extensions]'#10;
    if ObjectFormat <> 'sha1' then
      Extensions := Extensions + #9'objectformat = ' + ObjectFormat + #10;
    // The git that knows the other format writes this section first
    if RefFormat <> 'files' then
      Text := Extensions + #9'refstorage = ' + RefFormat + #10 + Text
    else
      Text := Text + Extensions;
  end;
  WriteText(GitDir + '/config', Text);
  WriteText(
    GitDir + '/description',
    'Unnamed repository; edit this file ''description'' to name the repository.'#10
  );
  WriteText(GitDir + '/info/exclude', '# Patterns of files to ignore, only for this copy'#10);
  if RefFormat = 'reftable' then
  begin
    RemoveTree(GitDir + '/refs/heads');
    RemoveTree(GitDir + '/refs/tags');
    MarkRefFormat(GitDir, RefFormat);
    var Config := TConfig.Create;
    Config.LoadAll(GitDir + '/config');
    TReftableStore.Create(
      GitDir,
      GitDir,
      Config,
      function: string
      begin
        Result := '';
      end
    ).SetSymbolic('HEAD', 'refs/heads/' + Branch);
  end;
end;

end.
