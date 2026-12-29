unit Pit.RevList;

// Lists commits and what belongs to them for scripts (git-rev-list).

interface

procedure RegisterRevList;

implementation

uses
  Pit.Base,
  Pit.Command,
  Pit.DiffOptions,
  Pit.Files,
  Pit.Format,
  Pit.Graph,
  Pit.History,
  Pit.Log,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.PathSpec,
  Pit.Repo,
  Pit.RevArgs,
  Pit.RevWalk,
  Pit.TreeScan,
  System.Generics.Collections,
  System.Math,
  System.SysUtils;

type
  TRevLister = class(TRefObject)
  private
    FRepo: TRepo;
    FArgs: TArgs;
    FInput: TRevInput;
    FSpec: TPathSpec;
    FFormat: TCommitFormat;
    // nil without --graph
    FGraph: TGraph;
    FAbbrevSize: Integer;
    FShortens: Boolean;
    // Only names are shown
    FIsBare: Boolean;
    // Also lists trees and files
    FObjects: Boolean;
    // The hidden commits next to the others, whose contents the reader of the list knows
    FEdges: TVec<TOid>;
    // More hidden commits, which are not shown
    FPassed: TVec<TOid>;
    function IdText(const Id: TOid): string;
    function TextOfItem(const Item: TRevItem): string;
    procedure ShowOne(const Item: TRevItem);
    procedure ShowCounts(const Items: TArray<TRevItem>; Objects: Integer);
    procedure Bisect(const Commits: TArray<TCommit>);
    function ObjectsOf(const Commits: TArray<TCommit>; const PerCommit: TProc<Integer>): TArray<
      string
    >;
  public
    constructor Create(const Context: TContext);
    function Run: Integer;
  end;

const
  RevListFlags = RevFlags + FormatFlags +
      ' graph no-graph timestamp count quiet header abbrev=? no-abbrev commit-header ' +
      'no-commit-header objects objects-edge objects-edge-aggressive no-object-names ' +
      'object-names in-commit-order disk-usage=? use-bitmap-index bisect-vars bisect-all ' +
      'verify-objects progress= ';

constructor TRevLister.Create(const Context: TContext);
begin
  inherited Create;
  FRepo := Context.Repo;
  FArgs := TArgs.Create(Context.Arguments, RevListFlags);
  for var Name in ['objects', 'objects-edge', 'objects-edge-aggressive', 'verify-objects'] do
    FObjects := FObjects or FArgs.Has(Name);
  FInput := TRevInput.Create(FRepo, FArgs, FObjects);
  FSpec := TPathSpec.Create(FRepo, FInput.Paths);
  case FArgs.LastOf('abbrev-commit oneline no-abbrev-commit') of
    'abbrev-commit', 'oneline': FShortens := True;
  end;
end;

function TRevLister.IdText(const Id: TOid): string;
begin
  if not FShortens then
    Exit(Id.ToHex);
  if FAbbrevSize > 0 then
    Result := FRepo.Objects.Abbreviate(Id, FAbbrevSize)
  else
    Result := FRepo.Objects.Abbreviate(Id);
end;

// Without the last line break
function TRevLister.TextOfItem(const Item: TRevItem): string;
begin
  var Mark := MarkOf(Item, FArgs);
  Result := '';
  var Time := '';
  if FArgs.Has('timestamp') then
    Time := Item.Commit.Time.ToString + ' ';
  if (Mark <> #0) and (FGraph = nil) then
    Result := Result + Mark;
  Result := Result + IdText(Item.Commit.Id);
  if FArgs.Has('parents') then
    for var Parent in Item.Parents do
      Result := Result + ' ' + IdText(Parent);
  if FArgs.Has('children') then
    for var Child in Item.Children do
      Result := Result + ' ' + IdText(Child);
  if FArgs.Has('header') then
  begin
    var Data := TextOf(FRepo.Objects.Read(Item.Commit.Id).Data);
    var Body := Data.IndexOf(#10#10);
    Exit(
      Time + Result + NewLine + Data.Substring(0, Body + 2) +
          IndentText(Data.Substring(Body + 2), '    ') + #0
    );
  end;
  if FFormat = nil then
    Exit(Time + Result);
  var Details := TCommitContext.None;
  Details.Side := SideOf(Item, FArgs);
  if FFormat.IsUser then
  begin
    // The template comes after the name
    var Text := Chomp(FFormat.Show(Item.Commit, Details));
    if FArgs.LastOf('commit-header no-commit-header') = 'no-commit-header' then
      Exit(Text);
    Exit(Time + 'commit ' + Result + NewLine + Text);
  end;
  if FFormat.IsOneLine then
    Exit(Time + Result + ' ' + Item.Commit.Subject);
  // The formats of the log begin with the line `commit ID`
  var Text := FFormat.Show(Item.Commit, Details);
  Text := Text.Substring(Text.IndexOf(NewLine) + 1);
  Result := Time + 'commit ' + Result + NewLine + Text;
end;

procedure TRevLister.ShowOne(const Item: TRevItem);
begin
  if FIsBare and not Item.IsBoundary then
  begin
    EmitLine(IdText(Item.Commit.Id));
    Exit;
  end;
  var Text := TextOfItem(Item);
  if FGraph = nil then
  begin
    Emit(Text);
    if not FArgs.Has('header') then
      EmitLine('');
    Exit;
  end;
  var Dot := MarkOf(Item, FArgs);
  if Dot = '-' then
    Dot := 'o'
  else if Dot = #0 then
    Dot := '*';
  FGraph.Next(Item.Commit.Id, Item.Drawn, Dot);
  while not FGraph.IsAtCommit do
    EmitLine(FGraph.NextLine);
  for var Part in Text.Split([NewLine]) do
    EmitLine(FGraph.NextLine + Part);
  while not FGraph.IsDone do
    EmitLine(FGraph.NextLine);
end;

{ --bisect }

// How many steps are left with so many commits
function BisectSteps(Count: Integer): Integer;
begin
  if Count < 3 then
    Exit(0);
  Result := 0;
  var Power := 1;
  while Power * 2 <= Count do
  begin
    Power := Power * 2;
    Inc(Result);
  end;
  if Power >= 3 * (Count - Power) then
    Dec(Result);
end;

procedure TRevLister.Bisect(const Commits: TArray<TCommit>);
begin
  var Count := Length(Commits);
  if Count = 0 then
  begin
    if FArgs.Has('bisect-vars') then
      raise EPit.CreateSilent(1);
    Exit;
  end;
  var InSet := TDictionary<TOid, Integer>.Create;
  var Weights: TArray<Integer> := [];
  SetLength(Weights, Count);
  try
    for var I := 0 to High(Commits) do
      InSet.AddOrSetValue(Commits[I].Id, I);
    // What a commit reaches among the others
    var WeightOf: TFunc<Integer, Integer> :=
        function(Index: Integer): Integer
        begin
          var Seen := THashSet<Integer>.Create;
          var Pending := TVec<Integer>.Create;
          Pending.Add(Index);
          Seen.Add(Index);
          while Pending.Count > 0 do
            for var Parent in Commits[Pending.Pop].Parents do
            begin
              var At: Integer;
              if InSet.TryGetValue(Parent, At) and Seen.Add(At) then
                Pending.Add(At);
            end;
          Result := Seen.Count;
          Seen.Free;
        end;
    var Best := -1;
    var ShowsAll := FArgs.Has('bisect-all');
    var ParentsOf: TFunc<Integer, TArray<Integer>> :=
        function(Index: Integer): TArray<Integer>
        begin
          Result := [];
          for var Parent in Commits[Index].Parents do
          begin
            var At: Integer;
            if InSet.TryGetValue(Parent, At) then
              Result := Result + [At];
          end;
        end;
    // From old to new: first those without parents, then merges, which need a walk each, and then
    // the others, each after its parent. The first one in the middle is taken.
    for var I := High(Commits) downto 0 do
      if Length(ParentsOf(I)) = 0 then
        Weights[I] := 1;
    for var I := High(Commits) downto 0 do
      if (Length(ParentsOf(I)) > 1) and ((Best < 0) or ShowsAll) then
      begin
        Weights[I] := WeightOf(I);
        if Abs(2 * Weights[I] - Count) <= 1 then
          Best := I;
      end;
    var IsDone := False;
    while not IsDone and ((Best < 0) or ShowsAll) do
    begin
      IsDone := True;
      for var I := High(Commits) downto 0 do
      begin
        if (Weights[I] > 0) or ((Best >= 0) and not ShowsAll) then
          Continue;
        var Parent := ParentsOf(I)[0];
        if Weights[Parent] = 0 then
          Continue;
        IsDone := False;
        Weights[I] := Weights[Parent] + 1;
        if Abs(2 * Weights[I] - Count) <= 1 then
          Best := I;
      end;
    end;
    var Distance: TFunc<Integer, Integer> :=
        function(Index: Integer): Integer
        begin
          Result := Min(Weights[Index], Count - Weights[Index]);
        end;
    if (Best < 0) or ShowsAll then
      // The oldest of equally good ones
      for var I := High(Commits) downto 0 do
        if (Best < 0) or (Distance(I) > Distance(Best)) then
          Best := I;
    if ShowsAll then
    begin
      var Keys: TArray<string> := [];
      for var I := 0 to High(Commits) do
        Keys := Keys +
            [PadNumber(MaxInt - Distance(I), 10) + Commits[I].Id.ToHex + PadNumber(I, 10)];
      TArray.Sort<string>(Keys);
      // The names of references go with the distance
      var Names := TCommitFormat.Create(FRepo, 'format:%D', False, False, True);
      for var Key in Keys do
      begin
        var I := StrToInt(Key.Substring(Length(Key) - 10));
        var Text := Names.Show(Commits[I]);
        if Text <> '' then
          Text := Text + ', ';
        EmitLine(
          IdText(Commits[I].Id) + ' (' + Text + 'dist=' + Distance(I).ToString + ')'
        );
      end;
    end
    else if not FArgs.Has('bisect-vars') then
    begin
      if (Best >= 0) and not FArgs.Has('quiet') then
      begin
        var Item := TRevItem.Create;
        Item.Commit := Commits[Best];
        ShowOne(Item);
      end;
      Exit;
    end;
    if not FArgs.Has('bisect-vars') then
      Exit;
    var Name := '';
    var Good := 0;
    var Bad := 0;
    if Best >= 0 then
    begin
      Name := Commits[Best].Id.ToHex;
      Good := Count - Weights[Best] - 1;
      Bad := Weights[Best] - 1;
    end;
    if ShowsAll then
      EmitLine('------');
    EmitLine('bisect_rev=''' + Name + '''');
    EmitLine('bisect_nr=' + Max(Good, Bad).ToString);
    EmitLine('bisect_good=' + Good.ToString);
    EmitLine('bisect_bad=' + Bad.ToString);
    EmitLine('bisect_all=' + Count.ToString);
    EmitLine('bisect_steps=' + BisectSteps(Count).ToString);
  finally
    InSet.Free;
  end;
end;

{ --objects }

// The lines of the objects: those that were named, then trees and files in the order in which the
// commits show them first. PerCommit is told how many there are after each commit.
function TRevLister.ObjectsOf(
  const Commits: TArray<TCommit>;
  const PerCommit: TProc<Integer>
): TArray<string>;
begin
  var Lines := TVec<string>.Create;
  var Seen := THashSet<TOid>.Create;
  try
    var HidesNames := FArgs.Has('no-object-names');
    var Add: TProc<TOid, string> :=
        procedure(Id: TOid; Path: string)
        begin
          if HidesNames then
            Lines.Add(Id.ToHex)
          else
            Lines.Add(Id.ToHex + ' ' + Path);
        end;
    var HasSpec := not FSpec.IsEmpty;
    var Scan := TTreeScan.Create;
    var AddTree: TProc<TOid, string, Boolean> := nil;
    AddTree :=
        procedure(Id: TOid; Path: string; IsShown: Boolean)
        begin
          if not Seen.Add(Id) then
            Exit;
          if IsShown then
            Add(Id, Path);
          // Nothing below a directory that is left out as a whole
          if HasSpec and IsShown and (Path <> '') then
            for var Item in FSpec.Items do
              if Item.Excluded and (Item.Attributes = '') and Item.Matches(Path) then
                Exit;
          var Prefix := Path;
          if Path <> '' then
            Prefix := Path + '/';
          // Most entries were seen before: only the names of the others are read
          var Data := FRepo.Objects.ReadKind(Id, TObjectKind.Tree);
          var Cursor := TTreeCursor.Create(Data);
          for var Start in Scan.NewEntries(Path, Data) do
          begin
            Cursor.MoveTo(Start);
            if Cursor.IsSubmodule then
              Continue;
            var Entry := Cursor.Id;
            if Seen.Contains(Entry) then
              Continue;
            var Below := Prefix + Cursor.Name;
            if Cursor.IsTree then
            begin
              if not IsShown or not HasSpec or FSpec.CanMatchBelow(Below) then
                AddTree(Entry, Below, IsShown);
            end
            else if (not IsShown or not HasSpec or FSpec.Matches(Below)) and Seen.Add(Entry) and
                IsShown then
              Add(Entry, Below);
          end;
        end;
    for var Id in FEdges.ToArray + FPassed.ToArray do
      AddTree(FRepo.Objects.ReadCommit(Id).Tree, '', False);
    for var Item in FInput.Objects do
      if FRepo.Objects.Read(Item.Id).Kind = TObjectKind.Tree then
        AddTree(Item.Id, Item.Source, True)
      else if Seen.Add(Item.Id) then
        Add(Item.Id, Item.Source);
    for var Commit in Commits do
    begin
      AddTree(Commit.Tree, '', True);
      if Assigned(PerCommit) then
        PerCommit(Lines.Count);
    end;
    Result := Lines.ToArray;
  finally
    Seen.Free;
  end;
end;

function HumanSize(const Size: Int64): string;
const
  Units: array[0..2] of string = ('KiB', 'MiB', 'GiB');
begin
  if Size = 1 then
    Exit('1 byte');
  if Size < 1024 then
    Exit(Size.ToString + ' bytes');
  var Value: Double := Size;
  var Index := -1;
  while (Value >= 1024) and (Index < High(Units)) do
  begin
    Value := Value / 1024;
    Inc(Index);
  end;
  Result := Format('%.2f', [Value]) + ' ' + Units[Index];
end;

procedure TRevLister.ShowCounts(const Items: TArray<TRevItem>; Objects: Integer);
begin
  var Left := 0;
  var Right := 0;
  var Same := 0;
  var MarksCopies := FArgs.Has('cherry-mark') or FArgs.Has('cherry');
  for var Item in Items do
    if Item.IsCopy and MarksCopies then
      Inc(Same)
    else if Item.IsLeft then
      Inc(Left)
    else
      Inc(Right);
  var Line := (Left + Right + Objects).ToString;
  if FArgs.Has('left-right') then
    Line := Left.ToString + #9 + Right.ToString;
  if MarksCopies then
    Line := Line + #9 + Same.ToString;
  EmitLine(Line);
end;

function TRevLister.Run: Integer;
begin
  Result := 0;
  if FInput.IsEmpty and (Length(FInput.Objects) = 0) and not FArgs.Has('ignore-missing') then
    raise EPit.CreateError('usage: pit rev-list [<options>] <commit>... [--] [<path>...]', 129);
  if FArgs.Has('notes') then
    raise EPit.Create('rev-list does not support display of notes');
  var Walk := ParseRevOptions(FRepo, FArgs, FInput, FSpec);
  var Bisects := FArgs.Has('bisect') or FArgs.Has('bisect-vars') or FArgs.Has('bisect-all');
  if FArgs.LastOf('graph no-graph') = 'graph' then
  begin
    FGraph := TGraph.Create([]);
    Walk.Graph := True;
    Walk.Rewrite := True;
    if Walk.Order = TRevOrder.ByDate then
      Walk.Order := TRevOrder.Topological;
  end;
  var Options := ParseShowOptions(FRepo, FArgs);
  FAbbrevSize := Options.AbbrevSize;
  if FArgs.LastOf('oneline pretty format') <> '' then
    FFormat := FormatFrom(FRepo, FArgs, Options);

  FIsBare := (FGraph = nil) and (FFormat = nil);
  var Extras: TArray<string> := [
    'timestamp',
    'parents',
    'children',
    'header',
    'left-right',
    'cherry-mark',
    'cherry'
  ];
  for var Name in Extras do
    FIsBare := FIsBare and not FArgs.Has(Name);

  // Everything else needs all commits first
  var IsPlain := not Bisects and not FObjects and not FArgs.Has('count') and
      not FArgs.Has('disk-usage') and not FArgs.Has('quiet');
  var Found := TVec<TRevItem>.Create;
  FEdges := TVec<TOid>.Create;
  FPassed := TVec<TOid>.Create;
  // Only the number of the commits
  var OnlyCounts := FArgs.Has('count') and not Bisects and not FObjects and
      not FArgs.Has('disk-usage') and not FArgs.Has('left-right') and
      not FArgs.Has('cherry-mark') and
      not FArgs.Has('cherry');
  var Number := 0;
  // Without hidden commits there is no edge
  if FObjects and (Length(Walk.Hidden) > 0) then
    Walk.OnEdge :=
        procedure(Id: TOid; Passed: Boolean)
        begin
          if Passed then
            FPassed.Add(Id)
          else if not TArray.Contains<TOid>(FEdges.ToArray, Id) then
            FEdges.Add(Id);
        end;
  WalkRevisions(
    FRepo,
    Walk,
    function(Item: TRevItem): Boolean
    begin
      Result := True;
      if OnlyCounts then
        Inc(Number)
      else if IsPlain then
        ShowOne(Item)
      else
        Found.Add(Item);
    end
  );
  if IsPlain then
    Exit;
  if OnlyCounts then
  begin
    EmitLine(Number.ToString);
    Exit;
  end;
  var Commits: TArray<TCommit> := [];
  SetLength(Commits, Found.Count);
  for var I := 0 to Found.Count - 1 do
    Commits[I] := Found[I].Commit;
  if Bisects then
  begin
    Bisect(Commits);
    Exit;
  end;
  var Counts: TArray<Integer> := [];
  var Objects: TArray<string> := [];
  if FObjects and FArgs.Has('in-commit-order') then
    Objects := ObjectsOf(
      Commits,
      procedure(Count: Integer)
      begin
        Counts := Counts + [Count];
      end
    )
  else if FObjects then
    Objects := ObjectsOf(Commits, nil);
  if FArgs.Has('disk-usage') then
  begin
    var Total: Int64 := 0;
    for var Commit in Commits do
      Inc(Total, FRepo.Objects.DiskSize(Commit.Id));
    for var Line in Objects do
      Inc(Total, FRepo.Objects.DiskSize(TOid.Parse(Line.Substring(0, HexSize))));
    case FArgs.Get('disk-usage') of
      '': EmitLine(Total.ToString);
      'human': EmitLine(HumanSize(Total));
    else
      raise EPit.CreateFmt(
        'invalid value for ''--disk-usage'': ''%s'', the only allowed format is ''human''',
        [FArgs.Get('disk-usage')]
      );
    end;
    Exit;
  end;
  if FArgs.Has('count') then
  begin
    ShowCounts(Found.ToArray, Length(Objects));
    Exit;
  end;
  if FArgs.Has('quiet') then
    Exit;
  if FArgs.Has('objects-edge') or FArgs.Has('objects-edge-aggressive') then
    for var Id in FEdges.ToArray do
      EmitLine('-' + IdText(Id));
  for var I := 0 to Found.Count - 1 do
  begin
    ShowOne(Found[I]);
    if not FArgs.Has('in-commit-order') then
      Continue;
    var First := 0;
    if I > 0 then
      First := Counts[I - 1];
    for var J := First to Counts[I] - 1 do
      EmitLine(Objects[J]);
  end;
  if not FArgs.Has('in-commit-order') then
    for var Line in Objects do
      EmitLine(Line);
end;

function RunRevList(const Context: TContext): Integer;
begin
  Result := TRevLister.Create(Context).Run;
end;

procedure RegisterRevList;
begin
  RegisterCommand('rev-list', 'List the names of commits and objects', RunRevList);
end;

end.
