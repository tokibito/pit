unit Pit.ShowBranch;

// Shows branches and their commits side by side (git-show-branch).

interface

procedure RegisterShowBranch;

implementation

uses
  Pit.Base,
  Pit.Command,
  Pit.DateFormat,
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
    // What the heading shows instead of the subject, for entries of reflogs
    Title: string;
  end;

// The first line, as git shows it here
function TitleOf(const Commit: TCommit): string;
begin
  Result := Commit.Subject;
  if Result.StartsWith('[PATCH] ') then
    Result := Result.Substring(8);
end;

function StepText(Generation: Integer): string;
begin
  Result := '';
  if Generation = 1 then
    Result := '^'
  else if Generation > 1 then
    Result := '~' + Generation.ToString;
end;

// All commits by time. Of equal times the one that was reached last comes first
function CommitsOf(const Repo: TRepo; const Tips: TArray<TOid>): TArray<TCommit>;
begin
  var Found := TVec<TCommit>.Create;
  var Seen := THashSet<TOid>.Create;
  // The next one is at the end
  var Pending := TVec<TCommit>.Create;
  var Add: TProc<TOid> :=
      procedure(Id: TOid)
      begin
        if not Seen.Add(Id) then
          Exit;
        var Commit := Repo.Objects.ReadCommit(Id);
        Pending.Add(Commit);
        var At := Pending.Count - 1;
        while (At > 0) and (Pending[At - 1].Time > Commit.Time) do
        begin
          Pending[At] := Pending[At - 1];
          Dec(At);
        end;
        Pending[At] := Commit;
      end;
  try
    for var Id in Tips do
      Add(Id);
    while Pending.Count > 0 do
    begin
      var Commit := Pending.Pop;
      Found.Add(Commit);
      for var Parent in Commit.Parents do
        Add(Parent);
    end;
    Result := Found.ToArray;
  finally
    Seen.Free;
  end;
end;

// Puts every commit after all its children. Of those that can come next it is the newest one, or the
// one that was reached last
function SortedCommits(const Commits: TArray<TCommit>; ByDate: Boolean): TArray<TCommit>;
begin
  Result := [];
  var Children := TDictionary<TOid, Integer>.Create;
  var Known := TDictionary<TOid, TCommit>.Create;
  var Queue := TCommitQueue.Create;
  var Stack := TVec<TCommit>.Create;
  var Sorted := TVec<TCommit>.Create;
  try
    for var Commit in Commits do
    begin
      Children.Add(Commit.Id, 0);
      Known.Add(Commit.Id, Commit);
    end;
    for var Commit in Commits do
      for var Parent in Commit.Parents do
        if Children.ContainsKey(Parent) then
          Children[Parent] := Children[Parent] + 1;
    for var I := 0 to High(Commits) do
      if ByDate then
      begin
        if Children[Commits[I].Id] = 0 then
          Queue.Push(Commits[I]);
      end
        // The newest one at the end
      else if Children[Commits[High(Commits) - I].Id] = 0 then
        Stack.Add(Commits[High(Commits) - I]);
    while (Queue.Count > 0) or (Stack.Count > 0) do
    begin
      var Commit: TCommit;
      if ByDate then
        Commit := Queue.Pop
      else
        Commit := Stack.Pop;
      Sorted.Add(Commit);
      for var Parent in Commit.Parents do
        if Children.ContainsKey(Parent) then
        begin
          Children[Parent] := Children[Parent] - 1;
          if Children[Parent] > 0 then
            Continue;
          if ByDate then
            Queue.Push(Known[Parent])
          else
            Stack.Add(Known[Parent]);
        end;
    end;
    Result := Sorted.ToArray;
  finally
    Children.Free;
    Known.Free;
  end;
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

// The entries of a reflog that `--reflog[=COUNT[,FIRST]]` asks for
function ReflogTips(const Repo: TRepo; const Args: TArgs): TArray<TTip>;
const
  DefaultCount = 4;
  MaxTips = 26;
begin
  for var Name in ['all', 'remotes', 'independent', 'merge-base', 'more'] do
    if Args.Has(Name) and ((Name <> 'more') or (Args.GetInt('more', 0) > 0)) then
      raise EPit.Create(
        'options ''--reflog'' and ''--all/--remotes/--independent/--merge-base'' cannot be ' +
            'used together'
      );
  var Text := Args.Get('reflog');
  var Count := DefaultCount;
  var First := 0;
  var Comma := Text.IndexOf(',');
  var From := '';
  if Comma >= 0 then
  begin
    From := Text.Substring(Comma + 1);
    Text := Text.Substring(0, Comma);
  end;
  if (Text <> '') and not TryStrToInt(Text, Count) then
    raise EPit.CreateError('unrecognized reflog param ''' + Args.Get('reflog') + '''', 129);
  if Count <= 0 then
    Count := DefaultCount;
  if Length(Args.All) > 1 then
    raise EPit.Create('--reflog option needs one branch name');
  if Count > MaxTips then
    raise EPit.CreateFmt('only %d entries can be shown at one time.', [MaxTips]);
  var Name := Repo.Refs.HeadBranch;
  if Name = '' then
    Name := 'HEAD';
  if Length(Args.All) = 1 then
    Name := Args.All[0];
  var Full := FullRefName(Repo, Name);
  if Full = '' then
    raise EPit.CreateFmt('no such ref %s', [Name]);
  // The commits are the ones of HEAD, but the texts those of its branch
  var Own := Repo.Refs.ReadLog(Full);
  var Entries := Own;
  if (Full = 'HEAD') and (Repo.Refs.HeadBranch <> '') then
    Entries := Repo.Refs.ReadLog(Repo.Refs.HeadBranch);
  var Dates := TDateMode.Parse('relative');
  var TimeOf: TFunc<Integer, Int64> :=
      function(Index: Integer): Int64
      begin
        var Who: string;
        var Email: string;
        var Zone: string;
        SplitIdent(Entries[High(Entries) - Index].Who, Who, Email, Result, Zone);
      end;
  if (From <> '') and not TryStrToInt(From, First) then
  begin
    var Limit := ParseLooseDate(From.TrimLeft(['@']));
    if From.StartsWith('@') then
      Limit := ParseLooseDate(From);
    while (First < High(Entries)) and (TimeOf(First) > Limit) do
      Inc(First);
  end;
  Result := [];
  for var I := First to Min(First + Count - 1, Min(High(Entries), High(Own))) do
  begin
    var Tip := Default(TTip);
    Tip.Name := Name + '@{' + I.ToString + '}';
    if not Repo.Objects.TryPeel(
      Own[High(Own) - I].NewId,
      TObjectKind.Commit,
      Tip.Id
    ) then
      Continue;
    // git shows the text of the entry after this one
    var Entry := Entries[High(Entries) - Max(I - 1, 0)];
    var Message := Entry.Message;
    if Message = '' then
      Message := '(none)';
    Tip.Title := '(' + Dates.ShowIdent(Entry.Who) + ') ' + Message;
    Result := Result + [Tip];
  end;
end;

function RunShowBranch(const Context: TContext): Integer;
const
  // As many as git has room for
  MaxTips = 26;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'g|reflog=? a|all r|remotes more= list no-name current sha1-name merge-base independent topo-order ' +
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
  if Args.Has('reflog') then
    Tips := ReflogTips(Repo, Args)
  else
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
  if (Length(Args.All) = 0) and not Args.Has('reflog') then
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
    if More < 0 then
      Line := Mark + ' '
    else if not Single then
      Line := StringOfChar(' ', I) + Mark + ' ';
    if not Args.Has('no-name') or not Single then
      Line := Line + '[' + Tips[I].Name + '] ';
    if not Single or (More < 0) or (More = 0) then
      if (Tips[I].Title <> '') and (not Single or (More < 0)) then
        EmitLine(Line + Tips[I].Title)
      else
        EmitLine(Line + TitleOf(Repo.Objects.ReadCommit(Tips[I].Id)));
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
  var Commits := SortedCommits(
    CommitsOf(Repo, Ids),
    Args.LastOf('date-order topo-order') = 'date-order'
  );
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
      EmitLine(Line + TitleOf(Commit));
    end;
  finally
    Names.Free;
    for var Items in Reached do
      Items.Free;
  end;
end;

procedure RegisterShowBranch;
begin
  RegisterCommand('show-branch', 'Show branches and their commits', RunShowBranch);
end;

end.
