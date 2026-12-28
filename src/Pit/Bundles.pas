unit Pit.Bundles;

// Files with references and a pack (gitformat-bundle, git-bundle).

interface

uses
  Pit.Base,
  Pit.Oid,
  Pit.Refs,
  Pit.Repo,
  System.SysUtils;

type
  TBundle = class(TRefObject)
  private
    FData: TBytes;
    FPackStart: Integer;
  public
    // As messages show it
    Name: string;
    Version: Integer;
    Format: string;
    Filter: string;
    // Commits that the receiver must have
    Prerequisites: TArray<TOid>;
    Refs: TArray<TRef>;
    // Raises when it is none
    constructor Create(const AData: TBytes; const AName: string);
    class function IsBundle(const Path: string): Boolean; static;
    function Pack: TBytes;
    // Which of the prerequisites the repository does not have
    function Missing(const Repo: TRepo): TArray<Integer>;
    // Writes the error about them
    procedure TellMissing(const Indexes: TArray<Integer>);
  end;

procedure RegisterBundles;

implementation

uses
  Pit.Command,
  Pit.Connected,
  Pit.Dates,
  Pit.Files,
  Pit.History,
  Pit.Objects,
  Pit.Output,
  Pit.Pack,
  Pit.PackWriter,
  Pit.Revisions,
  Puy.Console,
  System.Classes,
  System.Generics.Collections;

const
  Signature = '# v%d git bundle';

class function TBundle.IsBundle(const Path: string): Boolean;
begin
  if not IsFile(Path) then
    Exit(False);
  var Head := TextOf(ReadFile(Path), 0, 16);
  Result := Head.StartsWith('# v2 git bundle') or Head.StartsWith('# v3 git bundle');
end;

constructor TBundle.Create(const AData: TBytes; const AName: string);
begin
  inherited Create;
  FData := AData;
  Name := AName;
  Format := 'sha1';
  var At := 0;
  var NextLine: TFunc<string> :=
      function: string
      begin
        var Stop := IndexOfByte(FData, 10, At);
        if Stop < 0 then
          raise EPit.CreateError('unexpected end of ''' + Name + '''');
        Result := TextOf(FData, At, Stop - At);
        At := Stop + 1;
      end;
  var First := '';
  if IndexOfByte(FData, 10, 0) >= 0 then
    First := NextLine();
  for var Known := 2 to 3 do
    if First = System.SysUtils.Format(Signature, [Known]) then
      Version := Known;
  if Version = 0 then
    raise EPit.CreateError('''' + Name + ''' does not look like a v2 or v3 bundle file');
  var Parsed: TArray<string> := [];
  while True do
  begin
    var Line := NextLine();
    if Line = '' then
      Break;
    if (Version = 3) and Line.StartsWith('@') then
      if Line.StartsWith('@object-format=') then
        Format := Line.Substring(15)
      else if Line.StartsWith('@filter=') then
        Filter := Line.Substring(8)
      else
        raise EPit.CreateError('unknown capability ''' + Line.Substring(1) + '''')
    else
      Parsed := Parsed + [Line];
  end;
  FixObjectFormat(Format);
  for var Line in Parsed do
  begin
    var IsNeeded := Line.StartsWith('-');
    var Text := Line;
    if IsNeeded then
      Text := Line.Substring(1);
    var Id: TOid;
    if not TOid.TryParse(Text.Substring(0, HexSize), Id) then
      raise EPit.CreateError('unrecognized header: ' + Line);
    if IsNeeded then
    begin
      Prerequisites := Prerequisites + [Id];
      Continue;
    end;
    var Ref := Default(TRef);
    Ref.Id := Id;
    Ref.Name := Text.Substring(HexSize + 1);
    Refs := Refs + [Ref];
  end;
  FPackStart := At;
end;

function TBundle.Pack: TBytes;
begin
  Result := Copy(FData, FPackStart, Length(FData));
end;

function TBundle.Missing(const Repo: TRepo): TArray<Integer>;
begin
  Result := [];
  var Known: TArray<TOid> := [];
  for var Item in Repo.Refs.List do
    Known := Known + [Item.Id];
  for var I := 0 to High(Prerequisites) do
    if not Repo.Objects.Exists(Prerequisites[I]) or
        not CheckConnected(Repo.Objects, [Prerequisites[I]], Known, []).IsComplete then
      Result := Result + [I];
end;

procedure TBundle.TellMissing(const Indexes: TArray<Integer>);
begin
  Note('error: Repository lacks these prerequisite commits:');
  for var I in Indexes do
    Note('error: ' + Prerequisites[I].ToHex + ' ');
end;

{ Commands }

function ReadInput: TBytes;
begin
  var Target := TMemoryStream.Create;
  var Buffer: TBytes;
  SetLength(Buffer, 65536);
  while True do
  begin
    var Got := TConsole.Input.Read(Buffer, 0, Length(Buffer));
    if Got <= 0 then
      Break;
    Target.WriteBuffer(Buffer, 0, Got);
  end;
  Result := Target.ToBytes;
end;

function LoadBundle(const Context: TContext; const Name: string): TBundle;
begin
  if Name = '-' then
    Exit(TBundle.Create(ReadInput, '<stdin>'));
  var Path := Context.FullPath(Name);
  if not StateOf(Path).Exists or IsDirectory(Path) then
    raise EPit.CreateError('could not open ''' + Name + '''');
  Result := TBundle.Create(ReadFile(Path), Name);
end;

type
  // What goes into a new bundle
  TSelection = record
    Refs: TArray<TRef>;
    Shown, Hidden: TArray<TOid>;
  end;

// The references that an argument names: one, or the ends of a range
procedure AddArgument(const Repo: TRepo; const Text: string; var Selection: TSelection);
begin
  var Revisions := Default(TRevisionSet);
  if not TryAddRevision(Repo, Text, Revisions) then
    raise UnknownRevision(Text);
  Selection.Shown := Selection.Shown + Revisions.Shown;
  Selection.Hidden := Selection.Hidden + Revisions.Hidden;
  if Text.StartsWith('^') then
    Exit;
  var Names: TArray<string> := [];
  if Text.Contains('...') then
    Names := Text.Split(['...'])
  else if Text.Contains('..') then
    Names := [Text.Substring(Text.IndexOf('..') + 2)]
  else
    Names := [Text];
  for var Name in Names do
  begin
    var Wanted := Name;
    if Wanted = '' then
      Wanted := 'HEAD';
    var Ref := Default(TRef);
    Ref.Name := FullRefName(Repo, Wanted);
    if (Ref.Name <> '') and Repo.Refs.TryRead(Ref.Name, Ref.Id) then
      Selection.Refs := Selection.Refs + [Ref];
  end;
end;

function UsageError(const Message: string): EPit;
begin
  Result := EPit.Create(Message);
  Result.ExitCode := 129;
end;

function CreateBundle(const Context: TContext; const Arguments: TArray<string>): Integer;
begin
  Result := 0;
  var Args := TArgs.Create(
    Arguments,
    'q|quiet progress all-progress all-progress-implied version= stdin all branches tags ' +
        'remotes not # n|max-count= after|since= before|until='
  );
  var Words := Args.Free;
  if Length(Words) = 0 then
    raise UsageError('need a <file> argument');
  var Repo := Context.Repo;
  var Version := 0;
  if Args.Has('version') then
  begin
    Version := StrToIntDef(Args.Get('version'), 0);
    if (Version <> 2) and (Version <> 3) then
      raise EPit.CreateFmt('unsupported bundle version %s', [Args.Get('version')]);
  end;
  if (Version = 2) and (ObjectFormat <> 'sha1') then
    raise EPit.CreateFmt('unsupported bundle version %d', [Version]);
  if Version = 0 then
    Version := IfThen(ObjectFormat = 'sha1', 2, 3);

  var Selection := Default(TSelection);
  for var Text in Copy(Words, 1, Length(Words)) do
    AddArgument(Repo, Text, Selection);
  if Args.Has('stdin') then
    for var Line in TextOf(ReadInput).Split([NewLine]) do
      if Line.Trim <> '' then
        AddArgument(Repo, Line.Trim, Selection);
  var Groups: TArray<string> := [];
  if Args.Has('all') then
    Groups := ['refs/']
  else
  begin
    if Args.Has('branches') then
      Groups := Groups + ['refs/heads/'];
    if Args.Has('tags') then
      Groups := Groups + ['refs/tags/'];
    if Args.Has('remotes') then
      Groups := Groups + ['refs/remotes/'];
  end;
  for var Group in Groups do
    for var Ref in Repo.Refs.List(Group) do
      Selection.Refs := Selection.Refs + [Ref];
  if Args.Has('all') and not Repo.HeadCommit.IsZero then
  begin
    var Head := Default(TRef);
    Head.Name := 'HEAD';
    Head.Id := Repo.HeadCommit;
    Selection.Refs := Selection.Refs + [Head];
  end;
  for var Name in ['not:all', 'not:branches', 'not:tags'] do
    if Args.Has(Name) then
    begin
      var Group := 'refs/';
      if Name = 'not:branches' then
        Group := 'refs/heads/'
      else if Name = 'not:tags' then
        Group := 'refs/tags/';
      for var Ref in Repo.Refs.List(Group) do
        Selection.Hidden := Selection.Hidden + [Ref.Id];
    end;
  for var Ref in Selection.Refs do
    Selection.Shown := Selection.Shown + [Ref.Id];

  var CommitsOf: TFunc<TArray<TOid>, TArray<TOid>> :=
      function(Ids: TArray<TOid>): TArray<TOid>
      begin
        Result := [];
        for var Id in Ids do
        begin
          var Commit: TOid;
          if Repo.Objects.TryPeel(Id, TObjectKind.Commit, Commit) then
            Result := Result + [Commit];
        end;
      end;
  var Walk := Default(TWalkOptions);
  Walk.MaxCount := Args.GetInt('#', Args.GetInt('max-count', 0));
  var Since := Int64(0);
  if Args.Has('since') then
    Since := SecondsAgo(Args.Get('since'));
  var Before := High(Int64);
  if Args.Has('until') then
    Before := SecondsAgo(Args.Get('until'));
  Walk.Filter :=
      function(Commit: TCommit): Boolean
      begin
        Result := (Commit.Time >= Since) and (Commit.Time <= Before);
      end;
  var Included := THashSet<TOid>.Create;
  var Boundary := TVec<TOid>.Create;
  try
    var Commits := WalkCommits(
      Repo.Objects,
      CommitsOf(Selection.Shown),
      CommitsOf(Selection.Hidden),
      Walk
    );
    for var Commit in Commits do
      Included.Add(Commit.Id);
    for var Commit in Commits do
      for var Parent in Commit.Parents do
        if not Included.Contains(Parent) and
            not TArray.Contains<TOid>(Boundary.ToArray, Parent) then
          Boundary.Add(Parent);

    var Header := TByteBuilder.Create;
    Header.AddLine(System.SysUtils.Format(Signature, [Version]));
    if Version = 3 then
      Header.AddLine('@object-format=' + ObjectFormat);
    for var Id in Boundary.ToArray do
      Header.AddLine('-' + Id.ToHex + ' ' + Repo.Objects.ReadCommit(Id).Subject);
    var Tips: TArray<TOid> := [];
    var Written := THashSet<string>.Create;
    try
      for var Ref in Selection.Refs do
      begin
        var Commit: TOid;
        // One that is left out by the limits is not in the bundle either
        if Repo.Objects.TryPeel(Ref.Id, TObjectKind.Commit, Commit) and
            not Included.Contains(Commit) then
          Continue;
        if not Written.Add(Ref.Name) then
          Continue;
        Header.AddLine(Ref.Id.ToHex + ' ' + Ref.Name);
        Tips := Tips + [Ref.Id];
      end;
    finally
      Written.Free;
    end;
    if Length(Tips) = 0 then
      raise EPit.Create('Refusing to create empty bundle.');
    Header.AddLine('');
    var Pack := WritePack(
      Repo.Objects,
      CollectObjects(Repo.Objects, Tips, Boundary.ToArray),
      TPackSettings.Default
    );
    Header.Add(Pack.Pack);
    if Words[0] = '-' then
      EmitBytes(Header.ToBytes)
    else
      WriteFile(Context.FullPath(Words[0]), Header.ToBytes);
  finally
    Included.Free;
  end;
end;

procedure ListHeads(const Bundle: TBundle; const Names: TArray<string>);
begin
  for var Ref in Bundle.Refs do
    if (Length(Names) = 0) or TArray.Contains<string>(Names, Ref.Name) then
      EmitLine(Ref.Id.ToHex + ' ' + Ref.Name);
end;

function RunBundle(const Context: TContext): Integer;
begin
  Result := 0;
  if Length(Context.Arguments) = 0 then
    raise EPit.CreateError('need a subcommand', 129);
  var Verb := Context.Arguments[0];
  var Arguments := Copy(Context.Arguments, 1, Length(Context.Arguments));
  if Verb = 'create' then
    Exit(CreateBundle(Context, Arguments));
  if (Verb <> 'verify') and (Verb <> 'list-heads') and (Verb <> 'unbundle') then
    raise EPit.CreateError('unknown subcommand: `' + Verb + '''', 129);
  var Args := TArgs.Create(Arguments, 'q|quiet progress');
  if Length(Args.All) = 0 then
    raise UsageError('need a <file> argument');
  // The names of objects depend on the repository
  if Verb <> 'list-heads' then
    if Context.Repo = nil then
      Exit(1);
  var Bundle := LoadBundle(Context, Args.All[0]);
  var Names := Copy(Args.All, 1, Length(Args.All));
  if Verb = 'list-heads' then
  begin
    ListHeads(Bundle, Names);
    Exit;
  end;
  var Missing := Bundle.Missing(Context.Repo);
  if Length(Missing) > 0 then
  begin
    Bundle.TellMissing(Missing);
    Exit(1);
  end;
  if Verb = 'unbundle' then
  begin
    SavePack(Context.Repo.Objects, IndexPack(Context.Repo.Objects, Bundle.Pack));
    ListHeads(Bundle, Names);
    Exit;
  end;
  Note(Bundle.Name + ' is okay');
  if not Args.Has('quiet') then
  begin
    if Length(Bundle.Refs) = 1 then
      EmitLine('The bundle contains this ref:')
    else
      EmitLine('The bundle contains these ' + Length(Bundle.Refs).ToString + ' refs:');
    ListHeads(Bundle, []);
    if Length(Bundle.Prerequisites) = 0 then
      EmitLine('The bundle records a complete history.')
    else
    begin
      if Length(Bundle.Prerequisites) = 1 then
        EmitLine('The bundle requires this ref:')
      else
        EmitLine(
          'The bundle requires these ' + Length(Bundle.Prerequisites).ToString + ' refs:'
        );
      for var Id in Bundle.Prerequisites do
        EmitLine(Id.ToHex + ' ');
    end;
    EmitLine('The bundle uses this hash algorithm: ' + Bundle.Format);
    if Bundle.Filter <> '' then
      EmitLine('The bundle uses this filter: ' + Bundle.Filter);
  end;
end;

procedure RegisterBundles;
begin
  RegisterCommand('bundle', 'Keep references and objects in one file', RunBundle);
end;

end.
