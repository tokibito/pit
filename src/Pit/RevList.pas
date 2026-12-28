unit Pit.RevList;

// Lists commits and what belongs to them for scripts (git-rev-list).

interface

procedure RegisterRevList;

implementation

uses
  Pit.Base,
  Pit.Command,
  Pit.CommitPatch,
  Pit.Dates,
  Pit.Files,
  Pit.Format,
  Pit.History,
  Pit.Input,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.PathSpec,
  Pit.Refs,
  Pit.Repo,
  Pit.Revisions,
  Pit.Wild,
  System.Generics.Collections,
  System.Math,
  System.RegularExpressions,
  System.SysUtils;

type
  TRevLister = class(TRefObject)
  private
    FRepo: TRepo;
    FArgs: TArgs;
    FRevisions: TRevisionSet;
    // Named tags, trees and files
    FOthers: TVec<string>;
    FOtherIds: TVec<TOid>;
    FSpec: TPathSpec;
    // Of A...B: what the left side reaches
    FLeft: THashSet<TOid>;
    // Commits whose changes are on both sides
    FSame: THashSet<TOid>;
    FFormat: TCommitFormat;
    // Also lists trees and files
    FObjects: Boolean;
    procedure AddName(const Name: string);
    procedure AddGroup(const Prefix, Pattern: string; const Excluded: TArray<string>);
    procedure ReadNames(const Arguments: TArray<string>);
    function Keep(const Commit: TCommit): Boolean;
    function IdText(const Id: TOid): string;
    procedure FindSides(const Commits: TArray<TCommit>);
    function MarkOf(const Commit: TCommit): string;
    procedure ShowOne(const Commit: TCommit; const Mark: string; const Extra: TArray<TOid>);
    function Boundary(const Commits: TArray<TCommit>): TArray<TCommit>;
    procedure Bisect(const Commits: TArray<TCommit>);
    function ObjectsOf(const Commits: TArray<TCommit>; const PerCommit: TProc<Integer>): TArray<
      string
    >;
  public
    constructor Create(const Context: TContext);
    destructor Destroy; override;
    function Run: Integer;
  end;

const
  RevListFlags =
      'all branches=? tags=? remotes=? glob= exclude= not max-count|n= # skip= since|after= ' +
      'until|before= max-age= min-age= author= committer= grep= i|regexp-ignore-case ' +
      'F|fixed-strings E|extended-regexp invert-grep merges no-merges min-parents= ' +
      'max-parents= no-min-parents no-max-parents first-parent reverse topo-order date-order ' +
      'author-date-order parents children timestamp left-right left-only right-only ' +
      'cherry-pick cherry-mark cherry boundary count quiet header pretty=? format= oneline ' +
      'abbrev-commit no-abbrev-commit abbrev= no-abbrev commit-header no-commit-header objects ' +
      'objects-edge objects-edge-aggressive no-object-names object-names in-commit-order ' +
      'disk-usage=? use-bitmap-index bisect bisect-vars bisect-all stdin no-walk=? do-walk ' +
      'ancestry-path full-history dense sparse verify-objects ignore-missing ' +
      'progress= date=';

constructor TRevLister.Create(const Context: TContext);
begin
  inherited Create;
  FRepo := Context.Repo;
  FArgs := TArgs.Create(Context.Arguments, RevListFlags);
  FOthers := TVec<string>.Create;
  FOtherIds := TVec<TOid>.Create;
  for var Name in ['objects', 'objects-edge', 'objects-edge-aggressive', 'verify-objects'] do
    FObjects := FObjects or FArgs.Has(Name);
  ReadNames(Context.Arguments);
end;

destructor TRevLister.Destroy;
begin
  FLeft.Free;
  FSame.Free;
  inherited Destroy;
end;

procedure TRevLister.AddName(const Name: string);
begin
  if TryAddRevision(FRepo, Name, FRevisions) then
  begin
    // A tag that was named is an object of its own
    var Id: TOid;
    if FObjects and not Name.StartsWith('^') and TryResolve(FRepo, Name, Id) then
      while FRepo.Objects.Read(Id).Kind = TObjectKind.Tag do
      begin
        var Tag := FRepo.Objects.ReadTag(Id);
        FOthers.Add(Tag.Name);
        FOtherIds.Add(Id);
        Id := Tag.Target;
      end;
    Exit;
  end;
  var Id: TOid;
  var Text := Name.TrimLeft(['^']);
  if TryResolve(FRepo, Text, Id) then
  begin
    if FObjects and not Name.StartsWith('^') then
    begin
      var Path := '';
      if Text.Contains(':') then
        Path := Text.Substring(Text.IndexOf(':') + 1);
      FOthers.Add(Path);
      FOtherIds.Add(Id);
    end;
    Exit;
  end;
  if FArgs.Has('ignore-missing') then
    Exit;
  raise UnknownRevision(Name);
end;

procedure TRevLister.AddGroup(const Prefix, Pattern: string; const Excluded: TArray<string>);
begin
  var Wanted := Pattern;
  if Pattern <> '' then
  begin
    if not Wanted.StartsWith(Prefix) then
      Wanted := Prefix + Wanted;
    if not HasWildcards(Wanted) then
      Wanted := Wanted.TrimRight(['/']) + '/*';
  end;
  for var Item in FRepo.Refs.List(Prefix) do
  begin
    var IsWanted := (Wanted = '') or WildMatch(Wanted, Item.Name, False);
    for var Text in Excluded do
      IsWanted := IsWanted and not WildMatch(Text, Item.Name, False) and
          not WildMatch(Prefix + Text, Item.Name, False);
    if not IsWanted then
      Continue;
    AddName(Item.Id.ToHex);
  end;
end;

// The names in the order they are given in, which matters for --not and --exclude
procedure TRevLister.ReadNames(const Arguments: TArray<string>);
begin
  var Paths: TArray<string> := FArgs.AfterDashes;
  var Excluded: TArray<string> := [];
  var Negated := False;
  var Take: TProc<string> :=
      procedure(Text: string)
      begin
        if not Negated then
        begin
          AddName(Text);
          Exit;
        end;
        var Before := FRevisions;
        FRevisions := Default(TRevisionSet);
        AddName(Text);
        var Turned := FRevisions;
        FRevisions := Before;
        FRevisions.Shown := FRevisions.Shown + Turned.Hidden;
        FRevisions.Hidden := FRevisions.Hidden + Turned.Shown;
      end;
  var Group: TProc<string, string> :=
      procedure(Prefix, Pattern: string)
      begin
        var Before := FRevisions;
        FRevisions := Default(TRevisionSet);
        AddGroup(Prefix, Pattern, Excluded);
        if (Prefix = 'refs/') and (Pattern = '') and not FRepo.HeadCommit.IsZero then
          AddName('HEAD');
        Excluded := [];
        var Found := FRevisions;
        FRevisions := Before;
        if Negated then
          FRevisions.Hidden := FRevisions.Hidden + Found.Shown
        else
          FRevisions.Shown := FRevisions.Shown + Found.Shown;
      end;
  var Pending := FArgs.Free;
  var Next := 0;
  var InPaths := False;
  for var Text in Arguments do
  begin
    if Text = '--' then
      Break;
    if Text = '--not' then
      Negated := not Negated
    else if Text = '--all' then
      Group('refs/', '')
    else if Text.StartsWith('--exclude=') then
      Excluded := Excluded + [Text.Substring(10)]
    else if Text.StartsWith('--glob=') then
      Group('refs/', Text.Substring(7))
    else
    begin
      for var Kind in ['branches', 'tags', 'remotes'] do
        if (Text = '--' + Kind) or Text.StartsWith('--' + Kind + '=') then
        begin
          var Prefix := 'refs/' + Kind + '/';
          if Kind = 'branches' then
            Prefix := 'refs/heads/';
          Group(Prefix, Text.Substring(Length(Kind) + 3));
        end;
      // The parser has turned those after --not around
      if (Next < Length(Pending)) and
          ((Text = Pending[Next]) or
          Negated and
          not Text.StartsWith('-')) then
      begin
        Inc(Next);
        if not InPaths then
        begin
          var Probe := Default(TRevisionSet);
          var Id: TOid;
          if TryAddRevision(FRepo, Text, Probe) or
              TryResolve(FRepo, Text.TrimLeft(['^']), Id) or FArgs.Has('ignore-missing') then
          begin
            Take(Text);
            Continue;
          end;
          if FArgs.HasDashes then
            raise EPit.CreateFmt('bad revision ''%s''', [Text]);
          InPaths := True;
        end;
        if (FRepo.WorkTree = '') or
            not HasWildcards(Text) and
            not StateOf(FRepo.FullPath(RepoPath(FRepo, Text))).Exists then
          raise UnknownRevision(Text);
        Paths := [Text] + Paths;
      end;
    end;
  end;
  if FArgs.Has('stdin') then
  begin
    InPaths := False;
    for var Line in InputLines do
      if InPaths then
        Paths := Paths + [Line]
      else if Line = '--' then
        InPaths := True
      else if Line = '--not' then
        Negated := not Negated
      else if Line = '--all' then
        Group('refs/', '')
      else if Line.StartsWith('-') then
        raise EPit.CreateFmt('options not supported in --stdin mode', [])
      else if Line <> '' then
        Take(Line);
  end;
  FSpec := TPathSpec.Create(FRepo, Paths);
end;

function MatchText(const Args: TArgs; const Pattern, Text: string): Boolean;
begin
  if Args.Has('F') or Args.Has('fixed-strings') then
    if Args.Has('regexp-ignore-case') then
      Exit(Text.ToLower.Contains(Pattern.ToLower))
    else
      Exit(Text.Contains(Pattern));
  var Options: TRegExOptions := [TRegExOption.roMultiLine];
  if Args.Has('regexp-ignore-case') then
    Include(Options, TRegExOption.roIgnoreCase);
  Result := TRegEx.IsMatch(Text, Pattern, Options);
end;

function TRevLister.Keep(const Commit: TCommit): Boolean;
begin
  var Count := Length(Commit.Parents);
  if FArgs.Has('merges') and (Count < 2) or
      (FArgs.Has('no-merges') or FArgs.Has('cherry')) and (Count > 1) or
      (Count < FArgs.GetInt('min-parents', 0)) or
      FArgs.Has('max-parents') and (FArgs.GetInt('max-parents', 0) >= 0) and
      (Count > FArgs.GetInt('max-parents', 0)) then
    Exit(False);
  for var Name in ['author', 'committer'] do
    if FArgs.Has(Name) then
    begin
      var Who := Commit.Author;
      if Name = 'committer' then
        Who := Commit.Committer;
      Who := Who.Substring(0, Who.LastIndexOf('>') + 1);
      var Fits := False;
      for var Pattern in FArgs.GetAll(Name) do
        Fits := Fits or MatchText(FArgs, Pattern, Who);
      if not Fits then
        Exit(False);
    end;
  if FArgs.Has('grep') then
  begin
    var Fits := False;
    for var Pattern in FArgs.GetAll('grep') do
      Fits := Fits or MatchText(FArgs, Pattern, Commit.Message);
    if Fits = FArgs.Has('invert-grep') then
      Exit(False);
  end;
  if FSpec.IsEmpty or FArgs.Has('sparse') then
    Exit(True);
  if Count = 0 then
    Exit(Length(ChangesOf(FRepo, Commit, FSpec)) > 0);
  // A commit that is like one of its parents is left out, in the full history only one that is
  // like all of them
  var Same := 0;
  for var Parent in Commit.Parents do
    if SameAtPaths(FRepo, FRepo.Objects.ReadCommit(Parent).Tree, Commit.Tree, FSpec) then
      Inc(Same);
  Result := (Same = 0) or FArgs.Has('full-history') and (Same < Count);
end;

function TRevLister.IdText(const Id: TOid): string;
begin
  if FArgs.Has('abbrev-commit') and not FArgs.Has('no-abbrev-commit') or FArgs.Has('oneline') then
    Result := FRepo.Objects.Abbreviate(Id, Max(FArgs.GetInt('abbrev', 7), 4))
  else
    Result := Id.ToHex;
end;

// Finds out which side of A...B each commit is on, and which changes are on both
procedure TRevLister.FindSides(const Commits: TArray<TCommit>);
begin
  if Length(FRevisions.Shown) < 2 then
    Exit;
  FLeft := Reachable(FRepo.Objects, [FRevisions.Shown[0]]);
  if not (FArgs.Has('cherry-pick') or FArgs.Has('cherry-mark') or FArgs.Has('cherry')) then
    Exit;
  FSame := THashSet<TOid>.Create;
  var ByPatch := TDictionary<TOid, TArray<TCommit>>.Create;
  try
    for var Commit in Commits do
      if Length(Commit.Parents) < 2 then
      begin
        var Id := PatchIdOf(FRepo, Commit);
        if Id.IsZero then
          Continue;
        var Old: TArray<TCommit>;
        if not ByPatch.TryGetValue(Id, Old) then
          Old := [];
        ByPatch.AddOrSetValue(Id, Old + [Commit]);
      end;
    for var Items in ByPatch.Values.ToArray do
    begin
      var OnLeft := False;
      var OnRight := False;
      for var Commit in Items do
        if FLeft.Contains(Commit.Id) then
          OnLeft := True
        else
          OnRight := True;
      if OnLeft and OnRight then
        for var Commit in Items do
          FSame.Add(Commit.Id);
    end;
  finally
    ByPatch.Free;
  end;
end;

function TRevLister.MarkOf(const Commit: TCommit): string;
begin
  Result := '';
  if (FSame <> nil) and FSame.Contains(Commit.Id) and
      (FArgs.Has('cherry-mark') or FArgs.Has('cherry')) then
    Exit('=');
  if FArgs.Has('left-right') then
    if (FLeft <> nil) and FLeft.Contains(Commit.Id) then
      Exit('<')
    else
      Exit('>');
  if FArgs.Has('cherry-mark') or FArgs.Has('cherry') then
    Result := '+';
end;

procedure TRevLister.ShowOne(
  const Commit: TCommit;
  const Mark: string;
  const Extra: TArray<TOid>
);
begin
  if FArgs.Has('quiet') then
    Exit;
  var Line := '';
  if FArgs.Has('timestamp') then
    Line := Commit.Time.ToString + ' ';
  Line := Line + Mark + IdText(Commit.Id);
  for var Id in Extra do
    Line := Line + ' ' + IdText(Id);
  if FArgs.Has('header') then
  begin
    var Data := TextOf(FRepo.Objects.Read(Commit.Id).Data);
    var Body := Data.IndexOf(#10#10);
    Emit(
      Line + NewLine + Data.Substring(0, Body + 2) + IndentText(Data.Substring(Body + 2), '    ') +
          #0
    );
    Exit;
  end;
  if FFormat = nil then
  begin
    EmitLine(Line);
    Exit;
  end;
  if FFormat.IsOneLine then
  begin
    EmitLine(Line + ' ' + Commit.Subject);
    Exit;
  end;
  var Text := FFormat.Show(Commit);
  // The formats of the log begin with the line `commit ID`
  if FFormat.IsLong then
    Text := Text.Substring(Text.IndexOf(NewLine) + 1);
  if not FArgs.Has('no-commit-header') then
    EmitLine('commit ' + Line);
  Emit(Text);
  if FFormat.IsLong then
    EmitLine('');
end;

// The hidden commits next to the shown ones
function TRevLister.Boundary(const Commits: TArray<TCommit>): TArray<TCommit>;
begin
  Result := [];
  var Shown := THashSet<TOid>.Create;
  try
    for var Commit in Commits do
      Shown.Add(Commit.Id);
    for var Commit in Commits do
      for var Parent in Commit.Parents do
        if Shown.Add(Parent) then
          Result := Result + [FRepo.Objects.ReadCommit(Parent)];
  finally
    Shown.Free;
  end;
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
    // From old to new, the simple ones first
    for var Pass := 1 to 3 do
      for var I := High(Commits) downto 0 do
      begin
        if ((Best >= 0) and not ShowsAll) or (Weights[I] > 0) then
          Continue;
        var Parents: TArray<Integer> := [];
        for var Parent in Commits[I].Parents do
        begin
          var At: Integer;
          if InSet.TryGetValue(Parent, At) then
            Parents := Parents + [At];
        end;
        if (Pass = 1) and (Length(Parents) = 0) then
        begin
          Weights[I] := 1;
          Continue;
        end;
        if Pass = 1 then
          Continue;
        if (Pass = 2) and (Length(Parents) < 2) then
          Continue;
        if (Length(Parents) = 1) and (Weights[Parents[0]] > 0) then
          Weights[I] := Weights[Parents[0]] + 1
        else
          Weights[I] := WeightOf(I);
        if Abs(2 * Weights[I] - Count) <= 1 then
          Best := I;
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
      if Best >= 0 then
        ShowOne(Commits[Best], '', []);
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
    var Add: TProc<TOid, string> :=
        procedure(Id: TOid; Path: string)
        begin
          if FArgs.Has('no-object-names') then
            Lines.Add(Id.ToHex)
          else
            Lines.Add(Id.ToHex + ' ' + Path);
        end;
    var AddTree: TProc<TOid, string, Boolean> := nil;
    AddTree :=
        procedure(Id: TOid; Path: string; IsShown: Boolean)
        begin
          if not Seen.Add(Id) then
            Exit;
          if IsShown then
            Add(Id, Path);
          for var Entry in FRepo.Objects.ReadTree(Id) do
          begin
            var Below := JoinPath(Path, Entry.Name);
            if Entry.IsTree then
            begin
              if not IsShown or FSpec.IsEmpty or FSpec.CanMatchBelow(Below) then
                AddTree(Entry.Id, Below, IsShown);
            end
            else if (Entry.Mode <> ModeSubmodule) and
                (not IsShown or FSpec.IsEmpty or FSpec.Matches(Below)) and Seen.Add(Entry.Id) and
                IsShown then
              Add(Entry.Id, Below);
          end;
        end;
    if Length(FRevisions.Hidden) > 0 then
    begin
      // What the commits at the border have is known to the reader of the list
      var Border := THashSet<TOid>.Create;
      var Reached := Reachable(FRepo.Objects, FRevisions.Hidden);
      try
        for var Commit in Commits do
          for var Parent in Commit.Parents do
            if Reached.Contains(Parent) then
              Border.Add(Parent);
        for var Id in Border.ToArray do
          AddTree(FRepo.Objects.ReadCommit(Id).Tree, '', False);
      finally
        Border.Free;
        Reached.Free;
      end;
    end;
    for var I := 0 to FOthers.Count - 1 do
    begin
      var Item := FRepo.Objects.Read(FOtherIds[I]);
      if Item.Kind = TObjectKind.Tree then
        AddTree(FOtherIds[I], FOthers[I], True)
      else if Seen.Add(FOtherIds[I]) then
        Add(FOtherIds[I], FOthers[I]);
    end;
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

function Turned(const Commits: TArray<TCommit>): TArray<TCommit>;
begin
  Result := [];
  for var I := High(Commits) downto 0 do
    Result := Result + [Commits[I]];
end;

function NewestFirst(const Commits: TArray<TCommit>): TArray<TCommit>;
begin
  Result := [];
  var Queue := TCommitQueue.Create;
  for var Commit in Commits do
    Queue.Push(Commit);
  while Queue.Count > 0 do
    Result := Result + [Queue.Pop];
end;

function TRevLister.Run: Integer;
begin
  Result := 0;
  var HasGroups := False;
  for var Name in ['all', 'branches', 'tags', 'remotes', 'glob', 'stdin'] do
    HasGroups := HasGroups or FArgs.Has(Name) or FArgs.Has('not:' + Name);
  if (Length(FRevisions.Shown) = 0) and (FOthers.Count = 0) and not HasGroups and
      (Length(FRevisions.Hidden) = 0) and not FArgs.Has('ignore-missing') then
    raise EPit.CreateError('usage: pit rev-list [<options>] <commit>... [--] [<path>...]', 129);

  if FArgs.Has('oneline') then
    FFormat := TCommitFormat.Create(FRepo, 'oneline', True, False, False)
  else if FArgs.Has('format') or FArgs.Has('pretty') then
  begin
    var Name := FArgs.Get('format', FArgs.Get('pretty'));
    if Name = '' then
      Name := 'medium';
    if FArgs.Has('format') and not Name.StartsWith('format:') and
        not Name.StartsWith('tformat:') then
      Name := 'tformat:' + Name;
    // Each commit ends with a line break here
    if Name.StartsWith('format:') then
      Name := 't' + Name;
    FFormat := TCommitFormat.Create(FRepo, Name, False, FArgs.Get('date').StartsWith('iso'), False);
  end;

  var Walk := Default(TWalkOptions);
  if FArgs.Has('topo-order') or FArgs.Has('date-order') or FArgs.Has('author-date-order') then
    Walk.Order := TWalkOrder.Topological;
  Walk.FirstParent := FArgs.Has('first-parent');
  var Limit := FArgs.GetInt('n', FArgs.GetInt('#', -1));
  var Skip := FArgs.GetInt('skip', 0);
  var Since := Low(Int64);
  var Until_ := High(Int64);
  if FArgs.Has('after') then
    Since := Int64.Parse(ParseDate(FArgs.Get('after')).Split([' '])[0]);
  if FArgs.Has('max-age') then
    Since := Int64.Parse(FArgs.Get('max-age'));
  if FArgs.Has('before') then
    Until_ := Int64.Parse(ParseDate(FArgs.Get('before')).Split([' '])[0]);
  if FArgs.Has('min-age') then
    Until_ := Int64.Parse(FArgs.Get('min-age'));
  Walk.Filter :=
      function(Commit: TCommit): Boolean
      begin
        Result := (Commit.Time >= Since) and (Commit.Time <= Until_) and Keep(Commit);
      end;
  if not FSpec.IsEmpty and not FArgs.Has('full-history') then
    Walk.Follow :=
        function(Commit: TCommit): TArray<TOid>
        begin
          Result := Commit.Parents;
          // The history of a merge that took over one side is the history of that side
          if Length(Commit.Parents) > 1 then
            for var Parent in Commit.Parents do
              if SameAtPaths(
                FRepo,
                FRepo.Objects.ReadCommit(Parent).Tree,
                Commit.Tree,
                FSpec
              ) then
                Exit([Parent]);
        end;

  var Commits: TArray<TCommit> := [];
  if FArgs.Has('no-walk') then
  begin
    var Queue := TCommitQueue.Create;
    for var Id in FRevisions.Shown do
      if FArgs.Get('no-walk') = 'unsorted' then
        Commits := Commits + [FRepo.Objects.ReadCommit(Id)]
      else
        Queue.Push(FRepo.Objects.ReadCommit(Id));
    while Queue.Count > 0 do
      Commits := Commits + [Queue.Pop];
  end
  else if Length(FRevisions.Shown) > 0 then
    Commits := WalkCommits(FRepo.Objects, FRevisions.Shown, FRevisions.Hidden, Walk);
  if FArgs.Has('ancestry-path') then
  begin
    // Only what is between the hidden commits and the shown ones
    var Kept: TArray<TCommit> := [];
    for var Commit in Commits do
    begin
      var Fits := False;
      for var Id in FRevisions.Hidden do
        Fits := Fits or IsAncestor(FRepo.Objects, Id, Commit.Id);
      if Fits then
        Kept := Kept + [Commit];
    end;
    Commits := Kept;
  end;
  if FRevisions.Symmetric then
    FindSides(Commits);
  var OnlyLeft := FArgs.Has('left-only');
  var OnlyRight := FArgs.Has('right-only') or FArgs.Has('cherry');
  if (FLeft <> nil) and (OnlyLeft or OnlyRight or FArgs.Has('cherry-pick')) then
  begin
    var Kept: TArray<TCommit> := [];
    for var Commit in Commits do
      if not (OnlyLeft and not FLeft.Contains(Commit.Id)) and
          not (OnlyRight and FLeft.Contains(Commit.Id)) and
          not (FArgs.Has('cherry-pick') and FSame.Contains(Commit.Id)) then
        Kept := Kept + [Commit];
    Commits := Kept;
  end;
  if FArgs.Has('bisect') or FArgs.Has('bisect-vars') or FArgs.Has('bisect-all') then
  begin
    Bisect(Commits);
    Exit;
  end;
  if Skip > 0 then
    Commits := Copy(Commits, Skip, Length(Commits));
  if Limit >= 0 then
    Commits := Copy(Commits, 0, Limit);

  var Children := TDictionary<TOid, TArray<TOid>>.Create;
  try
    if FArgs.Has('children') then
      for var Commit in Commits do
        for var Parent in Commit.Parents do
        begin
          var Old: TArray<TOid>;
          if not Children.TryGetValue(Parent, Old) then
            Old := [];
          Children.AddOrSetValue(Parent, [Commit.Id] + Old);
        end;
    var Edge: TArray<TCommit> := [];
    if FArgs.Has('boundary') then
    begin
      // Those that were left out on purpose first
      var Known := Reachable(FRepo.Objects, FRevisions.Hidden);
      var Others: TArray<TCommit> := [];
      for var Commit in Boundary(Commits) do
        if Known.Contains(Commit.Id) then
          Edge := Edge + [Commit]
        else
          Others := [Commit] + Others;
      Known.Free;
      Edge := NewestFirst(Edge) + Others;
    end;
    if FArgs.Has('reverse') then
    begin
      Commits := Turned(Commits);
      Edge := Turned(Edge);
    end;

    var Counts: TArray<Integer> := [];
    var Objects: TArray<string> := [];
    if FObjects then
      Objects := ObjectsOf(
        Commits,
        procedure(Count: Integer)
        begin
          Counts := Counts + [Count];
        end
      );
    if FArgs.Has('disk-usage') then
    begin
      var Total: Int64 := 0;
      for var Commit in Commits do
        Inc(Total, FRepo.Objects.DiskSize(Commit.Id));
      for var Line in Objects do
        Inc(Total, FRepo.Objects.DiskSize(TOid.Parse(Line.Substring(0, HexSize))));
      if FArgs.Get('disk-usage') = 'human' then
        EmitLine(HumanSize(Total))
      else if FArgs.Get('disk-usage') = '' then
        EmitLine(Total.ToString)
      else
        raise EPit.CreateFmt(
          'invalid value for ''--disk-usage'': ''%s'', the only allowed format is ''human''',
          [FArgs.Get('disk-usage')]
        );
      Exit;
    end;
    if FArgs.Has('count') then
    begin
      var Left := 0;
      var Right := 0;
      var Same := 0;
      for var Commit in Commits do
        if (FSame <> nil) and FSame.Contains(Commit.Id) and
            (FArgs.Has('cherry-mark') or FArgs.Has('cherry')) then
          Inc(Same)
        else if (FLeft <> nil) and FLeft.Contains(Commit.Id) then
          Inc(Left)
        else
          Inc(Right);
      var Line := (Left + Right + Length(Objects)).ToString;
      if FArgs.Has('left-right') then
        Line := Left.ToString + #9 + Right.ToString;
      if FArgs.Has('cherry-mark') or FArgs.Has('cherry') then
        Line := Line + #9 + Same.ToString;
      EmitLine(Line);
      Exit;
    end;
    var ShowAll: TProc<TArray<TCommit>, Boolean> :=
        procedure(Items: TArray<TCommit>; IsEdge: Boolean)
        begin
          for var I := 0 to High(Items) do
          begin
            var Extra: TArray<TOid> := [];
            if FArgs.Has('parents') then
              Extra := Items[I].Parents
            else if FArgs.Has('children') then
              if not Children.TryGetValue(Items[I].Id, Extra) then
                Extra := [];
            if IsEdge then
              ShowOne(Items[I], '-', Extra)
            else
              ShowOne(Items[I], MarkOf(Items[I]), Extra);
            if not IsEdge and FArgs.Has('in-commit-order') and FObjects then
            begin
              var First := 0;
              if I > 0 then
                First := Counts[I - 1];
              for var J := First to Counts[I] - 1 do
                EmitLine(Objects[J]);
            end;
          end;
        end;
    if FArgs.Has('objects-edge') or FArgs.Has('objects-edge-aggressive') then
      ShowAll(Boundary(Commits), True);
    ShowAll(Commits, False);
    ShowAll(Edge, True);
    if not FArgs.Has('in-commit-order') and not FArgs.Has('quiet') then
      for var Line in Objects do
        EmitLine(Line);
  finally
    Children.Free;
  end;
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
