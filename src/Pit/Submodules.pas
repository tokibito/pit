unit Pit.Submodules;

// Repositories inside of the work tree (gitsubmodules, gitmodules): what .gitmodules says about
// them, how their files stand, and how their changes are shown.

interface

uses
  Pit.Base,
  Pit.Changes,
  Pit.Config,
  Pit.Index,
  Pit.Oid,
  Pit.Repo,
  Pit.WorkTree;

type
  TSubmodule = record
    Name: string;
    Path: string;
    Url: string;
    Branch: string;
    Update: string;
    Ignore: string;
    Shallow: string;
    FetchRecurse: string;
  end;

  TSubmodules = class(TRefObject)
  private
    FItems: TArray<TSubmodule>;
  public
    // Reads .gitmodules of the work tree, or of the index when there is none
    constructor Create(const Repo: TRepo);
    function TryFind(const Path: string; out Item: TSubmodule): Boolean;
    property Items: TArray<TSubmodule> read FItems;
  end;

const
  ModulesFile = '.gitmodules';

// Names become directories below modules/, so they may not lead out of there
function IsSafeSubmoduleName(const Name: string): Boolean;
// What is wrong with the text of a .gitmodules file, as `gitmodulesName: ...` for fsck
function ProblemsOfModules(const Text: string): TArray<string>;
// Whether a value could be taken for an option by a program it is given to
function LooksLikeOption(const Text: string): Boolean;
// The URL with ./ and ../ resolved from the one of the superproject
function ResolveSubmoduleUrl(const Repo: TRepo; const Url: string): string;
// Whether the user is interested in the submodule: its own setting, `submodule.active`, or a URL
function IsActive(const Repo: TRepo; const Item: TSubmodule): Boolean;
// Whether there is a repository in the directory of the submodule
function IsPopulated(const Repo: TRepo; const Path: string): Boolean;
// The repository in it. It has to have the same object format, or this raises
function OpenSubmodule(const Repo: TRepo; const Path: string): TRepo;
// The commit that is checked out there
function TrySubmoduleHead(const Repo: TRepo; const Path: string; out Id: TOid): Boolean;
// The name of a commit as `submodule status` shows it, such as heads/main, or an empty string
function NameOfCommit(const Repo: TRepo; const Id: TOid): string;
// Points the `.git` file and core.worktree at each other
procedure ConnectSubmodule(const Repo: TRepo; const Path, GitDir: string);
// Moves the repository of a submodule below modules/ and says so
procedure AbsorbGitDir(const Repo: TRepo; const Path: string; const Shown: string = '');
// Raises when .gitmodules has changes that are not in the index
procedure CheckModulesStaged(const Repo: TRepo; const Index: TIndex; const Tree: TWorkTree);
// Take a removed or renamed submodule out of .gitmodules and put the result into the index
procedure RemoveModuleSection(const Repo: TRepo; const Index: TIndex; const Path: string);
procedure RenameModulePath(const Repo: TRepo; const Index: TIndex; const OldPath, Path: string);

type
  TLogPair = record
    // How many commits are only on the new side and only on the old one
    Lines: TArray<string>;
    // `..`, or `...` when the old one is not below the new one
    Range: string;
    Rewind: Boolean;
    Problem: string;
  end;

// The commits between two states of a submodule by their first parents, `  > ` for new ones
function CompareSubmodule(
  const Repo: TRepo;
  const Path: string;
  const OldId, NewId: TOid
): TLogPair;

implementation

uses
  Pit.Files,
  Pit.History,
  Pit.Objects,
  Pit.Output,
  Pit.Pack,
  Pit.Patch,
  Pit.PathSpec,
  Pit.Platform,
  Pit.Refs,
  Pit.Revisions,
  Pit.Status,
  Pit.Urls,
  Pit.Worktrees,
  System.Generics.Collections,
  System.Math,
  System.SysUtils;

function IsSafeSubmoduleName(const Name: string): Boolean;
begin
  if Name = '' then
    Exit(False);
  for var Part in Name.Replace('\', '/').Split(['/']) do
    if Part = '..' then
      Exit(False);
  Result := True;
end;

// Without a host or with a line break the answer of a credential helper could be for another one
function IsSafeUrl(const Url: string): Boolean;
begin
  if LooksLikeOption(Url) then
    Exit(False);
  if Url.StartsWith('./') or Url.StartsWith('../') then
  begin
    var Rest := Url;
    var IsAbove := False;
    while Rest.StartsWith('./') or Rest.StartsWith('../') do
    begin
      IsAbove := IsAbove or Rest.StartsWith('../');
      Rest := Rest.Substring(Rest.IndexOf('/') + 1);
    end;
    if IsAbove and (Rest.StartsWith(':') or Rest.StartsWith('/')) then
      Exit(False);
    Exit(not PercentDecode(Url).Contains(#10));
  end;
  var Scheme := Url.Substring(0, Max(Url.IndexOf('://'), 0)).ToLower;
  if (Scheme <> 'http') and (Scheme <> 'https') and (Scheme <> 'ftp') and (Scheme <> 'ftps') then
    Exit(True);
  var Parsed: TUrl;
  Result := TUrl.TryParse(Url, Parsed) and (Parsed.Host <> '') and
      not PercentDecode(Url).Contains(#10);
end;

function ProblemsOfModules(const Text: string): TArray<string>;
begin
  Result := [];
  var Given := TConfig.Create;
  try
    Given.LoadText(Text, ModulesFile);
  except
    on EPit do
      Exit(['gitmodulesParse: could not parse gitmodules blob']);
  end;
  for var Entry in Given.Entries do
  begin
    var Dot := Entry.Key.LastIndexOf('.');
    if not Entry.Key.StartsWith('submodule.') or (Dot < Length('submodule.')) then
      Continue;
    var Name := Entry.Key.Substring(Length('submodule.'), Dot - Length('submodule.'));
    if not IsSafeSubmoduleName(Name) then
      Result := Result + ['gitmodulesName: disallowed submodule name: ' + Name];
    case Entry.Key.Substring(Dot + 1) of
      'url':
        if not IsSafeUrl(Entry.Value) then
          Result := Result + ['gitmodulesUrl: disallowed submodule url: ' + Entry.Value];
      'path':
        if LooksLikeOption(Entry.Value) then
          Result := Result + ['gitmodulesPath: disallowed submodule path: ' + Entry.Value];
      'update':
        if Entry.Value.StartsWith('!') then
          Result := Result +
              ['gitmodulesUpdate: disallowed submodule update setting: ' + Entry.Value];
    end;
  end;
end;

function LooksLikeOption(const Text: string): Boolean;
begin
  Result := Text.StartsWith('-');
end;

constructor TSubmodules.Create(const Repo: TRepo);
begin
  inherited Create;
  FItems := [];
  var Text := '';
  var Path := Repo.FullPath(ModulesFile);
  var State := StateOf(Path);
  // A link could lead anywhere
  if (Repo.WorkTree <> '') and State.Exists and (State.Kind = TFileKind.fkFile) then
    Text := ReadText(Path)
  else if not State.Exists and IsFile(Repo.IndexPath) then
  begin
    var Entry: TIndexEntry;
    if TIndex.Create(Repo.IndexPath, Repo.WorkTree).TryGet(ModulesFile, Entry) and
        (Entry.Mode <> ModeLink) then
      Text := TextOf(Repo.Objects.ReadBlob(Entry.Id));
  end;
  if Text = '' then
    Exit;
  var Config := TConfig.Create;
  Config.LoadText(Text, ModulesFile);
  for var Name in Config.Subsections('submodule') do
  begin
    if not IsSafeSubmoduleName(Name) then
    begin
      Note('warning: ignoring suspicious submodule name: ' + Name);
      Continue;
    end;
    var Item := Default(TSubmodule);
    var Prefix := 'submodule.' + Name + '.';
    Item.Name := Name;
    Item.Path := Config.Get(Prefix + 'path');
    Item.Url := Config.Get(Prefix + 'url');
    Item.Branch := Config.Get(Prefix + 'branch');
    Item.Update := Config.Get(Prefix + 'update');
    Item.Ignore := Config.Get(Prefix + 'ignore');
    Item.Shallow := Config.Get(Prefix + 'shallow');
    Item.FetchRecurse := Config.Get(Prefix + 'fetchrecursesubmodules');
    if LooksLikeOption(Item.Path) then
    begin
      Note(
        'warning: ignoring ''' + Prefix + 'path'' which may be interpreted as a command-line ' +
            'option: ' + Item.Path
      );
      Continue;
    end;
    if LooksLikeOption(Item.Url) then
    begin
      Note(
        'warning: ignoring ''' + Prefix + 'url'' which may be interpreted as a command-line ' +
            'option: ' + Item.Url
      );
      Item.Url := '';
    end;
    // A repository of others may not say which programs run here
    if Item.Update.StartsWith('!') then
      raise EPit.CreateFmt('invalid value for ''%supdate''', [Prefix]);
    FItems := FItems + [Item];
  end;
end;

function TSubmodules.TryFind(const Path: string; out Item: TSubmodule): Boolean;
begin
  Item := Default(TSubmodule);
  for var Known in FItems do
    if Known.Path = Path then
    begin
      Item := Known;
      Exit(True);
    end;
  Result := False;
end;

{ URLs }

function IsRelativeUrl(const Url: string): Boolean;
begin
  Result := Url.StartsWith('./') or Url.StartsWith('../');
end;

function ResolveSubmoduleUrl(const Repo: TRepo; const Url: string): string;
begin
  if not IsRelativeUrl(Url) then
    Exit(Url);
  var Remote := '';
  if Repo.Refs.HeadBranch <> '' then
    Remote := Repo.Config.Get('branch.' + ShortRefName(Repo.Refs.HeadBranch) + '.remote');
  if (Remote = '') or (Remote = '.') then
    Remote := 'origin';
  var Base := Repo.Config.Get('remote.' + Remote + '.url', Repo.WorkTree);
  while (Length(Base) > 1) and Base.EndsWith('/') do
    Base := Base.Substring(0, Length(Base) - 1);
  // A relative path of the superproject stays one
  var IsLocal := not Base.Contains(':') and not IsRooted(Base);
  if IsLocal and not IsRelativeUrl(Base) then
    Base := './' + Base;
  var Rest := Url;
  var Separator := '/';
  while True do
  begin
    if Rest.StartsWith('./') then
    begin
      Rest := Rest.Substring(2);
      Continue;
    end;
    if not Rest.StartsWith('../') then
      Break;
    Rest := Rest.Substring(3);
    var Cut := Base.LastIndexOf('/');
    if Cut < 0 then
    begin
      // `host:path` of ssh
      Cut := Base.LastIndexOf(':');
      Separator := ':';
      if Cut < 0 then
        raise EPit.CreateFmt('cannot strip one component off url ''%s''', [Base]);
    end;
    Base := Base.Substring(0, Cut);
  end;
  Result := Base + Separator + Rest;
  if Result.EndsWith('/') then
    Result := Result.Substring(0, Length(Result) - 1);
  if IsLocal and Result.StartsWith('./') then
    Result := Result.Substring(2);
end;

function IsActive(const Repo: TRepo; const Item: TSubmodule): Boolean;
begin
  var Key := 'submodule.' + Item.Name + '.active';
  var Value: string;
  if Repo.Config.TryGet(Key, Value) then
    Exit(Repo.Config.GetBool(Key, False));
  var Patterns := Repo.Config.GetAll('submodule.active');
  if Length(Patterns) > 0 then
  begin
    // From the top, wherever the command runs
    var Rooted: TArray<string> := [];
    for var Pattern in Patterns do
      if Pattern.StartsWith(':') then
        Rooted := Rooted + [Pattern]
      else if (Pattern = '.') or (Pattern = './') then
        Exit(True)
      else
        Rooted := Rooted + [':/' + Pattern];
    Exit(TPathSpec.Create(Repo, Rooted).Matches(Item.Path));
  end;
  Result := Repo.Config.TryGet('submodule.' + Item.Name + '.url', Value);
end;

{ Their repositories }

function IsPopulated(const Repo: TRepo; const Path: string): Boolean;
begin
  try
    Result := ReadGitFile(Repo.FullPath(Path) + '/.git') <> '';
  except
    on EPit do
      Result := False;
  end;
end;

function OpenSubmodule(const Repo: TRepo; const Path: string): TRepo;
begin
  var Full := Repo.FullPath(Path);
  var GitDir := ReadGitFile(Full + '/.git');
  if GitDir = '' then
    raise EPit.CreateFmt('no submodule repository found in ''%s''', [Path]);
  Result := TRepo.Create(GitDir, Full, '', []);
end;

function TrySubmoduleHead(const Repo: TRepo; const Path: string; out Id: TOid): Boolean;
begin
  Id := TOid.Zero;
  if not IsPopulated(Repo, Path) then
    Exit(False);
  try
    Id := OpenSubmodule(Repo, Path).HeadCommit;
  except
    // One with other object names cannot be recorded here
    on EPit do
      Exit(False);
  end;
  Result := not Id.IsZero;
end;

procedure ConnectSubmodule(const Repo: TRepo; const Path, GitDir: string);
begin
  var Full := Repo.FullPath(Path);
  MakeDirectories(Full);
  WriteText(Full + '/.git', 'gitdir: ' + RelativePath(Full, GitDir) + NewLine);
  // A repository with settings for each work tree keeps this one there
  var ConfigPath := GitDir + '/config';
  if IsFile(GitDir + '/config.worktree') then
    ConfigPath := GitDir + '/config.worktree';
  SetConfigValue(ConfigPath, 'core.worktree', RelativePath(GitDir, Full));
end;

procedure AbsorbGitDir(const Repo: TRepo; const Path, Shown: string);
begin
  var Item: TSubmodule;
  if not TSubmodules.Create(Repo).TryFind(Path, Item) then
    raise EPit.CreateFmt('could not lookup name for submodule ''%s''', [Path]);
  var OldDir := Repo.FullPath(Path) + '/.git';
  var NewDir := Repo.GitPath('modules/' + Item.Name);
  if StateOf(NewDir).Exists then
    raise EPit.CreateFmt('could not migrate git directory from ''%s'' to ''%s''', [OldDir, NewDir]);
  if IsDirectory(OldDir + '/worktrees') then
    raise EPit.CreateFmt(
      'relocate_gitdir for submodule ''%s'' with more than one worktree not supported',
      [Path]
    );
  var Name := Shown;
  if Name = '' then
    Name := Path;
  Note(
    'Migrating git directory of ''' + Name + ''' from'#10'''' + OldDir + ''' to'#10'''' + NewDir +
        ''''
  );
  MakeDirectories(ParentOf(NewDir));
  TFileSystem.Host.Rename(OldDir, NewDir);
  ConnectSubmodule(Repo, Path, NewDir);
end;

procedure CheckModulesStaged(const Repo: TRepo; const Index: TIndex; const Tree: TWorkTree);
begin
  var Entry: TIndexEntry;
  if not Index.TryGet(ModulesFile, Entry) then
    Exit;
  var NewMode: Integer;
  var NewId: TOid;
  var Refreshed: Boolean;
  if not (Tree.Check(Index, Entry, NewMode, NewId, Refreshed) in
      [TWorkState.Same, TWorkState.Deleted]) then
    raise EPit.Create('please stage your changes to .gitmodules or stash them to proceed');
end;

procedure RemoveModuleSection(const Repo: TRepo; const Index: TIndex; const Path: string);
begin
  var Item: TSubmodule;
  if not IsFile(Repo.FullPath(ModulesFile)) then
    Exit;
  if not TSubmodules.Create(Repo).TryFind(Path, Item) then
  begin
    Note('warning: Could not find section in .gitmodules where path=' + Path);
    Exit;
  end;
  var Tree := TWorkTree.Create(Repo);
  CheckModulesStaged(Repo, Index, Tree);
  RemoveConfigSection(Repo.FullPath(ModulesFile), 'submodule.' + Item.Name);
  Index.Put(Tree.StoreFile(ModulesFile));
end;

procedure RenameModulePath(const Repo: TRepo; const Index: TIndex; const OldPath, Path: string);
begin
  var GitDir := '';
  if IsFile(Repo.FullPath(Path) + '/.git') then
  begin
    // The file has a path relative to the old place
    var Text := ReadText(Repo.FullPath(Path) + '/.git').Trim;
    if Text.StartsWith('gitdir: ') then
      GitDir := AbsolutePath(JoinPath(Repo.FullPath(OldPath), SlashPath(Text.Substring(8))));
    if LooksLikeGitDir(GitDir) then
      ConnectSubmodule(Repo, Path, GitDir);
  end;
  if not IsFile(Repo.FullPath(ModulesFile)) then
    Exit;
  var Item: TSubmodule;
  if not TSubmodules.Create(Repo).TryFind(OldPath, Item) then
  begin
    Note('warning: Could not find section in .gitmodules where path=' + OldPath);
    Exit;
  end;
  SetConfigValue(Repo.FullPath(ModulesFile), 'submodule.' + Item.Name + '.path', Path);
  Index.Put(TWorkTree.Create(Repo).StoreFile(ModulesFile));
end;

{ How their files stand }

// Which changes in it do not count: none, untracked, dirty or all
function IgnoreFor(const Repo: TRepo; const Path, Given, Default_: string): string;
begin
  Result := Given;
  if Result <> '' then
    Exit;
  var Item: TSubmodule;
  if TSubmodules.Create(Repo).TryFind(Path, Item) then
    Result := Repo.Config.Get('submodule.' + Item.Name + '.ignore', Item.Ignore);
  if Result = '' then
    Result := Repo.Config.Get('diff.ignoresubmodules', Default_);
end;

function Probe(const Repo: TRepo; const Path, Given, Default_: string): TSubmoduleState;
begin
  Result := Default(TSubmoduleState);
  if not IsPopulated(Repo, Path) then
    Exit;
  var Ignore := IgnoreFor(Repo, Path, Given, Default_);
  case Ignore of
    'none', 'untracked', 'dirty', 'all': ;
  else
    raise EPit.CreateFmt('bad --ignore-submodules argument: %s', [Ignore]);
  end;
  if Ignore = 'all' then
    Exit;
  try
    var Inner := OpenSubmodule(Repo, Path);
    Result.Head := Inner.HeadCommit;
    // Before its first commit there is nothing to compare with
    if Result.Head.IsZero then
      Exit;
    Result.IsKnown := True;
    if Ignore = 'dirty' then
      Exit;
    var Status := TStatus.Create(
      Inner,
      nil,
      Ignore = 'none',
      TUntrackedMode.Normal,
      False,
      nil,
      Ignore
    );
    Result.HasUntracked := Length(Status.Untracked) > 0;
    Result.IsModified := Length(Status.Staged) + Length(Status.Unmerged) > 0;
    for var Change in Status.Unstaged do
      // New files in a submodule of the submodule are new files here too
      if Change.Dirt = DirtUntracked then
        Result.HasUntracked := True
      else
        Result.IsModified := True;
  except
    on E: EPit do
      if E.Message.StartsWith('mismatched algorithms') then
      begin
        Result.IsKnown := True;
        Result.Head := TOid.Zero;
      end
      else
        raise;
  end;
end;

{ Names of commits }

type
  TNamedCommit = record
    Name: string;
    // 2 for an annotated tag, 1 for another tag, 0 for the rest
    Rank: Integer;
  end;

// The nearest name before the commit, as `describe` gives it
function Describe(const Repo: TRepo; const Id: TOid; MinRank: Integer; AllRefs: Boolean): string;
const
  MaxCandidates = 10;
begin
  Result := '';
  var Names := TDictionary<TOid, TNamedCommit>.Create;
  var Flags := TDictionary<TOid, Integer>.Create;
  try
    for var Ref in Repo.Refs.List do
    begin
      var IsTag := Ref.Name.StartsWith('refs/tags/');
      if not IsTag and not AllRefs then
        Continue;
      var Target: TOid;
      if not Repo.Objects.TryPeel(Ref.Id, TObjectKind.Commit, Target) then
        Continue;
      var Item := Default(TNamedCommit);
      if AllRefs then
        Item.Name := Ref.Name.Substring(5)
      else
        Item.Name := ShortRefName(Ref.Name);
      if IsTag then
        Item.Rank := 1 + Ord(Ref.Id <> Target);
      var Known: TNamedCommit;
      if (Item.Rank < MinRank) or
          Names.TryGetValue(Target, Known) and (Known.Rank >= Item.Rank) then
        Continue;
      Names.AddOrSetValue(Target, Item);
    end;
    if Names.Count = 0 then
      Exit;
    var Exact: TNamedCommit;
    if Names.TryGetValue(Id, Exact) then
      Exit(Exact.Name);

    // Counts for each candidate the commits that it does not have
    var Queue := TCommitQueue.Create;
    var Candidates: TArray<string> := [];
    var Depths: TArray<Integer> := [];
    var Seen := 0;
    Queue.Push(Repo.Objects.ReadCommit(Id));
    Flags.Add(Id, 0);
    while Queue.Count > 0 do
    begin
      var Commit := Queue.Pop;
      var Bits := Flags[Commit.Id];
      Inc(Seen);
      var Item: TNamedCommit;
      if (Length(Candidates) < MaxCandidates) and Names.TryGetValue(Commit.Id, Item) then
      begin
        Bits := Bits or (1 shl Length(Candidates));
        Candidates := Candidates + [Item.Name];
        Depths := Depths + [Seen - 1];
      end;
      for var I := 0 to High(Candidates) do
        if Bits and (1 shl I) = 0 then
          Depths[I] := Depths[I] + 1;
      Flags[Commit.Id] := Bits;
      // Below all candidates nothing changes any more
      if (Length(Candidates) > 0) and (Bits = 1 shl Length(Candidates) - 1) and
          ((Length(Candidates) = MaxCandidates) or (Queue.Count = 0)) then
        Break;
      for var Parent in Commit.Parents do
      begin
        var Old: Integer;
        if Flags.TryGetValue(Parent, Old) then
          Flags[Parent] := Old or Bits
        else
        begin
          Flags.Add(Parent, Bits);
          Queue.Push(Repo.Objects.ReadCommit(Parent));
        end;
      end;
    end;
    if Length(Candidates) = 0 then
      Exit;
    var Best := 0;
    for var I := 1 to High(Candidates) do
      if Depths[I] < Depths[Best] then
        Best := I;
    Result := Candidates[Best] + '-' + Depths[Best].ToString + '-g' + Repo.Objects.Abbreviate(Id);
  finally
    Names.Free;
    Flags.Free;
  end;
end;

type
  TNameStep = record
    Base: string;
    Generation: Integer;
    Distance: Integer;
  end;

// The tag after the commit with the way back to it, such as v1~2
function DescribeContains(const Repo: TRepo; const Id: TOid): string;
const
  MergeWeight = 65535;
begin
  Result := '';
  var Names := TDictionary<TOid, TNameStep>.Create;
  try
    for var Ref in Repo.Refs.List('refs/tags/') do
    begin
      var Target: TOid;
      if not Repo.Objects.TryPeel(Ref.Id, TObjectKind.Commit, Target) or
          not IsAncestor(Repo.Objects, Id, Target) then
        Continue;
      var Start := Default(TNameStep);
      Start.Base := ShortRefName(Ref.Name);
      var Pending := TVec<TOid>.Create;
      var Known: TNameStep;
      if Names.TryGetValue(Target, Known) and (Known.Distance <= 0) then
        Continue;
      Names.AddOrSetValue(Target, Start);
      Pending.Add(Target);
      while Pending.Count > 0 do
      begin
        var Current := Pending.Pop;
        var Step := Names[Current];
        var Parents := Repo.Objects.ReadCommit(Current).Parents;
        for var I := 0 to High(Parents) do
        begin
          var Next := Step;
          if I = 0 then
          begin
            Inc(Next.Generation);
            Inc(Next.Distance);
          end
          else
          begin
            if Step.Generation > 0 then
              Next.Base := Step.Base + '~' + Step.Generation.ToString;
            Next.Base := Next.Base + '^' + (I + 1).ToString;
            Next.Generation := 0;
            Inc(Next.Distance, MergeWeight);
          end;
          if Names.TryGetValue(Parents[I], Known) and (Known.Distance <= Next.Distance) then
            Continue;
          Names.AddOrSetValue(Parents[I], Next);
          Pending.Add(Parents[I]);
        end;
      end;
    end;
    var Found: TNameStep;
    if not Names.TryGetValue(Id, Found) then
      Exit;
    Result := Found.Base;
    if Found.Generation > 0 then
      Result := Result + '~' + Found.Generation.ToString;
  finally
    Names.Free;
  end;
end;

function NameOfCommit(const Repo: TRepo; const Id: TOid): string;
begin
  if not Repo.Objects.Exists(Id) then
    Exit('');
  Result := Describe(Repo, Id, 2, False);
  if Result = '' then
    Result := Describe(Repo, Id, 1, False);
  if Result = '' then
    Result := DescribeContains(Repo, Id);
  if Result = '' then
    Result := Describe(Repo, Id, 0, True);
  if Result = '' then
    Result := Repo.Objects.Abbreviate(Id);
end;

{ Showing changes }

function CompareSubmodule(
  const Repo: TRepo;
  const Path: string;
  const OldId, NewId: TOid
): TLogPair;
begin
  Result := Default(TLogPair);
  Result.Lines := [];
  Result.Range := '...';
  if OldId.IsZero then
    Result.Problem := '(new submodule)'
  else if NewId.IsZero then
    Result.Problem := '(submodule deleted)';
  if Result.Problem <> '' then
    Exit;
  if not IsPopulated(Repo, Path) then
  begin
    Result.Problem := '(commits not present)';
    Exit;
  end;
  var Inner: TRepo := nil;
  try
    Inner := OpenSubmodule(Repo, Path);
  except
    on EPit do
    begin
      Result.Problem := '(commits not present)';
      Exit;
    end;
  end;
  if not Inner.Objects.Exists(OldId) or not Inner.Objects.Exists(NewId) then
  begin
    Result.Problem := '(commits not present)';
    Exit;
  end;
  var IsForward := IsAncestor(Inner.Objects, OldId, NewId);
  Result.Rewind := not IsForward and IsAncestor(Inner.Objects, NewId, OldId);
  if IsForward or Result.Rewind then
    Result.Range := '..';
  // Both sides together in the order of their dates, along the first parents
  var Hidden := MergeBases(Inner.Objects, OldId, NewId);
  var Options := Default(TWalkOptions);
  Options.FirstParent := True;
  var New := THashSet<TOid>.Create;
  try
    for var Commit in WalkCommits(Inner.Objects, [NewId], Hidden, Options) do
      New.Add(Commit.Id);
    for var Commit in WalkCommits(Inner.Objects, [OldId, NewId], Hidden, Options) do
      if New.Contains(Commit.Id) then
        Result.Lines := Result.Lines + ['  > ' + Commit.Subject]
      else
        Result.Lines := Result.Lines + ['  < ' + Commit.Subject];
  finally
    New.Free;
  end;
end;

// The tracked files as they are in the work tree
function FilesNow(const Index: TIndex; const Tree: TWorkTree): TArray<TFileEntry>;
begin
  var Changed := TDictionary<string, TChange>.Create;
  var Files := TVec<TFileEntry>.Create;
  try
    for var Change in Tree.Changes(Index, nil, False) do
      Changed.AddOrSetValue(Change.Path, Change);
    for var Entry in IndexFiles(Index) do
    begin
      var Item := Entry;
      var Change: TChange;
      if Changed.TryGetValue(Item.Path, Change) then
      begin
        if Change.Status = 'D' then
          Continue;
        Item.Mode := Change.NewMode;
        Item.Id := Change.NewId;
      end;
      Files.Add(Item);
    end;
  finally
    Changed.Free;
  end;
  Result := Files.ToArray;
end;

procedure ShowSubmoduleChange(
  const Repo: TRepo;
  const Change: TChange;
  const Options: TShowOptions
);
begin
  var OldId := Change.OldId;
  var NewId := Change.NewId;
  if Change.OldMode <> ModeSubmodule then
    OldId := TOid.Zero;
  if Change.NewMode <> ModeSubmodule then
    NewId := TOid.Zero;
  var Path := Change.OldPath;
  if (Change.Dirt and DirtUntracked) <> 0 then
    EmitLine('Submodule ' + Path + ' contains untracked content');
  if (Change.Dirt and DirtModified) <> 0 then
    EmitLine('Submodule ' + Path + ' contains modified content');
  var IsSame := OldId = NewId;
  if IsSame and (Change.Dirt <> 0) and (Options.Submodule = 'log') then
    Exit;
  var Pair := CompareSubmodule(Repo, Path, OldId, NewId);
  if not IsSame or (Change.Dirt = 0) then
  begin
    var Line := 'Submodule ' + Path + ' ' + Repo.Objects.Abbreviate(OldId) + Pair.Range +
        Repo.Objects.Abbreviate(NewId);
    if Pair.Problem <> '' then
      Line := Line + ' ' + Pair.Problem
    else if Pair.Rewind then
      Line := Line + ' (rewind):'
    else
      Line := Line + ':';
    EmitLine(Line);
  end;
  if Options.Submodule = 'log' then
  begin
    for var Line in Pair.Lines do
      EmitLine(Line);
    Exit;
  end;
  // The files of the submodule, with its path in front of theirs
  if (Pair.Problem = '(commits not present)') or not IsPopulated(Repo, Path) then
    Exit;
  var Inner := OpenSubmodule(Repo, Path);
  var OldTree := EmptyTree;
  var NewTree := EmptyTree;
  if not OldId.IsZero and Inner.Objects.Exists(OldId) then
    OldTree := Inner.Objects.ReadCommit(OldId).Tree;
  if not NewId.IsZero and Inner.Objects.Exists(NewId) then
    NewTree := Inner.Objects.ReadCommit(NewId).Tree;
  var Changes := DiffTrees(Inner.Objects, OldTree, NewTree);
  var Reader: TContentReader := nil;
  if (Change.Dirt and DirtModified) <> 0 then
  begin
    var Tree := TWorkTree.Create(Inner);
    var Index := TIndex.Create(Inner.IndexPath, Inner.WorkTree);
    Changes := DiffFiles(FlattenTree(Inner.Objects, OldTree), FilesNow(Index, Tree));
    Reader :=
        function(const Item: TChange): TBytes
        begin
          Result := Tree.ReadContents(Item.Path, StateOf(Inner.FullPath(Item.Path)));
        end;
  end;
  var Lower := Options;
  Lower.OldPrefix := Options.OldPrefix + Path + '/';
  Lower.NewPrefix := Options.NewPrefix + Path + '/';
  Changes := DetectRenames(Inner.Objects, Changes, DefaultRenameScore, True, nil, Reader);
  Pit.Patch.ShowChanges(Inner, Changes, Lower, Reader);
end;

initialization
  ProbeSubmodule := Probe;
  ShowSubmodule := ShowSubmoduleChange;
end.
