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
  Pit.Input,
  Pit.Objects,
  Pit.Output,
  Pit.Pack,
  Pit.PackWriter,
  Pit.PathSpec,
  Pit.RevArgs,
  Pit.Revisions,
  Pit.RevWalk,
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

function LoadBundle(const Context: TContext; const Name: string): TBundle;
begin
  if Name = '-' then
    Exit(TBundle.Create(ReadInput, '<stdin>'));
  var Path := Context.FullPath(Name);
  if not StateOf(Path).Exists or IsDirectory(Path) then
    raise EPit.CreateError('could not open ''' + Name + '''');
  Result := TBundle.Create(ReadFile(Path), Name);
end;

// The references that an argument names: one, or the ends of a range
function RefsOf(const Repo: TRepo; const Text: string): TArray<TRef>;
begin
  Result := [];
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
      Result := Result + [Ref];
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
    'q|quiet progress all-progress all-progress-implied version= ' + RevFlags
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

  // What follows the file is as for rev-list
  var At := 0;
  while Arguments[At] <> Words[0] do
    Inc(At);
  Args := TArgs.Create(Copy(Arguments, At + 1, Length(Arguments)), RevFlags);
  var Input := TRevInput.Create(Repo, Args, True);
  var Refs: TArray<TRef> := [];
  for var Name in Input.Names do
    Refs := Refs + RefsOf(Repo, Name);
  var Included := THashSet<TOid>.Create;
  var Known := Reachable(Repo.Objects, Input.Hidden);
  var Boundary := TVec<TOid>.Create;
  try
    var Commits := TVec<TCommit>.Create;
    WalkRevisions(
      Repo,
      ParseRevOptions(Repo, Args, Input, TPathSpec.Create(Repo, Input.Paths)),
      function(Item: TRevItem): Boolean
      begin
        Commits.Add(Item.Commit);
        Result := True;
      end
    );
    for var Commit in Commits.ToArray do
      Included.Add(Commit.Id);
    for var Commit in Commits.ToArray do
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
      for var Ref in Refs do
      begin
        var Commit: TOid;
        // One that is left out by the limits is not in the bundle either
        if Repo.Objects.TryPeel(Ref.Id, TObjectKind.Commit, Commit) and
            not Included.Contains(Commit) then
        begin
          if not Known.Contains(Commit) then
            Note('warning: ref ''' + Ref.Name + ''' is excluded by the rev-list options');
          Continue;
        end;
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
