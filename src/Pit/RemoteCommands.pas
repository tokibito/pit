unit Pit.RemoteCommands;

// The commands about the known repositories: remote and ls-remote.

interface

procedure RegisterRemoteCommands;

implementation

uses
  Pit.Base,
  Pit.Command,
  Pit.Config,
  Pit.Fetching,
  Pit.Files,
  Pit.History,
  Pit.Oid,
  Pit.Output,
  Pit.Refs,
  Pit.RefSpecs,
  Pit.Repo,
  Pit.Transport,
  Pit.Urls,
  Pit.Wild,
  System.Generics.Collections,
  System.Generics.Defaults,
  System.Math,
  System.RegularExpressions,
  System.SysUtils;

function Usage(const Text: string): EPit;
begin
  Result := EPit.CreateError('usage: pit remote ' + Text, 129);
end;

// Raises when there is no such remote
procedure NeedRemote(const Repo: TRepo; const Name: string; const Message: string);
begin
  if not TArray.Contains<string>(RemoteNames(Repo.Config), Name) then
    raise EPit.CreateError(Format(Message, [Name]), 2);
end;

const
  NoSuch = 'No such remote ''%s''';
  NoSuchRemote = 'No such remote: ''%s''';

procedure SetAll(const Path, Key: string; const Values: TArray<string>);
begin
  // The first one takes the place of the old ones
  UnsetConfigValue(Path, Key);
  for var Value in Values do
    SetConfigValue(Path, Key, Value, True);
end;

// Lets refs/remotes/NAME/HEAD stand for a branch
procedure LinkHead(const Repo: TRepo; const Name, Branch, Reason: string);
begin
  var Head := 'refs/remotes/' + Name + '/HEAD';
  var Target := 'refs/remotes/' + Name + '/' + Branch;
  var OldId: TOid;
  var NewId: TOid;
  if not Repo.Refs.TryRead(Head, OldId) then
    OldId := TOid.Zero;
  Repo.Refs.SetSymbolic(Head, Target);
  if Repo.Refs.TryRead(Target, NewId) then
    Repo.Refs.LogOnly(Head, OldId, NewId, Reason);
end;

{ add, rename, remove }

procedure AddRemote(const Context: TContext; const Arguments: TArray<string>);
begin
  var Args := TArgs.Create(Arguments, 'f|fetch t|track= m|master= tags mirror=?');
  if Length(Args.All) <> 2 then
    raise Usage('add [<options>] <name> <url>');
  var Repo := Context.Repo;
  var Path := Repo.Config.LocalPath;
  var Name := Args.All[0];
  var Mirror := '';
  if Args.Has('mirror') then
  begin
    Mirror := Args.Get('mirror');
    case Mirror of
      '':
      begin
        Note(
          'warning: --mirror is dangerous and deprecated; please'#10#9 +
              ' use --mirror=fetch or --mirror=push instead'
        );
        Mirror := 'both';
      end;
      'fetch', 'push': ;
    else
      raise EPit.CreateError('unknown mirror argument: ' + Mirror, 129);
    end;
  end;
  if (Mirror <> '') and Args.Has('master') then
    raise EPit.Create('specifying a master branch makes no sense with --mirror');
  if (Mirror = 'push') and Args.Has('track') then
    raise EPit.Create('specifying branches to track makes sense only with fetch mirrors');
  if not IsValidRefName('refs/remotes/' + Name + '/x') then
    raise EPit.CreateFmt('''%s'' is not a valid remote name', [Name]);
  if TArray.Contains<string>(RemoteNames(Repo.Config), Name) then
    raise EPit.CreateError('remote ' + Name + ' already exists.', 3);
  SetConfigValue(Path, 'remote.' + Name + '.url', Args.All[1], True);
  if Mirror <> 'push' then
  begin
    var Branches := Args.GetAll('track');
    if Length(Branches) = 0 then
      Branches := ['*'];
    for var Branch in Branches do
      if Mirror = '' then
        SetConfigValue(
          Path,
          'remote.' + Name + '.fetch',
          '+refs/heads/' + Branch + ':refs/remotes/' + Name + '/' + Branch,
          True
        )
      else if Branch = '*' then
        SetConfigValue(Path, 'remote.' + Name + '.fetch', '+refs/*:refs/*', True)
      else
        SetConfigValue(
          Path,
          'remote.' + Name + '.fetch',
          '+refs/' + Branch + ':refs/' + Branch,
          True
        );
  end;
  if (Mirror = 'push') or (Mirror = 'both') then
    SetConfigValue(Path, 'remote.' + Name + '.mirror', 'true');
  if LastOption(Arguments, 'tags') <> '' then
    SetConfigValue(Path, 'remote.' + Name + '.tagOpt', LastOption(Arguments, 'tags'));
  Context.Reopen;
  if Args.Has('fetch') then
  begin
    EmitLine('Updating ' + Name);
    var Fetch: TCommandProc;
    FindCommand('fetch', Fetch);
    Context.Arguments := [Name];
    if Fetch(Context) <> 0 then
      raise EPit.CreateError('Could not fetch ' + Name);
    Context.Reopen;
  end;
  if Args.Has('master') then
    LinkHead(Context.Repo, Name, Args.Get('master'), 'remote add');
end;

procedure RenameRemote(const Context: TContext; const Arguments: TArray<string>);
begin
  var Args := TArgs.Create(Arguments, 'progress');
  if Length(Args.All) <> 2 then
    raise Usage('rename [--[no-]progress] <old> <new>');
  var Repo := Context.Repo;
  var Path := Repo.Config.LocalPath;
  var Old := Args.All[0];
  var New := Args.All[1];
  NeedRemote(Repo, Old, NoSuchRemote);
  if Old = New then
    Exit;
  if TArray.Contains<string>(RemoteNames(Repo.Config), New) then
    raise EPit.CreateError('remote ' + New + ' already exists.', 3);
  if not IsValidRefName('refs/remotes/' + New + '/x') then
    raise EPit.CreateFmt('''%s'' is not a valid remote name', [New]);
  var OldPrefix := 'refs/remotes/' + Old + '/';
  var NewPrefix := 'refs/remotes/' + New + '/';
  RenameConfigSection(Path, 'remote.' + Old, 'remote.' + New);
  var Specs := Repo.Config.GetAll('remote.' + Old + '.fetch');
  var Changed: TArray<string> := [];
  var Follows := False;
  for var Spec in Specs do
  begin
    Follows := Follows or Spec.Contains(':' + OldPrefix);
    Changed := Changed + [Spec.Replace(':' + OldPrefix, ':' + NewPrefix)];
  end;
  if Follows then
    SetAll(Path, 'remote.' + New + '.fetch', Changed)
  else if Length(Specs) > 0 then
    Note(
      'warning: Not updating non-default fetch refspec'#10#9 + Specs[0] +
          #10#9'Please update the configuration manually if necessary.'
    );
  for var Branch in Repo.Config.Subsections('branch') do
  begin
    var Keys: TArray<string> := ['remote', 'pushRemote'];
    for var Key in Keys do
      if Repo.Config.Get('branch.' + Branch + '.' + Key) = Old then
        SetConfigValue(Path, 'branch.' + Branch + '.' + Key, New);
  end;
  if Repo.Config.Get('remote.pushdefault') = Old then
    SetConfigValue(Path, 'remote.pushDefault', New);
  if not Follows then
    Exit;
  // The symbolic ones first go away, because they stand for names that change
  var Links := TVec<string>.Create;
  var Refs := Repo.Refs.List(OldPrefix);
  for var Item in Refs do
  begin
    var Target := Repo.Refs.SymbolicTarget(Item.Name);
    if Target = '' then
      Continue;
    Links.Add(Item.Name);
    Links.Add(Target);
    Repo.Refs.Delete(Item.Name);
  end;
  for var Item in Refs do
    if not TArray.Contains<string>(Links.ToArray, Item.Name) or
        Repo.Refs.Exists(Item.Name) then
    begin
      var Name := NewPrefix + Item.Name.Substring(Length(OldPrefix));
      Repo.Refs.Rename(
        Item.Name,
        Name,
        'remote: renamed ' + Item.Name + ' to ' + Name
      );
    end;
  for var I := 0 to Links.Count div 2 - 1 do
  begin
    var Name := NewPrefix + Links[2 * I].Substring(Length(OldPrefix));
    var Target := Links[2 * I + 1];
    if Target.StartsWith(OldPrefix) then
      Target := NewPrefix + Target.Substring(Length(OldPrefix));
    Repo.Refs.SetSymbolic(Name, Target);
    var Id: TOid;
    if Repo.Refs.TryRead(Target, Id) then
      Repo.Refs.LogOnly(
        Name,
        TOid.Zero,
        Id,
        'remote: renamed ' + Links[2 * I] + ' to ' + Name
      );
  end;
end;

procedure RemoveRemote(const Context: TContext; const Names: TArray<string>);
begin
  if Length(Names) <> 1 then
    raise Usage('remove <name>');
  var Repo := Context.Repo;
  var Path := Repo.Config.LocalPath;
  var Name := Names[0];
  NeedRemote(Repo, Name, NoSuchRemote);
  var Own := RemoteSettings(Repo.Config, Name).FetchSpecs;
  // What another remote maps to the same place stays
  var Others: TArray<TRefSpec> := [];
  for var Other in RemoteNames(Repo.Config) do
    if Other <> Name then
      Others := Others + RemoteSettings(Repo.Config, Other).FetchSpecs;
  RemoveConfigSection(Path, 'remote.' + Name);
  for var Branch in Repo.Config.Subsections('branch') do
  begin
    if Repo.Config.Get('branch.' + Branch + '.remote') = Name then
    begin
      UnsetConfigValue(Path, 'branch.' + Branch + '.remote');
      UnsetConfigValue(Path, 'branch.' + Branch + '.merge');
    end;
    if Repo.Config.Get('branch.' + Branch + '.pushremote') = Name then
      UnsetConfigValue(Path, 'branch.' + Branch + '.pushremote');
  end;
  if Repo.Config.Get('remote.pushdefault') = Name then
    UnsetConfigValue(Path, 'remote.pushdefault');
  var IsTarget: TFunc<TArray<TRefSpec>, string, Boolean> :=
      function(Specs: TArray<TRefSpec>; Ref: string): Boolean
      begin
        Result := False;
        for var Spec in Specs do
          if Spec.Unmap(Ref) <> '' then
            Exit(True);
      end;
  var Kept: TArray<string> := [];
  for var Item in Repo.Refs.List do
  begin
    if not IsTarget(Own, Item.Name) or IsTarget(Others, Item.Name) then
      Continue;
    if Item.Name.StartsWith('refs/remotes/') then
      Repo.Refs.Delete(Item.Name)
    else if Item.Name.StartsWith('refs/heads/') then
      Kept := Kept + [ShortRefName(Item.Name)];
  end;
  if Length(Kept) = 0 then
    Exit;
  if Length(Kept) = 1 then
    Note(
      'Note: A branch outside the refs/remotes/ hierarchy was not removed;'#10 +
          'to delete it, use:'
    )
  else
    Note(
      'Note: Some branches outside the refs/remotes/ hierarchy were not removed;'#10 +
          'to delete them, use:'
    );
  for var Branch in Kept do
    Note('  git branch -d ' + Branch);
end;

{ URLs, branches and HEAD }

procedure SetUrl(const Context: TContext; const Arguments: TArray<string>);
begin
  var Args := TArgs.Create(Arguments, 'push add delete');
  var Names := Args.All;
  if (Length(Names) < 2) or (Length(Names) > 3) or
      (Length(Names) = 3) and (Args.Has('add') or Args.Has('delete')) then
    raise Usage('set-url [--push] <name> <newurl> [<oldurl>]');
  if Args.Has('add') and Args.Has('delete') then
    raise EPit.Create('--add --delete doesn''t make sense');
  var Repo := Context.Repo;
  var Path := Repo.Config.LocalPath;
  NeedRemote(Repo, Names[0], NoSuch);
  var Key := 'remote.' + Names[0] + '.' + IfThen(Args.Has('push'), 'pushurl', 'url');
  var Values := Repo.Config.GetAll(Key);
  if Args.Has('add') then
  begin
    SetConfigValue(Path, Key, Names[1], True);
    Exit;
  end;
  if (Length(Names) = 2) and not Args.Has('delete') then
  begin
    SetConfigValue(Path, Key, Names[1]);
    Exit;
  end;
  var Pattern := Names[High(Names)];
  var Kept: TArray<string> := [];
  var Matches := 0;
  for var Value in Values do
    if TRegEx.IsMatch(Value, Pattern) then
    begin
      Inc(Matches);
      if (Matches = 1) and not Args.Has('delete') then
        Kept := Kept + [Names[1]];
    end
    else
      Kept := Kept + [Value];
  if Matches = 0 then
    raise EPit.CreateFmt('No such URL found: %s', [Pattern]);
  if Args.Has('delete') and (Length(Kept) = 0) and not Args.Has('push') then
    raise EPit.Create('Will not delete all non-push URLs');
  SetAll(Path, Key, Kept);
end;

procedure GetUrl(const Context: TContext; const Arguments: TArray<string>);
begin
  var Args := TArgs.Create(Arguments, 'push all');
  if Length(Args.All) <> 1 then
    raise Usage('get-url [--push] [--all] <name>');
  NeedRemote(Context.Repo, Args.All[0], NoSuch);
  var Settings := RemoteSettings(Context.Repo.Config, Args.All[0]);
  if not Settings.IsConfigured then
    raise EPit.CreateFmt('no URLs configured for remote ''%s''', [Args.All[0]]);
  var Urls := Settings.Urls;
  if Args.Has('push') then
    Urls := Settings.PushUrls;
  if not Args.Has('all') then
    Urls := [Urls[0]];
  for var Url in Urls do
    EmitLine(Url);
end;

procedure SetBranches(const Context: TContext; const Arguments: TArray<string>);
begin
  var Args := TArgs.Create(Arguments, 'add');
  if Length(Args.All) = 0 then
    raise EPit.CreateError('no remote specified', 129);
  var Repo := Context.Repo;
  var Name := Args.All[0];
  NeedRemote(Repo, Name, NoSuch);
  var Key := 'remote.' + Name + '.fetch';
  if not Args.Has('add') then
    UnsetConfigValue(Repo.Config.LocalPath, Key);
  for var Branch in Copy(Args.All, 1, Length(Args.All)) do
    if Repo.Config.GetBool('remote.' + Name + '.mirror', False) then
      SetConfigValue(
        Repo.Config.LocalPath,
        Key,
        '+refs/' + Branch + ':refs/' + Branch,
        True
      )
    else
      SetConfigValue(
        Repo.Config.LocalPath,
        Key,
        '+refs/heads/' + Branch + ':refs/remotes/' + Name + '/' + Branch,
        True
      );
end;

// The branches that HEAD of the other side may stand for
function HeadsOf(const Remote: TRemote; const Refs: TArray<TRemoteRef>): TArray<string>;
begin
  if Remote.HeadTarget <> '' then
    Exit([ShortRefName(Remote.HeadTarget)]);
  Result := [];
  for var Head in Refs do
    if Head.Name = 'HEAD' then
      for var Item in Refs do
        if Item.Name.StartsWith('refs/heads/') and (Item.Id = Head.Id) then
          Result := Result + [ShortRefName(Item.Name)];
end;

function Ask(const Context: TContext; const Settings: TRemoteSettings; out Refs: TArray<
  TRemoteRef
>): TRemote;
begin
  Result := OpenForFetch(
    Context.Repo,
    Context.Repo.StartDirectory,
    Settings,
    TArgs.Create([], '')
  );
  Refs := Result.ListRefs(False, nil);
  Result.Close;
end;

procedure SetHead(const Context: TContext; const Arguments: TArray<string>);
begin
  var Args := TArgs.Create(Arguments, 'a|auto d|delete');
  var Repo := Context.Repo;
  var Count := 2;
  if Args.Has('auto') or Args.Has('delete') then
    Count := 1;
  if Length(Args.All) <> Count then
    raise Usage('set-head <name> (-a | --auto | -d | --delete | <branch>)');
  var Name := Args.All[0];
  var Head := 'refs/remotes/' + Name + '/HEAD';
  if Args.Has('delete') then
  begin
    if Repo.Refs.SymbolicTarget(Head) <> '' then
      Repo.Refs.Delete(Head);
    Exit;
  end;
  var Branch := '';
  if Args.Has('auto') then
  begin
    var Refs: TArray<TRemoteRef>;
    var Heads := HeadsOf(Ask(Context, RemoteSettings(Repo.Config, Name), Refs), Refs);
    if Length(Heads) = 0 then
      raise EPit.CreateError('Cannot determine remote HEAD');
    if Length(Heads) > 1 then
    begin
      var Text := 'Multiple remote HEAD branches. Please choose one explicitly with:';
      for var Item in Heads do
        Text := Text + #10'  git remote set-head ' + Name + ' ' + Item;
      raise EPit.CreateError(Text);
    end;
    Branch := Heads[0];
  end
  else
    Branch := Args.All[1];
  var Target := 'refs/remotes/' + Name + '/' + Branch;
  if not Repo.Refs.Exists(Target) then
    raise EPit.CreateError('Not a valid ref: ' + Target);
  LinkHead(Repo, Name, Branch, 'remote set-head');
  if Args.Has('auto') then
    EmitLine(Name + '/HEAD set to ' + Branch);
end;

{ show, prune, update }

// The references here whose counterpart on the other side is gone
function StaleRefs(
  const Repo: TRepo;
  const Settings: TRemoteSettings;
  const Refs: TArray<TRemoteRef>
): TArray<TRef>;
begin
  Result := [];
  var Alive := THashSet<string>.Create;
  try
    for var Item in Refs do
      for var Spec in Settings.FetchSpecs do
        if Spec.Map(Item.Name) <> '' then
          Alive.Add(Spec.Map(Item.Name));
    for var Local in Repo.Refs.List do
    begin
      var IsOurs := False;
      for var Spec in Settings.FetchSpecs do
        IsOurs := IsOurs or (Spec.Unmap(Local.Name) <> '');
      if IsOurs and not Alive.Contains(Local.Name) and
          (Repo.Refs.SymbolicTarget(Local.Name) = '') then
        Result := Result + [Local];
    end;
  finally
    Alive.Free;
  end;
end;

procedure PruneRemotes(const Context: TContext; const Arguments: TArray<string>);
begin
  var Args := TArgs.Create(Arguments, 'n|dry-run');
  if Length(Args.All) = 0 then
    raise Usage('prune [-n | --dry-run] <name>');
  var Repo := Context.Repo;
  for var Name in Args.All do
  begin
    var Settings := RemoteSettings(Repo.Config, Name);
    var Refs: TArray<TRemoteRef>;
    Ask(Context, Settings, Refs);
    var Stale := StaleRefs(Repo, Settings, Refs);
    if Length(Stale) = 0 then
      Continue;
    EmitLine('Pruning ' + Name);
    EmitLine('URL: ' + Settings.Url);
    for var Item in Stale do
      if Args.Has('dry-run') then
        EmitLine(' * [would prune] ' + ShortRefName(Item.Name))
      else
      begin
        Repo.Refs.Delete(Item.Name);
        EmitLine(' * [pruned] ' + ShortRefName(Item.Name));
      end;
  end;
end;

type
  // Rows whose columns are as wide as their longest text
  TTable = class(TRefObject)
  private
    FRows: TVec<TArray<string>>;
  public
    constructor Create;
    procedure Add(const Cells: TArray<string>);
    // Sorted. The last column is not padded
    procedure Print(const Title: string);
    function Count: Integer;
  end;

constructor TTable.Create;
begin
  inherited Create;
  FRows := TVec<TArray<string>>.Create;
end;

procedure TTable.Add(const Cells: TArray<string>);
begin
  FRows.Add(Cells);
end;

function TTable.Count: Integer;
begin
  Result := FRows.Count;
end;

procedure TTable.Print(const Title: string);
begin
  if FRows.Count = 0 then
    Exit;
  EmitLine(Title);
  var Widths: TArray<Integer> := [];
  for var Row in FRows.ToArray do
    for var I := 0 to High(Row) do
    begin
      if I > High(Widths) then
        Widths := Widths + [0];
      Widths[I] := Max(Widths[I], Length(Row[I]));
    end;
  var Lines: TArray<string> := [];
  var Rows := FRows.ToArray;
  TArray.Sort<TArray<string>>(
    Rows,
    TComparer<TArray<string>>.Construct(
      function(const X, Y: TArray<string>): Integer
      begin
        Result := CompareStr(X[0], Y[0]);
        // The names of the other side
        if (Result = 0) and (Length(X) > 2) then
          Result := CompareStr(X[2], Y[2]);
      end
    )
  );
  for var Row in Rows do
  begin
    var Line := '   ';
    for var I := 0 to High(Row) do
      if I < High(Row) then
        Line := Line + ' ' + Row[I].PadRight(Widths[I])
      else if Row[I] <> '' then
        Line := Line + ' ' + Row[I];
    Lines := Lines + [Line];
  end;
  for var Line in Lines do
    EmitLine(Line);
end;

procedure ShowPushes(
  const Repo: TRepo;
  const Settings: TRemoteSettings;
  const Refs: TArray<TRemoteRef>;
  IsQueried: Boolean
);
begin
  var Table := TTable.Create;
  var Specs := Settings.PushSpecs;
  if not IsQueried then
  begin
    if Length(Specs) = 0 then
      Table.Add(['(matching)', 'pushes to', '(matching)']);
    for var Spec in Specs do
    begin
      var Source := Spec.Source;
      var Target := Spec.Target;
      if Source = '' then
        Source := IfThen(Target = '', '(matching)', '(delete)');
      if Target = '' then
        Target := IfThen(Spec.HasTarget and (Spec.Source = ''), '(matching)', Spec.Source);
      Table.Add([Source, IfThen(Spec.Force, 'forces to', 'pushes to'), Target]);
    end;
    if Length(Specs) > 1 then
      Table.Print('  Local refs configured for ''git push'' (status not queried):')
    else
      Table.Print('  Local ref configured for ''git push'' (status not queried):');
    Exit;
  end;
  var AddPair: TProc<TRef, string, Boolean> :=
      procedure(Local: TRef; Target: string; Force: Boolean)
      begin
        var Status := '(create)';
        for var Item in Refs do
          if Item.Name = Target then
            if Item.Id = Local.Id then
              Status := '(up to date)'
            else if Repo.Objects.Exists(Item.Id) and
                IsAncestor(Repo.Objects, Item.Id, Local.Id) then
              Status := '(fast-forwardable)'
            else
              Status := '(local out of date)';
        Table.Add(
          [
            ShortRefName(Local.Name),
            IfThen(Force, 'forces to', 'pushes to'),
            ShortRefName(Target),
            Status
          ]
        );
      end;
  if Length(Specs) = 0 then
    Specs := [TRefSpec.Parse(':')];
  for var Spec in Specs do
    for var Local in Repo.Refs.List('refs/heads/') do
    begin
      if (Spec.Source = '') and (Spec.Target = '') then
      begin
        for var Item in Refs do
          if Item.Name = Local.Name then
            AddPair(Local, Local.Name, Spec.Force);
        Continue;
      end;
      var Full := Spec;
      if (Full.Source <> '') and not Full.Source.StartsWith('refs/') then
        Full.Source := 'refs/heads/' + Full.Source;
      if not Full.HasTarget then
        Full.Target := Full.Source
      else if not Full.Target.StartsWith('refs/') then
        Full.Target := 'refs/heads/' + Full.Target;
      if Full.Map(Local.Name) <> '' then
        AddPair(Local, Full.Map(Local.Name), Spec.Force);
    end;
  if Table.Count > 1 then
    Table.Print('  Local refs configured for ''git push'':')
  else
    Table.Print('  Local ref configured for ''git push'':');
end;

procedure ShowRemote(const Context: TContext; const Name: string; IsQueried: Boolean);
begin
  var Repo := Context.Repo;
  var Settings := RemoteSettings(Repo.Config, Name);
  var Refs: TArray<TRemoteRef> := [];
  var Heads: TArray<string> := [];
  if IsQueried then
    Heads := HeadsOf(Ask(Context, Settings, Refs), Refs);
  EmitLine('* remote ' + Name);
  EmitLine('  Fetch URL: ' + Settings.Url);
  for var Url in Settings.PushUrls do
    EmitLine('  Push  URL: ' + Url);
  if not IsQueried then
    EmitLine('  HEAD branch: (not queried)')
  else if Length(Heads) = 0 then
    EmitLine('  HEAD branch: (unknown)')
  else if Length(Heads) = 1 then
    EmitLine('  HEAD branch: ' + Heads[0])
  else
  begin
    EmitLine('  HEAD branch (remote HEAD is ambiguous, may be one of the following):');
    for var Head in Heads do
      EmitLine('    ' + Head);
  end;

  var Branches := TTable.Create;
  if IsQueried then
  begin
    for var Item in Refs do
    begin
      var Target := MapRef(Settings.FetchSpecs, Item.Name);
      if not Item.Name.StartsWith('refs/heads/') then
        Continue;
      if Target = '' then
      begin
        if IsExcluded(Settings.FetchSpecs, Item.Name) then
          Branches.Add([ShortRefName(Item.Name), 'skipped']);
        Continue;
      end;
      if Repo.Refs.Exists(Target) then
        Branches.Add([ShortRefName(Item.Name), 'tracked'])
      else
        Branches.Add(
          [
            ShortRefName(Item.Name),
            'new (next fetch will store in remotes/' + Name + ')'
          ]
        );
    end;
    for var Item in StaleRefs(Repo, Settings, Refs) do
      Branches.Add([Item.Name, 'stale (use ''git remote prune'' to remove)']);
  end
  else
    for var Item in Repo.Refs.List('refs/remotes/' + Name + '/') do
      if Repo.Refs.SymbolicTarget(Item.Name) = '' then
        Branches.Add([Item.Name.Substring(Length('refs/remotes/' + Name + '/'))]);
  var Title := '  Remote branches:';
  if Branches.Count = 1 then
    Title := '  Remote branch:';
  if not IsQueried then
    Title := Title + ' (status not queried)';
  Branches.Print(Title);

  // What `pull` does with the branches here
  var Pulls: TArray<string> := [];
  var Width := 0;
  var HasRebase := False;
  var Kinds := TDictionary<string, Boolean>.Create;
  try
    for var Branch in Repo.Config.Subsections('branch') do
      if (Repo.Config.Get('branch.' + Branch + '.remote') = Name) and
          (Repo.Config.Get('branch.' + Branch + '.merge') <> '') then
      begin
        Pulls := Pulls + [Branch];
        Width := Max(Width, Length(Branch));
        var Setting := Repo.Config.Get('branch.' + Branch + '.rebase').ToLower;
        var Rebases := (Setting <> '') and (Setting <> 'false') and (Setting <> 'no') and
            (Setting <> '0') and (Setting <> 'off');
        HasRebase := HasRebase or Rebases;
        Kinds.AddOrSetValue(Branch, Rebases);
      end;
    TArray.Sort<string>(Pulls);
    if Length(Pulls) = 1 then
      EmitLine('  Local branch configured for ''git pull'':')
    else if Length(Pulls) > 1 then
      EmitLine('  Local branches configured for ''git pull'':');
    for var Branch in Pulls do
    begin
      var Merges := Repo.Config.GetAll('branch.' + Branch + '.merge');
      var Line := '    ' + Branch.PadRight(Width) + ' ';
      if Kinds[Branch] then
        Line := Line + 'rebases onto remote ' + ShortRefName(Merges[0])
      else
        Line := Line + IfThen(HasRebase, ' ', '') + 'merges with remote ' +
            ShortRefName(Merges[0]);
      EmitLine(Line);
      for var I := 1 to High(Merges) do
        EmitLine(
          '    ' + StringOfChar(' ', Width) + ' ' + IfThen(HasRebase, ' ', '') +
              '   and with remote ' + ShortRefName(Merges[I])
        );
    end;
  finally
    Kinds.Free;
  end;
  ShowPushes(Repo, Settings, Refs, IsQueried);
end;

procedure ListRemotes(const Repo: TRepo; IsVerbose: Boolean);
begin
  var Sorted := RemoteNames(Repo.Config);
  TArray.Sort<string>(Sorted);
  for var Name in Sorted do
  begin
    if not IsVerbose then
    begin
      EmitLine(Name);
      Continue;
    end;
    var Settings := RemoteSettings(Repo.Config, Name);
    if not Settings.IsConfigured then
    begin
      EmitLine(Name);
      Continue;
    end;
    var Filter := '';
    if Settings.IsPromisor and (Settings.Filter <> '') then
      Filter := ' [' + Settings.Filter + ']';
    EmitLine(Name + #9 + Settings.Url + ' (fetch)' + Filter);
    for var Url in Settings.PushUrls do
      EmitLine(Name + #9 + Url + ' (push)');
  end;
end;

function UpdateRemotes(const Context: TContext; const Arguments: TArray<string>): Integer;
begin
  var Args := TArgs.Create(Arguments, 'p|prune v|verbose');
  var Config := Context.Repo.Config;
  var Names := Args.All;
  if Length(Names) = 0 then
    if Length(Config.GetAll('remotes.default')) > 0 then
      Names := ['default']
    else
      for var Name in RemoteNames(Config) do
        if not Config.GetBool('remote.' + Name + '.skipdefaultupdate', False) then
          Names := Names + [Name];
  var Fetch: TCommandProc;
  FindCommand('fetch', Fetch);
  var Start: TArray<string> := ['--multiple'];
  if Args.Has('prune') then
    Start := Start + ['--prune'];
  if Args.Has('verbose') then
    Start := Start + ['--verbose'];
  if Length(Names) = 0 then
    Exit(0);
  Context.Arguments := Start + Names;
  Result := Fetch(Context);
end;

function RunRemote(const Context: TContext): Integer;
begin
  Result := 0;
  // --verbose comes before the subcommand
  var IsVerbose := False;
  var Arguments := Context.Arguments;
  while (Length(Arguments) > 0) and ((Arguments[0] = '-v') or (Arguments[0] = '--verbose')) do
  begin
    IsVerbose := True;
    Arguments := Copy(Arguments, 1, Length(Arguments));
  end;
  if Length(Arguments) = 0 then
  begin
    ListRemotes(Context.Repo, IsVerbose);
    Exit;
  end;
  var Verb := Arguments[0];
  Arguments := Copy(Arguments, 1, Length(Arguments));
  case Verb of
    'add': AddRemote(Context, Arguments);
    'rename': RenameRemote(Context, Arguments);
    'remove', 'rm': RemoveRemote(Context, Arguments);
    'set-url': SetUrl(Context, Arguments);
    'get-url': GetUrl(Context, Arguments);
    'set-branches': SetBranches(Context, Arguments);
    'set-head': SetHead(Context, Arguments);
    'prune': PruneRemotes(Context, Arguments);
    'update':
    begin
      if IsVerbose then
        Arguments := ['-v'] + Arguments;
      Result := UpdateRemotes(Context, Arguments);
    end;
    'show':
    begin
      var Args := TArgs.Create(Arguments, 'n');
      if Length(Args.All) = 0 then
        ListRemotes(Context.Repo, IsVerbose);
      for var Name in Args.All do
        ShowRemote(Context, Name, not Args.Has('n'));
    end;
  else
    if Verb.StartsWith('-') then
      TArgs.Create([Verb], 'v|verbose');
    raise EPit.CreateError('unknown subcommand: `' + Verb + '''', 129);
  end;
end;

{ ls-remote }

// Compares numbers in the names as numbers
function CompareVersions(const X, Y: string): Integer;
begin
  var I := 1;
  var J := 1;
  while (I <= Length(X)) and (J <= Length(Y)) do
  begin
    if CharInSet(X[I], ['0'..'9']) and CharInSet(Y[J], ['0'..'9']) then
    begin
      var A := '';
      while (I <= Length(X)) and CharInSet(X[I], ['0'..'9']) do
      begin
        A := A + X[I];
        Inc(I);
      end;
      var B := '';
      while (J <= Length(Y)) and CharInSet(Y[J], ['0'..'9']) do
      begin
        B := B + Y[J];
        Inc(J);
      end;
      A := A.TrimLeft(['0']);
      B := B.TrimLeft(['0']);
      if Length(A) <> Length(B) then
        Exit(Length(A) - Length(B));
      if A <> B then
        Exit(IfThen(A < B, -1, 1));
      Continue;
    end;
    if X[I] <> Y[J] then
      Exit(Ord(X[I]) - Ord(Y[J]));
    Inc(I);
    Inc(J);
  end;
  Result := (Length(X) - I) - (Length(Y) - J);
end;

procedure SortRemoteRefs(var Refs: TArray<TRemoteRef>; const Keys: TArray<string>);
begin
  for var Key in Keys do
  begin
    var Sign := 1;
    var Name := Key;
    if Name.StartsWith('-') then
    begin
      Sign := -1;
      Name := Name.Substring(1);
    end;
    if (Name <> 'refname') and (Name <> 'version:refname') and (Name <> 'v:refname') and
        (Name <> 'objectname') then
      raise EPit.CreateFmt('unknown field name: %s', [Name]);
    TArray.Sort<TRemoteRef>(
      Refs,
      TComparer<TRemoteRef>.Construct(
        function(const X, Y: TRemoteRef): Integer
        begin
          if Name = 'objectname' then
            Result := X.Id.CompareTo(Y.Id)
          else if Name = 'refname' then
            Result := CompareStr(X.Name, Y.Name)
          else
            Result := CompareVersions(X.Name, Y.Name);
          Result := Result * Sign;
        end
      )
    );
  end;
end;

function RunLsRemote(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'h|heads|branches t|tags refs q|quiet symref exit-code get-url exec|upload-pack= sort= ' +
        'o|server-option='
  );
  Result := 0;
  var Names := Args.All;
  var Config := Context.Config;
  var Name := '';
  if Length(Names) > 0 then
    Name := Names[0]
  else
  begin
    var Repo: TRepo := nil;
    try
      Repo := Context.Repo;
    except
      on EPit do
        raise EPit.Create('No remote configured to list refs from.');
    end;
    Name := DefaultRemote(Repo);
    if not RemoteSettings(Config, Name).IsConfigured then
      raise EPit.Create('No remote configured to list refs from.');
  end;
  var Settings := RemoteSettings(Config, Name);
  if Args.Has('get-url') then
  begin
    EmitLine(Settings.Url);
    Exit;
  end;
  if (Length(Names) = 0) and not Args.Has('quiet') then
    Note('From ' + Settings.Url);
  var Options := DefaultOptions;
  Options.Program_ := Args.Get('upload-pack', Settings.UploadPack);
  Options.Proxy := Settings.Proxy;
  Options.ServerOptions := Args.GetAll('server-option');
  var Start := Context.Directory;
  if Settings.IsConfigured then
    Start := Context.Repo.StartDirectory;
  var Prefixes: TArray<string> := nil;
  if Args.Has('branches') or Args.Has('tags') then
  begin
    if Args.Has('branches') then
      Prefixes := ['refs/heads/'];
    if Args.Has('tags') then
      Prefixes := Prefixes + ['refs/tags/'];
  end;
  var Remote := OpenRemote(Settings.Url, Start, Config, Options);
  var Refs := Remote.ListRefs(False, Prefixes);
  Remote.Close;

  var Lines := TVec<TRemoteRef>.Create;
  for var Item in Refs do
  begin
    var IsHead := Item.Name.StartsWith('refs/heads/');
    var IsTag := Item.Name.StartsWith('refs/tags/');
    if (Args.Has('branches') or Args.Has('tags')) and not (Args.Has('branches') and IsHead) and
        not (Args.Has('tags') and IsTag) or Args.Has('refs') and (Item.Name = 'HEAD') then
      Continue;
    var Shown := Default(TRemoteRef);
    Shown.Name := Item.Name;
    Shown.Id := Item.Id;
    Shown.Target := Item.Target;
    Lines.Add(Shown);
    if not Item.Peeled.IsZero and not Args.Has('refs') then
    begin
      Shown := Default(TRemoteRef);
      Shown.Name := Item.Name + '^{}';
      Shown.Id := Item.Peeled;
      Lines.Add(Shown);
    end;
  end;
  var Sorted := Lines.ToArray;
  if Args.Has('sort') then
    SortRemoteRefs(Sorted, Args.GetAll('sort'));
  var Count := 0;
  for var Item in Sorted do
  begin
    var Wanted := Length(Names) < 2;
    var Plain := Item.Name;
    if Plain.EndsWith('^{}') then
      Plain := Plain.Substring(0, Length(Plain) - 3);
    for var Pattern in Copy(Names, 1, Length(Names)) do
      Wanted := Wanted or WildMatch('*/' + Pattern, '/' + Plain, False);
    if not Wanted then
      Continue;
    Inc(Count);
    if Args.Has('symref') and (Item.Target <> '') then
      EmitLine('ref: ' + Item.Target + #9 + Item.Name);
    EmitLine(Item.Id.ToHex + #9 + Item.Name);
  end;
  if Args.Has('exit-code') and (Count = 0) then
    Result := 2;
end;

procedure RegisterRemoteCommands;
begin
  RegisterCommand('remote', 'List and change the known repositories', RunRemote);
  RegisterCommand('ls-remote', 'List the references of another repository', RunLsRemote);
end;

end.
