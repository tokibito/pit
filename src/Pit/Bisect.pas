unit Pit.Bisect;

// The command bisect: finds the commit that has brought a change by testing commits in between.
// The state is in the files BISECT_* and the references below refs/bisect, as git has them. How
// the next commit is chosen is described in git-bisect-lk2009.

interface

procedure RegisterBisect;

implementation

uses
  Pit.Base,
  Pit.Branches,
  Pit.Changes,
  Pit.Command,
  Pit.Files,
  Pit.History,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.PathSpec,
  Pit.Platform,
  Pit.Refs,
  Pit.Repo,
  Pit.Revisions,
  Puy.Process,
  System.Generics.Collections,
  System.Generics.Defaults,
  System.SysUtils;

const
  Folder = 'refs/bisect/';
  // Exit codes of a step
  CodeGoOn = 0;
  CodeOnlySkipped = 2;
  CodeBadBase = 3;

type
  TBisect = class(TRefObject)
  private
    FContext: TContext;
    FRepo: TRepo;
    // The words for the new and the old state
    FBad, FGood: string;
    function PathOf(const Name: string): string;
    function Load(const Name: string): string;
    function Has(const Name: string): Boolean;
    procedure LoadTerms;
    procedure AddLog(const Text: string);
    procedure CheckTerm(const Term: string);
    function Describe(const Id: TOid): string;
    function Marked(const Prefix: string): TArray<TOid>;
    function BadCommit: TOid;
    procedure Mark(const State: string; const Id: TOid; WithCommand: Boolean = True);
    procedure Clean;
    // Goes back to where the bisection was started, or to another commit
    function GoBack(const Target: string): Integer;
    function RunOther(const Name: string; const Args: TArray<string>): Integer;
    procedure Tell(const Text: string);

    function CheckBases(const Bad: TOid; const Goods: TArray<TOid>; out Code: Integer): Boolean;
    function Test(const Id: TOid; const Heading: string): Integer;
    function Next(IsAsked: Boolean): Integer;
    function AutoNext: Integer;
    function RunTest(const Line: string): Integer;
  public
    // Set when the first commit was found
    IsFound: Boolean;
    constructor Create(const AContext: TContext);
    function Start(const Arguments: TArray<string>): Integer;
    function SetState(const State: string; const Names: TArray<string>): Integer;
    function Skip(const Names: TArray<string>): Integer;
    function Terms(const Arguments: TArray<string>): Integer;
    function Reset(const Names: TArray<string>): Integer;
    function Log: Integer;
    function Replay(const Path: string): Integer;
    function Run(const Command: TArray<string>): Integer;
    function View(const Arguments: TArray<string>): Integer;
    function IsActive: Boolean;
    procedure NeedActive;
  end;

constructor TBisect.Create(const AContext: TContext);
begin
  inherited Create;
  FContext := AContext;
  FRepo := AContext.Repo;
  LoadTerms;
end;

function TBisect.PathOf(const Name: string): string;
begin
  Result := FRepo.GitPath('BISECT_' + Name);
end;

function TBisect.Has(const Name: string): Boolean;
begin
  Result := IsFile(PathOf(Name));
end;

function TBisect.Load(const Name: string): string;
begin
  Result := '';
  if Has(Name) then
    Result := ReadText(PathOf(Name));
end;

procedure TBisect.LoadTerms;
begin
  FBad := 'bad';
  FGood := 'good';
  if not Has('TERMS') then
    Exit;
  var Lines := Load('TERMS').Split([NewLine]);
  if Length(Lines) > 1 then
  begin
    FBad := Lines[0];
    FGood := Lines[1];
  end;
end;

procedure TBisect.AddLog(const Text: string);
begin
  AppendText(PathOf('LOG'), Text + NewLine);
end;

procedure TBisect.CheckTerm(const Term: string);
const
  Known: array[0..10] of string = (
    'help',
    'start',
    'skip',
    'next',
    'reset',
    'visualize',
    'view',
    'replay',
    'log',
    'run',
    'terms'
  );
begin
  if (Term = '') or not IsValidRefName(Folder + Term) then
    raise EPit.CreateError('''' + Term + ''' is not a valid term');
  for var Name in Known do
    if Term = Name then
      raise EPit.CreateError('can''t use the builtin command ''' + Term + ''' as a term');
end;

function TBisect.Describe(const Id: TOid): string;
begin
  Result := '[' + Id.ToHex + '] ' + FRepo.Objects.ReadCommit(Id).Subject;
end;

function TBisect.Marked(const Prefix: string): TArray<TOid>;
begin
  Result := [];
  for var Item in FRepo.Refs.List(Folder) do
    if Item.Name.StartsWith(Folder + Prefix + '-') then
      Result := Result + [Item.Id];
end;

function TBisect.BadCommit: TOid;
begin
  if not FRepo.Refs.TryRead(Folder + FBad, Result) then
    Result := TOid.Zero;
end;

procedure TBisect.Mark(const State: string; const Id: TOid; WithCommand: Boolean);
begin
  var Name := Folder + State;
  if State <> FBad then
    Name := Name + '-' + Id.ToHex;
  FRepo.Refs.Update(Name, Id, 'bisect');
  AddLog('# ' + State + ': ' + Describe(Id));
  if WithCommand then
    AddLog('git bisect ' + State + ' ' + Id.ToHex);
end;

function TBisect.IsActive: Boolean;
begin
  Result := Has('START');
end;

procedure TBisect.NeedActive;
begin
  if IsActive then
    Exit;
  Note('You need to start by "git bisect start"'#10);
  raise EPit.CreateSilent(1);
end;

procedure TBisect.Tell(const Text: string);
begin
  EmitLine('status: ' + Text);
  AddLog('# status: ' + Text);
end;

procedure TBisect.Clean;
begin
  for var Item in FRepo.Refs.List(Folder) do
    FRepo.Refs.Delete(Item.Name);
  if IsDirectory(FRepo.GitPath('refs/bisect')) then
    RemoveTree(FRepo.GitPath('refs/bisect'));
  var Names: TArray<string> := [
    'ANCESTORS_OK',
    'EXPECTED_REV',
    'FIRST_PARENT',
    'HEAD',
    'LOG',
    'NAMES',
    'RUN',
    'TERMS',
    'START'
  ];
  for var Name in Names do
    RemoveFile(PathOf(Name));
end;

function TBisect.RunOther(const Name: string; const Args: TArray<string>): Integer;
begin
  var Proc: TCommandProc;
  FindCommand(Name, Proc);
  FContext.Arguments := Args;
  Result := Proc(FContext);
end;

function TBisect.GoBack(const Target: string): Integer;
begin
  Result := 0;
  if Has('HEAD') and (Target = '') then
    // The files were not touched
    Exit;
  var Place := Target;
  if Place = '' then
    Place := Load('START').Trim;
  try
    Result := RunOther('checkout', [Place, '--']);
  except
    on E: EPit do
    begin
      Note(E.Prefix + E.Message);
      Result := 1;
    end;
  end;
  if Result <> 0 then
    Note(
      'error: could not check out original HEAD ''' + Place +
          '''. Try ''git bisect reset <commit>''.'
    );
end;

function TBisect.Reset(const Names: TArray<string>): Integer;
begin
  if Length(Names) > 1 then
    raise EPit.CreateError('''git bisect reset'' requires either no argument or a commit');
  var Target := '';
  if Length(Names) = 1 then
  begin
    var Id: TOid;
    if not TryResolveCommit(FRepo, Names[0], Id) then
      raise EPit.CreateError('''' + Names[0] + ''' is not a valid commit');
    Target := Names[0];
  end
  else if not IsActive then
  begin
    EmitLine('We are not bisecting.');
    Exit(0);
  end;
  Result := GoBack(Target);
  if Result = 0 then
    Clean;
end;

function QuoteArgument(const Text: string): string;
begin
  Result := '''' + Text.Replace('''', '''\''''').Replace('!', '''\!''') + '''';
end;

function QuoteAll(const Items: TArray<string>): string;
begin
  Result := '';
  for var Item in Items do
    Result := Result + ' ' + QuoteArgument(Item);
end;

function TBisect.Start(const Arguments: TArray<string>): Integer;
begin
  var NoCheckout := False;
  var FirstParent := False;
  var Bad := 'bad';
  var Good := 'good';
  var HasTerms := False;
  var Ids: TArray<TOid> := [];
  var Paths: TArray<string> := [];
  var HasDashes := TArray.Contains<string>(Arguments, '--');
  var I := 0;
  while I < Length(Arguments) do
  begin
    var Text := Arguments[I];
    Inc(I);
    if Text = '--' then
    begin
      Paths := Copy(Arguments, I, Length(Arguments));
      Break;
    end;
    if Text.StartsWith('--') then
    begin
      var Value := '';
      var Name := Text;
      if Text.Contains('=') then
      begin
        Name := Text.Substring(0, Text.IndexOf('='));
        Value := Text.Substring(Length(Name) + 1);
      end
      else if Text.StartsWith('--term-') and (I < Length(Arguments)) then
      begin
        Value := Arguments[I];
        Inc(I);
      end;
      case Name of
        '--no-checkout': NoCheckout := True;
        '--first-parent': FirstParent := True;
        '--term-good', '--term-old':
        begin
          Good := Value;
          HasTerms := True;
        end;
        '--term-bad', '--term-new':
        begin
          Bad := Value;
          HasTerms := True;
        end;
      else
        raise EPit.CreateError('unrecognized option: ''' + Text + '''');
      end;
      Continue;
    end;
    var Id: TOid;
    if TryResolveCommit(FRepo, Text, Id) then
      Ids := Ids + [Id]
    else if HasDashes then
      raise EPit.CreateFmt('''%s'' does not appear to be a valid revision', [Text])
    else
      // git takes it for a path, but does not use it without `--`
      Break;
  end;

  // Where to go back to: the first start counts when there was one
  var Place := '';
  if IsActive then
  begin
    Place := Load('START').Trim;
    Result := GoBack('');
    if Result <> 0 then
      Exit;
  end
  else if FRepo.Refs.HeadBranch <> '' then
    Place := ShortRefName(FRepo.Refs.HeadBranch)
  else if FRepo.HeadCommit.IsZero then
    raise EPit.CreateError('bad HEAD - I need a HEAD')
  else
    Place := FRepo.HeadCommit.ToHex;
  CheckTerm(Good);
  CheckTerm(Bad);
  if Good = Bad then
    raise EPit.CreateError('please use two different terms');
  Clean;
  WriteText(PathOf('START'), Place + NewLine);
  if FirstParent then
    WriteText(PathOf('FIRST_PARENT'), NewLine);
  if NoCheckout then
    FRepo.Refs.SetDirect('BISECT_HEAD', FRepo.HeadCommit);
  if Length(Paths) > 0 then
    WriteText(PathOf('NAMES'), QuoteAll(['--'] + Paths) + NewLine)
  else
    WriteText(PathOf('NAMES'), NewLine);
  if HasTerms or (Length(Ids) > 0) then
    WriteText(PathOf('TERMS'), Bad + NewLine + Good + NewLine);
  LoadTerms;
  for var J := 0 to High(Ids) do
    if J = 0 then
      Mark(FBad, Ids[J], False)
    else
      Mark(FGood, Ids[J], False);
  AddLog('git bisect start' + QuoteAll(Arguments));
  try
    Result := AutoNext;
  except
    on E: EPit do
    begin
      Note(E.Prefix + E.Message);
      Result := 1;
    end;
  end;
  if (Result <> 0) and (Result <> CodeOnlySkipped) and (Result <> CodeBadBase) then
    // It could not even begin
    Clean;
end;

function TBisect.SetState(const State: string; const Names: TArray<string>): Integer;
begin
  NeedActive;
  // The first use tells which words are meant
  if not Has('TERMS') then
  begin
    if (State = 'new') or (State = 'old') then
      WriteText(PathOf('TERMS'), 'new'#10'old'#10)
    else
      WriteText(PathOf('TERMS'), FBad + NewLine + FGood + NewLine);
    LoadTerms;
  end;
  if (State = FBad) and (Length(Names) > 1) then
    raise EPit.CreateError('''git bisect ' + FBad + ''' can take only one argument.');
  var Ids: TArray<TOid> := [];
  if Length(Names) = 0 then
    if Has('HEAD') then
      Ids := [TOid.Parse(Load('HEAD').Trim)]
    else
      Ids := [FRepo.HeadCommit];
  for var Name in Names do
  begin
    var Id: TOid;
    if not TryResolveCommit(FRepo, Name, Id) then
      raise EPit.CreateError('Bad rev input: ' + Name);
    Ids := Ids + [Id];
  end;
  for var Id in Ids do
  begin
    Mark(State, Id);
    // Another commit than the one that was asked about
    if Has('EXPECTED_REV') and (Load('EXPECTED_REV').Trim <> Id.ToHex) then
    begin
      RemoveFile(PathOf('ANCESTORS_OK'));
      RemoveFile(PathOf('EXPECTED_REV'));
    end;
  end;
  Result := AutoNext;
end;

function TBisect.Skip(const Names: TArray<string>): Integer;
begin
  NeedActive;
  var Ids: TArray<TOid> := [];
  for var Name in Names do
    if Name.Contains('..') then
    begin
      var Revisions := Default(TRevisionSet);
      if not TryAddRevision(FRepo, Name, Revisions) then
        raise EPit.CreateError('Bad rev input: ' + Name);
      for var Commit in WalkCommits(
        FRepo.Objects,
        Revisions.Shown,
        Revisions.Hidden,
        Default(TWalkOptions)
      ) do
        Ids := Ids + [Commit.Id];
    end
    else
    begin
      var Id: TOid;
      if not TryResolveCommit(FRepo, Name, Id) then
        raise EPit.CreateError('Bad rev input: ' + Name);
      Ids := Ids + [Id];
    end;
  if Length(Names) = 0 then
    if Has('HEAD') then
      Ids := [TOid.Parse(Load('HEAD').Trim)]
    else
      Ids := [FRepo.HeadCommit];
  for var Id in Ids do
    Mark('skip', Id);
  Result := AutoNext;
end;

function TBisect.Terms(const Arguments: TArray<string>): Integer;
begin
  if not Has('TERMS') then
    raise EPit.CreateError('no terms defined');
  Result := 0;
  if Length(Arguments) = 0 then
  begin
    EmitLine(
      'Your current terms are ' + FGood + ' for the old state'#10'and ' + FBad +
          ' for the new state.'
    );
    Exit;
  end;
  case Arguments[0] of
    '--term-good', '--term-old': EmitLine(FGood);
    '--term-bad', '--term-new': EmitLine(FBad);
  else
    raise EPit.CreateError(
      'invalid argument ' + Arguments[0] + ' for ''git bisect terms''.'#10 +
          'Supported options are: --term-good|--term-old and --term-bad|--term-new.'
    );
  end;
end;

function TBisect.Log: Integer;
begin
  if not Has('LOG') or (Load('LOG') = '') then
    raise EPit.CreateError('We are not bisecting.');
  Emit(Load('LOG'));
  Result := 0;
end;

{ Choosing }

type
  TCandidate = record
    Commit: TCommit;
    // How many of the candidates it can reach, with itself
    Weight: Integer;
    Distance: Integer;
  end;

  TChooser = class(TRefObject)
  private
    FObjects: TObjectStore;
    FFirstParent: Boolean;
    // All commits in question, the oldest first
    FCommits: TArray<TCommit>;
    FPlaces: TDictionary<TOid, Integer>;
    // Whether a commit changes one of the paths
    FMatters: TArray<Boolean>;
    FWeights: TArray<Integer>;
    function ParentsOf(At: Integer): TArray<Integer>;
    function CountFrom(At: Integer): Integer;
  public
    Total: Integer;
    constructor Create(
      const Repo: TRepo;
      const Bad: TOid;
      const Goods: TArray<TOid>;
      const Paths: TArray<string>;
      AFirstParent: Boolean
    );
    destructor Destroy; override;
    // The best one to test. Returns False when there is none
    function TryChoose(out Best: TCandidate): Boolean;
    // All of them, the best one first
    function Sorted: TArray<TCandidate>;
  end;

constructor TChooser.Create(
  const Repo: TRepo;
  const Bad: TOid;
  const Goods: TArray<TOid>;
  const Paths: TArray<string>;
  AFirstParent: Boolean
);
begin
  inherited Create;
  FObjects := Repo.Objects;
  FFirstParent := AFirstParent;
  FPlaces := TDictionary<TOid, Integer>.Create;
  var Walk := Default(TWalkOptions);
  Walk.Reversed := True;
  Walk.FirstParent := AFirstParent;
  FCommits := WalkCommits(Repo.Objects, [Bad], Goods, Walk);
  SetLength(FMatters, Length(FCommits));
  SetLength(FWeights, Length(FCommits));
  var Spec := TPathSpec.Create(Repo, Paths);
  for var I := 0 to High(FCommits) do
  begin
    FPlaces.Add(FCommits[I].Id, I);
    FWeights[I] := -1;
    FMatters[I] := True;
    if Length(Paths) > 0 then
    begin
      FMatters[I] := False;
      // A merge matters when it differs from all its parents
      var Differs := 0;
      var Parents := FCommits[I].Parents;
      if FFirstParent then
        Parents := Copy(Parents, 0, 1);
      var Trees: TArray<TOid> := [];
      for var Id in Parents do
        Trees := Trees + [Repo.Objects.ReadCommit(Id).Tree];
      if Length(Trees) = 0 then
        Trees := [EmptyTree];
      for var Tree in Trees do
      begin
        var Found := False;
        for var Change in DiffTrees(Repo.Objects, Tree, FCommits[I].Tree) do
          Found := Found or Spec.Matches(Change.Path);
        if Found then
          Inc(Differs);
      end;
      FMatters[I] := Differs = Length(Trees);
    end;
    if FMatters[I] then
      Inc(Total);
  end;
end;

destructor TChooser.Destroy;
begin
  FPlaces.Free;
  inherited Destroy;
end;

function TChooser.ParentsOf(At: Integer): TArray<Integer>;
begin
  Result := [];
  for var Id in FCommits[At].Parents do
  begin
    var Place: Integer;
    if FPlaces.TryGetValue(Id, Place) then
      Result := Result + [Place];
    if FFirstParent then
      Break;
  end;
end;

// Counts one by one, for merges, whose parents can have commits in common
function TChooser.CountFrom(At: Integer): Integer;
begin
  Result := 0;
  var Seen: TArray<Boolean>;
  SetLength(Seen, Length(FCommits));
  var Pending := TVec<Integer>.Create;
  Pending.Add(At);
  Seen[At] := True;
  while Pending.Count > 0 do
  begin
    var Current := Pending.Pop;
    if FMatters[Current] then
      Inc(Result);
    for var Parent in ParentsOf(Current) do
      if not Seen[Parent] then
      begin
        Seen[Parent] := True;
        Pending.Add(Parent);
      end;
  end;
end;

function TChooser.TryChoose(out Best: TCandidate): Boolean;
begin
  Best := Default(TCandidate);
  Result := False;
  var IsHalf: TFunc<Integer, Boolean> :=
      function(Weight: Integer): Boolean
      begin
        // No other one can be better
        var Rest := 2 * Weight - Total;
        Result := (Rest >= -1) and (Rest <= 1);
      end;
  for var I := 0 to High(FCommits) do
  begin
    var Parents := ParentsOf(I);
    if Length(Parents) > 1 then
    begin
      FWeights[I] := CountFrom(I);
      if FMatters[I] and IsHalf(FWeights[I]) then
      begin
        Best.Commit := FCommits[I];
        Best.Weight := FWeights[I];
        Exit(True);
      end;
    end
    else if Length(Parents) = 0 then
      FWeights[I] := Ord(FMatters[I]);
  end;
  // The oldest come first, so the parent of each one is known
  for var I := 0 to High(FCommits) do
  begin
    if FWeights[I] >= 0 then
      Continue;
    FWeights[I] := FWeights[ParentsOf(I)[0]] + Ord(FMatters[I]);
    if FMatters[I] and IsHalf(FWeights[I]) then
    begin
      Best.Commit := FCommits[I];
      Best.Weight := FWeights[I];
      Exit(True);
    end;
  end;
  var Distance := -1;
  for var I := 0 to High(FCommits) do
  begin
    if not FMatters[I] then
      Continue;
    var Here := FWeights[I];
    if Total - Here < Here then
      Here := Total - Here;
    if Here > Distance then
    begin
      Distance := Here;
      Best.Commit := FCommits[I];
      Best.Weight := FWeights[I];
      Result := True;
    end;
  end;
end;

function TChooser.Sorted: TArray<TCandidate>;
begin
  var Unused: TCandidate;
  TryChoose(Unused);
  Result := [];
  for var I := 0 to High(FCommits) do
  begin
    if not FMatters[I] then
      Continue;
    var Item := Default(TCandidate);
    Item.Commit := FCommits[I];
    if FWeights[I] < 0 then
      FWeights[I] := CountFrom(I);
    Item.Weight := FWeights[I];
    Item.Distance := Item.Weight;
    if Total - Item.Weight < Item.Weight then
      Item.Distance := Total - Item.Weight;
    Result := Result + [Item];
  end;
  TArray.Sort<TCandidate>(
    Result,
    TComparer<TCandidate>.Construct(
      function(const A, B: TCandidate): Integer
      begin
        Result := B.Distance - A.Distance;
        if Result = 0 then
          Result := A.Commit.Id.CompareTo(B.Commit.Id);
      end
    )
  );
end;

// About how many tests are left after this one
function StepsLeft(Total: Integer): Integer;
begin
  if Total < 3 then
    Exit(0);
  Result := 0;
  var Power := 1;
  while Power * 2 <= Total do
  begin
    Power := Power * 2;
    Inc(Result);
  end;
  // As measured with git: one more from a third above a power of two on
  if 3 * Int64(Total) <= 4 * Int64(Power) then
    Dec(Result);
end;

function Counted(Count: Integer; const Noun: string): string;
begin
  Result := Count.ToString + ' ' + Noun;
  if Count <> 1 then
    Result := Result + 's';
end;

// Goes to a commit for the next test
function TBisect.Test(const Id: TOid; const Heading: string): Integer;
begin
  EmitLine(Heading);
  WriteText(PathOf('EXPECTED_REV'), Id.ToHex + NewLine);
  if Has('HEAD') then
    FRepo.Refs.SetDirect('BISECT_HEAD', Id)
  else
    SwitchTo(FRepo, Id, '', Id.ToHex, False);
  EmitLine(Describe(Id));
  Result := CodeGoOn;
end;

// A good commit that is on another branch only helps when the common ancestor is good. Returns
// False when that is not known yet, or not so: Code is the result then.
function TBisect.CheckBases(
  const Bad: TOid;
  const Goods: TArray<TOid>;
  out Code: Integer
): Boolean;
begin
  Code := 0;
  if Has('ANCESTORS_OK') then
    Exit(True);
  var Bases := TVec<TOid>.Create;
  for var Good in Goods do
    if not IsAncestor(FRepo.Objects, Good, Bad) then
      for var Id in MergeBases(FRepo.Objects, Bad, Good) do
        if not TArray.Contains<TOid>(Bases.ToArray, Id) then
          Bases.Add(Id);
  var GoodList := '';
  for var Good in Goods do
    GoodList := GoodList + ' ' + Good.ToHex;
  GoodList := '[' + GoodList.Trim + ']';
  for var Base in Bases.ToArray do
  begin
    if Base = Bad then
    begin
      if Load('EXPECTED_REV').Trim = Bad.ToHex then
      begin
        Note('The merge base ' + Base.ToHex + ' is ' + FBad + '.');
        if (FBad = 'bad') and (FGood = 'good') then
          Note(
            'This means the bug has been fixed between ' + Base.ToHex + ' and ' + GoodList + '.'
          )
        else if (FBad = 'new') and (FGood = 'old') then
          Note(
            'The property has changed between ' + Base.ToHex + ' and ' + GoodList + '.'
          )
        else
          Note(
            'This means the first ''' + FGood + ''' commit is between ' + Base.ToHex + ' and ' +
                GoodList + '.'
          );
        Code := CodeBadBase;
        Exit(False);
      end;
      Note(
        'Some ' + FGood + ' revs are not ancestors of the ' + FBad + ' rev.'#10 +
            'git bisect cannot work properly in this case.'#10 +
            'Maybe you mistook ' + FGood + ' and ' + FBad + ' revs?'
      );
      Code := 1;
      Exit(False);
    end;
    if TArray.Contains<TOid>(Goods, Base) then
      Continue;
    if TArray.Contains<TOid>(Marked('skip'), Base) then
    begin
      Note(
        'warning: the merge base between ' + Bad.ToHex + ' and ' + GoodList +
            ' must be skipped.'#10'So we cannot be sure the first ' + FBad +
            ' commit is between ' + Base.ToHex + ' and ' + Bad.ToHex +
            '.'#10'We continue anyway.'
      );
      Continue;
    end;
    Code := Test(Base, 'Bisecting: a merge base must be tested');
    Exit(False);
  end;
  WriteText(PathOf('ANCESTORS_OK'), '');
  Result := True;
end;

function TBisect.Next(IsAsked: Boolean): Integer;
begin
  var Bad := BadCommit;
  var Goods := Marked(FGood);
  if IsAsked and (Length(Goods) = 0) then
    Note('warning: bisecting only with a ' + FBad + ' commit');
  if TArray.Contains<TOid>(Goods, Bad) then
  begin
    EmitLine(Bad.ToHex + ' was both ' + FGood + ' and ' + FBad);
    Exit(1);
  end;
  if not CheckBases(Bad, Goods, Result) then
    Exit;
  var Paths := SplitCommandLine(Load('NAMES').Trim);
  var Chooser := TChooser.Create(
    FRepo,
    Bad,
    Goods,
    Copy(Paths, 1, Length(Paths)),
    Has('FIRST_PARENT')
  );
  var Best: TCandidate;
  if not Chooser.TryChoose(Best) then
  begin
    Note('No testable commit found.'#10'Maybe you started with bad path arguments?');
    Exit(4);
  end;
  var Skipped := Marked('skip');
  // What is said about the rest is about the best one, also when another one is tested
  var Weight := Best.Weight;
  if Length(Skipped) > 0 then
  begin
    var All := Chooser.Sorted;
    Best := All[0];
    Weight := Best.Weight;
    var Open: TArray<TCandidate> := [];
    for var Item in All do
      if not TArray.Contains<TOid>(Skipped, Item.Commit.Id) and (Item.Commit.Id <> Bad) then
        Open := Open + [Item];
    if Length(Open) = 0 then
    begin
      if Length(All) > 1 then
      begin
        EmitLine('There are only ''skip''ped commits left to test.');
        EmitLine('The first ' + FBad + ' commit could be any of:');
        AddLog('# only skipped commits left to test');
        for var Item in All do
        begin
          EmitLine(Item.Commit.Id.ToHex);
          AddLog('# possible first ' + FBad + ' commit: ' + Describe(Item.Commit.Id));
        end;
        EmitLine('We cannot bisect more!');
        Exit(CodeOnlySkipped);
      end;
    end
    else if TArray.Contains<TOid>(Skipped, Best.Commit.Id) then
    begin
      // Away from what cannot be tested: at random, with the better ones more often. The same
      // question gets the same answer.
      var Seed := Int64(Length(Open)) * 1103515245 + 12345;
      var Chance := Double((Seed shr 8) and $FFFF) / 65536;
      var At := Trunc(Chance * Sqrt(Chance) * Length(Open));
      Best := Open[At];
    end;
  end;
  if Best.Commit.Id = Bad then
  begin
    EmitLine(Bad.ToHex + ' is the first ' + FBad + ' commit');
    AddLog('# first ' + FBad + ' commit: ' + Describe(Bad));
    IsFound := True;
    Exit(RunOther('show', ['--stat', '--summary', '--no-color', Bad.ToHex]));
  end;
  Result := Test(
    Best.Commit.Id,
    'Bisecting: ' + Counted(Chooser.Total - Weight - 1, 'revision') +
        ' left to test after this (roughly ' + Counted(StepsLeft(Chooser.Total), 'step') + ')'
  );
end;

// The next test when enough is known
function TBisect.AutoNext: Integer;
begin
  var HasBad := not BadCommit.IsZero;
  var GoodCount := Length(Marked(FGood));
  Result := 0;
  if HasBad and (GoodCount > 0) then
    Exit(Next(False));
  if not HasBad and (GoodCount = 0) then
    Tell('waiting for both ' + FGood + ' and ' + FBad + ' commits')
  else if HasBad then
    Tell('waiting for ' + FGood + ' commit(s), ' + FBad + ' commit known')
  else
    Tell(
      'waiting for ' + FBad + ' commit, ' + Counted(GoodCount, FGood + ' commit') + ' known'
    );
end;

{ The other commands }

function TBisect.Replay(const Path: string): Integer;
begin
  if not IsFile(FContext.FullPath(Path)) then
    raise EPit.CreateError('cannot read file ''' + Path + ''' for replaying');
  var Text := ReadText(FContext.FullPath(Path));
  Reset([]);
  for var Item in Text.Split([NewLine]) do
  begin
    var Words := SplitCommandLine(Item.Trim([#13, ' ']));
    // `git bisect start` or `git-bisect start`
    if (Length(Words) > 1) and (Words[0] = 'git') and (Words[1] = 'bisect') then
      Words := Copy(Words, 2, Length(Words))
    else if (Length(Words) > 0) and (Words[0] = 'git-bisect') then
      Words := Copy(Words, 1, Length(Words))
    else
      Continue;
    if Length(Words) = 0 then
      Continue;
    LoadTerms;
    var Rest := Copy(Words, 1, Length(Words));
    case Words[0] of
      'start':
      begin
        Result := Start(Rest);
        if Result <> 0 then
          Exit;
      end;
      'terms': Terms(Rest);
    else
      // Only noted: the next test is chosen at the end
      if not Has('TERMS') then
      begin
        if (Words[0] = 'new') or (Words[0] = 'old') then
          WriteText(PathOf('TERMS'), 'new'#10'old'#10)
        else
          WriteText(PathOf('TERMS'), 'bad'#10'good'#10);
        LoadTerms;
      end;
      if (Words[0] <> 'skip') and (Words[0] <> FBad) and (Words[0] <> FGood) then
        raise EPit.CreateError('?? what are you talking about?');
      for var Name in Rest do
        Mark(Words[0], ResolveCommit(FRepo, Name));
    end;
  end;
  Result := AutoNext;
end;

// Returns the exit code of the user's command
function TBisect.RunTest(const Line: string): Integer;
begin
  EmitLine('running ' + Line);
  FlushOutput;
  var Status := ShellCommand(Line, [])
      .Dir(FRepo.WorkTree)
      .Stdin(TStdio.Inherit)
      .Stdout(TStdio.Inherit)
      .Stderr(TStdio.Inherit)
      .Status;
  Result := Integer(Status.Code);
  if not Status.Success and (Result = 0) then
    // Ended by a signal
    Result := 128;
end;

function TBisect.Run(const Command: TArray<string>): Integer;
begin
  if not IsActive or BadCommit.IsZero or (Length(Marked(FGood)) = 0) then
  begin
    if IsActive and (Length(Command) = 0) then
      raise EPit.CreateError('''git bisect run'' failed: no command provided.');
    if IsActive then
      AutoNext;
    Exit(1);
  end;
  if Length(Command) = 0 then
    raise EPit.CreateError('''git bisect run'' failed: no command provided.');
  var Line := QuoteAll(Command).Trim;
  Result := 0;
  var IsFirst := True;
  while True do
  begin
    var Number := RunTest(Line);
    if IsFirst and ((Number = 126) or (Number = 127)) and not Has('HEAD') then
    begin
      // Either the commit is bad, or the command cannot be run at all: then not on a good one
      var Here := FRepo.HeadCommit;
      var Good := Marked(FGood)[0];
      SwitchTo(FRepo, Good, '', Good.ToHex, False);
      EmitLine(Describe(Good));
      var Other := RunTest(Line);
      if Other <> 0 then
        Note(
          'error: bogus exit code ' + Other.ToString + ' for ' + FGood + ' revision'
        );
      SwitchTo(FRepo, Here, '', Here.ToHex, False);
      EmitLine(Describe(Here));
      if Other <> 0 then
        Exit(1);
    end;
    IsFirst := False;
    if Number >= 128 then
    begin
      Note(
        'error: bisect run failed: exit code ' + Number.ToString + ' from ' + Line +
            ' is < 0 or >= 128'
      );
      Exit((256 - Number) and 255);
    end;
    if Number = 125 then
      Result := Skip([])
    else if Number = 0 then
      Result := SetState(FGood, [])
    else
      Result := SetState(FBad, []);
    if IsFound then
    begin
      EmitLine('bisect found first ' + FBad + ' commit');
      Exit(0);
    end;
    if Result = CodeOnlySkipped then
    begin
      Note('error: bisect run cannot continue any more');
      Exit;
    end;
    if Result <> 0 then
    begin
      Note('error: bisect run failed: ''git bisect'' exited with error code ' + Result.ToString);
      Exit;
    end;
  end;
end;

function TBisect.View(const Arguments: TArray<string>): Integer;
begin
  NeedActive;
  if BadCommit.IsZero or (Length(Marked(FGood)) = 0) then
    Exit(AutoNext);
  var Args := Arguments + [Folder + FBad];
  for var Id in Marked(FGood) do
    Args := Args + ['^' + Id.ToHex];
  Result := RunOther('log', Args + SplitCommandLine(Load('NAMES').Trim));
end;

const
  Usage = 'usage: pit bisect start [--term-(new|bad)=<term> --term-(old|good)=<term>]' +
      '    [--no-checkout] [--first-parent] [<bad> [<good>...]] [--]    [<pathspec>...]'#10 +
      '   or: pit bisect (good|bad) [<rev>...]'#10 +
      '   or: pit bisect terms [--term-good | --term-bad]'#10 +
      '   or: pit bisect skip [(<rev>|<range>)...]'#10'   or: pit bisect next'#10 +
      '   or: pit bisect reset [<commit>]'#10'   or: pit bisect visualize'#10 +
      '   or: pit bisect replay <logfile>'#10'   or: pit bisect log'#10 +
      '   or: pit bisect run <cmd> [<arg>...]'#10;

function UsageError(const Text: string): EPit;
begin
  Result := EPit.Create(Text + NewLine + NewLine + Usage);
  Result.ExitCode := 129;
end;

function RunBisect(const Context: TContext): Integer;
begin
  var Arguments := Context.Arguments;
  if Length(Arguments) = 0 then
    raise UsageError('need a command');
  var Verb := Arguments[0];
  Arguments := Copy(Arguments, 1, Length(Arguments));
  Context.Repo.NeedWorkTree;
  var Bisect := TBisect.Create(Context);
  case Verb of
    'start': Result := Bisect.Start(Arguments);
    'reset': Result := Bisect.Reset(Arguments);
    'terms': Result := Bisect.Terms(Arguments);
    'log': Result := Bisect.Log;
    'skip': Result := Bisect.Skip(Arguments);
    'next':
    begin
      Bisect.NeedActive;
      if Bisect.BadCommit.IsZero then
        Result := Bisect.AutoNext
      else
        Result := Bisect.Next(True);
    end;
    'run': Result := Bisect.Run(Arguments);
    'view', 'visualize': Result := Bisect.View(Arguments);
    'replay':
    begin
      if Length(Arguments) <> 1 then
        raise EPit.CreateError('no logfile given');
      Result := Bisect.Replay(Arguments[0]);
    end;
  else
    var IsWord := (Verb = Bisect.FBad) or (Verb = Bisect.FGood);
    if not Bisect.Has('TERMS') then
      IsWord := IsWord or (Verb = 'new') or (Verb = 'old');
    if not IsWord then
    begin
      Note(
        'error: Invalid command: you''re currently in a ' + Bisect.FBad + '/' + Bisect.FGood +
            ' bisect'
      );
      raise UsageError('unknown command: ''' + Verb + '''');
    end;
    Result := Bisect.SetState(Verb, Arguments);
  end;
end;

procedure RegisterBisect;
begin
  RegisterCommand('bisect', 'Find the commit that has brought a change', RunBisect);
end;

end.
