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
  System.SysUtils;

type
  TRepo = class(TRefObject)
  private
    FGitDir: string;
    FWorkTree: string;
    FPrefix: string;
    FConfig: TConfig;
    FObjects: TObjectStore;
    FRefs: TRefStore;
    FBare: Boolean;
    FIndexSettings: TIndexSettings;
    function IndexSettings: TIndexSettings;
  public
    // Prefix is the current directory from the top of the work tree, with `/` at its end
    constructor Create(const AGitDir, AWorkTree, APrefix: string; const Overrides: TArray<string>);
    function IndexPath: string;
    function GitPath(const Name: string): string;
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
// Looks for the repository from the directory upwards
function FindRepo(const Directory: string; const Overrides: TArray<string>): TRepo;
// Makes the files of a new repository, whose objects have the names of UseObjectFormat. Existing ones are kept. Returns whether it is new.
function InitRepo(const GitDir: string; Bare: Boolean; const Branch: string): Boolean;

// Whether there may be references below refs/replace
function HasReplacements(const GitDir: string): Boolean;

implementation

uses
  Pit.Dates,
  Pit.Platform;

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

function HasReplacements(const GitDir: string): Boolean;
begin
  if IsFile(GitDir + '/packed-refs') and
      ReadText(GitDir + '/packed-refs').Contains(' refs/replace/') then
    Exit(True);
  Result := False;
  if IsDirectory(GitDir + '/refs/replace') then
    for var Entry in TFileSystem.Host.ListDirectory(GitDir + '/refs/replace') do
      Exit(True);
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
  FWorkTree := AWorkTree;
  FPrefix := APrefix;
  FConfig := TConfig.Create;
  FConfig.LoadAll(AGitDir + '/config');
  if FConfig.GetBool('extensions.worktreeconfig', False) then
    FConfig.LoadFile(AGitDir + '/config.worktree');
  ApplyOverrides(FConfig, Overrides);
  FBare := FConfig.GetBool('core.bare', AWorkTree = '');
  var Version := FConfig.GetInt('core.repositoryformatversion', 0);
  if Version > 1 then
    raise EPit.CreateFmt('Expected git repo version <= 1, found %d', [Version]);
  if Version > 0 then
    FixObjectFormat(FConfig.Get('extensions.objectformat', 'sha1'))
  else
    FixObjectFormat('sha1');
  if FConfig.Get('extensions.refstorage', 'files') <> 'files' then
    raise EPit.Create('only the files backend of references is supported');
  FObjects := TObjectStore.Create(AGitDir + '/objects');
  var Settings := FConfig;
  FObjects.IgnoresMulti := not FConfig.GetBool('core.multipackindex', True);
  FObjects.GraphTest :=
      function: Boolean
      begin
        Result := Settings.GetBool('core.commitgraph', True) and
            not IsFile(AGitDir + '/shallow') and not HasReplacements(AGitDir);
      end;
  FObjects.ShallowPath := AGitDir + '/shallow';
  if Assigned(OnOpen) then
    OnOpen(Self);
  // The repository has the references: a strong reference back would keep both alive
  var Config := FConfig;
  FRefs := TRefStore.Create(
    AGitDir,
    FConfig,
    function: string
    begin
      Result := IdentOf(Config, 'COMMITTER', False);
    end
  );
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

function TRepo.IndexPath: string;
begin
  // Whoever asks opens the index next
  NextIndexSettings := IndexSettings;
  Result := EnvVar('GIT_INDEX_FILE');
  if Result = '' then
    Result := FGitDir + '/index';
end;

function TRepo.GitPath(const Name: string): string;
begin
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

function LooksLikeGitDir(const Path: string): Boolean;
begin
  Result := DirectoryExists(Path + '/objects') and DirectoryExists(Path + '/refs') and
      FileExists(Path + '/HEAD', False);
end;

function FindRepo(const Directory: string; const Overrides: TArray<string>): TRepo;
begin
  var Given := EnvVar('GIT_DIR');
  if Given <> '' then
  begin
    if not LooksLikeGitDir(Given) then
      raise EPit.CreateFmt('not a git repository: ''%s''', [Given]);
    var Tree := EnvVar('GIT_WORK_TREE');
    if Tree = '' then
      Tree := Directory;
    Exit(TRepo.Create(JoinPath(Directory, Given), Tree, '', Overrides));
  end;
  var Current := Directory;
  while True do
  begin
    var Path := JoinPath(Current, '.git');
    if FileExists(Path) then
    begin
      // `gitdir: PATH` as in a submodule
      var Text := ReadText(Path).Trim;
      if Text.StartsWith('gitdir: ') then
        Path := JoinPath(Current, Text.Substring(8));
    end;
    if LooksLikeGitDir(Path) then
    begin
      var Prefix := Directory.Substring(Length(Current));
      if Prefix.StartsWith('/') then
        Prefix := Prefix.Substring(1);
      if Prefix <> '' then
        Prefix := Prefix + '/';
      Exit(TRepo.Create(Path, Current, Prefix, Overrides));
    end;
    if LooksLikeGitDir(Current) then
      Exit(TRepo.Create(Current, '', '', Overrides));
    if (Current = '/') or (Current = '') or (ParentOf(Current) = Current) then
      raise EPit.Create('not a git repository (or any of the parent directories): .git');
    Current := ParentOf(Current);
    if Current = '' then
      Current := '/';
  end;
  Result := nil;
end;

function InitRepo(const GitDir: string; Bare: Boolean; const Branch: string): Boolean;
begin
  Result := not FileExists(GitDir + '/HEAD', False);
  var Folders: TArray<string> := [
    'objects/info',
    'objects/pack',
    'refs/heads',
    'refs/tags',
    'info',
    'hooks'
  ];
  for var Name in Folders do
    MakeDirectories(GitDir + '/' + Name);
  if not Result then
    Exit;
  WriteText(GitDir + '/HEAD', 'ref: refs/heads/' + Branch + NewLine);
  var Format := 0;
  if ObjectFormat <> 'sha1' then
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
    Text := Text + '[extensions]'#10#9'objectformat = ' + ObjectFormat + #10;
  WriteText(GitDir + '/config', Text);
  WriteText(
    GitDir + '/description',
    'Unnamed repository; edit this file ''description'' to name the repository.'#10
  );
  WriteText(GitDir + '/info/exclude', '# Patterns of files to ignore, only for this copy'#10);
end;

end.
