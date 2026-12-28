unit Pit.Worktrees;

// The work trees of a repository (git-worktree, gitrepository-layout): which there are, what they
// have checked out, and which branches they need.

interface

uses
  Pit.Base,
  Pit.Oid,
  Pit.Repo;

type
  TWorktreeInfo = record
    // Its directory below worktrees/, or empty for the main one
    Id: string;
    // Where its files are; for a bare repository the repository
    Path: string;
    GitDir: string;
    Head: TOid;
    // The full name of the branch, or empty when HEAD is detached
    Branch: string;
    IsBare: Boolean;
    IsCurrent: Boolean;
    IsLocked: Boolean;
    LockReason: string;
    // Why `worktree prune` would remove it, or empty
    PruneReason: string;
    function IsMain: Boolean;
    // The name of a reference as seen from the current work tree
    function RefName(const Name: string): string;
  end;

// The main one first, the others in the order of their paths. Expire is the time in seconds up to
// which a missing one is not mentioned; without it every missing one is.
function ListWorktrees(const Repo: TRepo; const Expire: Int64 = High(Int64)): TArray<TWorktreeInfo>;
// Forgets the work trees whose files are gone
procedure PruneWorktrees(const Repo: TRepo; const Expire: Int64; Show, DryRun: Boolean);
// A path as it is written from a directory, with `..` where needed; `.` for the directory itself
function RelativePath(const Directory, Path: string): string;
// The work tree in which the one of the repository is a submodule, or an empty string
function SuperprojectOf(const Repo: TRepo): string;
// Seconds since 1970 for a limit such as `now`, `never`, `3.months.ago` or a date
function ExpiryTime(const Text: string): Int64;
// Whether an unfinished operation goes back to the branch: rebased, bisected or empty
function BranchInOperation(const Info: TWorktreeInfo; const Branch: string): string;
// The path of the work tree that has the branch checked out or is in the middle of an operation on
// it. The current one only counts with IncludeCurrent.
function FindBranchUser(
  const Repo: TRepo;
  const Branch: string;
  IncludeCurrent: Boolean;
  out Path: string
): Boolean;
// Raises when another work tree has the branch checked out: two with one branch would undo each
// other's commits
procedure CheckUnused(const Repo: TRepo; const Full: string);

implementation

uses
  Pit.Dates,
  Pit.Files,
  Pit.Index,
  Pit.Objects,
  Pit.Output,
  Pit.Platform,
  Pit.Refs,
  System.Generics.Collections,
  System.Generics.Defaults,
  System.SysUtils;

function TWorktreeInfo.IsMain: Boolean;
begin
  Result := Id = '';
end;

function TWorktreeInfo.RefName(const Name: string): string;
begin
  if IsMain then
    Result := 'main-worktree/' + Name
  else
    Result := 'worktrees/' + Id + '/' + Name;
end;

procedure LoadHead(const Repo: TRepo; var Info: TWorktreeInfo);
begin
  Info.IsCurrent := Info.GitDir = Repo.GitDir;
  var Name := Info.RefName('HEAD');
  Info.Branch := Repo.Refs.SymbolicTarget(Name);
  if not Repo.Refs.TryRead(Name, Info.Head) then
    Info.Head := TOid.Zero;
end;

procedure CheckPrunable(var Info: TWorktreeInfo; const Expire: Int64);
begin
  if Info.IsLocked then
    Exit;
  if not IsFile(Info.GitDir + '/gitdir') then
  begin
    Info.PruneReason := 'gitdir file does not exist';
    Exit;
  end;
  if ReadText(Info.GitDir + '/gitdir').Trim = '' then
  begin
    Info.PruneReason := 'invalid gitdir file';
    Exit;
  end;
  if StateOf(Info.Path + '/.git').Exists then
    Exit;
  // It may be on a disk that is not there now: git waits a while after the last use
  var Used := StateOf(Info.GitDir + '/index');
  if Used.Exists and (Used.Modified div 1000000000 > Expire) then
    Exit;
  Info.PruneReason := 'gitdir file points to non-existent location';
end;

function ListWorktrees(const Repo: TRepo; const Expire: Int64): TArray<TWorktreeInfo>;
begin
  var Main := Default(TWorktreeInfo);
  Main.GitDir := Repo.CommonDir;
  Main.Path := Repo.CommonDir;
  if Repo.IsLinked then
  begin
    // What the settings say about the main one
    var IsBare := Repo.Config.GetBool('core.bare', False);
    if Main.Path.EndsWith('/.git') then
      Main.Path := ParentOf(Main.Path);
    Main.IsBare := IsBare;
  end
  else
  begin
    Main.IsBare := Repo.Bare;
    if Main.Path.EndsWith('/.git') then
      Main.Path := ParentOf(Main.Path)
    else if (Repo.WorkTree <> '') and (Repo.Config.Get('core.worktree') = '') then
      Main.Path := Repo.CommonDir;
  end;
  LoadHead(Repo, Main);
  var Linked: TArray<TWorktreeInfo> := [];
  var Folder := Repo.CommonDir + '/worktrees';
  if DirectoryExists(Folder) then
    for var Entry in TFileSystem.Host.ListDirectory(Folder) do
    begin
      if Entry.Kind <> TFileKind.fkDirectory then
        Continue;
      var Info := Default(TWorktreeInfo);
      Info.Id := Entry.Name;
      Info.GitDir := Folder + '/' + Entry.Name;
      if IsFile(Info.GitDir + '/gitdir') then
      begin
        Info.Path := JoinPath(Info.GitDir, SlashPath(ReadText(Info.GitDir + '/gitdir').Trim));
        Info.Path := AbsolutePath(Info.Path);
        if Info.Path.EndsWith('/.git') then
          Info.Path := ParentOf(Info.Path);
      end;
      Info.IsLocked := IsFile(Info.GitDir + '/locked');
      if Info.IsLocked then
        Info.LockReason := ReadText(Info.GitDir + '/locked').Trim;
      CheckPrunable(Info, Expire);
      if IsFile(Info.GitDir + '/HEAD') then
        LoadHead(Repo, Info);
      Linked := Linked + [Info];
    end;
  TArray.Sort<TWorktreeInfo>(
    Linked,
    TComparer<TWorktreeInfo>.Construct(
      function(const X, Y: TWorktreeInfo): Integer
      begin
        if X.Path < Y.Path then
          Exit(-1);
        Result := Ord(X.Path > Y.Path);
      end
    )
  );
  Result := [Main] + Linked;
end;

procedure PruneWorktrees(const Repo: TRepo; const Expire: Int64; Show, DryRun: Boolean);
begin
  for var Info in ListWorktrees(Repo, Expire) do
  begin
    if Info.IsMain or (Info.PruneReason = '') then
      Continue;
    if Show then
      Note('Removing worktrees/' + Info.Id + ': ' + Info.PruneReason);
    if not DryRun then
      RemoveTree(Info.GitDir);
  end;
  if not DryRun and DirectoryExists(Repo.CommonDir + '/worktrees') then
    RemoveDir(Repo.CommonDir + '/worktrees');
end;

function RelativePath(const Directory, Path: string): string;
begin
  var From := Directory.TrimRight(['/']).Split(['/']);
  var To_ := Path.TrimRight(['/']).Split(['/']);
  if (Length(From) = 0) or (Length(To_) = 0) or (From[0] <> To_[0]) then
    Exit(Path);
  var Same := 0;
  while (Same < Length(From)) and (Same < Length(To_)) and (From[Same] = To_[Same]) do
    Inc(Same);
  Result := '';
  for var I := Same to High(From) do
    Result := JoinPath(Result, '..');
  for var I := Same to High(To_) do
    Result := JoinPath(Result, To_[I]);
  if Result = '' then
    Result := '.';
end;

function SuperprojectOf(const Repo: TRepo): string;
begin
  Result := '';
  if Repo.WorkTree = '' then
    Exit;
  var Outer: TRepo := nil;
  try
    Outer := FindRepo(ParentOf(Repo.WorkTree), []);
  except
    on EPit do
      Exit;
  end;
  if (Outer.WorkTree = '') or not IsFile(Outer.IndexPath) then
    Exit;
  var Entry: TIndexEntry;
  var Path := Repo.WorkTree.Substring(Length(Outer.WorkTree) + 1);
  if TIndex.Create(Outer.IndexPath, Outer.WorkTree).TryGet(Path, Entry) and
      (Entry.Mode = ModeSubmodule) then
    Result := Outer.WorkTree;
end;

function ExpiryTime(const Text: string): Int64;
begin
  case Text.ToLower of
    'now', 'all': Exit(High(Int64));
    'never', 'false': Exit(-1);
  end;
  var Words := Text.ToLower.Replace(' ', '.').Split(['.']);
  var Count: Int64;
  if (Length(Words) = 3) and (Words[2] = 'ago') and Int64.TryParse(Words[0], Count) then
  begin
    var Size: Int64 := 0;
    case Words[1].TrimRight(['s']) of
      'second': Size := 1;
      'minute': Size := 60;
      'hour': Size := 3600;
      'day': Size := 86400;
      'week': Size := 7 * 86400;
      'month': Size := 30 * 86400;
      'year': Size := 365 * 86400;
    end;
    if Size > 0 then
      Exit(TInstant.Now.ToUnixSeconds - Count * Size);
  end;
  if not Int64.TryParse(ParseDate(Text).Split([' '])[0], Result) then
    raise EPit.CreateFmt('invalid date: %s', [Text]);
end;

type
  TBusyBranch = record
    Branch: string;
    Operation: string;
  end;

// The branches an unfinished rebase or bisect goes back to
function BusyBranches(const GitDir: string): TArray<TBusyBranch>;
begin
  var Found := TVec<TBusyBranch>.Create;
  var Add: TProc<string, string> :=
      procedure(Branch, Operation: string)
      begin
        var Item := Default(TBusyBranch);
        Item.Branch := Branch;
        Item.Operation := Operation;
        Found.Add(Item);
      end;
  for var Folder in ['rebase-merge', 'rebase-apply'] do
    if IsFile(GitDir + '/' + Folder + '/head-name') then
      Add(ReadText(GitDir + '/' + Folder + '/head-name').Trim, 'rebased');
  // `rebase --update-refs` lists more of them: name, old and new object
  if IsFile(GitDir + '/rebase-merge/update-refs') then
    for var Line in ReadText(GitDir + '/rebase-merge/update-refs').Split([NewLine]) do
      if Line.StartsWith('refs/') then
        Add(Line, 'rebased');
  if IsFile(GitDir + '/BISECT_START') then
    Add('refs/heads/' + ShortRefName(ReadText(GitDir + '/BISECT_START').Trim), 'bisected');
  Result := Found.ToArray;
end;

function BranchInOperation(const Info: TWorktreeInfo; const Branch: string): string;
begin
  Result := '';
  for var Item in BusyBranches(Info.GitDir) do
    if Item.Branch = Branch then
      Result := Item.Operation;
end;

function FindBranchUser(
  const Repo: TRepo;
  const Branch: string;
  IncludeCurrent: Boolean;
  out Path: string
): Boolean;
begin
  Path := '';
  // Most repositories have only one, whose HEAD is quickly read
  if not DirectoryExists(Repo.CommonDir + '/worktrees') and not IncludeCurrent then
    Exit(False);
  for var Info in ListWorktrees(Repo) do
  begin
    if Info.IsCurrent and not IncludeCurrent or Info.IsBare then
      Continue;
    var IsUsed := Info.Branch = Branch;
    IsUsed := IsUsed or (BranchInOperation(Info, Branch) <> '');
    if IsUsed then
    begin
      Path := Info.Path;
      Exit(True);
    end;
  end;
  Result := False;
end;

procedure CheckUnused(const Repo: TRepo; const Full: string);
begin
  var Path: string;
  if FindBranchUser(Repo, Full, False, Path) then
    raise EPit.CreateFmt(
      '''%s'' is already used by worktree at ''%s''',
      [ShortRefName(Full), Path]
    );
end;

end.
