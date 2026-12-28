unit Pit.Repo;

// A repository: where it is, its configuration, objects and references, and the identity.

interface

uses
  Pit.Base,
  Pit.Config,
  Pit.Files,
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
    property GitDir: string read FGitDir;
    property WorkTree: string read FWorkTree;
    property Prefix: string read FPrefix;
    property Bare: Boolean read FBare;
    property Config: TConfig read FConfig;
    property Objects: TObjectStore read FObjects;
    property Refs: TRefStore read FRefs;
  end;

// Looks for the repository from the directory upwards
function FindRepo(const Directory: string; const Overrides: TArray<string>): TRepo;
// Makes the files of a new repository, whose objects have the names of UseObjectFormat. Existing ones are kept. Returns whether it is new.
function InitRepo(const GitDir: string; Bare: Boolean; const Branch: string): Boolean;

implementation

uses
  Pit.Dates,
  Pit.Platform,
  System.Generics.Collections,
  System.IOUtils;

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
  for var Item in Overrides do
  begin
    var Equal := Pos('=', Item);
    if Equal = 0 then
      FConfig.Override(Item, 'true')
    else
      FConfig.Override(Copy(Item, 1, Equal - 1), Copy(Item, Equal + 1, Length(Item)));
  end;
  FBare := FConfig.GetBool('core.bare', AWorkTree = '');
  QuotesAll := FConfig.GetBool('core.quotepath', True);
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

function TRepo.IndexPath: string;
begin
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
    Config.LoadAll(GitDir + '/config');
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
  var GivenTree := EnvVar('GIT_WORK_TREE');
  if GivenTree <> '' then
    GivenTree := AbsolutePath(JoinPath(Directory, SlashPath(GivenTree)));
  var Given := EnvVar('GIT_DIR');
  if Given <> '' then
  begin
    Given := AbsolutePath(JoinPath(Directory, SlashPath(Given)));
    if IsFile(Given) and ReadText(Given).StartsWith('gitdir: ') then
      Given := AbsolutePath(JoinPath(ParentOf(Given), ReadText(Given).Trim.Substring(8)));
    if not LooksLikeGitDir(Given) then
      raise EPit.CreateFmt('not a git repository: ''%s''', [EnvVar('GIT_DIR')]);
    Exit(OpenWithTree(Given, GivenTree, Directory, Directory, Overrides));
  end;
  var Ceilings := SlashPath(EnvVar('GIT_CEILING_DIRECTORIES')).Split([TPath.PathSeparator]);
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
      Exit(OpenWithTree(Path, GivenTree, Current, Directory, Overrides));
    if LooksLikeGitDir(Current) then
      if GivenTree <> '' then
        Exit(OpenWithTree(Current, GivenTree, '', Directory, Overrides))
      else
        Exit(TRepo.Create(Current, '', '', Overrides));
    if (Current = '/') or (Current = '') or (ParentOf(Current) = Current) or
        TArray.Contains<string>(Ceilings, ParentOf(Current)) then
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
  if IsWindows and not Bare then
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
