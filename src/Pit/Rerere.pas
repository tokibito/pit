unit Pit.Rerere;

// Remembers how conflicts were resolved and does the same when they come again. The form of
// .git/rr-cache and how a conflict gets its name are described in the technical document rerere
// of git.

interface

uses
  Pit.Output,
  Pit.Repo;

procedure RegisterRerere;

// After a merge has stopped, and before a commit: notes new conflicts and what became of the
// known ones. Resolved files are added to the index when AutoUpdate is set.
procedure RememberConflicts(const Repo: TRepo; AutoUpdate: Boolean);
// The options --rerere-autoupdate and --no-rerere-autoupdate, or else the configuration
function WantsAutoUpdate(const Repo: TRepo; const Args: TArgs = nil): Boolean;
// Forgets the conflicts of a merge that is given up
procedure ForgetConflicts(const Repo: TRepo);

implementation

uses
  Pit.Attributes,
  Pit.Base,
  Pit.Command,
  Pit.Diff,
  Pit.Files,
  Pit.Index,
  Pit.Merge,
  Pit.Oid,
  Pit.PathSpec,
  Pit.WorkTree,
  System.DateUtils,
  System.Generics.Collections,
  System.SysUtils;

{ Normal form }

type
  TConflictText = record
    // Without labels and common ancestors, and with the sides in order
    Contents: TBytes;
    // The name of the conflict
    Name: string;
    Count: Integer;
    // False when marks are without their counterparts
    IsValid: Boolean;
  end;

  TConflictReader = class(TRefObject)
  private
    FLines: TArray<string>;
    FAt: Integer;
    FValid: Boolean;
    FHash: string;
    FCount: Integer;
    // How long the marks are
    FSize: Integer;
    function IsMark(const Line: string; Mark: Char): Boolean;
    // Reads a conflict whose first mark was read, and returns it in its normal form
    function ReadConflict(IsInner: Boolean): string;
  public
    constructor Create(const Lines: TArray<string>; Size: Integer);
    function Read: string;
  end;

constructor TConflictReader.Create(const Lines: TArray<string>; Size: Integer);
begin
  inherited Create;
  FSize := Size;
  FLines := Lines;
  FValid := True;
end;

// Whether a line is a mark: as often the character, and nothing or a space after it
function TConflictReader.IsMark(const Line: string; Mark: Char): Boolean;
begin
  if not Line.StartsWith(StringOfChar(Mark, FSize)) then
    Exit(False);
  Result := (Length(Line) = FSize) or (Pos(Line[FSize + 1], ' '#9#10#13) > 0);
end;

const
  OursMark = '<';
  BaseMark = '|';
  MiddleMark = '=';
  TheirsMark = '>';

function TConflictReader.ReadConflict(IsInner: Boolean): string;
type
  TPart = (Ours, Base, Theirs);
begin
  var Part := TPart.Ours;
  var Sides: array[TPart] of string := ('', '', '');
  while FAt < Length(FLines) do
  begin
    var Line := FLines[FAt];
    Inc(FAt);
    if IsMark(Line, OursMark) then
      Sides[Part] := Sides[Part] + ReadConflict(True)
    else if IsMark(Line, BaseMark) and (Part = TPart.Ours) then
      Part := TPart.Base
    else if IsMark(Line, MiddleMark) and (Part <> TPart.Theirs) then
      Part := TPart.Theirs
    else if IsMark(Line, TheirsMark) and (Part = TPart.Theirs) then
    begin
      var First := Sides[TPart.Ours];
      var Second := Sides[TPart.Theirs];
      if First > Second then
      begin
        First := Second;
        Second := Sides[TPart.Ours];
      end;
      if not IsInner then
      begin
        Inc(FCount);
        FHash := FHash + First + #0 + Second + #0;
      end;
      Exit(
        StringOfChar(OursMark, FSize) + NewLine + First + StringOfChar(MiddleMark, FSize) +
            NewLine + Second + StringOfChar(TheirsMark, FSize) + NewLine
      );
    end
    else
      Sides[Part] := Sides[Part] + Line;
  end;
  FValid := False;
  Result := '';
end;

function TConflictReader.Read: string;
begin
  var Parts := TVec<string>.Create;
  while FAt < Length(FLines) do
  begin
    var Line := FLines[FAt];
    Inc(FAt);
    if IsMark(Line, OursMark) then
      Parts.Add(ReadConflict(False))
    else
      Parts.Add(Line);
  end;
  Result := string.Join('', Parts.ToArray);
end;

function Normalize(const Data: TBytes; Size: Integer): TConflictText;
begin
  Result := Default(TConflictText);
  if IsBinary(Data) then
    Exit;
  // One character for each byte, so that the sides are compared by bytes
  var Lines := ToLossless(Data, False).Split([NewLine]);
  for var I := 0 to High(Lines) - 1 do
    Lines[I] := Lines[I] + NewLine;
  var Reader := TConflictReader.Create(Lines, Size);
  Result.Contents := FromLossless(Reader.Read, False);
  Result.Count := Reader.FCount;
  Result.IsValid := Reader.FValid;
  var Hasher := THasher.Create;
  Hasher.Update(FromLossless(Reader.FHash, False));
  Result.Name := BytesToHex(Hasher.Bytes);
end;

{ The memory }

type
  TRerere = class(TRefObject)
  private
    FRepo: TRepo;
    // The conflicts of the merge that is going on: path to name, with `.N` for a variant
    FOpen: TDictionary<string, string>;
    function PathOf(const Name, Image: string): string;
    function HasImage(const Name, Image: string): Boolean;
    // All variants of a conflict that are known
    function VariantsOf(const Name: string): TArray<string>;
    function ReadCurrent(const Path: string): TBytes;
    // Repeats a resolution. Returns False when the text around the conflict is too different
    function TryRepeat(
      const Path, Name: string;
      const Current: TConflictText;
      AutoUpdate: Boolean
    ): Boolean;
    procedure Remove(const Name: string);
    function OpenPaths: TArray<string>;
  public
    constructor Create(const ARepo: TRepo);
    destructor Destroy; override;
    procedure Save;
    procedure Go(AutoUpdate: Boolean);
    procedure Forget(const Path: string);
    procedure Clear;
    procedure CollectGarbage;
    procedure ShowStatus;
    procedure ShowRemaining;
    procedure ShowDiff;
  end;

function IsEnabled(const Repo: TRepo): Boolean;
begin
  Result := Repo.Config.GetBool(
    'rerere.enabled',
    IsDirectory(Repo.GitPath('rr-cache'))
  );
end;

constructor TRerere.Create(const ARepo: TRepo);
begin
  inherited Create;
  FRepo := ARepo;
  FOpen := TDictionary<string, string>.Create;
  MakeDirectories(ARepo.GitPath('rr-cache'));
  if not IsFile(ARepo.GitPath('MERGE_RR')) then
    Exit;
  for var Item in ReadText(ARepo.GitPath('MERGE_RR')).Split([#0]) do
  begin
    var Tab := Item.IndexOf(#9);
    if Tab > 0 then
      FOpen.AddOrSetValue(Item.Substring(Tab + 1), Item.Substring(0, Tab));
  end;
end;

destructor TRerere.Destroy;
begin
  FOpen.Free;
  inherited Destroy;
end;

function TRerere.OpenPaths: TArray<string>;
begin
  Result := FOpen.Keys.ToArray;
  TArray.Sort<string>(Result);
end;

procedure TRerere.Save;
begin
  if (FOpen.Count = 0) and not IsFile(FRepo.GitPath('MERGE_RR')) then
    Exit;
  var Text := '';
  for var Path in OpenPaths do
    Text := Text + FOpen[Path] + #9 + Path + #0;
  WriteText(FRepo.GitPath('MERGE_RR'), Text);
end;

function TRerere.PathOf(const Name, Image: string): string;
begin
  var Dot := Name.IndexOf('.');
  if Dot < 0 then
    Exit(FRepo.GitPath('rr-cache/' + Name + '/' + Image));
  Result := FRepo.GitPath('rr-cache/' + Name.Substring(0, Dot) + '/' + Image + Name.Substring(Dot));
end;

function TRerere.HasImage(const Name, Image: string): Boolean;
begin
  Result := IsFile(PathOf(Name, Image));
end;

function TRerere.VariantsOf(const Name: string): TArray<string>;
begin
  Result := [];
  if HasImage(Name, 'preimage') then
    Result := [Name];
  var Number := 1;
  while HasImage(Name + '.' + Number.ToString, 'preimage') do
  begin
    Result := Result + [Name + '.' + Number.ToString];
    Inc(Number);
  end;
end;

procedure TRerere.Remove(const Name: string);
begin
  var Images: TArray<string> := ['preimage', 'postimage', 'thisimage'];
  for var Image in Images do
    RemoveFile(PathOf(Name, Image));
  var Folder := ParentOf(PathOf(Name, 'preimage'));
  if IsDirectory(Folder) and (Length(TFileSystem.Host.ListDirectory(Folder)) = 0) then
    RemoveTree(Folder);
end;

function TRerere.ReadCurrent(const Path: string): TBytes;
begin
  Result := [];
  if IsFile(FRepo.FullPath(Path)) and
      (StateOf(FRepo.FullPath(Path)).Kind = TFileKind.fkFile) then
    Result := ReadFile(FRepo.FullPath(Path));
end;

function TRerere.TryRepeat(
  const Path, Name: string;
  const Current: TConflictText;
  AutoUpdate: Boolean
): Boolean;
begin
  if not HasImage(Name, 'postimage') then
    Exit(False);
  WriteFile(PathOf(Name, 'thisimage'), Current.Contents);
  var Resolved := ReadFile(PathOf(Name, 'postimage'));
  var Merged := MergeTexts(
    ReadFile(PathOf(Name, 'preimage')),
    Current.Contents,
    Resolved,
    Default(TMergeOptions)
  );
  if Merged.Conflicts > 0 then
    Exit(False);
  // What is used stays longer
  WriteFile(PathOf(Name, 'postimage'), Resolved);
  var Files := TWorkTree.Create(FRepo);
  var Mode := Files.ModeOf(StateOf(FRepo.FullPath(Path)));
  Files.WriteContents(Path, Mode, Merged.Contents);
  if AutoUpdate then
  begin
    var Index := TIndex.Create(FRepo.IndexPath, FRepo.WorkTree, True);
    Index.Put(Files.StoreFile(Path, Mode));
    Index.Save;
    Note('Staged ''' + Path + ''' using previous resolution.');
  end
  else
    Note('Resolved ''' + Path + ''' using previous resolution.');
  Result := True;
end;

// Paths that both sides have as files
function MergedPaths(const Index: TIndex): TArray<string>;
begin
  Result := [];
  for var Path in Index.UnmergedPaths do
  begin
    var Ours: TIndexEntry;
    var Theirs: TIndexEntry;
    if Index.TryGetStage(Path, 2, Ours) and Index.TryGetStage(Path, 3, Theirs) and
        (Ours.Mode and Theirs.Mode and $8000 <> 0) and (Ours.Mode and $F000 = $8000) and
        (Theirs.Mode and $F000 = $8000) then
      Result := Result + [Path];
  end;
end;

procedure TRerere.Go(AutoUpdate: Boolean);
begin
  var Index := TIndex.Create(FRepo.IndexPath, FRepo.WorkTree);
  for var Path in MergedPaths(Index) do
  begin
    var Current := Normalize(ReadCurrent(Path), MarkerSize(FRepo, Path));
    if not Current.IsValid or (Current.Count = 0) then
      Continue;
    if FOpen.ContainsKey(Path) then
      Continue;
    FOpen.Add(Path, Current.Name);
  end;
  for var Path in OpenPaths do
  begin
    var Name := FOpen[Path];
    var Current := Normalize(ReadCurrent(Path), MarkerSize(FRepo, Path));
    if not Current.IsValid then
      Continue;
    if Current.Count = 0 then
    begin
      // The user has resolved it, or has deleted the file
      if HasImage(Name, 'preimage') and IsFile(FRepo.FullPath(Path)) then
      begin
        WriteFile(PathOf(Name, 'postimage'), ReadCurrent(Path));
        Note('Recorded resolution for ''' + Path + '''.');
      end;
      FOpen.Remove(Path);
      Continue;
    end;
    var Variants := VariantsOf(Name.Split(['.'])[0]);
    var IsDone := False;
    var IsOpen := False;
    for var Variant in Variants do
      if not IsDone then
        if TryRepeat(Path, Variant, Current, AutoUpdate) then
          IsDone := True
        else if not HasImage(Variant, 'postimage') then
        begin
          // The same conflict that nobody has resolved yet
          IsOpen := True;
          FOpen[Path] := Variant;
        end;
    if IsDone then
    begin
      FOpen.Remove(Path);
      Continue;
    end;
    if IsOpen and HasImage(FOpen[Path], 'thisimage') then
      Continue;
    if not IsOpen and (Length(Variants) > 0) then
      FOpen[Path] := Name.Split(['.'])[0] + '.' + Length(Variants).ToString;
    MakeDirectories(ParentOf(PathOf(FOpen[Path], 'preimage')));
    WriteFile(PathOf(FOpen[Path], 'preimage'), Current.Contents);
    Note('Recorded preimage for ''' + Path + '''');
  end;
  Save;
end;

// The conflict as the merge has left it, from the versions in the index
function MergeAgain(const Repo: TRepo; const Index: TIndex; const Path: string): TBytes;
begin
  var Base: TBytes := [];
  var Entry: TIndexEntry;
  if Index.TryGetStage(Path, 1, Entry) then
    Base := Repo.Objects.ReadBlob(Entry.Id);
  Index.TryGetStage(Path, 2, Entry);
  var Ours := Repo.Objects.ReadBlob(Entry.Id);
  Index.TryGetStage(Path, 3, Entry);
  var Theirs := Repo.Objects.ReadBlob(Entry.Id);
  var Options := Default(TMergeOptions);
  Options.MoreMarks := MarkerSize(Repo, Path) - 7;
  Result := MergeTexts(Base, Ours, Theirs, Options).Contents;
end;

procedure TRerere.Forget(const Path: string);
begin
  var Index := TIndex.Create(FRepo.IndexPath, FRepo.WorkTree);
  var Current := Normalize(MergeAgain(FRepo, Index, Path), MarkerSize(FRepo, Path));
  if not Current.IsValid or (Current.Count = 0) then
  begin
    Note('error: could not parse conflict hunks in ''' + Path + '''');
    Exit;
  end;
  var Found := '';
  for var Variant in VariantsOf(Current.Name) do
    if (Found = '') and HasImage(Variant, 'postimage') and
        (MergeTexts(
          ReadFile(PathOf(Variant, 'preimage')),
          Current.Contents,
          ReadFile(PathOf(Variant, 'postimage')),
          Default(TMergeOptions)
        ).Conflicts = 0) then
      Found := Variant;
  if Found = '' then
  begin
    Note('error: no remembered resolution for ''' + Path + '''');
    Exit;
  end;
  RemoveFile(PathOf(Found, 'postimage'));
  WriteFile(PathOf(Found, 'preimage'), Current.Contents);
  Note('Updated preimage for ''' + Path + '''');
  FOpen.AddOrSetValue(Path, Found);
  Note('Forgot resolution for ''' + Path + '''');
end;

procedure TRerere.Clear;
begin
  for var Path in OpenPaths do
    if not HasImage(FOpen[Path], 'postimage') then
      Remove(FOpen[Path]);
  FOpen.Clear;
  RemoveFile(FRepo.GitPath('MERGE_RR'));
end;

procedure TRerere.CollectGarbage;
begin
  var Resolved := FRepo.Config.GetInt('gc.rerereresolved', 60);
  var Unresolved := FRepo.Config.GetInt('gc.rerereunresolved', 15);
  var Now_ := DateTimeToUnix(Now, False);
  for var Folder in TFileSystem.Host.ListDirectory(FRepo.GitPath('rr-cache')) do
  begin
    if Folder.Kind <> TFileKind.fkDirectory then
      Continue;
    for var Variant in VariantsOf(Folder.Name) do
    begin
      var Image := 'preimage';
      var Days := Unresolved;
      if HasImage(Variant, 'postimage') then
      begin
        Image := 'postimage';
        Days := Resolved;
      end;
      var Written := StateOf(PathOf(Variant, Image)).Modified div 1000000000;
      if Written < Now_ - Int64(Days) * 86400 then
        Remove(Variant);
    end;
  end;
end;

procedure TRerere.ShowStatus;
begin
  for var Path in OpenPaths do
    EmitLine(Path);
end;

procedure TRerere.ShowRemaining;
begin
  var Index := TIndex.Create(FRepo.IndexPath, FRepo.WorkTree);
  var Known := MergedPaths(Index);
  for var Path in Index.UnmergedPaths do
    if FOpen.ContainsKey(Path) or not TArray.Contains<string>(Known, Path) then
      EmitLine(Path);
end;

procedure TRerere.ShowDiff;
begin
  for var Path in OpenPaths do
  begin
    if not HasImage(FOpen[Path], 'preimage') then
      Continue;
    EmitLine('--- a/' + Path);
    EmitLine('+++ b/' + Path);
    var Target := TByteBuilder.Create;
    WriteUnified(
      Target,
      CompareTexts(ReadFile(PathOf(FOpen[Path], 'preimage')), ReadCurrent(Path)),
      3
    );
    for var Line in ToLossless(Target.ToBytes, False).TrimRight([#10]).Split([NewLine]) do
    begin
      var Text := Line;
      // Without the heading
      if Text.StartsWith('@@') then
        Text := Text.Substring(0, Text.IndexOf('@@', 2) + 2);
      EmitBytes(FromLossless(Text + NewLine, False));
    end;
  end;
end;

{ For other commands }

procedure RememberConflicts(const Repo: TRepo; AutoUpdate: Boolean);
begin
  if IsEnabled(Repo) then
    TRerere.Create(Repo).Go(AutoUpdate);
end;

function WantsAutoUpdate(const Repo: TRepo; const Args: TArgs): Boolean;
begin
  Result := Repo.Config.GetBool('rerere.autoupdate', False);
  if Args <> nil then
    Result := Args.Has('rerere-autoupdate') or
        Result and not Args.Has('no-rerere-autoupdate');
end;

procedure ForgetConflicts(const Repo: TRepo);
begin
  if IsFile(Repo.GitPath('MERGE_RR')) and IsEnabled(Repo) then
    TRerere.Create(Repo).Clear;
end;

{ The command }

function RunRerere(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'rerere-autoupdate no-rerere-autoupdate');
  var Repo := Context.Repo;
  Repo.NeedWorkTree;
  Result := 0;
  var Names := Args.All;
  if Length(Names) = 0 then
  begin
    RememberConflicts(Repo, WantsAutoUpdate(Repo, Args));
    Exit;
  end;
  if not TArray.Contains<string>(
    ['clear', 'forget', 'diff', 'status', 'remaining', 'gc'],
    Names[0]
  ) then
    raise EPit.CreateError(
      'usage: pit rerere [clear | forget <pathspec>... | diff | status | remaining | gc]',
      129
    );
  if not IsEnabled(Repo) then
    Exit;
  var Rerere := TRerere.Create(Repo);
  case Names[0] of
    'clear': Rerere.Clear;
    'gc': Rerere.CollectGarbage;
    'status': Rerere.ShowStatus;
    'remaining': Rerere.ShowRemaining;
    'diff': Rerere.ShowDiff;
    'forget':
    begin
      if Length(Names) < 2 then
        Note('warning: ''git rerere forget'' without paths is deprecated');
      var Spec := TPathSpec.Create(Repo, Copy(Names, 1, Length(Names)));
      for var Path in MergedPaths(TIndex.Create(Repo.IndexPath, Repo.WorkTree)) do
        if Spec.Matches(Path) then
          Rerere.Forget(Path);
      Rerere.Save;
    end;
  end;
end;

procedure RegisterRerere;
begin
  RegisterCommand('rerere', 'Repeat how conflicts were resolved', RunRerere);
end;

end.
