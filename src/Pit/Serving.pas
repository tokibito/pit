unit Pit.Serving;

// The other side of fetch and push: git-upload-pack and git-receive-pack (gitprotocol-pack,
// gitprotocol-v2). Also used inside of the process for repositories of this computer.

interface

uses
  Pit.Base,
  Pit.Connected,
  Pit.Filters,
  Pit.Hooks,
  Pit.Oid,
  Pit.Packets,
  Pit.Refs,
  Pit.Repo,
  System.Generics.Collections,
  System.SysUtils;

type
  // What one fetch asks for
  TFetchJob = record
    Wants: TArray<TOid>;
    // The objects of the client that are here too
    Common: TArray<TOid>;
    ClientShallow: TArray<TOid>;
    // 0 for no limit
    Depth: Integer;
    IsRelative: Boolean;
    // Seconds since 1970, or 0
    Since: Int64;
    ExcludedRefs: TArray<string>;
    Filter: TObjectFilter;
    WantsOffsets: Boolean;
    WantsTags: Boolean;
    WantsProgress: Boolean;
    function LimitsDepth: Boolean;
  end;

  TUploadPack = class(TRefObject)
  private
    FRepo: TRepo;
    // Of the older protocol: 0, or 65520 or 1000 for the packets
    FBandSize: Integer;
    // The commits below which nothing is sent
    FCut: THashSet<TOid>;
    FNewShallow, FUnshallow: TArray<TOid>;
    function AllowsFilter: Boolean;
    function VisibleRefs: TArray<TRef>;
    procedure CheckWants(const Wants: TArray<TOid>);
    procedure ReadDepth(const Line: string; var Job: TFetchJob);
    // Finds the new boundary of the history
    procedure PlanShallow(const Job: TFetchJob);
    function IsEnough(const Job: TFetchJob): Boolean;
    procedure SendPack(const Job: TFetchJob; const Target: TPacketWriter; BandSize: Integer);
    procedure ListRefs(const Source: TPacketReader; const Target: TPacketWriter);
    procedure Fetch(const Source: TPacketReader; const Target: TPacketWriter);
    procedure TellSizes(const Source: TPacketReader; const Target: TPacketWriter);
  public
    constructor Create(const ARepo: TRepo);
    destructor Destroy; override;
    procedure AdvertiseRefs(const Target: TPacketWriter; IsStateless: Boolean);
    procedure AdvertiseCapabilities(const Target: TPacketWriter);
    // One command of version 2. False when there are no more
    function ServeCommand(const Source: TPacketReader; const Target: TPacketWriter): Boolean;
    // What follows the references in the older protocol
    procedure Serve(const Source: TPacketReader; const Target: TPacketWriter; IsStateless: Boolean);
  end;

  TPushCommand = record
    OldId, NewId: TOid;
    Name: string;
    Failure: string;
  end;

  TReceivePack = class(TRefObject)
  private
    FRepo: TRepo;
    FTarget: TPacketWriter;
    FHasBand: Boolean;
    FClientShallow: TArray<TOid>;
    FAtomic: Boolean;
    // What has come, until it is checked
    FPack: TIncoming;
    // The work tree that has the branch of the command, for receive.denyCurrentBranch=updateInstead
    FPlace: string;
    FHooks, FTalk: THookOptions;
    // To the user on the other side
    procedure Tell(const Text: string);
    // The reason why a command is refused, or an empty string
    function Refusal(const Item: TPushCommand): string;
    function UpdateWorkTree(const Path: string; const Item: TPushCommand): string;
    procedure Apply(var Item: TPushCommand);
    procedure PrepareHooks;
    // Makes the changes that were not refused so far
    procedure Change(var Commands: TArray<TPushCommand>);
    procedure Execute(var Commands: TArray<TPushCommand>);
  public
    // What came with `push --push-option`
    PushOptions: TArray<string>;
    constructor Create(const ARepo: TRepo);
    procedure AdvertiseRefs(const Target: TPacketWriter);
    procedure Serve(const Source: TPacketReader; const Target: TPacketWriter);
  end;

const
  Agent = 'pit/0.1.0';
  // `--unshallow`
  InfiniteDepth = 2147483647;

// Opens the repository that a URL or a client names. Strict only takes the directory itself
function OpenServed(const Path: string; IsStrict: Boolean): TRepo;

procedure RegisterServing;

implementation

uses
  Pit.Changes,
  Pit.Checkout,
  Pit.Command,
  Pit.Config,
  Pit.Files,
  Pit.History,
  Pit.Index,
  Pit.Objects,
  Pit.Output,
  Pit.Pack,
  Pit.PackWriter,
  Pit.Platform,
  Pit.Revisions,
  Pit.WorkTree,
  Pit.Worktrees,
  Puy.Console,
  System.Classes;

function TFetchJob.LimitsDepth: Boolean;
begin
  Result := (Depth > 0) or (Since > 0) or (Length(ExcludedRefs) > 0);
end;

function TryOpen(const Path: string; out Repo: TRepo): Boolean;
begin
  Repo := nil;
  var Folder := Path;
  // `gitdir: PATH`, as in a submodule and in a linked work tree
  if IsFile(Folder) then
    if ReadText(Folder).StartsWith('gitdir: ') then
      Folder := ReadGitFile(Folder)
    else
      Exit(False);
  if (Folder = '') or not LooksLikeGitDir(Folder) then
    Exit(False);
  CheckOwner(Folder, [Folder], []);
  var Tree := '';
  if NameOf(Folder) = '.git' then
    Tree := ParentOf(Folder);
  if NameOf(Path) = '.git' then
    Tree := ParentOf(Path);
  Repo := TRepo.Create(Folder, Tree, '', []);
  Result := True;
end;

function OpenServed(const Path: string; IsStrict: Boolean): TRepo;
begin
  var Full := AbsolutePath(ExpandHome(Path));
  while (Length(Full) > 1) and Full.EndsWith('/') do
    Full := Full.Substring(0, Length(Full) - 1);
  if not IsStrict then
  begin
    var Endings: TArray<string> := ['/.git', '', '.git/.git', '.git'];
    for var Ending in Endings do
      if TryOpen(Full + Ending, Result) then
        Exit;
  end
  else if TryOpen(Full, Result) then
    Exit;
  raise EPit.CreateFmt('''%s'' does not appear to be a git repository', [Path]);
end;

// transfer.hideRefs and the one of the service: the last one that matches counts
function IsHidden(const Repo: TRepo; const Service, Name: string): Boolean;
begin
  Result := False;
  for var Entry in Repo.Config.Entries do
  begin
    if (Entry.Key <> 'transfer.hiderefs') and (Entry.Key <> Service + '.hiderefs') then
      Continue;
    var Prefix := Entry.Value;
    var Hides := not Prefix.StartsWith('!');
    if not Hides then
      Prefix := Prefix.Substring(1);
    if Prefix.StartsWith('^') then
      Prefix := Prefix.Substring(1);
    while Prefix.EndsWith('/') do
      Prefix := Prefix.Substring(0, Length(Prefix) - 1);
    if (Name = Prefix) or Name.StartsWith(Prefix + '/') then
      Result := Hides;
  end;
end;

function PeeledOf(const Repo: TRepo; const Id: TOid): TOid;
begin
  Result := TOid.Zero;
  var Kind: TObjectKind;
  var Size: Integer;
  if Repo.Objects.TryHead(Id, Kind, Size) and (Kind = TObjectKind.Tag) then
    Result := Repo.Objects.Peel(Id, TObjectKind.Unknown);
end;

{ TUploadPack }

constructor TUploadPack.Create(const ARepo: TRepo);
begin
  inherited Create;
  FRepo := ARepo;
  FCut := THashSet<TOid>.Create;
end;

destructor TUploadPack.Destroy;
begin
  FCut.Free;
  inherited Destroy;
end;

function TUploadPack.AllowsFilter: Boolean;
begin
  Result := FRepo.Config.GetBool('uploadpack.allowfilter', False);
end;

// HEAD first
function TUploadPack.VisibleRefs: TArray<TRef>;
begin
  var Found := TVec<TRef>.Create;
  if not FRepo.HeadCommit.IsZero and not IsHidden(FRepo, 'uploadpack', 'HEAD') then
  begin
    var Head := Default(TRef);
    Head.Name := 'HEAD';
    Head.Id := FRepo.HeadCommit;
    Found.Add(Head);
  end;
  for var Item in FRepo.Refs.List do
    if not IsHidden(FRepo, 'uploadpack', Item.Name) then
      Found.Add(Item);
  Result := Found.ToArray;
end;

procedure TUploadPack.AdvertiseRefs(const Target: TPacketWriter; IsStateless: Boolean);
begin
  var Features := 'multi_ack thin-pack side-band side-band-64k ofs-delta shallow deepen-since ' +
      'deepen-not deepen-relative no-progress include-tag multi_ack_detailed';
  if FRepo.Config.GetBool('uploadpack.allowtipsha1inwant', False) or
      FRepo.Config.GetBool('uploadpack.allowanysha1inwant', False) then
    Features := Features + ' allow-tip-sha1-in-want';
  if FRepo.Config.GetBool('uploadpack.allowreachablesha1inwant', False) or
      FRepo.Config.GetBool('uploadpack.allowanysha1inwant', False) then
    Features := Features + ' allow-reachable-sha1-in-want';
  if FRepo.Refs.HeadBranch <> '' then
    Features := Features + ' symref=HEAD:' + FRepo.Refs.HeadBranch;
  if AllowsFilter then
    Features := Features + ' filter';
  Features := Features + ' object-format=' + ObjectFormat + ' agent=' + Agent;
  var Refs := VisibleRefs;
  if Length(Refs) = 0 then
    Target.Line(TOid.Zero.ToHex + ' capabilities^{}'#0 + Features);
  for var I := 0 to High(Refs) do
  begin
    var Line := Refs[I].Id.ToHex + ' ' + Refs[I].Name;
    if I = 0 then
      Line := Line + #0 + Features;
    Target.Line(Line);
    var Peeled := PeeledOf(FRepo, Refs[I].Id);
    if not Peeled.IsZero then
      Target.Line(Peeled.ToHex + ' ' + Refs[I].Name + '^{}');
  end;
  for var Id in FRepo.Objects.ShallowIds do
    Target.Line('shallow ' + Id.ToHex);
  Target.Flush;
end;

procedure TUploadPack.AdvertiseCapabilities(const Target: TPacketWriter);
begin
  Target.Line('version 2');
  Target.Line('agent=' + Agent);
  if FRepo.Config.Get('lsrefs.unborn', 'advertise') = 'advertise' then
    Target.Line('ls-refs=unborn')
  else
    Target.Line('ls-refs');
  if AllowsFilter then
    Target.Line('fetch=shallow wait-for-done filter')
  else
    Target.Line('fetch=shallow wait-for-done');
  Target.Line('server-option');
  Target.Line('object-format=' + ObjectFormat);
  Target.Line('object-info');
  Target.Flush;
end;

procedure TUploadPack.ListRefs(const Source: TPacketReader; const Target: TPacketWriter);
begin
  var Peels := False;
  var ShowsTargets := False;
  var ShowsUnborn := False;
  var Prefixes: TArray<string> := [];
  var Line: string;
  while Source.NextLine(Line) do
    if Line = 'peel' then
      Peels := True
    else if Line = 'symrefs' then
      ShowsTargets := True
    else if Line = 'unborn' then
      ShowsUnborn := FRepo.Config.Get('lsrefs.unborn', 'advertise') <> 'ignore'
    else if Line.StartsWith('ref-prefix ') then
      Prefixes := Prefixes + [Line.Substring(11)];
  var IsWanted: TFunc<string, Boolean> :=
      function(Name: string): Boolean
      begin
        Result := Length(Prefixes) = 0;
        for var Prefix in Prefixes do
          if Name.StartsWith(Prefix) then
            Exit(True);
      end;
  if ShowsUnborn and FRepo.HeadCommit.IsZero and (FRepo.Refs.HeadBranch <> '') and
      IsWanted('HEAD') then
    Target.Line('unborn HEAD symref-target:' + FRepo.Refs.HeadBranch);
  for var Item in VisibleRefs do
  begin
    if not IsWanted(Item.Name) then
      Continue;
    var Text := Item.Id.ToHex + ' ' + Item.Name;
    if ShowsTargets and (FRepo.Refs.SymbolicTarget(Item.Name) <> '') then
      Text := Text + ' symref-target:' + FRepo.Refs.SymbolicTarget(Item.Name);
    if Peels then
    begin
      var Peeled := PeeledOf(FRepo, Item.Id);
      if not Peeled.IsZero then
        Text := Text + ' peeled:' + Peeled.ToHex;
    end;
    Target.Line(Text);
  end;
  Target.Flush;
end;

procedure TUploadPack.TellSizes(const Source: TPacketReader; const Target: TPacketWriter);
begin
  Target.Line('size');
  var Line: string;
  while Source.NextLine(Line) do
    if Line.StartsWith('oid ') then
    begin
      var Id := TOid.Parse(Line.Substring(4));
      var Kind: TObjectKind;
      var Size: Integer;
      if FRepo.Objects.TryHead(Id, Kind, Size) then
        Target.Line(Id.ToHex + ' ' + Size.ToString)
      else
        Target.Line(Id.ToHex + ' ');
    end;
  Target.Flush;
end;

procedure TUploadPack.CheckWants(const Wants: TArray<TOid>);
begin
  var Allowed := THashSet<TOid>.Create;
  try
    for var Item in VisibleRefs do
      Allowed.Add(Item.Id);
    var AllowsAny := FRepo.Config.GetBool('uploadpack.allowanysha1inwant', False);
    var AllowsReachable := FRepo.Config.GetBool('uploadpack.allowreachablesha1inwant', False);
    if FRepo.Config.GetBool('uploadpack.allowtipsha1inwant', False) then
      for var Item in FRepo.Refs.List do
        Allowed.Add(Item.Id);
    var Reached: THashSet<TOid> := nil;
    try
      for var Id in Wants do
      begin
        if Allowed.Contains(Id) or AllowsAny and FRepo.Objects.Exists(Id) then
          Continue;
        if AllowsReachable then
        begin
          if Reached = nil then
          begin
            var Tips: TArray<TOid> := [];
            for var Tip in Allowed do
            begin
              var Commit: TOid;
              if FRepo.Objects.TryPeel(Tip, TObjectKind.Commit, Commit) then
                Tips := Tips + [Commit];
            end;
            Reached := Reachable(FRepo.Objects, Tips);
          end;
          if Reached.Contains(Id) then
            Continue;
        end;
        raise EPit.CreateFmt('upload-pack: not our ref %s', [Id.ToHex]);
      end;
    finally
      if Reached <> nil then
        Reached.Free;
    end;
  finally
    Allowed.Free;
  end;
end;

procedure TUploadPack.ReadDepth(const Line: string; var Job: TFetchJob);
begin
  if Line.StartsWith('shallow ') then
  begin
    var Id := TOid.Parse(Line.Substring(8));
    if FRepo.Objects.Exists(Id) then
      Job.ClientShallow := Job.ClientShallow + [Id];
  end
  else if Line = 'deepen-relative' then
    Job.IsRelative := True
  else if Line.StartsWith('deepen-since ') then
    Job.Since := StrToInt64(Line.Substring(13))
  else if Line.StartsWith('deepen-not ') then
    Job.ExcludedRefs := Job.ExcludedRefs + [Line.Substring(11)]
  else if Line.StartsWith('deepen ') then
  begin
    if not TryStrToInt(Line.Substring(7), Job.Depth) or (Job.Depth <= 0) then
      raise EPit.CreateFmt('Invalid deepen: %s', [Line]);
  end
  else if Line.StartsWith('filter ') then
  begin
    if not AllowsFilter then
      raise EPit.CreateFmt('unexpected line: ''%s''', [Line]);
    Job.Filter := TObjectFilter.Parse(Line.Substring(7));
  end;
end;

procedure TUploadPack.PlanShallow(const Job: TFetchJob);
begin
  FCut.Clear;
  FNewShallow := [];
  FUnshallow := [];
  var Known := THashSet<TOid>.Create;
  var Level := TDictionary<TOid, Integer>.Create;
  try
    for var Id in Job.ClientShallow do
      Known.Add(Id);
    var Queue := TVec<TOid>.Create;
    for var Id in Job.Wants do
    begin
      var Commit: TOid;
      if FRepo.Objects.TryPeel(Id, TObjectKind.Commit, Commit) and
          not Level.ContainsKey(Commit) then
      begin
        Level.Add(Commit, 1);
        Queue.Add(Commit);
      end;
    end;
    // One generation after the other, so that the first way to a commit is the shortest
    var Follow: TProc<TFunc<TCommit, Boolean>> :=
        procedure(GoesOn: TFunc<TCommit, Boolean>)
        begin
          var At := 0;
          while At < Queue.Count do
          begin
            var Commit := FRepo.Objects.ReadCommit(Queue[At]);
            Inc(At);
            if not GoesOn(Commit) then
              Continue;
            for var Parent in Commit.Parents do
              if not Level.ContainsKey(Parent) then
              begin
                Level.Add(Parent, Level[Commit.Id] + 1);
                Queue.Add(Parent);
              end;
          end;
        end;
    var Boundary: TArray<TOid> := [];
    if not Job.LimitsDepth then
    begin
      // The client keeps its boundary, and gets the one of this repository
      for var Id in Job.ClientShallow do
        FCut.Add(Id);
      if Length(FRepo.Objects.ShallowIds) > 0 then
      begin
        Follow(
          function(Commit: TCommit): Boolean
          begin
            Result := not Known.Contains(Commit.Id);
          end
        );
        for var Id in FRepo.Objects.ShallowIds do
          if Level.ContainsKey(Id) and not Known.Contains(Id) then
            FNewShallow := FNewShallow + [Id];
      end;
      Exit;
    end;
    if (Job.Since > 0) or (Length(Job.ExcludedRefs) > 0) then
    begin
      var Excluded: TArray<TOid> := [];
      for var Name in Job.ExcludedRefs do
      begin
        var Id: TOid;
        var Full := FullRefName(FRepo, Name);
        if (Full = '') or not FRepo.Refs.TryRead(Full, Id) then
          raise EPit.CreateFmt('git upload-pack: ambiguous deepen-not: deepen-not %s', [Name]);
        Excluded := Excluded + [FRepo.Objects.Peel(Id, TObjectKind.Commit)];
      end;
      var Below := Reachable(FRepo.Objects, Excluded);
      try
        var IsIn: TFunc<TCommit, Boolean> :=
            function(Commit: TCommit): Boolean
            begin
              Result := (Commit.Time >= Job.Since) and not Below.Contains(Commit.Id);
            end;
        Follow(IsIn);
        var Count := 0;
        for var Id in Queue.ToArray do
        begin
          var Commit := FRepo.Objects.ReadCommit(Id);
          if not IsIn(Commit) then
            Continue;
          Inc(Count);
          for var Parent in Commit.Parents do
            if not IsIn(FRepo.Objects.ReadCommit(Parent)) then
            begin
              Boundary := Boundary + [Id];
              Break;
            end;
          if Known.Contains(Id) and
              ((Length(Boundary) = 0) or (Boundary[High(Boundary)] <> Id)) then
            FUnshallow := FUnshallow + [Id];
        end;
        if Count = 0 then
          raise EPit.Create('no commits selected for shallow requests');
      finally
        Below.Free;
      end;
    end
    else
    begin
      var Depth := Job.Depth;
      if Job.IsRelative and (Length(Job.ClientShallow) > 0) then
      begin
        // As far below the present boundary
        Follow(
          function(Commit: TCommit): Boolean
          begin
            Result := not Known.Contains(Commit.Id);
          end
        );
        var Present := 0;
        for var Id in Job.ClientShallow do
        begin
          var Found: Integer;
          if Level.TryGetValue(Id, Found) and (Found > Present) then
            Present := Found;
        end;
        if Depth < InfiniteDepth - Present then
          Inc(Depth, Present);
        // From the start again, without the boundary
        var Starts: TArray<TOid> := [];
        for var Id in Queue.ToArray do
          if Level[Id] = 1 then
            Starts := Starts + [Id];
        Level.Clear;
        Queue.Clear;
        for var Id in Starts do
        begin
          Level.Add(Id, 1);
          Queue.Add(Id);
        end;
      end;
      Follow(
        function(Commit: TCommit): Boolean
        begin
          Result := (Depth = InfiniteDepth) or (Level[Commit.Id] < Depth);
        end
      );
      for var Id in Queue.ToArray do
        if (Depth <> InfiniteDepth) and (Level[Id] >= Depth) or
            FRepo.Objects.IsShallow(Id) then
          Boundary := Boundary + [Id]
        else if Known.Contains(Id) then
          FUnshallow := FUnshallow + [Id];
    end;
    for var Id in Boundary do
    begin
      FCut.Add(Id);
      if not Known.Contains(Id) then
        FNewShallow := FNewShallow + [Id];
    end;
    for var Id in FUnshallow do
      Known.Remove(Id);
    for var Id in Known do
      FCut.Add(Id);
  finally
    Known.Free;
    Level.Free;
  end;
end;

// Whether every wanted commit has a common one below it, so that more names would not help
function TUploadPack.IsEnough(const Job: TFetchJob): Boolean;
begin
  if Length(Job.Common) = 0 then
    Exit(False);
  var Common := THashSet<TOid>.Create;
  try
    for var Id in Job.Common do
      Common.Add(Id);
    for var Want in Job.Wants do
    begin
      var Start: TOid;
      if not FRepo.Objects.TryPeel(Want, TObjectKind.Commit, Start) then
        Exit(False);
      var Found := False;
      var Seen := THashSet<TOid>.Create;
      try
        var Pending := TVec<TOid>.Create;
        Pending.Add(Start);
        while not Found and (Pending.Count > 0) do
        begin
          var Id := Pending.Pop;
          Found := Common.Contains(Id);
          if not Found and Seen.Add(Id) then
            Pending.AddRange(FRepo.Objects.ReadCommit(Id).Parents);
        end;
      finally
        Seen.Free;
      end;
      if not Found then
        Exit(False);
    end;
  finally
    Common.Free;
  end;
  Result := True;
end;

procedure TUploadPack.SendPack(
  const Job: TFetchJob;
  const Target: TPacketWriter;
  BandSize: Integer
);
begin
  var Options := Default(TCollectOptions);
  Options.CutTips := FCut;
  Options.CutHidden := THashSet<TOid>.Create;
  Options.Filter := Job.Filter;
  try
    for var Id in Job.ClientShallow do
      Options.CutHidden.Add(Id);
    // What was cut off below the old boundary
    var Tips := Job.Wants;
    for var Id in FUnshallow do
      Tips := Tips + FRepo.Objects.ReadCommit(Id).Parents;
    var Items := CollectObjects(FRepo.Objects, Tips, Job.Common, Options);
    if Job.WantsTags then
    begin
      var Sent := THashSet<TOid>.Create;
      try
        for var Item in Items do
          Sent.Add(Item.Id);
        for var Ref in VisibleRefs do
        begin
          var Peeled := PeeledOf(FRepo, Ref.Id);
          if Peeled.IsZero or not Sent.Contains(Peeled) then
            Continue;
          var Current := Ref.Id;
          while (Current <> Peeled) and Sent.Add(Current) do
          begin
            var Item := Default(TPackItem);
            Item.Id := Current;
            Items := Items + [Item];
            Current := FRepo.Objects.ReadTag(Current).Target;
          end;
        end;
      finally
        Sent.Free;
      end;
    end;
    var Settings := TPackSettings.Default;
    if not Job.WantsOffsets then
    begin
      Settings.Window := 0;
      Settings.Reuse := False;
    end;
    if Job.WantsProgress and (BandSize > 0) then
    begin
      Target.Band(
        2,
        BytesOf('Enumerating objects: ' + Length(Items).ToString + ', done.'#10),
        BandSize
      );
      Target.Send;
    end;
    var Pack := WritePack(FRepo.Objects, Items, Settings);
    if BandSize = 0 then
    begin
      Target.Raw(Pack.Pack);
      Exit;
    end;
    if Job.WantsProgress then
      Target.Band(
        2,
        BytesOf(
          'Total ' + Pack.Count.ToString + ' (delta ' + Pack.Deltas.ToString +
              '), reused 0 (delta 0), pack-reused 0'#10
        ),
        BandSize
      );
    Target.Band(1, Pack.Pack, BandSize);
    Target.Flush;
  finally
    Options.CutHidden.Free;
  end;
end;

procedure TUploadPack.Fetch(const Source: TPacketReader; const Target: TPacketWriter);
begin
  var Job := Default(TFetchJob);
  Job.WantsProgress := True;
  var IsDone := False;
  var WaitsForDone := False;
  var HaveCount := 0;
  var Line: string;
  while Source.NextLine(Line) do
    if Line.StartsWith('want ') then
    begin
      var Id: TOid;
      if not TOid.TryParse(Line.Substring(5), Id) or not FRepo.Objects.Exists(Id) then
        raise EPit.CreateFmt('upload-pack: not our ref %s', [Line.Substring(5)]);
      Job.Wants := Job.Wants + [Id];
    end
    else if Line.StartsWith('have ') then
    begin
      Inc(HaveCount);
      var Id: TOid;
      if TOid.TryParse(Line.Substring(5), Id) and FRepo.Objects.Exists(Id) then
        Job.Common := Job.Common + [Id];
    end
    else
      case Line of
        'done': IsDone := True;
        'wait-for-done': WaitsForDone := True;
        'thin-pack': ;
        'ofs-delta': Job.WantsOffsets := True;
        'include-tag': Job.WantsTags := True;
        'no-progress': Job.WantsProgress := False;
      else
        ReadDepth(Line, Job);
      end;
  if not IsDone and (HaveCount > 0) then
  begin
    Target.Line('acknowledgments');
    if Length(Job.Common) = 0 then
      Target.Line('NAK');
    for var Id in Job.Common do
      Target.Line('ACK ' + Id.ToHex);
    if WaitsForDone or not IsEnough(Job) then
    begin
      Target.Flush;
      Exit;
    end;
    Target.Line('ready');
    Target.Delimiter;
  end;
  PlanShallow(Job);
  if Job.LimitsDepth or (Length(FNewShallow) > 0) then
  begin
    Target.Line('shallow-info');
    for var Id in FNewShallow do
      Target.Line('shallow ' + Id.ToHex);
    for var Id in FUnshallow do
      Target.Line('unshallow ' + Id.ToHex);
    Target.Delimiter;
  end;
  Target.Line('packfile');
  SendPack(Job, Target, 65520);
end;

function TUploadPack.ServeCommand(
  const Source: TPacketReader;
  const Target: TPacketWriter
): Boolean;
begin
  var Command := '';
  var Arguments := Source;
  while True do
  begin
    var Payload: TBytes;
    case Source.Next(Payload) of
      TPacketKind.EndOfStream: Exit(False);
      TPacketKind.Data:
      begin
        var Line := Chomp(TextOf(Payload));
        if Line.StartsWith('command=') then
          Command := Line.Substring(8)
        else if Line.StartsWith('object-format=') and
            (Line.Substring(14) <> ObjectFormat) then
          raise EPit.CreateFmt(
            'mismatched object format: server %s; client %s',
            [ObjectFormat, Line.Substring(14)]
          );
      end;
      TPacketKind.Delimiter: Break;
    else
      // An empty request ends the connection
      if Command = '' then
        Exit(False);
      // A command without arguments
      Arguments := TPacketReader.CreateFromBytes(BytesOf(FlushPacket));
      Break;
    end;
  end;
  case Command of
    'ls-refs': ListRefs(Arguments, Target);
    'fetch': Fetch(Arguments, Target);
    'object-info': TellSizes(Arguments, Target);
  else
    raise EPit.CreateFmt('invalid command ''%s''', [Command]);
  end;
  Target.Send;
  Result := True;
end;

procedure TUploadPack.Serve(
  const Source: TPacketReader;
  const Target: TPacketWriter;
  IsStateless: Boolean
);
begin
  var Job := Default(TFetchJob);
  Job.WantsProgress := True;
  var Features: TArray<string> := [];
  var Line: string;
  while Source.NextLine(Line) do
    if Line.StartsWith('want ') then
    begin
      if Length(Job.Wants) = 0 then
        Features := Line.Substring(5 + HexSize).Trim.Split([' ']);
      Job.Wants := Job.Wants + [TOid.Parse(Line.Substring(5, HexSize))];
    end
    else
      ReadDepth(Line, Job);
  if Length(Job.Wants) = 0 then
    Exit;
  var Has: TFunc<string, Boolean> :=
      function(Name: string): Boolean
      begin
        Result := TArray.Contains<string>(Features, Name);
      end;
  CheckWants(Job.Wants);
  Job.WantsOffsets := Has('ofs-delta');
  Job.WantsTags := Has('include-tag');
  Job.WantsProgress := not Has('no-progress');
  Job.IsRelative := Job.IsRelative or Has('deepen-relative');
  if Has('side-band-64k') then
    FBandSize := 65520
  else if Has('side-band') then
    FBandSize := 1000;
  PlanShallow(Job);
  if Job.LimitsDepth then
  begin
    for var Id in FNewShallow do
      Target.Line('shallow ' + Id.ToHex);
    for var Id in FUnshallow do
      Target.Line('unshallow ' + Id.ToHex);
    Target.Flush;
    Target.Send;
  end;
  var Word := '';
  if Has('multi_ack_detailed') then
    Word := ' common'
  else if Has('multi_ack') then
    Word := ' continue';
  var IsReady := False;
  while True do
  begin
    var Payload: TBytes;
    case Source.Next(Payload) of
      TPacketKind.EndOfStream: Exit;
      TPacketKind.Data:
      begin
        Line := Chomp(TextOf(Payload));
        if Line = 'done' then
          Break;
        if not Line.StartsWith('have ') then
          raise EPit.CreateFmt('expected SHA1 list, got ''%s''', [Line]);
        var Id := TOid.Parse(Line.Substring(5));
        var IsKnown := FRepo.Objects.Exists(Id);
        if IsKnown then
          Job.Common := Job.Common + [Id];
        if (Word <> '') and (IsKnown or IsReady) then
          Target.Line('ACK ' + Id.ToHex + Word)
        else if IsKnown and (Length(Job.Common) = 1) then
          Target.Line('ACK ' + Id.ToHex);
      end;
    else
      if not IsReady and (Word <> '') and IsEnough(Job) then
      begin
        IsReady := True;
        if Word = ' common' then
          Target.Line('ACK ' + Job.Common[High(Job.Common)].ToHex + ' ready');
      end;
      if (Word <> '') or (Length(Job.Common) = 0) then
        Target.Line('NAK');
      Target.Send;
      if IsStateless then
        Exit;
    end;
  end;
  if Length(Job.Common) = 0 then
    Target.Line('NAK')
  else if Word <> '' then
    Target.Line('ACK ' + Job.Common[High(Job.Common)].ToHex);
  SendPack(Job, Target, FBandSize);
  Target.Send;
end;

{ TReceivePack }

constructor TReceivePack.Create(const ARepo: TRepo);
begin
  inherited Create;
  FRepo := ARepo;
end;

procedure TReceivePack.AdvertiseRefs(const Target: TPacketWriter);
begin
  var Features := 'report-status report-status-v2 delete-refs side-band-64k quiet';
  if FRepo.Config.GetBool('receive.advertiseatomic', True) then
    Features := Features + ' atomic';
  Features := Features + ' ofs-delta';
  if FRepo.Config.GetBool('receive.advertisepushoptions', False) then
    Features := Features + ' push-options';
  Features := Features + ' object-format=' + ObjectFormat + ' agent=' + Agent;
  var Count := 0;
  for var Item in FRepo.Refs.List do
  begin
    if IsHidden(FRepo, 'receive', Item.Name) then
      Continue;
    var Line := Item.Id.ToHex + ' ' + Item.Name;
    if Count = 0 then
      Line := Line + #0 + Features;
    Inc(Count);
    Target.Line(Line);
  end;
  if Count = 0 then
    Target.Line(TOid.Zero.ToHex + ' capabilities^{}'#0 + Features);
  for var Id in FRepo.Objects.ShallowIds do
    Target.Line('shallow ' + Id.ToHex);
  Target.Flush;
end;

procedure TReceivePack.Tell(const Text: string);
begin
  if FHasBand then
    FTarget.Band(2, BytesOf(Text + NewLine))
  else
    Note(Text);
end;

function TReceivePack.Refusal(const Item: TPushCommand): string;
begin
  Result := '';
  FPlace := '';
  // Checked out here or in another work tree
  var User: string;
  var IsCurrent := (Item.Name <> '') and FindBranchUser(FRepo, Item.Name, True, User);
  if not Item.Name.StartsWith('refs/') or not IsValidRefName(Item.Name) then
  begin
    Tell('error: refusing to update funny ref ''' + Item.Name + ''' remotely');
    Exit('funny refname');
  end;
  if IsHidden(FRepo, 'receive', Item.Name) then
    if Item.NewId.IsZero then
      Exit('deny deleting a hidden ref')
    else
      Exit('deny updating a hidden ref');
  // Deleting the branch of another work tree counts as well
  if IsCurrent and (not Item.NewId.IsZero or (User <> FRepo.WorkTree)) then
    case FRepo.Config.Get('receive.denycurrentbranch', 'refuse').ToLower of
      'ignore', 'false', 'no', 'off', '0': ;
      'updateinstead':
        if not Item.NewId.IsZero then
          // After the hook has agreed
          FPlace := User;
      'warn': Tell('warning: updating the current branch');
    else
      Tell('error: refusing to update checked out branch: ' + Item.Name);
      var Setting: string;
      if not FRepo.Config.TryGet('receive.denycurrentbranch', Setting) then
        Tell(
          'error: By default, updating the current branch in a non-bare repository'#10 +
              'is denied, because it will make the index and work tree inconsistent'#10 +
              'with what you pushed, and will require ''git reset --hard'' to match'#10 +
              'the work tree to HEAD.'#10#10 +
              'You can set the ''receive.denyCurrentBranch'' configuration variable'#10 +
              'to ''ignore'' or ''warn'' in the remote repository to allow pushing into'#10 +
              'its current branch; however, this is not recommended unless you'#10 +
              'arranged to update its work tree to match what you pushed in some'#10 +
              'other way.'#10#10 +
              'To squelch this message and still keep the default behaviour, set'#10 +
              '''receive.denyCurrentBranch'' configuration variable to ''refuse''.'
        );
      Exit('branch is currently checked out');
    end;
  if Item.NewId.IsZero then
  begin
    if FRepo.Config.GetBool('receive.denydeletes', False) and not Item.OldId.IsZero then
    begin
      Tell('error: denying ref deletion for ' + Item.Name);
      Exit('deletion prohibited');
    end;
    if (IsCurrent or (FRepo.Refs.HeadBranch = Item.Name)) and not Item.OldId.IsZero then
      case FRepo.Config.Get('receive.denydeletecurrent', 'refuse').ToLower of
        'ignore', 'false', 'no', 'off', '0': ;
        'warn': Tell('warning: deleting the current branch');
      else
        Tell('error: refusing to delete the current branch: ' + Item.Name);
        Exit('deletion of the current branch prohibited');
      end;
  end;
  if FRepo.Config.GetBool('receive.denynonfastforwards', False) and
      not Item.OldId.IsZero and not Item.NewId.IsZero and
      Item.Name.StartsWith('refs/heads/') and
      not IsAncestor(FRepo.Objects, Item.OldId, Item.NewId) then
  begin
    Tell('error: denying non-fast-forward ' + Item.Name + ' (you should pull first)');
    Exit('non-fast-forward');
  end;
  if not RunUpdateHook(FRepo, THookUpdate.Create(Item.Name, Item.OldId, Item.NewId), FHooks) then
  begin
    Tell('error: hook declined to update ' + Item.Name);
    Exit('hook declined');
  end;
  if FPlace <> '' then
    Result := UpdateWorkTree(FPlace, Item);
end;

// receive.denyCurrentBranch=updateInstead: only when nothing has been changed
function TReceivePack.UpdateWorkTree(
  const Path: string;
  const Item: TPushCommand
): string;
begin
  Result := '';
  try
    var Repo := FRepo;
    if Path <> FRepo.WorkTree then
      Repo := TRepo.Create(ReadGitFile(Path + '/.git'), Path, '', []);
    var IsThere: Boolean;
    var IsDone := RunPushToCheckout(Repo, Item.NewId, FHooks, IsThere);
    if IsThere then
      if IsDone then
        Exit
      else
        Exit('push-to-checkout hook declined');
    var Index := TIndex.Create(Repo.IndexPathOf(Repo.GitDir), Repo.WorkTree, True);
    var Checkout := TCheckout.Create(Repo, Index);
    for var Listed in Index.Entries do
    begin
      var Entry := Listed;
      var NewMode: Integer;
      var NewId: TOid;
      var Refreshed: Boolean;
      if Checkout.Tree.Check(Index, Entry, NewMode, NewId, Refreshed) <> TWorkState.Same then
        Exit('Working directory has unstaged changes');
    end;
    if Length(DiffTreeIndex(Repo.Objects, Repo.HeadTree, Index)) > 0 then
      Exit('Working directory has staged changes');
    Checkout.Move(Repo.HeadTree, Repo.Objects.ReadCommit(Item.NewId).Tree);
    Index.Save;
  except
    on E: EPit do
      Exit('Could not update working tree to new HEAD');
  end;
end;

procedure TReceivePack.Apply(var Item: TPushCommand);
begin
  try
    if Item.NewId.IsZero then
    begin
      var Current: TOid;
      if not FRepo.Refs.TryRead(Item.Name, Current) then
        Tell('warning: deleting a non-existent ref')
      else
        FRepo.Refs.DeleteFrom(Item.Name, Item.OldId);
    end
    else
      FRepo.Refs.UpdateFrom(Item.Name, Item.OldId, Item.NewId, 'push');
  except
    // Locked, or changed by another process
    on E: EPit do
    begin
      Tell('error: ' + E.Message);
      Item.Failure := 'failed to update ref';
    end;
  end;
end;

// The hooks run in the repository, and what they write goes to the user on the other side
procedure TReceivePack.PrepareHooks;
begin
  AttachReferenceHook(FRepo, True);
  var Rest := '';
  FHooks := Default(THookOptions);
  FHooks.OnOutput :=
      procedure(Data: TBytes)
      begin
        Rest := Rest + TextOf(Data);
        while Rest.Contains(NewLine) do
        begin
          Tell(FirstLine(Rest));
          Rest := Rest.Substring(Rest.IndexOf(NewLine) + 1);
        end;
      end;
  FHooks.InRepository := True;
  // Only for two of the hooks
  FTalk := FHooks;
  if FRepo.Config.GetBool('receive.advertisepushoptions', False) then
  begin
    FTalk.Variables :=
        ['GIT_PUSH_OPTION_COUNT=' + Length(PushOptions).ToString];
    for var I := 0 to High(PushOptions) do
      FTalk.Variables := FTalk.Variables +
          ['GIT_PUSH_OPTION_' + I.ToString + '=' + PushOptions[I]];
  end;
end;

// The commands that nothing speaks against, as the hooks want them
function Accepted(const Commands: TArray<TPushCommand>): TArray<THookUpdate>;
begin
  Result := [];
  for var Item in Commands do
    if Item.Failure = '' then
      Result := Result + [THookUpdate.Create(Item.Name, Item.OldId, Item.NewId)];
end;

procedure TReceivePack.Execute(var Commands: TArray<TPushCommand>);
begin
  PrepareHooks;
  var Known: TArray<TOid> := [];
  for var Item in FRepo.Refs.List do
    Known := Known + [Item.Id];
  // Those of the first command are not shown to the others, so each one is complete by itself
  for var I := 0 to High(Commands) do
  begin
    if Commands[I].NewId.IsZero then
      Continue;
    var Connection := CheckConnected(
      FRepo.Objects,
      [Commands[I].NewId],
      Known,
      FClientShallow
    );
    if not Connection.IsComplete then
      Commands[I].Failure := 'missing necessary objects'
    else if Length(Connection.NewShallow) > 0 then
      if FRepo.Config.GetBool('receive.shallowupdate', False) then
        FRepo.Objects.UpdateShallow(Connection.NewShallow, [])
      else
        Commands[I].Failure := 'shallow update not allowed';
  end;
  if not RunPreReceive(FRepo, Accepted(Commands), FTalk) then
    for var I := 0 to High(Commands) do
      if Commands[I].Failure = '' then
        Commands[I].Failure := 'pre-receive hook declined';
  // The hook proc-receive is not supported: what it is for cannot be changed
  var IsTold := False;
  for var I := 0 to High(Commands) do
    for var Entry in FRepo.Config.Entries do
      if (Commands[I].Failure = '') and (Entry.Key = 'receive.procreceiverefs') and
          (Commands[I].Name + '/').StartsWith(Entry.Value.TrimRight(['/']) + '/') then
      begin
        if not IsTold then
          Tell('error: cannot find hook ''proc-receive''');
        IsTold := True;
        Commands[I].Failure := 'fail to run proc-receive hook';
      end;
  // The objects stay when one of the references needs them
  var IsNeeded := False;
  for var Item in Commands do
    IsNeeded := IsNeeded or not Item.NewId.IsZero and (Item.Failure = '');
  FinishIncoming(FRepo, FPack, IsNeeded, 'receive');
  Change(Commands);
  RunPostReceive(FRepo, Accepted(Commands), FTalk);
  RunPostUpdate(FRepo, Accepted(Commands), FHooks);
end;

procedure TReceivePack.Change(var Commands: TArray<TPushCommand>);
begin
  var HasFailed := False;
  for var I := 0 to High(Commands) do
  begin
    if Commands[I].Failure = '' then
      Commands[I].Failure := Refusal(Commands[I]);
    if Commands[I].Failure <> '' then
      HasFailed := True;
    if not FAtomic and (Commands[I].Failure = '') then
      Apply(Commands[I]);
  end;
  if not FAtomic then
    Exit;
  // All or nothing: what was done is taken back
  var Done := 0;
  var Lines := '';
  for var Item in Commands do
    Lines := Lines + Item.OldId.ToHex + ' ' + Item.NewId.ToHex + ' ' + Item.Name + NewLine;
  if not HasFailed then
  begin
    try
      FRepo.Refs.Prepare(Lines);
    except
      on E: EPit do
      begin
        Tell('error: ' + E.Message);
        for var I := 0 to High(Commands) do
          Commands[I].Failure := 'transaction failed';
        Exit;
      end;
    end;
    for var I := 0 to High(Commands) do
    begin
      Apply(Commands[I]);
      if Commands[I].Failure <> '' then
      begin
        HasFailed := True;
        Break;
      end;
      Inc(Done);
    end;
    FRepo.Refs.Finish(Lines, not HasFailed);
  end;
  if not HasFailed then
    Exit;
  for var I := Done - 1 downto 0 do
  begin
    var Back := Commands[I];
    Back.OldId := Commands[I].NewId;
    Back.NewId := Commands[I].OldId;
    Apply(Back);
  end;
  for var I := 0 to High(Commands) do
    if Commands[I].Failure = '' then
      Commands[I].Failure := 'atomic push failure';
end;

procedure TReceivePack.Serve(const Source: TPacketReader; const Target: TPacketWriter);
begin
  FTarget := Target;
  var Commands: TArray<TPushCommand> := [];
  var Features: TArray<string> := [];
  var Line: string;
  while Source.NextLine(Line) do
  begin
    if Line.StartsWith('shallow ') then
    begin
      FClientShallow := FClientShallow + [TOid.Parse(Line.Substring(8))];
      Continue;
    end;
    if Line.StartsWith('push-cert') then
      raise EPit.Create('signed pushes are not supported');
    var Zero := Line.IndexOf(#0);
    if Zero >= 0 then
    begin
      Features := Line.Substring(Zero + 1).Trim.Split([' ']);
      Line := Line.Substring(0, Zero);
    end;
    var Item := Default(TPushCommand);
    if (Length(Line) < 2 * HexSize + 3) or
        not TOid.TryParse(Line.Substring(0, HexSize), Item.OldId) or
        not TOid.TryParse(Line.Substring(HexSize + 1, HexSize), Item.NewId) then
      raise EPit.CreateFmt('protocol error: expected old/new/ref, got ''%s''', [Line]);
    Item.Name := Line.Substring(2 * HexSize + 2);
    Commands := Commands + [Item];
  end;
  if Length(Commands) = 0 then
    Exit;
  FHasBand := TArray.Contains<string>(Features, 'side-band-64k');
  FAtomic := TArray.Contains<string>(Features, 'atomic');
  if TArray.Contains<string>(Features, 'push-options') then
    while Source.NextLine(Line) do
      PushOptions := PushOptions + [Line];
  var NeedsPack := False;
  for var Item in Commands do
    NeedsPack := NeedsPack or not Item.NewId.IsZero;
  var Unpacked := 'ok';
  if NeedsPack then
    try
      var Pack := Source.ReadPack;
      if (Length(Pack) < 12) or (BE32(Pack, 8) > 0) then
        FPack := KeepIncoming(FRepo, Pack);
    except
      on E: EPit do
      begin
        Unpacked := 'index-pack abnormal exit';
        Tell('error: ' + E.Message);
      end;
    end;
  if Unpacked = 'ok' then
    Execute(Commands)
  else
    for var I := 0 to High(Commands) do
      Commands[I].Failure := 'unpacker error';
  if not TArray.Contains<string>(Features, 'report-status') and
      not TArray.Contains<string>(Features, 'report-status-v2') then
  begin
    Target.Send;
    Exit;
  end;
  var Report := TPacketWriter.Create;
  Report.Line('unpack ' + Unpacked);
  for var Item in Commands do
    if Item.Failure = '' then
      Report.Line('ok ' + Item.Name)
    else
      Report.Line('ng ' + Item.Name + ' ' + Item.Failure);
  Report.Flush;
  if FHasBand then
  begin
    Target.Band(1, Report.ToBytes);
    Target.Flush;
  end
  else
    Target.Raw(Report.ToBytes);
  Target.Send;
end;

{ Commands }

// The version that the client asks for with GIT_PROTOCOL
function AskedVersion: Integer;
begin
  Result := 0;
  for var Item in EnvVar('GIT_PROTOCOL').Split([':']) do
    if Item.StartsWith('version=') and (StrToIntDef(Item.Substring(8), 0) > Result) then
      Result := StrToIntDef(Item.Substring(8), 0);
end;

const
  ServerOptions = 'stateless-rpc advertise-refs http-backend-info-refs strict timeout= q|quiet ' +
      'skip-connectivity-check';

type
  // Hands each piece on at once
  TOutputStream = class(TStream)
  public
    function Read(var Buffer: TBytes; Offset, Count: Integer): Integer; overload; override;
    function Write(const Buffer: TBytes; Offset, Count: Integer): Integer; overload; override;
    function Seek(const Offset: Int64; Origin: TSeekOrigin): Int64; override;
  end;

// Runs Proc and tells the client about an error
function Guard(const Target: TPacketWriter; const Proc: TProc): Integer;
begin
  Result := 0;
  try
    Proc();
    Target.Send;
    Flush(Output);
  except
    on E: EPit do
    begin
      Target.Line('ERR ' + E.Message);
      Target.Send;
      Flush(Output);
      raise;
    end;
  end;
end;

function TOutputStream.Read(var Buffer: TBytes; Offset, Count: Integer): Integer;
begin
  Result := 0;
end;

function TOutputStream.Write(const Buffer: TBytes; Offset, Count: Integer): Integer;
begin
  TConsole.Output.WriteBuffer(Buffer, Offset, Count);
  Flush(Output);
  Result := Count;
end;

function TOutputStream.Seek(const Offset: Int64; Origin: TSeekOrigin): Int64;
begin
  raise EStreamError.Create('an output has no position');
end;

function RunUploadPack(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, ServerOptions);
  if Length(Args.All) <> 1 then
    raise EPit.CreateError(
      'usage: pit upload-pack [--[no-]strict] [--timeout=<n>] [--stateless-rpc] ' +
          '[--advertise-refs] <directory>',
      129
    );
  var Path := Args.All[0];
  if not Path.StartsWith('~') then
    Path := Context.FullPath(Path);
  var Server := TUploadPack.Create(OpenServed(Path, Args.Has('strict')));
  var Source := TPacketReader.Create(TConsole.Input);
  var Target := TPacketWriter.Create(TOutputStream.Create);
  var OnlyRefs := Args.Has('advertise-refs') or Args.Has('http-backend-info-refs');
  var Stateless := Args.Has('stateless-rpc');
  var Version := AskedVersion;
  Result := Guard(
    Target,
    procedure
    begin
      if Version = 2 then
      begin
        if OnlyRefs or not Stateless then
          Server.AdvertiseCapabilities(Target);
        Target.Send;
        if OnlyRefs then
          Exit;
        while Server.ServeCommand(Source, Target) and not Stateless do
          Continue;
        Exit;
      end;
      if OnlyRefs or not Stateless then
      begin
        if Version = 1 then
          Target.Line('version 1');
        Server.AdvertiseRefs(Target, Stateless);
      end;
      Target.Send;
      if not OnlyRefs then
        Server.Serve(Source, Target, Stateless);
    end
  );
end;

function RunReceivePack(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, ServerOptions);
  if Length(Args.All) <> 1 then
    raise EPit.CreateError('usage: pit receive-pack <git-dir>', 129);
  var Path := Args.All[0];
  if not Path.StartsWith('~') then
    Path := Context.FullPath(Path);
  var Server := TReceivePack.Create(OpenServed(Path, False));
  var Source := TPacketReader.Create(TConsole.Input);
  var Target := TPacketWriter.Create(TOutputStream.Create);
  var OnlyRefs := Args.Has('advertise-refs') or Args.Has('http-backend-info-refs');
  var Stateless := Args.Has('stateless-rpc');
  Result := Guard(
    Target,
    procedure
    begin
      if OnlyRefs or not Stateless then
      begin
        if AskedVersion = 1 then
          Target.Line('version 1');
        Server.AdvertiseRefs(Target);
      end;
      Target.Send;
      if not OnlyRefs then
        Server.Serve(Source, Target);
    end
  );
end;

procedure RegisterServing;
begin
  RegisterCommand('upload-pack', 'Send objects to a client that fetches', RunUploadPack);
  RegisterCommand('receive-pack', 'Take what a client pushes', RunReceivePack);
end;

end.
