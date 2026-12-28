unit Pit.ShowBranch;

// Shows branches and their commits side by side (git-show-branch), and the older form of the log
// (git-whatchanged).

interface

procedure RegisterShowBranch;

implementation

uses
  Pit.Base,
  Pit.Command,
  Pit.History,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.Refs,
  Pit.Repo,
  Pit.Revisions,
  Pit.Wild,
  System.Generics.Collections,
  System.Math,
  System.SysUtils;

type
  TTip = record
    Name: string;
    Id: TOid;
    IsCurrent: Boolean;
  end;

function StepText(Generation: Integer): string;
begin
  Result := '';
  if Generation = 1 then
    Result := '^'
  else if Generation > 1 then
    Result := '~' + Generation.ToString;
end;

// Names the commits after the tips: along the first parents, then into the other parents of merges
function NameCommits(
  const Repo: TRepo;
  const Tips: TArray<TTip>;
  const Commits: TArray<TCommit>
): TDictionary<TOid, string>;
begin
  Result := TDictionary<TOid, string>.Create;
  var InList := THashSet<TOid>.Create;
  var Generations := TDictionary<TOid, Integer>.Create;
  var Bases := TDictionary<TOid, string>.Create;
  try
    for var Commit in Commits do
      InList.Add(Commit.Id);
    var Follow: TProc<TOid, string, Integer> :=
        procedure(Start: TOid; Name: string; First: Integer)
        begin
          var Id := Start;
          var Generation := First;
          while not Id.IsZero and InList.Contains(Id) and not Bases.ContainsKey(Id) do
          begin
            Generations.AddOrSetValue(Id, Generation);
            Bases.AddOrSetValue(Id, Name);
            Inc(Generation);
            Id := Repo.Objects.ReadCommit(Id).FirstParent;
          end;
        end;
    // The tips keep their names, and the first one to reach a commit names it
    for var Tip in Tips do
      if not Bases.ContainsKey(Tip.Id) then
      begin
        Generations.AddOrSetValue(Tip.Id, 0);
        Bases.AddOrSetValue(Tip.Id, Tip.Name);
      end;
    for var Commit in Commits do
      if Bases.ContainsKey(Commit.Id) then
        Follow(Commit.FirstParent, Bases[Commit.Id], Generations[Commit.Id] + 1);
    var IsChanged := True;
    while IsChanged do
    begin
      IsChanged := False;
      for var Commit in Commits do
        if Bases.ContainsKey(Commit.Id) then
          for var I := 1 to High(Commit.Parents) do
            if InList.Contains(Commit.Parents[I]) and not Bases.ContainsKey(Commit.Parents[I]) then
            begin
              var Name := Bases[Commit.Id] + StepText(Generations[Commit.Id]) + '^' +
                  (I + 1).ToString;
              Follow(Commit.Parents[I], Name, 0);
              IsChanged := True;
            end;
    end;
    for var Id in Bases.Keys.ToArray do
      Result.Add(Id, Bases[Id] + StepText(Generations[Id]));
  finally
    InList.Free;
    Generations.Free;
    Bases.Free;
  end;
end;

function RunShowBranch(const Context: TContext): Integer;
const
  // As many as git has room for
  MaxTips = 26;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'a|all r|remotes more= list no-name current sha1-name merge-base independent topo-order ' +
        'date-order topics sparse color=? no-color'
  );
  var Repo := Context.Repo;
  var Tips: TArray<TTip> := [];
  var Head := Repo.Refs.HeadBranch;
  var Add: TProc<string, TOid, string> :=
      procedure(Name: string; Id: TOid; Full: string)
      begin
        for var Tip in Tips do
          if Tip.Name = Name then
            Exit;
        var Tip := Default(TTip);
        Tip.Name := Name;
        if not Repo.Objects.TryPeel(Id, TObjectKind.Commit, Tip.Id) then
          Exit;
        Tip.IsCurrent := (Full <> '') and (Full = Head);
        if Length(Tips) >= MaxTips then
          raise EPit.CreateFmt('cannot handle more than %d revs.', [MaxTips]);
        Tips := Tips + [Tip];
      end;
  var AddGroup: TProc<string> :=
      procedure(Prefix: string)
      begin
        for var Item in Repo.Refs.List(Prefix) do
          Add(ShortRefName(Item.Name), Item.Id, Item.Name);
      end;
  for var Name in Args.All do
  begin
    var Id: TOid;
    if TryResolve(Repo, Name, Id) then
    begin
      Add(Name, Id, FullRefName(Repo, Name));
      Continue;
    end;
    if not HasWildcards(Name) then
      raise EPit.CreateFmt('bad sha1 reference %s', [Name]);
    for var Item in Repo.Refs.List do
      if WildMatch(Name, Item.Name, False) or WildMatch(Name, ShortRefName(Item.Name), False) then
        Add(ShortRefName(Item.Name), Item.Id, Item.Name);
  end;
  if Length(Args.All) = 0 then
  begin
    if Args.Has('all') or not Args.Has('remotes') then
      AddGroup('refs/heads/');
    if Args.Has('all') or Args.Has('remotes') then
      AddGroup('refs/remotes/');
  end;
  if Args.Has('current') and (Head <> '') and not Repo.HeadCommit.IsZero then
    Add(ShortRefName(Head), Repo.HeadCommit, Head);
  Result := 0;
  if Length(Tips) = 0 then
  begin
    Note('No revs to be shown.');
    Exit;
  end;
  if Args.Has('merge-base') then
  begin
    var Bases: TArray<TOid> := [Tips[0].Id];
    for var I := 1 to High(Tips) do
    begin
      var Next: TArray<TOid> := [];
      for var Base in Bases do
        for var Id in MergeBases(Repo.Objects, Base, Tips[I].Id) do
          if not TArray.Contains<TOid>(Next, Id) then
            Next := Next + [Id];
      Bases := Next;
    end;
    for var Id in Bases do
      EmitLine(Id.ToHex);
    Exit(Ord(Length(Bases) = 0));
  end;
  if Args.Has('independent') then
  begin
    for var I := 0 to High(Tips) do
    begin
      var IsReached := False;
      for var J := 0 to High(Tips) do
        IsReached := IsReached or
            (I <> J) and (Tips[I].Id <> Tips[J].Id) and
            IsAncestor(Repo.Objects, Tips[I].Id, Tips[J].Id) or
            (J < I) and (Tips[I].Id = Tips[J].Id);
      if not IsReached then
        EmitLine(Tips[I].Id.ToHex);
    end;
    Exit;
  end;

  var More := Args.GetInt('more', 0);
  if Args.Has('list') then
    More := -1;
  var Single := Length(Tips) = 1;
  for var I := 0 to High(Tips) do
  begin
    var Mark := '!';
    if More < 0 then
      Mark := ' ';
    if Tips[I].IsCurrent then
      Mark := '*';
    var Line := '';
    if not Single then
      if More < 0 then
        Line := Mark + ' '
      else
        Line := StringOfChar(' ', I) + Mark + ' ';
    if not Args.Has('no-name') or not Single then
      Line := Line + '[' + Tips[I].Name + '] ';
    if not Single or (More < 0) or (More = 0) then
      EmitLine(Line + Repo.Objects.ReadCommit(Tips[I].Id).Subject);
  end;
  if (More < 0) or Single and (More = 0) then
    Exit;
  if not Single then
    EmitLine(StringOfChar('-', Length(Tips)));

  var Ids: TArray<TOid> := [];
  var Reached: TArray<THashSet<TOid>> := [];
  for var Tip in Tips do
  begin
    Ids := Ids + [Tip.Id];
    Reached := Reached + [Reachable(Repo.Objects, [Tip.Id])];
  end;
  var Walk := Default(TWalkOptions);
  // Children always come before their parents
  Walk.Order := TWalkOrder.Topological;
  var Commits := WalkCommits(Repo.Objects, Ids, [], Walk);
  var Names := NameCommits(Repo, Tips, Commits);
  try
    var ShownCommon := False;
    for var Commit in Commits do
    begin
      var Count := 0;
      for var Items in Reached do
        Inc(Count, Ord(Items.Contains(Commit.Id)));
      var IsCommon := Count = Length(Tips);
      var IsMerge := Length(Commit.Parents) > 1;
      var IsTip := False;
      for var Tip in Tips do
        IsTip := IsTip or (Tip.Id = Commit.Id);
      if IsMerge and (Count = 1) and not IsTip and not Args.Has('sparse') then
        Continue;
      if ShownCommon then
      begin
        // After the first commit of all branches any other one counts
        if More <= 0 then
          Break;
        Dec(More);
      end;
      ShownCommon := ShownCommon or IsCommon;
      if Args.Has('topics') and Reached[0].Contains(Commit.Id) and not IsCommon then
        Continue;
      var Line := '';
      if not Single then
      begin
        for var I := 0 to High(Tips) do
          if not Reached[I].Contains(Commit.Id) then
            Line := Line + ' '
          else if IsMerge then
            Line := Line + '-'
          else if Tips[I].IsCurrent then
            Line := Line + '*'
          else
            Line := Line + '+';
        Line := Line + ' ';
      end;
      if Args.Has('sha1-name') then
        Line := Line + '[' + Repo.Objects.Abbreviate(Commit.Id) + '] '
      else if not Args.Has('no-name') then
        Line := Line + '[' + Names[Commit.Id] + '] ';
      EmitLine(Line + Commit.Subject);
    end;
  finally
    Names.Free;
    for var Items in Reached do
      Items.Free;
  end;
end;

function RunWhatChanged(const Context: TContext): Integer;
begin
  var Proc: TCommandProc;
  FindCommand('log', Proc);
  // The lists of files are the default, and merges have none
  var Has: TArray<string> := [];
  var ShowsOther := False;
  for var Text in Context.Arguments do
  begin
    if Text = '--' then
      Break;
    for var Name in [
      '-p',
      '-u',
      '--patch',
      '--stat',
      '--numstat',
      '--shortstat',
      '--name-only',
      '--name-status',
      '--summary',
      '--raw',
      '-s',
      '--no-patch'
    ] do
      ShowsOther := ShowsOther or (Text = Name);
  end;
  if not ShowsOther then
    Has := ['--raw'];
  Context.Arguments := Has + ['--no-merges'] + Context.Arguments;
  Result := Proc(Context);
end;

procedure RegisterShowBranch;
begin
  RegisterCommand('show-branch', 'Show branches and their commits', RunShowBranch);
  RegisterCommand('whatchanged', 'Show the history with the changed files', RunWhatChanged);
end;

end.
