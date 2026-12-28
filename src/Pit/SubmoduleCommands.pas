unit Pit.SubmoduleCommands;

// git submodule, and the parts of other commands that go on in submodules. What changes something
// in a submodule runs as a process of its own there: it can have other object names, and its
// settings are not those of the superproject.

interface

uses
  Pit.Command,
  Pit.Oid,
  Pit.Output,
  Pit.Repo;

procedure RegisterSubmoduleCommands;
// Lets merges look into the submodules of the repository of the context
procedure KnowSubmodules(const Context: TContext);

// Runs pit in a directory with the settings of the command line. Returns the exit code
function RunInside(
  const Context: TContext;
  const Directory: string;
  const Args: TArray<string>;
  const DisplayPrefix: string = ''
): Integer;

// After a clone: gets the submodules that `submodule.active` names
function CloneSubmodules(const Context: TContext; const Options: TArray<string>): Integer;

// Whether a command goes on in submodules, by its option (yes, no or empty) and submodule.recurse
function WantsRecursion(const Repo: TRepo; const Given: string): Boolean;
// What --recurse-submodules and --no-recurse-submodules say: a value, yes, no or empty
function RecursionOption(const Args: TArgs): string;
// For checkout, switch and reset: raises when a submodule that NewTree changes has changes of its
// own, unless they are to be thrown away. Then clears the directories of those that go away.
procedure PrepareSubmodules(const Repo: TRepo; const NewTree: TOid; Force: Boolean);
// Moves the submodules to the commits of the index
procedure MoveSubmodules(const Repo: TRepo; Force: Boolean);
// Moves one to a commit and throws its changes away, if the user is interested in it
procedure ForceSubmodule(const Repo: TRepo; const Path: string; const Id: TOid);
// After a fetch: goes on in submodules. Mode is yes, on-demand or no; New are the commits that
// came, and Known those that were here before
function FetchSubmodules(
  const Context: TContext;
  const Mode: string;
  const New, Known: TArray<TOid>;
  Quiet: Boolean
): Integer;
// Before a push: checks that the submodules have pushed what the commits need, or pushes it
procedure PushSubmodules(
  const Context: TContext;
  const Mode: string;
  const New, Known: TArray<TOid>;
  const Remote: string;
  Quiet: Boolean
);

implementation

uses
  Pit.Base,
  Pit.Changes,
  Pit.Checkout,
  Pit.Config,
  Pit.Describe,
  Pit.Files,
  Pit.History,
  Pit.Ignore,
  Pit.Index,
  Pit.Merge,
  Pit.Objects,
  Pit.Pack,
  Pit.PathSpec,
  Pit.Platform,
  Pit.Refs,
  Pit.Revisions,
  Pit.Status,
  Pit.Submodules,
  Pit.Urls,
  Pit.WorkTree,
  Pit.Worktrees,
  Puy.OS,
  Puy.Process,
  System.Generics.Collections,
  System.SysUtils;

const
  // Tells a pit in a submodule how the user calls the path to it
  PrefixVariable = 'PIT_SUPER_PREFIX';
  // They speak of the superproject
  OwnVariables: array[0..11] of string = (
    'GIT_DIR',
    'GIT_WORK_TREE',
    'GIT_COMMON_DIR',
    'GIT_INDEX_FILE',
    'GIT_PREFIX',
    'GIT_OBJECT_DIRECTORY',
    'GIT_ALTERNATE_OBJECT_DIRECTORIES',
    'GIT_NO_REPLACE_OBJECTS',
    'GIT_REPLACE_REF_BASE',
    'GIT_SHALLOW_FILE',
    'GIT_GRAFT_FILE',
    'GIT_NAMESPACE'
  );

procedure RaiseUsage(const Text: string);
begin
  raise EPit.CreateError('usage: pit submodule ' + Text, 129);
end;

var
  // Whether this is `pit submodule`, which gets the URLs from .gitmodules
  IsModuleCommand: Boolean = False;

procedure CleanEnvironment(const Command: TCommand);
begin
  for var Name in OwnVariables do
    Command.EnvRemove(Name);
  if IsModuleCommand then
    Command.Env('GIT_PROTOCOL_FROM_USER', '0');
end;

function CommandInside(
  const Context: TContext;
  const Directory: string;
  const Args: TArray<string>;
  const DisplayPrefix: string
): TCommand;
begin
  var All: TArray<string> := [];
  for var Item in Context.Overrides do
    All := All + ['-c', Item];
  Result := TCommand.CreateSelf.Args(All + Args).Dir(Directory);
  CleanEnvironment(Result);
  Result.Env(PrefixVariable, DisplayPrefix);
end;

function RunInside(
  const Context: TContext;
  const Directory: string;
  const Args: TArray<string>;
  const DisplayPrefix: string
): Integer;
begin
  FlushOutput;
  var Status := CommandInside(Context, Directory, Args, DisplayPrefix)
      .Stdin(TStdio.Inherit)
      .Stdout(TStdio.Inherit)
      .Stderr(TStdio.Inherit)
      .Status;
  Result := Integer(Status.Code);
  if not Status.Success and (Result = 0) then
    Result := 128;
end;

type
  TModuleEntry = record
    // From the top, and as the user sees it
    Path: string;
    Shown: string;
    Id: TOid;
    IsUnmerged: Boolean;
  end;

// The submodules of the index that match the arguments
function ModulesOf(const Repo: TRepo; const Names: TArray<string>): TArray<TModuleEntry>;
begin
  var Spec := TPathSpec.Create(Repo, Names);
  var Found := TVec<TModuleEntry>.Create;
  var Prefix := EnvVar(PrefixVariable);
  if IsFile(Repo.IndexPath) then
    for var Entry in TIndex.Create(Repo.IndexPath, Repo.WorkTree).Entries do
    begin
      if not Spec.Matches(Entry.Path) or (Entry.Mode <> ModeSubmodule) then
        Continue;
      if (Found.Count > 0) and (Found.Last.Path = Entry.Path) then
        Continue;
      var Item := Default(TModuleEntry);
      Item.Path := Entry.Path;
      Item.Shown := Prefix + RelativeTo(Repo.Prefix, Entry.Path);
      Item.Id := Entry.Id;
      Item.IsUnmerged := Entry.Stage > 0;
      Found.Add(Item);
    end;
  if Spec.Unmatched <> '' then
    raise EPit.CreateError(
      'pathspec ''' + Spec.Unmatched + ''' did not match any file(s) known to git'
    );
  Result := Found.ToArray;
end;

function ModuleAt(const Modules: TSubmodules; const Path: string): TSubmodule;
begin
  if not Modules.TryFind(Path, Result) then
    raise EPit.CreateFmt('no submodule mapping found in .gitmodules for path ''%s''', [Path]);
end;

{ status }

function RunStatus(const Context: TContext; const Args: TArgs; Quiet: Boolean): Integer;
begin
  var Repo := Context.Repo;
  var Modules := TSubmodules.Create(Repo);
  Result := 0;
  for var Entry in ModulesOf(Repo, Args.All) do
  begin
    var Item := ModuleAt(Modules, Entry.Path);
    if Entry.IsUnmerged then
    begin
      if not Quiet then
        EmitLine('U' + TOid.Zero.ToHex + ' ' + Entry.Shown);
      Continue;
    end;
    if not IsActive(Repo, Item) or not IsPopulated(Repo, Entry.Path) then
    begin
      if not Quiet then
        EmitLine('-' + Entry.Id.ToHex + ' ' + Entry.Shown);
      Continue;
    end;
    var Inner := OpenSubmodule(Repo, Entry.Path);
    var Head := Inner.HeadCommit;
    var Mark := ' ';
    if Head <> Entry.Id then
      Mark := '+';
    if Args.Has('cached') then
      Head := Entry.Id;
    var Line := Mark + Head.ToHex + ' ' + Entry.Shown;
    if not Quiet then
    begin
      var Name := NameOfCommit(Inner, Head);
      if Name <> '' then
        Line := Line + ' (' + Name + ')';
      EmitLine(Line);
    end;
    if Args.Has('recursive') then
    begin
      var Rest: TArray<string> := ['submodule', 'status', '--recursive'];
      if Args.Has('cached') then
        Rest := Rest + ['--cached'];
      if Quiet then
        Rest := ['submodule', '--quiet'] + Copy(Rest, 1, Length(Rest));
      if RunInside(Context, Repo.FullPath(Entry.Path), Rest, Entry.Shown + '/') <> 0 then
        raise EPit.CreateFmt('failed to recurse into submodule ''%s''', [Entry.Shown]);
    end;
  end;
end;

{ init }

procedure InitModule(
  const Repo: TRepo;
  const Item: TSubmodule;
  const Shown: string;
  Quiet: Boolean
);
begin
  var ConfigPath := Repo.GitPath('config');
  var Prefix := 'submodule.' + Item.Name + '.';
  if not IsActive(Repo, Item) then
    SetConfigValue(ConfigPath, Prefix + 'active', 'true');
  var Known: string;
  if not Repo.Config.TryGet(Prefix + 'url', Known) then
  begin
    if Item.Url = '' then
      raise EPit.CreateFmt('No url found for submodule path ''%s'' in .gitmodules', [Shown]);
    var IsRelative := Item.Url.StartsWith('./') or Item.Url.StartsWith('../');
    if IsRelative and (Length(Repo.Config.Subsections('remote')) = 0) then
      Note(
        'warning: could not look up configuration ''remote.origin.url''. Assuming this ' +
            'repository is its own authoritative upstream.'
      );
    var Url := ResolveSubmoduleUrl(Repo, Item.Url);
    SetConfigValue(ConfigPath, Prefix + 'url', Url);
    if not Quiet then
      Note(
        'Submodule ''' + Item.Name + ''' (' + Url + ') registered for path ''' + Shown + ''''
      );
  end;
  if (Item.Update <> '') and not Repo.Config.TryGet(Prefix + 'update', Known) then
    SetConfigValue(ConfigPath, Prefix + 'update', Item.Update);
end;

procedure InitModules(
  const Context: TContext;
  const Entries: TArray<TModuleEntry>;
  WereNamed, Quiet: Boolean
);
begin
  var Repo := Context.Repo;
  var Modules := TSubmodules.Create(Repo);
  var OnlyActive := not WereNamed and (Length(Repo.Config.GetAll('submodule.active')) > 0);
  for var Entry in Entries do
  begin
    var Item: TSubmodule;
    if not Modules.TryFind(Entry.Path, Item) then
      raise EPit.CreateFmt('No url found for submodule path ''%s'' in .gitmodules', [Entry.Shown]);
    if not OnlyActive or IsActive(Repo, Item) then
      InitModule(Repo, Item, Entry.Shown, Quiet);
  end;
  Context.Reopen;
end;

{ Cloning }

type
  TUpdateOptions = record
    Quiet, Recursive, Init, Remote, NoFetch, Force, DryRun: Boolean;
    // checkout, merge, rebase, or empty for what the settings say
    Mode: string;
    // For clone and fetch: --depth, --reference and so on
    CloneOptions: TArray<string>;
    FetchOptions: TArray<string>;
  end;

function ModuleGitDir(const Repo: TRepo; const Name: string): string;
begin
  // Each work tree has its own
  Result := Repo.GitPath('modules/' + Name);
end;

// Gets the repository of a submodule and puts it below modules/
// With submodule.alternateLocation=superproject the submodules of what the superproject borrows
// from are borrowed from as well
function AlternatesFor(const Repo: TRepo; const Name: string): TArray<string>;
begin
  Result := [];
  var Location := Repo.Config.Get('submodule.alternatelocation', 'no');
  if Location <> 'superproject' then
    Exit;
  var Strategy := Repo.Config.Get('submodule.alternateerrorstrategy', 'die');
  for var Store in Repo.Objects.Alternates do
  begin
    // A directory that is not of a repository is of no use
    if NameOf(Store.Directory) <> 'objects' then
      Continue;
    var Path := ParentOf(Store.Directory) + '/modules/' + Name;
    if LooksLikeGitDir(Path) then
      Result := Result + ['--reference', Path]
    else if Strategy = 'die' then
    begin
      if Repo.Config.GetBool('advice.submodulealternateerrorstrategydie', True) then
        Note(
          'hint: An alternate computed from a superproject''s alternate is invalid.'#10 +
              'hint: To allow Git to clone without an alternate in such a case, set'#10 +
              'hint: submodule.alternateErrorStrategy to ''info'' or, equivalently, clone with'#10 +
              'hint: ''--reference-if-able'' instead of ''--reference''.'
        );
      raise EPit.CreateFmt(
        'submodule ''%s'' cannot add alternate: path ''%s'' does not exist',
        [Name, Path + '/']
      );
    end
    else if Strategy = 'info' then
      Note(
        'submodule ''' + Name + ''' cannot add alternate: path ''' + Path + '/'' does not exist'
      );
  end;
end;

procedure CloneModule(
  const Context: TContext;
  const Name, Path, Url: string;
  const Options: TArray<string>;
  Quiet: Boolean
);
begin
  var Repo := Context.Repo;
  var Full := Repo.FullPath(Path);
  var Alternates := AlternatesFor(Repo, Name);
  if not Quiet then
    Note('Cloning into ''' + Full + '''...');
  var GitDir := ModuleGitDir(Repo, Name);
  var Failed := '';
  var Temp := GitDir + '.pit-clone';
  try
    RemoveTree(Temp);
    MakeDirectories(ParentOf(GitDir));
    var Args: TArray<string> := ['clone', '--quiet', '--no-checkout'];
    Args := Args + Options + Alternates;
    if RunInside(Context, Repo.WorkTree, Args + ['--', Url, Temp]) <> 0 then
      Failed := ' ';
  except
    on E: EPit do
      Failed := E.Message;
  end;
  if Failed <> '' then
  begin
    RemoveTree(Temp);
    RemoveEmptyDirectories(ParentOf(GitDir), Repo.GitDir);
    if Failed <> ' ' then
      Note('fatal: ' + Failed);
    raise EPit.CreateFmt('clone of ''%s'' into submodule path ''%s'' failed', [Url, Full]);
  end;
  TFileSystem.Host.Rename(Temp + '/.git', GitDir);
  RemoveTree(Temp);
  ConnectSubmodule(Repo, Path, GitDir);
  // Submodules of the submodule do the same
  var Names: TArray<string> := [
    'submodule.alternateLocation',
    'submodule.alternateErrorStrategy'
  ];
  for var Key in Names do
  begin
    var Value: string;
    if Repo.Config.TryGet(Key, Value) then
      SetConfigValue(GitDir + '/config', Key, Value);
  end;
  var Source := RewriteUrl(Repo.Config, Url, False);
  if not Quiet and IsRooted(Source) then
    Note('done.');
end;

{ add }

function RunAdd(const Context: TContext; const Args: TArgs; Quiet: Boolean): Integer;
begin
  var Repo := Context.Repo;
  var Names := Args.All;
  if (Length(Names) = 0) or (Length(Names) > 2) then
    RaiseUsage('add [-b <branch>] [-f] [--name <name>] [--] <repository> [<path>]');
  var Given := SlashPath(Names[0]);
  var IsRelative := Given.StartsWith('./') or Given.StartsWith('../');
  if IsRelative and (Repo.Prefix <> '') then
    raise EPit.Create(
      'Relative path can only be used from the toplevel of the working tree'
    );
  if LooksLikeOption(Given) or
      not IsRelative and not Given.Contains(':') and
      not IsRooted(Given) then
    raise EPit.CreateFmt('repo URL: ''%s'' must be absolute or begin with ./|../', [Names[0]]);
  var Url := ResolveSubmoduleUrl(Repo, Given);
  var Path := '';
  if Length(Names) = 2 then
    Path := RepoPath(Repo, Names[1])
  else
  begin
    Path := Given.TrimRight(['/']);
    if Path.EndsWith('/.git') then
      Path := Path.Substring(0, Length(Path) - 5);
    Path := Path.Substring(Path.LastIndexOfAny(['/', ':']) + 1);
    if Path.EndsWith('.git') then
      Path := Path.Substring(0, Length(Path) - 4);
    Path := RepoPath(Repo, Path);
  end;
  Path := Path.TrimRight(['/']);
  if (Path = '') or LooksLikeOption(Path) then
    raise EPit.CreateFmt('''%s'' is not a valid submodule path', [Path]);
  var Force := Args.Has('force');
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
  var Known: TIndexEntry;
  if Index.HasBelow(Path) then
    raise EPit.CreateFmt('''%s'' already exists in the index', [Path]);
  if Index.TryGet(Path, Known) then
    if not Force then
      raise EPit.CreateFmt('''%s'' already exists in the index', [Path])
    else if Known.Mode <> ModeSubmodule then
      raise EPit.CreateFmt('''%s'' already exists in the index and is not a submodule', [Path]);
  if not Force and TIgnore.Create(Repo).IsIgnored(Path, True) then
  begin
    Note(
      'The following paths are ignored by one of your .gitignore files:'#10 + Path +
          #10'hint: Use -f if you really want to add them.'
    );
    Exit(1);
  end;
  var Name := Args.Get('name', Path);
  if not IsSafeSubmoduleName(Name) then
    raise EPit.CreateFmt('''%s'' is not a valid submodule name', [Name]);

  var Full := Repo.FullPath(Path);
  var GitDir := ModuleGitDir(Repo, Name);
  var HasFiles := IsDirectory(Full) and
      (Length(TFileSystem.Host.ListDirectory(Full)) > 0) or IsFile(Full);
  var Branch := Args.Get('branch');
  if HasFiles then
  begin
    if not IsPopulated(Repo, Path) then
      raise EPit.CreateFmt('''%s'' already exists and is not a valid git repo', [Path]);
    if not Quiet then
      Note('Adding existing repo at ''' + Path + ''' to the index');
  end
  else
  begin
    if IsDirectory(GitDir) then
    begin
      if not Force then
      begin
        var Text := 'A git directory for ''' + Name + ''' is found locally with remote(s):';
        var Inner := TConfig.Create;
        Inner.LoadFile(GitDir + '/config');
        for var Remote in Inner.Subsections('remote') do
          Text := Text + #10'  ' + Remote + #9 + Inner.Get('remote.' + Remote + '.url');
        Note(Text);
        raise EPit.Create(
          'If you want to reuse this local git directory instead of cloning again from'#10'  ' +
              Url + #10'use the ''--force'' option. If the local git directory is not the ' +
              'correct repo'#10'or you are unsure what this means choose another name with ' +
              'the ''--name'' option.'
        );
      end;
      if not Quiet then
        EmitLine('Reactivating local git directory for submodule ''' + Name + '''');
      ConnectSubmodule(Repo, Path, GitDir);
    end
    else
    begin
      var Options: TArray<string> := [];
      if Args.Has('depth') then
        Options := Options + ['--depth', Args.Get('depth')];
      for var Item in Args.GetAll('reference') do
        Options := Options + ['--reference', Item];
      if Args.Has('dissociate') then
        Options := Options + ['--dissociate'];
      if Args.Has('ref-format') then
        Options := Options + ['--ref-format=' + Args.Get('ref-format')];
      CloneModule(Context, Name, Path, Url, Options, Quiet);
    end;
    var Checkout: TArray<string> := ['checkout', '-f', '-q'];
    if Branch <> '' then
      Checkout := Checkout + ['-B', Branch, 'origin/' + Branch];
    if RunInside(Context, Full, Checkout) <> 0 then
      raise EPit.CreateFmt('unable to checkout submodule ''%s''', [Path]);
  end;

  // In the superproject
  var Locked := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
  var Tree := TWorkTree.Create(Repo);
  Locked.Put(Tree.StoreFile(Path));
  var ModulesPath := Repo.FullPath(ModulesFile);
  SetConfigValue(ModulesPath, 'submodule.' + Name + '.path', Path);
  SetConfigValue(ModulesPath, 'submodule.' + Name + '.url', Names[0]);
  if Branch <> '' then
    SetConfigValue(ModulesPath, 'submodule.' + Name + '.branch', Branch);
  Locked.Put(Tree.StoreFile(ModulesFile));
  Locked.Save;
  SetConfigValue(Repo.GitPath('config'), 'submodule.' + Name + '.url', Url);
  var Item := Default(TSubmodule);
  Item.Name := Name;
  Item.Path := Path;
  // The settings can already say so for all
  if (Length(Repo.Config.GetAll('submodule.active')) = 0) or not IsActive(Repo, Item) then
    SetConfigValue(Repo.GitPath('config'), 'submodule.' + Name + '.active', 'true');
  Result := 0;
end;

{ update }

function DefaultRemoteOf(const Repo: TRepo): string;
begin
  Result := '';
  if Repo.Refs.HeadBranch <> '' then
    Result := Repo.Config.Get('branch.' + ShortRefName(Repo.Refs.HeadBranch) + '.remote');
  if (Result = '') or (Result = '.') then
    Result := 'origin';
end;

// The commit of the branch that the submodule follows
function RemoteCommit(
  const Context: TContext;
  const Item: TSubmodule;
  const Entry: TModuleEntry;
  const Options: TUpdateOptions
): TOid;
begin
  var Repo := Context.Repo;
  var Branch := Repo.Config.Get('submodule.' + Item.Name + '.branch', Item.Branch);
  if Branch = '.' then
  begin
    if Repo.Refs.HeadBranch = '' then
      raise EPit.CreateFmt(
        'Submodule (%s) branch configured to inherit branch from superproject, but the ' +
            'superproject is not on any branch',
        [Item.Name]
      );
    Branch := ShortRefName(Repo.Refs.HeadBranch);
  end;
  if Branch = '' then
    Branch := 'HEAD';
  var Full := Repo.FullPath(Entry.Path);
  var Remote := DefaultRemoteOf(OpenSubmodule(Repo, Entry.Path));
  if not Options.NoFetch then
  begin
    var Args: TArray<string> := ['fetch'];
    if Options.Quiet then
      Args := Args + ['--quiet'];
    if RunInside(Context, Full, Args + Options.FetchOptions) <> 0 then
      raise EPit.CreateFmt('Unable to fetch in submodule path ''%s''', [Entry.Shown]);
  end;
  if not OpenSubmodule(Repo, Entry.Path)
      .Refs
      .TryRead(
        'refs/remotes/' + Remote + '/' + Branch,
        Result
      ) then
    raise EPit.CreateFmt(
      'Unable to find current %s/%s revision in submodule path ''%s''',
      [Remote, Branch, Entry.Shown]
    );
end;

procedure FetchCommit(
  const Context: TContext;
  const Entry: TModuleEntry;
  const Id: TOid;
  const Options: TUpdateOptions
);
begin
  var Repo := Context.Repo;
  var Full := Repo.FullPath(Entry.Path);
  if Options.NoFetch or OpenSubmodule(Repo, Entry.Path).Objects.Exists(Id) then
    Exit;
  var Args: TArray<string> := ['fetch'];
  if Options.Quiet then
    Args := Args + ['--quiet'];
  Args := Args + Options.FetchOptions;
  if RunInside(Context, Full, Args) <> 0 then
    Note(
      'Unable to fetch in submodule path ''' + Entry.Shown + '''; trying to directly fetch ' +
          Id.ToHex + ':'
    );
  if OpenSubmodule(Repo, Entry.Path).Objects.Exists(Id) then
    Exit;
  // A commit that no reference leads to
  Args := Args + [DefaultRemoteOf(OpenSubmodule(Repo, Entry.Path)), Id.ToHex];
  if (RunInside(Context, Full, Args) <> 0) or
      not OpenSubmodule(Repo, Entry.Path).Objects.Exists(Id) then
    raise EPit.CreateFmt(
      'Fetched in submodule path ''%s'', but it did not contain %s. Direct fetching of that ' +
          'commit failed.',
      [Entry.Shown, Id.ToHex]
    );
end;

function UpdateModule(
  const Context: TContext;
  const Item: TSubmodule;
  const Entry: TModuleEntry;
  const Options: TUpdateOptions;
  WasCloned: Boolean
): Integer;
begin
  Result := 0;
  var Repo := Context.Repo;
  var Full := Repo.FullPath(Entry.Path);
  var Setting := Repo.Config.Get('submodule.' + Item.Name + '.update', Item.Update);
  var Mode := Options.Mode;
  if Mode = '' then
    Mode := Setting;
  if Mode = '' then
    Mode := 'checkout';
  // A new one has nothing to merge
  if WasCloned and (Mode <> 'none') and not Mode.StartsWith('!') then
    Mode := 'checkout';
  var Id := Entry.Id;
  if Options.Remote then
    Id := RemoteCommit(Context, Item, Entry, Options);
  var Inner := OpenSubmodule(Repo, Entry.Path);
  if WasCloned or Options.Force or (Inner.HeadCommit <> Id) then
  begin
    FetchCommit(Context, Entry, Id, Options);
    var Code := 0;
    var Done := '';
    var Failure := '';
    if Mode.StartsWith('!') then
    begin
      var Text := Mode.Substring(1);
      FlushOutput;
      var Command := ShellCommand(Text, [Id.ToHex]).Dir(Full);
      CleanEnvironment(Command);
      if not Command.Stdin(TStdio.Inherit)
          .Stdout(TStdio.Inherit)
          .Stderr(TStdio.Inherit)
          .Status
          .Success then
        Code := 128;
      Done := '''' + Text + ' ' + Id.ToHex + '''';
      Failure := 'Execution of ''' + Text + ' ' + Id.ToHex + ''' failed in submodule path ''' +
          Entry.Shown + '''';
    end
    else
    begin
      var Args: TArray<string> := [];
      case Mode of
        'checkout':
        begin
          Args := ['checkout', '-q'];
          if WasCloned or Options.Force then
            Args := Args + ['-f'];
          Done := 'checked out ''' + Id.ToHex + '''';
          Failure := 'Unable to checkout ''' + Id.ToHex + ''' in submodule path ''' +
              Entry.Shown + '''';
        end;
        'rebase':
        begin
          Args := ['rebase'];
          Done := 'rebased into ''' + Id.ToHex + '''';
          Failure := 'Unable to rebase ''' + Id.ToHex + ''' in submodule path ''' +
              Entry.Shown + '''';
        end;
        'merge':
        begin
          Args := ['merge'];
          Done := 'merged in ''' + Id.ToHex + '''';
          Failure := 'Unable to merge ''' + Id.ToHex + ''' in submodule path ''' +
              Entry.Shown + '''';
        end;
      else
        raise EPit.CreateFmt(
          'Invalid update mode ''%s'' configured for submodule path ''%s''',
          [Mode, Entry.Path]
        );
      end;
      if Options.Quiet and (Mode <> 'checkout') then
        Args := Args + ['--quiet'];
      Code := RunInside(Context, Full, Args + [Id.ToHex]);
    end;
    if Code <> 0 then
    begin
      if Mode <> 'checkout' then
        raise EPit.Create(Failure);
      // The others can still be checked out
      Note('fatal: ' + Failure);
      Exit(1);
    end;
    if not Options.Quiet then
      EmitLine('Submodule path ''' + Entry.Shown + ''': ' + Done);
  end;
  if not Options.Recursive then
    Exit;
  var Rest: TArray<string> := ['submodule'];
  if Options.Quiet then
    Rest := Rest + ['--quiet'];
  Rest := Rest + ['update', '--recursive'];
  if Options.Init then
    Rest := Rest + ['--init'];
  if Options.Remote then
    Rest := Rest + ['--remote'];
  if Options.NoFetch then
    Rest := Rest + ['--no-fetch'];
  if Options.Force then
    Rest := Rest + ['--force'];
  if Options.Mode <> '' then
    Rest := Rest + ['--' + Options.Mode];
  Result := RunInside(Context, Full, Rest + Options.CloneOptions, Entry.Shown + '/');
end;

function UpdateModules(
  const Context: TContext;
  const Names: TArray<string>;
  const Options: TUpdateOptions
): Integer;
type
  TUpdate = record
    Item: TSubmodule;
    Entry: TModuleEntry;
    WasCloned: Boolean;
  end;
begin
  Result := 0;
  var Entries := ModulesOf(Context.Repo, Names);
  if Options.Init then
    InitModules(Context, Entries, Length(Names) > 0, Options.Quiet);
  var Repo := Context.Repo;
  var Modules := TSubmodules.Create(Repo);
  var Updates := TVec<TUpdate>.Create;
  for var Entry in Entries do
  begin
    var Step := Default(TUpdate);
    Step.Entry := Entry;
    if Entry.IsUnmerged then
    begin
      Note('Skipping unmerged submodule ' + Entry.Shown);
      Continue;
    end;
    if not Modules.TryFind(Entry.Path, Step.Item) then
    begin
      if Length(Names) > 0 then
        Note(
          'Submodule path ''' + Entry.Shown +
              ''' not initialized'#10'Maybe you want to use ''update --init''?'
        );
      Continue;
    end;
    var Mode := Repo.Config.Get('submodule.' + Step.Item.Name + '.update', Step.Item.Update);
    if (Options.Mode = '') and (Mode = 'none') then
    begin
      Note('Skipping submodule ''' + Entry.Shown + '''');
      Continue;
    end;
    if not IsActive(Repo, Step.Item) then
    begin
      if Length(Names) > 0 then
        Note(
          'Submodule path ''' + Entry.Shown +
              ''' not initialized'#10'Maybe you want to use ''update --init''?'
        );
      Continue;
    end;
    if not IsPopulated(Repo, Entry.Path) then
    begin
      Step.WasCloned := True;
      var GitDir := ModuleGitDir(Repo, Step.Item.Name);
      if IsDirectory(GitDir) then
        ConnectSubmodule(Repo, Entry.Path, GitDir)
      else
      begin
        var Url := Repo.Config.Get('submodule.' + Step.Item.Name + '.url');
        if Url = '' then
          Url := ResolveSubmoduleUrl(Repo, Step.Item.Url);
        var CloneArgs := Options.CloneOptions;
        if Step.Item.Shallow.ToLower = 'true' then
          if not TArray.Contains<string>(CloneArgs, '--no-recommend-shallow') then
            CloneArgs := CloneArgs + ['--depth', '1'];
        var Kept: TArray<string> := [];
        for var Text in CloneArgs do
          if not Text.Contains('recommend-shallow') then
            Kept := Kept + [Text];
        for var Try_ := 1 to 2 do
          try
            CloneModule(Context, Step.Item.Name, Entry.Path, Url, Kept, Options.Quiet);
            Break;
          except
            on E: EPit do
            begin
              Note('fatal: ' + E.Message);
              if Try_ = 1 then
                Note('Failed to clone ''' + Entry.Shown + '''. Retry scheduled')
              else
              begin
                Note('Failed to clone ''' + Entry.Shown + ''' a second time, aborting');
                raise EPit.CreateSilent(1);
              end;
            end;
          end;
      end;
    end;
    Updates.Add(Step);
  end;
  for var Step in Updates.ToArray do
  begin
    var Code := UpdateModule(Context, Step.Item, Step.Entry, Options, Step.WasCloned);
    if Code <> 0 then
      Result := Code;
  end;
end;

function RunUpdate(const Context: TContext; const Args: TArgs; Quiet: Boolean): Integer;
begin
  var Options := Default(TUpdateOptions);
  Options.Quiet := Quiet;
  Options.Recursive := Args.Has('recursive');
  Options.Init := Args.Has('init') or Args.Has('require-init');
  Options.Remote := Args.Has('remote');
  Options.NoFetch := Args.Has('no-fetch');
  Options.Force := Args.Has('force');
  Options.CloneOptions := [];
  Options.FetchOptions := [];
  // The last one counts
  for var Text in Context.Arguments do
    case Text of
      '--checkout', '--merge', '--rebase': Options.Mode := Text.Substring(2);
      '--no-recommend-shallow': Options.CloneOptions := Options.CloneOptions + [Text];
      '--no-single-branch': Options.CloneOptions := Options.CloneOptions + [Text];
      '--': Break;
    end;
  if Args.Has('depth') then
  begin
    Options.CloneOptions := Options.CloneOptions + ['--depth', Args.Get('depth')];
    Options.FetchOptions := ['--depth', Args.Get('depth')];
  end;
  for var Item in Args.GetAll('reference') do
    Options.CloneOptions := Options.CloneOptions + ['--reference', Item];
  if Args.Has('dissociate') then
    Options.CloneOptions := Options.CloneOptions + ['--dissociate'];
  if Args.Has('filter') then
    Options.CloneOptions := Options.CloneOptions + ['--filter=' + Args.Get('filter')];
  if Args.Has('single-branch') then
    Options.CloneOptions := Options.CloneOptions + ['--single-branch'];
  Result := UpdateModules(Context, Args.All, Options);
end;

{ foreach }

function RunForeach(const Context: TContext; IsQuiet: Boolean): Integer;
begin
  var Words := Context.Arguments;
  var Quiet := IsQuiet;
  var Recursive := False;
  // The options of the command are not ours
  while (Length(Words) > 0) and Words[0].StartsWith('-') do
  begin
    case Words[0] of
      '-q', '--quiet': Quiet := True;
      '--recursive': Recursive := True;
      '--': ;
    else
      raise EPit.CreateError('unknown option `' + Words[0].TrimLeft(['-']) + '''', 129);
    end;
    var IsEnd := Words[0] = '--';
    Words := Copy(Words, 1, Length(Words));
    if IsEnd then
      Break;
  end;
  var Repo := Context.Repo;
  var Modules := TSubmodules.Create(Repo);
  Result := 0;
  for var Entry in ModulesOf(Repo, []) do
  begin
    var Item := ModuleAt(Modules, Entry.Path);
    if not IsPopulated(Repo, Entry.Path) then
      Continue;
    if not Quiet then
      EmitLine('Entering ''' + Entry.Shown + '''');
    FlushOutput;
    var Full := Repo.FullPath(Entry.Path);
    if Length(Words) > 0 then
    begin
      var Command: TCommand := nil;
      if Length(Words) = 1 then
        Command := ShellCommand(Words[0], [])
      else if (FindProgram(Words[0]) <> '') and not Words[0].Contains('/') then
        // Windows would look for it in the directory of the submodule first
        Command := TCommand.Create(FindProgram(Words[0])).Args(Copy(Words, 1, Length(Words)))
      else
        Command := TCommand.Create(Words[0]).Args(Copy(Words, 1, Length(Words)));
      CleanEnvironment(Command);
      Command.Dir(Full)
          .Env('name', Item.Name)
          .Env('sm_path', Entry.Path)
          .Env('path', Entry.Path)
          .Env('displaypath', Entry.Shown)
          .Env('sha1', Entry.Id.ToHex)
          .Env('toplevel', Repo.WorkTree);
      if not Command.Stdin(TStdio.Inherit)
          .Stdout(TStdio.Inherit)
          .Stderr(TStdio.Inherit)
          .Status
          .Success then
        raise EPit.CreateFmt('run_command returned non-zero status for %s'#10'.', [Entry.Shown]);
    end;
    if not Recursive then
      Continue;
    var Rest: TArray<string> := ['submodule', 'foreach', '--recursive'];
    if Quiet then
      Rest := Rest + ['--quiet'];
    if RunInside(Context, Full, Rest + ['--'] + Words, Entry.Shown + '/') <> 0 then
      raise EPit.CreateFmt(
        'run_command returned non-zero status while recursing in the nested submodules of ' +
            '%s'#10'.',
        [Entry.Shown]
      );
  end;
end;

{ sync, set-url, set-branch }

procedure SyncModules(
  const Context: TContext;
  const Names: TArray<string>;
  Recursive, Quiet: Boolean
);
begin
  var Repo := Context.Repo;
  var Modules := TSubmodules.Create(Repo);
  for var Entry in ModulesOf(Repo, Names) do
  begin
    var Item := ModuleAt(Modules, Entry.Path);
    if not IsActive(Repo, Item) then
      Continue;
    var Url := ResolveSubmoduleUrl(Repo, Item.Url);
    if not Quiet then
      EmitLine('Synchronizing submodule url for ''' + Entry.Shown + '''');
    SetConfigValue(Repo.GitPath('config'), 'submodule.' + Item.Name + '.url', Url);
    if not IsPopulated(Repo, Entry.Path) then
      Continue;
    var Inner := OpenSubmodule(Repo, Entry.Path);
    var InnerUrl := Url;
    // A path that starts at the superproject has to start at the submodule there
    if (Item.Url.StartsWith('./') or Item.Url.StartsWith('../')) and not Url.Contains(':') and
        not IsRooted(Url) then
      for var Part in Entry.Path.Split(['/']) do
        InnerUrl := '../' + InnerUrl;
    SetConfigValue(
      Inner.GitPath('config'),
      'remote.' + DefaultRemoteOf(Inner) + '.url',
      InnerUrl
    );
    if not Recursive then
      Continue;
    var Rest: TArray<string> := ['submodule'];
    if Quiet then
      Rest := Rest + ['--quiet'];
    if RunInside(
      Context,
      Repo.FullPath(Entry.Path),
      Rest + ['sync', '--recursive'],
      Entry.Shown + '/'
    ) <> 0 then
      raise EPit.CreateFmt('failed to recurse into submodule ''%s''', [Entry.Path]);
  end;
end;

function RunSetUrl(const Context: TContext; const Args: TArgs; Quiet: Boolean): Integer;
begin
  if Length(Args.All) <> 2 then
    RaiseUsage('set-url [--quiet] <path> <newurl>');
  var Repo := Context.Repo;
  var Path := RepoPath(Repo, Args.All[0]);
  var Item := ModuleAt(TSubmodules.Create(Repo), Path);
  SetConfigValue(
    Repo.FullPath(ModulesFile),
    'submodule.' + Item.Name + '.url',
    Args.All[1]
  );
  Context.Reopen;
  SyncModules(Context, [Args.All[0]], False, Quiet);
  Result := 0;
end;

function RunSetBranch(const Context: TContext; const Args: TArgs): Integer;
begin
  if not Args.Has('branch') and not Args.Has('default') then
    raise EPit.Create('--branch or --default required');
  if Args.Has('branch') and Args.Has('default') then
    raise EPit.Create('options ''--branch'' and ''--default'' cannot be used together');
  if Length(Args.All) <> 1 then
    RaiseUsage('set-branch (-d|--default) | (-b|--branch <branch>) <path>');
  var Repo := Context.Repo;
  var Item := ModuleAt(TSubmodules.Create(Repo), RepoPath(Repo, Args.All[0]));
  var Key := 'submodule.' + Item.Name + '.branch';
  if Args.Has('default') then
    UnsetConfigValue(Repo.FullPath(ModulesFile), Key)
  else
    SetConfigValue(Repo.FullPath(ModulesFile), Key, Args.Get('branch'));
  Result := 0;
end;

{ deinit, absorbgitdirs }

function RunDeinit(const Context: TContext; const Args: TArgs; Quiet: Boolean): Integer;
begin
  if Args.Has('all') and (Length(Args.All) > 0) then
    raise EPit.CreateError('pathspec and --all are incompatible', 129);
  if not Args.Has('all') and (Length(Args.All) = 0) then
    raise EPit.Create('Use ''--all'' if you really want to deinitialize all submodules');
  var Repo := Context.Repo;
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
  var Tree := TWorkTree.Create(Repo);
  Tree.IgnoreInSubmodules := 'none';
  var Modules := TSubmodules.Create(Repo);
  Result := 0;
  for var Path_ in ModulesOf(Repo, Args.All) do
  begin
    var Item: TSubmodule;
    if not Modules.TryFind(Path_.Path, Item) then
      Continue;
    var Full := Repo.FullPath(Path_.Path);
    if IsDirectory(Full) then
    begin
      if IsDirectory(Full + '/.git') then
      begin
        if not Quiet then
          Note(
            'Submodule work tree ''' + Path_.Shown + ''' contains a .git directory. This will ' +
                'be replaced with a .git file by using absorbgitdirs.'
          );
        AbsorbGitDir(Repo, Path_.Path);
      end;
      if not Args.Has('force') then
      begin
        var IsClean := True;
        try
          CheckModulesStaged(Repo, Index, Tree);
          for var Change in Tree.Changes(
            Index,
            TPathSpec.Create(Repo, [':/' + Path_.Path]),
            False
          ) do
            IsClean := IsClean and (Change.Path <> Path_.Path);
        except
          on E: EPit do
          begin
            Note('fatal: ' + E.Message);
            IsClean := False;
          end;
        end;
        if not IsClean then
          raise EPit.CreateFmt(
            'Submodule work tree ''%s'' contains local modifications; use ''-f'' to discard them',
            [Path_.Shown]
          );
      end;
      RemoveTree(Full);
      if not Quiet then
        EmitLine('Cleared directory ''' + Path_.Shown + '''');
      MakeDirectories(Full);
      // Its repository is a bare one until the submodule comes back
      if IsFile(ModuleGitDir(Repo, Item.Name) + '/config') then
        UnsetConfigValue(ModuleGitDir(Repo, Item.Name) + '/config', 'core.worktree');
    end;
    if RemoveConfigSection(Repo.GitPath('config'), 'submodule.' + Item.Name) and not Quiet then
      EmitLine(
        'Submodule ''' + Item.Name + ''' (' + Item.Url + ') unregistered for path ''' +
            Path_.Shown + ''''
      );
  end;
end;

function RunAbsorb(const Context: TContext; const Args: TArgs): Integer;
begin
  var Repo := Context.Repo;
  Result := 0;
  for var Entry in ModulesOf(Repo, Args.All) do
  begin
    if not IsPopulated(Repo, Entry.Path) then
      Continue;
    if IsDirectory(Repo.FullPath(Entry.Path) + '/.git') then
      AbsorbGitDir(Repo, Entry.Path, Entry.Shown);
    var Code := RunInside(
      Context,
      Repo.FullPath(Entry.Path),
      ['submodule', 'absorbgitdirs'],
      Entry.Shown + '/'
    );
    if Code <> 0 then
      raise EPit.CreateFmt('could not recurse into submodule ''%s''', [Entry.Path]);
  end;
end;

{ summary }

// The submodules of a tree, or of the index or the work tree
type
  TModuleIds = TDictionary<string, TFileEntry>;

// Title is shown before the first one
procedure ShowModuleChanges(
  const Repo: TRepo;
  const Changes: TArray<TChange>;
  const Spec: TPathSpec;
  Limit: Integer;
  const Title: string = ''
);
begin
  var HasTitle := Title = '';
  for var Change in Changes do
  begin
    if (Change.OldMode <> ModeSubmodule) and (Change.NewMode <> ModeSubmodule) or
        (Spec <> nil) and not Spec.IsEmpty and not Spec.Matches(Change.Path) then
      Continue;
    var Shown := EnvVar(PrefixVariable) + RelativeTo(Repo.Prefix, Change.Path);
    // status shows the paths from the top
    if Title <> '' then
      Shown := Change.Path;
    var OldText := TOid.Zero.ToHex.Substring(0, 7);
    var NewText := OldText;
    var Lines: TArray<string> := [];
    var Problem := '';
    var IsOldModule := Change.OldMode = ModeSubmodule;
    var IsNewModule := Change.NewMode = ModeSubmodule;
    var Inner: TRepo := nil;
    if IsPopulated(Repo, Change.Path) then
      Inner := OpenSubmodule(Repo, Change.Path);
    if IsNewModule and (Inner = nil) then
      // Never checked out here
      Continue;
    if not Change.OldId.IsZero then
      OldText := Change.OldId.ToHex.Substring(0, 7);
    if not Change.NewId.IsZero then
      NewText := Change.NewId.ToHex.Substring(0, 7);
    var Range := OldText + '...' + NewText;
    if Change.Status = 'T' then
    begin
      Range := OldText + '(blob)->' + NewText + '(submodule)';
      if IsOldModule then
        Range := OldText + '(submodule)->' + NewText + '(blob)';
    end;
    if Inner <> nil then
    begin
      for var Pair in [Change.OldId, Change.NewId] do
        if (IsOldModule and (Pair = Change.OldId) or IsNewModule and (Pair = Change.NewId)) and
            not Pair.IsZero and not Inner.Objects.Exists(Pair) then
          if Problem = '' then
            Problem := '  Warn: ' + Shown + ' doesn''t contain commit ' + Pair.ToHex
          else
            Problem := '  Warn: ' + Shown + ' doesn''t contain commits ' + Change.OldId.ToHex +
                ' and ' + Change.NewId.ToHex;
      if Problem = '' then
        if IsOldModule and IsNewModule then
          Lines := CompareSubmodule(Repo, Change.Path, Change.OldId, Change.NewId).Lines
        else if IsNewModule then
          Lines := ['  > ' + Inner.Objects.ReadCommit(Change.NewId).Subject]
        else if IsOldModule then
          Lines := ['  < ' + Inner.Objects.ReadCommit(Change.OldId).Subject];
    end;
    if not HasTitle then
    begin
      EmitLine(Title);
      EmitLine('');
      HasTitle := True;
    end;
    if Length(Lines) > 0 then
      EmitLine('* ' + Shown + ' ' + Range + ' (' + Length(Lines).ToString + '):')
    else
      EmitLine('* ' + Shown + ' ' + Range + ':');
    if Problem <> '' then
      EmitLine(Problem);
    for var I := 0 to High(Lines) do
      if (Limit < 0) or (I < Limit) then
        EmitLine(Lines[I]);
    EmitLine('');
  end;
end;

// As `submodule summary` in the output of status
procedure ShowInStatus(
  const Repo: TRepo;
  const Changes: TArray<TChange>;
  Limit: Integer;
  const Title: string
);
begin
  ShowModuleChanges(Repo, Changes, nil, Limit, Title);
end;

function RunSummary(const Context: TContext; const Args: TArgs): Integer;
begin
  var Repo := Context.Repo;
  Result := 0;
  if Args.Has('cached') and Args.Has('files') then
    raise EPit.Create('options ''--cached'' and ''--files'' cannot be used together');
  var Limit := Args.GetInt('summary-limit', -1);
  if Limit = 0 then
    Exit;
  var Names := Args.Free;
  var Tree := Repo.HeadTree;
  if Length(Names) > 0 then
  begin
    var Id: TOid;
    if TryResolve(Repo, Names[0], Id) then
    begin
      if Args.Has('files') then
        raise EPit.Create('--files does not take a commit');
      Tree := Repo.Objects.Peel(Id, TObjectKind.Tree);
      Names := Copy(Names, 1, Length(Names));
    end;
  end;
  Names := Names + Args.AfterDashes;
  var Spec := TPathSpec.Create(Repo, Names);
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
  var Old := IndexFiles(Index);
  if not Args.Has('files') then
    Old := FlattenTree(Repo.Objects, Tree);
  var New := IndexFiles(Index);
  if not Args.Has('cached') then
  begin
    // What is checked out in them
    var Kept := TVec<TFileEntry>.Create;
    for var Entry in New do
    begin
      var Item := Entry;
      if Item.Mode = ModeSubmodule then
      begin
        var Head: TOid;
        if not IsDirectory(Repo.FullPath(Item.Path)) then
          Continue;
        if TrySubmoduleHead(Repo, Item.Path, Head) then
          Item.Id := Head;
      end;
      Kept.Add(Item);
    end;
    New := Kept.ToArray;
  end;
  ShowModuleChanges(Repo, DiffFiles(Old, New), Spec, Limit);
end;

{ The command }

function RunSubmodule(const Context: TContext): Integer;
const
  CloneFlags = 'reference= dissociate depth= ref-format= filter= single-branch no-single-branch ';
begin
  IsModuleCommand := True;
  var Words := Context.Arguments;
  var Quiet := False;
  var Cached := False;
  while (Length(Words) > 0) and Words[0].StartsWith('-') do
  begin
    case Words[0] of
      '-q', '--quiet': Quiet := True;
      '--cached': Cached := True;
    else
      RaiseUsage('[--quiet] [--cached] <command>');
    end;
    Words := Copy(Words, 1, Length(Words));
  end;
  Context.Repo.NeedWorkTree;
  var Verb := 'status';
  if Length(Words) > 0 then
  begin
    Verb := Words[0];
    Words := Copy(Words, 1, Length(Words));
  end;
  if Cached and (Verb <> 'status') and (Verb <> 'summary') then
    RaiseUsage('[--quiet] [--cached] <command>');
  if Cached then
    Words := ['--cached'] + Words;
  Context.Arguments := Words;
  if Verb = 'foreach' then
    Exit(RunForeach(Context, Quiet));
  var Flags := '';
  case Verb of
    'status': Flags := 'cached recursive';
    'add': Flags := 'b|branch= f|force name= progress ' + CloneFlags;
    'init', 'absorbgitdirs', 'set-url': Flags := '';
    'update':
      Flags := 'init require-init remote N|no-fetch f|force checkout merge rebase recursive ' +
          'recommend-shallow no-recommend-shallow progress j|jobs= ' + CloneFlags;
    'sync': Flags := 'recursive';
    'deinit': Flags := 'f|force all';
    'summary': Flags := 'cached files n|summary-limit= for-status';
    'set-branch': Flags := 'b|branch= d|default';
  else
    raise EPit.CreateError('usage: pit submodule [--quiet] [--cached] <command>');
  end;
  var Args := TArgs.Create(Words, 'q|quiet ' + Flags);
  Quiet := Quiet or Args.Has('quiet');
  Result := 0;
  case Verb of
    'status': Result := RunStatus(Context, Args, Quiet);
    'add': Result := RunAdd(Context, Args, Quiet);
    'init':
      InitModules(Context, ModulesOf(Context.Repo, Args.All), Length(Args.All) > 0, Quiet);
    'update': Result := RunUpdate(Context, Args, Quiet);
    'sync': SyncModules(Context, Args.All, Args.Has('recursive'), Quiet);
    'deinit': Result := RunDeinit(Context, Args, Quiet);
    'summary': Result := RunSummary(Context, Args);
    'set-url': Result := RunSetUrl(Context, Args, Quiet);
    'set-branch': Result := RunSetBranch(Context, Args);
    'absorbgitdirs': Result := RunAbsorb(Context, Args);
  end;
end;

{ For other commands }

function CloneSubmodules(const Context: TContext; const Options: TArray<string>): Integer;
begin
  Result := RunInside(
    Context,
    Context.Repo.WorkTree,
    ['submodule', 'update', '--init', '--recursive'] + Options
  );
end;

function WantsRecursion(const Repo: TRepo; const Given: string): Boolean;
begin
  if Given <> '' then
    Exit(Given <> 'no');
  Result := Repo.Config.GetBool('submodule.recurse', False);
end;

// Those the user has checked out
function PopulatedModules(const Repo: TRepo): TArray<TModuleEntry>;
begin
  var Found := TVec<TModuleEntry>.Create;
  var Modules := TSubmodules.Create(Repo);
  for var Entry in ModulesOf(Repo, []) do
  begin
    var Item: TSubmodule;
    if Modules.TryFind(Entry.Path, Item) and IsActive(Repo, Item) and
        IsPopulated(Repo, Entry.Path) then
      Found.Add(Entry);
  end;
  Result := Found.ToArray;
end;

function RecursionOption(const Args: TArgs): string;
begin
  if Args.Has('no-recurse-submodules') then
    Exit('no');
  Result := Args.Get('recurse-submodules');
  if (Result = '') and Args.Has('recurse-submodules') then
    Result := 'yes';
end;

// Forgets where the files of a repository below modules/ were, and of those in it
procedure Disconnect(const GitDir: string);
begin
  if IsFile(GitDir + '/config') then
    UnsetConfigValue(GitDir + '/config', 'core.worktree');
  // Names can have a slash
  var Pending := TVec<string>.Create;
  Pending.Add(GitDir + '/modules');
  while Pending.Count > 0 do
  begin
    var Folder := Pending.Pop;
    if not IsDirectory(Folder) then
      Continue;
    for var Entry in TFileSystem.Host.ListDirectory(Folder) do
      if LooksLikeGitDir(Folder + '/' + Entry.Name) then
        Disconnect(Folder + '/' + Entry.Name)
      else if Entry.Kind = TFileKind.fkDirectory then
        Pending.Add(Folder + '/' + Entry.Name);
  end;
end;

procedure PrepareSubmodules(const Repo: TRepo; const NewTree: TOid; Force: Boolean);
begin
  var Going: TArray<string> := [];
  var Wanted := TDictionary<string, TOid>.Create;
  var Blocked := '';
  try
    for var Item in FlattenTree(Repo.Objects, NewTree) do
      if Item.Mode = ModeSubmodule then
        Wanted.Add(Item.Path, Item.Id);
    for var Entry in PopulatedModules(Repo) do
    begin
      var Id: TOid;
      var Stays := Wanted.TryGetValue(Entry.Path, Id);
      if Stays and (Id = Entry.Id) then
        Continue;
      if not Stays then
        Going := Going + [Entry.Path];
      if Force then
        Continue;
      var State := ProbeSubmodule(Repo, Entry.Path, 'none', '');
      if State.IsModified or State.IsKnown and (State.Head <> Entry.Id) or
          not Stays and State.HasUntracked then
      begin
        Note('error: Submodule ''' + Entry.Path + ''' could not be updated.');
        Blocked := Blocked + #9 + Entry.Path + NewLine;
      end;
    end;
  finally
    Wanted.Free;
  end;
  if Blocked <> '' then
    raise EPit.CreateError('Cannot update submodule:'#10 + Blocked + 'Aborting');
  for var Path in Going do
  begin
    if IsDirectory(Repo.FullPath(Path) + '/.git') then
      AbsorbGitDir(Repo, Path);
    var GitDir := ReadGitFile(Repo.FullPath(Path) + '/.git');
    RemoveTree(Repo.FullPath(Path));
    MakeDirectories(Repo.FullPath(Path));
    Disconnect(GitDir);
  end;
end;

procedure MoveSubmodule(
  const Repo: TRepo;
  const Item: TSubmodule;
  const Path: string;
  const Id: TOid;
  Force: Boolean
);
begin
  var IsBack := False;
  if not IsPopulated(Repo, Path) then
  begin
    // One that was here before can come back without a clone
    if not IsDirectory(ModuleGitDir(Repo, Item.Name)) then
      Exit;
    ConnectSubmodule(Repo, Path, ModuleGitDir(Repo, Item.Name));
    IsBack := True;
  end;
  var Inner := OpenSubmodule(Repo, Path);
  var OldId := Inner.HeadCommit;
  if not Force and not IsBack and (OldId = Id) then
    Exit;
  if not Inner.Objects.Exists(Id) then
    raise EPit.CreateError('Submodule ''' + Path + ''' could not be updated.');
  var NewTree := Inner.Objects.ReadCommit(Id).Tree;
  PrepareSubmodules(Inner, NewTree, Force or IsBack);
  var Index := TIndex.Create(Inner.IndexPath, Inner.WorkTree, True);
  var Checkout := TCheckout.Create(Inner, Index);
  if Force or IsBack then
    Checkout.Force(NewTree)
  else
    Checkout.Move(Inner.HeadTree, NewTree);
  Index.Save;
  if (OldId <> Id) or (Inner.Refs.HeadBranch <> '') then
  begin
    Inner.Refs.SetDirect('HEAD', Id);
    Inner.Refs.LogOnly('HEAD', OldId, Id, '');
  end;
  MoveSubmodules(Inner, Force or IsBack);
end;

procedure MoveSubmodules(const Repo: TRepo; Force: Boolean);
begin
  var Modules := TSubmodules.Create(Repo);
  for var Entry in ModulesOf(Repo, []) do
  begin
    var Item: TSubmodule;
    if not Entry.IsUnmerged and Modules.TryFind(Entry.Path, Item) and IsActive(Repo, Item) then
      MoveSubmodule(Repo, Item, Entry.Path, Entry.Id, Force);
  end;
end;

procedure ForceSubmodule(const Repo: TRepo; const Path: string; const Id: TOid);
begin
  var Item: TSubmodule;
  if TSubmodules.Create(Repo).TryFind(Path, Item) and IsActive(Repo, Item) then
    MoveSubmodule(Repo, Item, Path, Id, True);
end;

// The commits that the submodules need for some commits of the superproject
function NeededCommits(
  const Repo: TRepo;
  const New, Known: TArray<TOid>
): TDictionary<string, TVec<TOid>>;
begin
  Result := TDictionary<string, TVec<TOid>>.Create;
  var Hidden: TArray<TOid> := [];
  for var Id in Known do
    if Repo.Objects.Exists(Id) then
      Hidden := Hidden + [Id];
  for var Commit in WalkCommits(Repo.Objects, New, Hidden, Default(TWalkOptions)) do
  begin
    var Before := EmptyTree;
    if Length(Commit.Parents) > 0 then
      Before := Repo.Objects.ReadCommit(Commit.Parents[0]).Tree;
    for var Change in DiffTrees(Repo.Objects, Before, Commit.Tree) do
    begin
      if Change.NewMode <> ModeSubmodule then
        Continue;
      var Ids: TVec<TOid>;
      if not Result.TryGetValue(Change.Path, Ids) then
      begin
        Ids := TVec<TOid>.Create;
        Result.Add(Change.Path, Ids);
      end;
      Ids.Add(Change.NewId);
    end;
  end;
end;

function FetchSubmodules(
  const Context: TContext;
  const Mode: string;
  const New, Known: TArray<TOid>;
  Quiet: Boolean
): Integer;
begin
  Result := 0;
  var Repo := Context.Repo;
  if (Mode = 'no') or Repo.Bare or not IsFile(Repo.FullPath(ModulesFile)) then
    Exit;
  var Modules := TSubmodules.Create(Repo);
  var Needed := NeededCommits(Repo, New, Known);
  try
    for var Entry in PopulatedModules(Repo) do
    begin
      var Item := ModuleAt(Modules, Entry.Path);
      var Wanted := Mode;
      if Wanted = '' then
        Wanted := Repo.Config.Get(
          'submodule.' + Item.Name + '.fetchrecursesubmodules',
          Item.FetchRecurse
        );
      if Wanted = '' then
        Wanted := Repo.Config.Get(
          'fetch.recursesubmodules',
          Repo.Config.Get('submodule.recurse', 'on-demand')
        );
      var IsWanted := False;
      if Wanted = 'on-demand' then
      begin
        var Ids: TVec<TOid>;
        if Needed.TryGetValue(Entry.Path, Ids) then
        begin
          var Inner := OpenSubmodule(Repo, Entry.Path);
          for var Id in Ids.ToArray do
            IsWanted := IsWanted or not Inner.Objects.Exists(Id);
        end;
      end
      else if not ParseConfigBool(Wanted, IsWanted) then
        raise EPit.CreateFmt('bad recurse-submodules argument: %s', [Wanted]);
      if not IsWanted then
        Continue;
      if not Quiet then
        Note('Fetching submodule ' + Entry.Shown);
      var Args: TArray<string> := ['fetch'];
      if Quiet then
        Args := Args + ['--quiet'];
      if Mode <> '' then
        Args := Args + ['--recurse-submodules=' + Mode];
      if RunInside(Context, Repo.FullPath(Entry.Path), Args, Entry.Shown + '/') <> 0 then
      begin
        Note('Errors during submodule fetch:'#10#9 + Entry.Path);
        Result := 1;
      end;
    end;
  finally
    Needed.Free;
  end;
end;

procedure PushSubmodules(
  const Context: TContext;
  const Mode: string;
  const New, Known: TArray<TOid>;
  const Remote: string;
  Quiet: Boolean
);
begin
  var Repo := Context.Repo;
  if (Mode = 'no') or (Mode = '') or Repo.Bare then
    Exit;
  if (Mode <> 'check') and (Mode <> 'on-demand') and (Mode <> 'only') then
    raise EPit.CreateFmt('bad recurse-submodules argument: %s', [Mode]);
  var Missing: TArray<string> := [];
  var Needed := NeededCommits(Repo, New, Known);
  try
    for var Entry in PopulatedModules(Repo) do
    begin
      var Ids: TVec<TOid>;
      if not Needed.TryGetValue(Entry.Path, Ids) then
        Continue;
      var Inner := OpenSubmodule(Repo, Entry.Path);
      var Tips: TArray<TOid> := [];
      var Remotes: TArray<TOid> := [];
      for var Item in Inner.Refs.List do
      begin
        var Id: TOid;
        if not Inner.Objects.TryPeel(Item.Id, TObjectKind.Commit, Id) then
          Continue;
        Tips := Tips + [Id];
        if Item.Name.StartsWith('refs/remotes/') then
          Remotes := Remotes + [Id];
      end;
      if not Inner.HeadCommit.IsZero then
        Tips := Tips + [Inner.HeadCommit];
      if Length(Remotes) = 0 then
        Continue;
      // Nothing can be said about commits that no reference there leads to
      var IsKnown := True;
      for var Id in Ids.ToArray do
        IsKnown := IsKnown and Inner.Objects.Exists(Id);
      IsKnown := IsKnown and
          (Length(WalkCommits(Inner.Objects, Ids.ToArray, Tips, Default(TWalkOptions))) = 0);
      if IsKnown and
          (Length(WalkCommits(Inner.Objects, Ids.ToArray, Remotes, Default(TWalkOptions))) > 0) then
        Missing := Missing + [Entry.Path];
    end;
  finally
    Needed.Free;
  end;
  if Length(Missing) = 0 then
    Exit;
  if Mode = 'check' then
  begin
    Note(
      'The following submodule paths contain changes that can'#10'not be found on any remote:'#10 +
          '  ' + string.Join(#10'  ', Missing) +
          #10#10'Please try'#10#10#9'git push --recurse-submodules=on-demand'#10#10 +
          'or cd to the path and use'#10#10#9'git push'#10#10'to push them to a remote.'#10
    );
    raise EPit.Create('Aborting.');
  end;
  for var Path in Missing do
  begin
    if not Quiet then
      Note('Pushing submodule ''' + Path + '''');
    var Args: TArray<string> := ['push', '--recurse-submodules=' + Mode];
    if Quiet then
      Args := Args + ['--quiet'];
    if RunInside(Context, Repo.FullPath(Path), Args) <> 0 then
    begin
      Note('Unable to push submodule ''' + Path + '''');
      raise EPit.Create('failed to push all needed submodules');
    end;
  end;
end;

var
  Current: TContext;

function Join(
  const Path: string;
  const Base, Ours, Theirs: TOid;
  out Joined: TOid;
  out Text: string
): Boolean;
begin
  Joined := TOid.Zero;
  Text := '';
  if (Current = nil) or not IsPopulated(Current.Repo, Path) then
    Exit(False);
  var Objects := OpenSubmodule(Current.Repo, Path).Objects;
  if Base.IsZero or not Objects.Exists(Base) or not Objects.Exists(Ours) or
      not Objects.Exists(Theirs) or not IsAncestor(Objects, Base, Ours) or
      not IsAncestor(Objects, Base, Theirs) then
    Exit(False);
  if IsAncestor(Objects, Ours, Theirs) then
    Joined := Theirs
  else if IsAncestor(Objects, Theirs, Ours) then
    Joined := Ours
  else
    Exit(False);
  Text := 'Note: Fast-forwarding submodule ' + Path + ' to ' + Joined.ToHex;
  Result := True;
end;

procedure KnowSubmodules(const Context: TContext);
begin
  Current := Context;
  JoinSubmodules := Join;
  ShowModules := ShowInStatus;
end;

procedure RegisterSubmoduleCommands;
begin
  RegisterCommand('submodule', 'Have other repositories in the work tree', RunSubmodule);
end;

end.
