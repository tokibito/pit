unit Pit.Ignore;

// Which paths are ignored (gitignore).

interface

uses
  Pit.Base,
  Pit.Index,
  Pit.Repo,
  System.Generics.Collections;

type
  TIgnoreRule = record
    Pattern: string;
    Negated: Boolean;
    DirectoryOnly: Boolean;
    // Has a `/`: matches the path from the directory of the file, not only the name
    Anchored: Boolean;
    Plain: Boolean;
    function Matches(const RelativePath, Name: string; IsDirectory: Boolean): Boolean;
  end;

  TIgnore = class(TRefObject)
  private
    FRepo: TRepo;
    FGlobal: TArray<TIgnoreRule>;
    FByDirectory: TDictionary<string, TArray<TIgnoreRule>>;
    // For the files outside of a sparse checkout, when they are needed
    FIndex: TIndex;
    function RulesOf(const Directory: string): TArray<TIgnoreRule>;
  public
    constructor Create(const ARepo: TRepo);
    destructor Destroy; override;
    // Only the rules for the path itself: its parents must not be ignored
    function IsIgnoredHere(const Path: string; IsDirectory: Boolean): Boolean;
    // Also when a parent directory is ignored
    function IsIgnored(const Path: string; IsDirectory: Boolean): Boolean;
  end;

function ParseIgnoreRules(const Text: string): TArray<TIgnoreRule>;

implementation

uses
  Pit.Files,
  Pit.Platform,
  Pit.Wild,
  System.SysUtils;

function TIgnoreRule.Matches(const RelativePath, Name: string; IsDirectory: Boolean): Boolean;
begin
  if DirectoryOnly and not IsDirectory then
    Exit(False);
  var Text := Name;
  if Anchored then
    Text := RelativePath;
  if Plain then
    Result := Text = Pattern
  else
    Result := WildMatch(Pattern, Text, True);
end;

function ParseIgnoreRules(const Text: string): TArray<TIgnoreRule>;
begin
  Result := [];
  for var Item in Text.Split([NewLine]) do
  begin
    var Line := Item;
    if Line.EndsWith(#13) then
      Line := Line.Substring(0, Length(Line) - 1);
    // Spaces at the end count only after a backslash
    while Line.EndsWith(' ') and not Line.EndsWith('\ ') do
      Line := Line.Substring(0, Length(Line) - 1);
    if (Line = '') or Line.StartsWith('#') then
      Continue;
    var Rule := Default(TIgnoreRule);
    if Line.StartsWith('!') then
    begin
      Rule.Negated := True;
      Line := Line.Substring(1);
    end;
    if Line.EndsWith('/') then
    begin
      Rule.DirectoryOnly := True;
      Line := Line.Substring(0, Length(Line) - 1);
    end;
    Rule.Anchored := Line.Contains('/');
    if Line.StartsWith('/') then
      Line := Line.Substring(1);
    if Line = '' then
      Continue;
    Rule.Pattern := Line;
    Rule.Plain := not HasWildcards(Line);
    Result := Result + [Rule];
  end;
end;

constructor TIgnore.Create(const ARepo: TRepo);
begin
  inherited Create;
  FRepo := ARepo;
  FByDirectory := TDictionary<string, TArray<TIgnoreRule>>.Create;
  var Path := ARepo.Config.Get('core.excludesfile');
  if Path = '' then
  begin
    Path := EnvVar('XDG_CONFIG_HOME');
    if Path = '' then
      Path := JoinPath(HomeDirectory, '.config');
    Path := Path + '/git/ignore';
  end
  else
    Path := ExpandHome(Path);
  var Files: TArray<string> := [Path, ARepo.GitPath('info/exclude')];
  // The later one has the higher precedence
  for var Name in Files do
    if IsFile(Name) then
      FGlobal := FGlobal + ParseIgnoreRules(ReadText(Name));
end;

destructor TIgnore.Destroy;
begin
  FByDirectory.Free;
  inherited Destroy;
end;

function TIgnore.RulesOf(const Directory: string): TArray<TIgnoreRule>;
begin
  if FByDirectory.TryGetValue(Directory, Result) then
    Exit;
  Result := [];
  var Path := FRepo.FullPath(JoinPath(Directory, '.gitignore'));
  // A link is not followed
  if FileExists(Path, False) and (StateOf(Path).Kind = TFileKind.fkFile) then
    Result := ParseIgnoreRules(ReadText(Path))
  else if FRepo.Config.GetBool('core.sparsecheckout', False) then
  begin
    if FIndex = nil then
      FIndex := TIndex.Create(FRepo.IndexPath, FRepo.WorkTree);
    var Entry: TIndexEntry;
    if FIndex.TryGet(JoinPath(Directory, '.gitignore'), Entry) and Entry.SkipWorktree then
      Result := ParseIgnoreRules(TextOf(FRepo.Objects.ReadBlob(Entry.Id)));
  end;
  FByDirectory.Add(Directory, Result);
end;

// 1 when a rule ignores the path, -1 when one keeps it, 0 when none matches
function Decide(
  const Rules: TArray<TIgnoreRule>;
  const RelativePath, Name: string;
  IsDirectory: Boolean
): Integer;
begin
  for var I := High(Rules) downto 0 do
    if Rules[I].Matches(RelativePath, Name, IsDirectory) then
    begin
      if Rules[I].Negated then
        Exit(-1);
      Exit(1);
    end;
  Result := 0;
end;

function TIgnore.IsIgnoredHere(const Path: string; IsDirectory: Boolean): Boolean;
begin
  var Name := NameOf(Path);
  var Directory := ParentOf(Path);
  while True do
  begin
    var Relative := Path;
    if Directory <> '' then
      Relative := Path.Substring(Length(Directory) + 1);
    var Decision := Decide(RulesOf(Directory), Relative, Name, IsDirectory);
    if Decision <> 0 then
      Exit(Decision > 0);
    if Directory = '' then
      Break;
    Directory := ParentOf(Directory);
  end;
  Result := Decide(FGlobal, Path, Name, IsDirectory) > 0;
end;

function TIgnore.IsIgnored(const Path: string; IsDirectory: Boolean): Boolean;
begin
  var Slash := Path.IndexOf('/');
  while Slash >= 0 do
  begin
    if IsIgnoredHere(Path.Substring(0, Slash), True) then
      Exit(True);
    Slash := Path.IndexOf('/', Slash + 1);
  end;
  Result := IsIgnoredHere(Path, IsDirectory);
end;

end.
