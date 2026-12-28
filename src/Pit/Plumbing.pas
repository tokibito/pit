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
  Pit.Wild,
  Pit.WorkTree,
  Puy.Console,
  System.Classes,
  System.Generics.Collections,
  System.SysUtils;

function RunInit(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'bare q|quiet b|initial-branch= object-format=');
  var Directory := Context.Directory;
  if Length(Args.Free) > 0 then
    Directory := AbsolutePath(Context.FullPath(Args.Free[0]));
  MakeDirectories(Directory);
  var GitDir := Directory;
  if not Args.Has('bare') then
    GitDir := JoinPath(Directory, '.git');
  var Config := TConfig.Create;
  Config.LoadAll('');
  var Branch := Args.Get('initial-branch', Config.Get('init.defaultbranch', 'master'));
  if not IsValidRefName('refs/heads/' + Branch) then
    raise EPit.CreateFmt('invalid initial branch name: ''%s''', [Branch]);
  var Format := Args.Get('object-format', EnvVar('GIT_DEFAULT_HASH'));
  if Format <> '' then
    UseObjectFormat(Format);
  var IsNew := InitRepo(GitDir, Args.Has('bare'), Branch);
  if not Args.Has('quiet') then
    if IsNew then
      EmitLine('Initialized empty Git repository in ' + GitDir + '/')
    else
      EmitLine('Reinitialized existing Git repository in ' + GitDir + '/');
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
  var Args := TArgs.Create(Context.Arguments, 'p= m= F=');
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
  EmitLine(Repo.Objects.Write(TObjectKind.Commit, Data).ToHex);
  Result := 0;
end;

function RunSymbolicRef(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'short q|quiet d|delete');
  var Repo := Context.Repo;
  var Names := Args.All;
  Result := 0;
  if Length(Names) = 2 then
  begin
    if (Names[0] = 'HEAD') and not Names[1].StartsWith('refs/') then
      raise EPit.Create('Refusing to point HEAD outside of refs/');
    Repo.Refs.SetSymbolic(Names[0], Names[1]);
    Exit;
  end;
  var Target := Repo.Refs.SymbolicTarget(Names[0]);
  if Target = '' then
  begin
    if Args.Has('quiet') then
      Exit(1);
    raise EPit.CreateFmt('ref %s is not a symbolic ref', [Names[0]]);
  end;
  if Args.Has('delete') then
    Repo.Refs.Delete(Names[0])
  else if Args.Has('short') then
    EmitLine(ShortRefName(Target))
  else
    EmitLine(Target);
end;

function RunShowRef(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'head heads|branches tags verify q|quiet s|hash d|dereference'
  );
  var Repo := Context.Repo;
  // A closure cannot set Result
  var Shown := False;
  var Show: TProc<string, TOid> :=
      procedure(Name: string; Id: TOid)
      begin
        Shown := True;
        if Args.Has('quiet') then
          Exit;
        if Args.Has('hash') then
          EmitLine(Id.ToHex)
        else
          EmitLine(Id.ToHex + ' ' + Name);
        if Args.Has('dereference') then
        begin
          var Kind: TObjectKind;
          var Size: Integer;
          if Repo.Objects.TryHead(Id, Kind, Size) and (Kind = TObjectKind.Tag) then
            EmitLine(Repo.Objects.Peel(Id, TObjectKind.Unknown).ToHex + ' ' + Name + '^{}');
        end;
      end;
  if Args.Has('verify') then
  begin
    for var Name in Args.All do
    begin
      var Id: TOid;
      if not (Name.StartsWith('refs/') or (Name = 'HEAD')) or not Repo.Refs.TryRead(Name, Id) then
      begin
        if Args.Has('quiet') then
          Exit(1);
        raise EPit.CreateFmt('''%s'' - not a valid ref', [Name]);
      end;
      Show(Name, Id);
    end;
    Exit(0);
  end;
  if Args.Has('head') and not Repo.HeadCommit.IsZero then
    Show('HEAD', Repo.HeadCommit);
  for var Item in Repo.Refs.List do
  begin
    if (Args.Has('branches') or Args.Has('tags')) and
        not (Args.Has('branches') and Item.Name.StartsWith('refs/heads/')) and
        not (Args.Has('tags') and Item.Name.StartsWith('refs/tags/')) then
      Continue;
    var Wanted := Length(Args.All) = 0;
    for var Name in Args.All do
      Wanted := Wanted or (Item.Name = Name) or Item.Name.EndsWith('/' + Name);
    if Wanted then
      Show(Item.Name, Item.Id);
  end;
  Result := 1;
  if Shown then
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
  RegisterCommand('symbolic-ref', 'Show and change symbolic references', RunSymbolicRef);
  RegisterCommand('show-ref', 'List references', RunShowRef);
  RegisterCommand('for-each-ref', 'List references in a format', RunForEachRef);
  RegisterCommand('merge-base', 'Find common ancestors', RunMergeBase);
  RegisterCommand('check-ignore', 'Tell which paths are ignored', RunCheckIgnore);
end;

end.
