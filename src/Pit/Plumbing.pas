unit Pit.Plumbing;

// The commands for objects, trees, references and the configuration.

interface

procedure RegisterPlumbing;

implementation

uses
  Pit.Base,
  Pit.Command,
  Pit.Config,
  Pit.Convert,
  Pit.Drivers,
  Pit.Files,
  Pit.Format,
  Pit.History,
  Pit.Ignore,
  Pit.Index,
  Pit.Input,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.PathSpec,
  Pit.Platform,
  Pit.RefFormat,
  Pit.RefList,
  Pit.Refs,
  Pit.Repo,
  Pit.Revisions,
  Pit.Signing,
  Pit.Submodules,
  Pit.Wild,
  Pit.WorkTree,
  Pit.Worktrees,
  Puy.Console,
  System.Classes,
  System.Generics.Collections,
  System.SysUtils;

function RunInit(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'bare q|quiet b|initial-branch= object-format= ref-format='
  );
  var Directory := Context.Directory;
  if Length(Args.Free) > 0 then
    Directory := AbsolutePath(Context.FullPath(Args.Free[0]));
  MakeDirectories(Directory);
  var GitDir := Directory;
  if not Args.Has('bare') then
    GitDir := JoinPath(Directory, '.git');
  var Shown := GitDir;
  if FileExists(GitDir) then
  begin
    Shown := ReadGitFile(GitDir);
    GitDir := CommonDirOf(Shown);
  end;
  var Config := TConfig.Create;
  Config.LoadAll('');
  var Branch := Args.Get('initial-branch', Config.Get('init.defaultbranch', 'master'));
  if not IsValidRefName('refs/heads/' + Branch) then
    raise EPit.CreateFmt('invalid initial branch name: ''%s''', [Branch]);
  var Format := Args.Get('object-format', EnvVar('GIT_DEFAULT_HASH'));
  if Format <> '' then
    UseObjectFormat(Format);
  var IsNew := not FileExists(GitDir + '/HEAD', False);
  if IsNew then
    InitRepo(
      GitDir,
      Args.Has('bare'),
      Branch,
      ChooseRefFormat(Args.Get('ref-format'), Config)
    )
  else
  begin
    // The settings tell what is there
    var Wanted := ObjectFormat;
    var Known := TRepo.Create(CommonDirOf(GitDir), Directory, '', []);
    if (Format <> '') and (Wanted <> ObjectFormat) then
      raise EPit.Create('attempt to reinitialize repository with different hash');
    if Args.Has('ref-format') and
        (ChooseRefFormat(Args.Get('ref-format'), Config) <> Known.Refs.Format) then
      raise EPit.Create(
        'attempt to reinitialize repository with different reference storage format'
      );
    InitRepo(GitDir, Args.Has('bare'), Branch, Known.Refs.Format);
  end;
  if not Args.Has('quiet') then
    if IsNew then
      EmitLine('Initialized empty Git repository in ' + GitDir + '/')
    else
      EmitLine('Reinitialized existing Git repository in ' + Shown + '/');
  Result := 0;
end;

function RunHashObject(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'w stdin t= path= no-filters stdin-paths');
  if Args.Has('path') and (Args.Has('no-filters') or Args.Has('stdin-paths')) then
  begin
    var Other := '--no-filters';
    if Args.Has('stdin-paths') then
      Other := '--stdin-paths';
    var Text := 'Can''t use --path with ' + Other;
    if Other = '--stdin-paths' then
      Text := 'Can''t use --stdin-paths with --path';
    raise EPit.CreateError(
      Text + #10'usage: pit hash-object [-t <type>] [-w] [--path=<file> | --no-filters]',
      129
    );
  end;
  Context.AdoptObjectFormat;
  var Kind := KindFromName(Args.Get('t', 'blob'));
  if Kind = TObjectKind.Unknown then
    raise EPit.CreateFmt('invalid object type "%s"', [Args.Get('t')]);
  var Show: TProc<TBytes> :=
      procedure(Data: TBytes)
      begin
        // The parsers raise an exception for malformed contents
        case Kind of
          TObjectKind.Tree: ParseTree(Data);
          TObjectKind.Commit: ParseCommit(TOid.Zero, Data);
        end;
        if Args.Has('w') then
          EmitLine(Context.Repo.Objects.Write(Kind, Data).ToHex)
        else
          EmitLine(HashObject(Kind, Data).ToHex);
      end;
  // As the file would be stored at the path
  var Convert: TFunc<string, TBytes, TBytes> :=
      function(Path: string; Data: TBytes): TBytes
      begin
        Result := Data;
        if Args.Has('no-filters') or (Kind <> TObjectKind.Blob) then
          Exit;
        // Without a repository there are no attributes
        var Repo: TRepo := nil;
        try
          Repo := Context.Repo;
        except
          on EPit do
            Exit;
        end;
        if Args.Has('path') then
          Path := Args.Get('path');
        Path := Repo.Prefix + SlashPath(Path);
        if IsRooted(Path) then
          Path := Path.Substring(Path.LastIndexOf('/') + 1);
        Result := ConverterOf(Repo).ToStored(Path, Data, TStoreMode.Checked);
      end;
  if Args.Has('stdin') then
    if Args.Has('path') then
      Show(Convert('', ReadInput))
    else
      Show(ReadInput);
  var Paths := Args.All;
  if Args.Has('stdin-paths') then
    Paths := Paths + InputLines;
  for var Path in Paths do
  begin
    if not IsFile(Context.FullPath(Path)) then
      raise EPit.CreateFmt('could not open ''%s'' for reading: No such file or directory', [Path]);
    Show(Convert(Path, ReadFile(Context.FullPath(Path))));
  end;
  Result := 0;
end;

function RunCommitTree(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'p= m= F= S|gpg-sign=? no-gpg-sign');
  var Repo := Context.Repo;
  if Length(Args.Free) <> 1 then
    raise EPit.CreateError('must give exactly one tree', 128);
  var Tree := ResolveKind(Repo, Args.Free[0], TObjectKind.Tree);
  var Parents: TArray<TOid> := [];
  for var Name in Args.GetAll('p') do
  begin
    var Id := ResolveCommit(Repo, Name);
    var Known := False;
    for var Parent in Parents do
      Known := Known or (Parent = Id);
    if Known then
      Note('error: duplicate parent ' + Id.ToHex + ' ignored')
    else
      Parents := Parents + [Id];
  end;
  var Message := '';
  for var Text in Args.GetAll('m') do
  begin
    if Message <> '' then
      Message := Message + NewLine;
    Message := Message + Chomp(Text) + NewLine;
  end;
  if Args.Has('F') then
    if Args.Get('F') = '-' then
      Message := Message + TextOf(ReadInput)
    else
      Message := Message + ReadText(Context.FullPath(Args.Get('F')))
  else if not Args.Has('m') then
    Message := TextOf(ReadInput);
  var Data := BuildCommit(Tree, Parents, Repo.AuthorIdent, Repo.CommitterIdent, Message);
  // commit.gpgSign is not for this command
  if Args.Has('gpg-sign') then
    Data := SignCommit(Repo, Data, Args.Get('gpg-sign'));
  EmitLine(Repo.Objects.Write(TObjectKind.Commit, Data).ToHex);
  Result := 0;
end;

function RunForEachRef(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'count= s|shell p|perl python tcl exclude= stdin' + RefListFlags
  );
  var Repo := Context.Repo;
  var Format := RefFormatFrom(Repo, Args, '%(objectname) %(objecttype)'#9'%(refname)');
  if Args.GetInt('count', 0) < 0 then
    raise EPit.CreateError('invalid --count argument: `' + Args.Get('count') + '''', 129);
  var Patterns := Args.All;
  if Args.Has('stdin') then
  begin
    if Length(Patterns) > 0 then
      raise EPit.CreateError('unknown arguments supplied with --stdin', 128);
    Patterns := InputLines;
  end;
  var Fits: TFunc<string, string, Boolean> :=
      function(Name, Pattern: string): Boolean
      begin
        var Wanted := Pattern;
        if Args.Has('ignore-case') and HasWildcards(Pattern) then
        begin
          Name := Name.ToLower;
          Wanted := Wanted.ToLower;
        end;
        Result := (Name = Wanted) or Name.StartsWith(Wanted.TrimRight(['/']) + '/') or
            WildMatch(Wanted, Name, True);
      end;
  var Shown := 0;
  for var Item in SelectRefs(Repo, Args, Repo.Refs.List) do
  begin
    var Wanted := Length(Patterns) = 0;
    for var Pattern in Patterns do
      Wanted := Wanted or Fits(Item.Name, Pattern);
    for var Pattern in Args.GetAll('exclude') do
      Wanted := Wanted and not Fits(Item.Name, Pattern);
    if not Wanted then
      Continue;
    if (Args.GetInt('count', 0) > 0) and (Shown >= Args.GetInt('count', 0)) then
      Break;
    var Line := Format.Render(Item);
    Inc(Shown);
    if (Line <> '') or not Args.Has('omit-empty') then
      EmitLine(Line);
  end;
  Result := 0;
end;

function RunMergeBase(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'a|all is-ancestor');
  var Repo := Context.Repo;
  var Names := Args.All;
  if Length(Names) <> 2 then
    raise EPit.CreateError('usage: pit merge-base [-a] <commit> <commit>', 129);
  var A := ResolveCommit(Repo, Names[0]);
  var B := ResolveCommit(Repo, Names[1]);
  if Args.Has('is-ancestor') then
  begin
    if IsAncestor(Repo.Objects, A, B) then
      Exit(0);
    Exit(1);
  end;
  var Bases := MergeBases(Repo.Objects, A, B);
  if Length(Bases) = 0 then
    Exit(1);
  if not Args.Has('all') then
    SetLength(Bases, 1);
  for var Id in Bases do
    EmitLine(Id.ToHex);
  Result := 0;
end;

function RunCheckIgnore(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'q|quiet stdin no-index');
  var Repo := Context.Repo;
  Repo.NeedWorkTree;
  var Ignore := TIgnore.Create(Repo);
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
  Result := 1;
  var Names := Args.All;
  if Args.Has('stdin') then
    Names := Names + InputLines;
  for var Name in Names do
  begin
    var Path := RepoPath(Repo, Name);
    if not Args.Has('no-index') and (Index.Contains(Path) or Index.HasBelow(Path)) then
      Continue;
    if Ignore.IsIgnored(Path, IsDirectory(Repo.FullPath(Path)) or Name.EndsWith('/')) then
    begin
      Result := 0;
      if not Args.Has('quiet') then
        EmitLine(QuotePath(Name));
    end;
  end;
end;

procedure RegisterPlumbing;
begin
  RegisterCommand('init', 'Make a repository', RunInit);
  RegisterCommand('hash-object', 'Name, and store, the contents of files', RunHashObject);
  RegisterCommand('commit-tree', 'Store a commit of a tree', RunCommitTree);
  RegisterCommand('for-each-ref', 'List references in a format', RunForEachRef);
  RegisterCommand('merge-base', 'Find common ancestors', RunMergeBase);
  RegisterCommand('check-ignore', 'Tell which paths are ignored', RunCheckIgnore);
end;

end.
