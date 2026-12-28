unit Pit.Sparse;

// A sparse checkout (git-sparse-checkout): only a part of the tracked files is in the work tree.

interface

uses
  Pit.Base,
  Pit.Ignore,
  Pit.Index,
  Pit.PathSpec,
  Pit.Repo,
  System.Generics.Collections;

type
  // Which files are wanted in the work tree
  TSparse = class(TRefObject)
  private
    FIsCone: Boolean;
    FRules: TArray<TIgnoreRule>;
    // In cone mode: directories with all that is below, and those of which only the files are in
    FWhole, FParents: THashSet<string>;
    function ParseCone(const Lines: TArray<string>): Boolean;
  public
    // The lines of the file. In cone mode only the patterns of directories are known; others make
    // it do without it.
    constructor Create(const Lines: TArray<string>; IsCone: Boolean);
    destructor Destroy; override;
    function Includes(const Path: string): Boolean;
    // The directories that were given, in cone mode
    function Directories: TArray<string>;
    property IsCone: Boolean read FIsCone;
  end;

const
  SparseFile = 'info/sparse-checkout';

// Nil when all files are wanted
function LoadSparse(const Repo: TRepo): TSparse;
function IsSparse(const Repo: TRepo): Boolean;
// The lines of the file for directories
function ConeLines(const Directories: TArray<string>): TArray<string>;
// Turns it on in the configuration of the work tree
procedure SetSparseConfig(const Repo: TRepo; IsOn, IsCone: Boolean);
procedure SaveSparse(const Repo: TRepo; const Lines: TArray<string>);

type
  // For commands that leave the paths alone that are not in the work tree
  TSparseGuard = class(TRefObject)
  private
    FSparse: TSparse;
    FIndex: TIndex;
    FIsOff: Boolean;
    FRefused: TArray<string>;
  public
    // IsOff is set by --sparse: everything is allowed
    constructor Create(const Repo: TRepo; const Index: TIndex; IsOff: Boolean);
    function Allows(const Path: string): Boolean;
    // Whether the work tree has it, also when everything is allowed
    function InCheckout(const Path: string): Boolean;
    procedure Refuse(const Path: string);
    // Refuses the arguments that only match what is not allowed
    procedure CheckItems(const Spec: TPathSpec; const Untracked: TArray<string>);
    // Tells about what was refused. Returns whether there was something
    function Report: Boolean;
    property Refused: TArray<string> read FRefused;
  end;

implementation

uses
  Pit.Config,
  Pit.Files,
  Pit.Output,
  System.SysUtils;

// Without the backslashes in front of special characters
function Unescape(const Text: string): string;
begin
  Result := '';
  var I := 1;
  while I <= Length(Text) do
  begin
    if (Text[I] = '\') and (I < Length(Text)) then
      Inc(I);
    Result := Result + Text[I];
    Inc(I);
  end;
end;

function Escape(const Text: string): string;
begin
  Result := '';
  for var C in Text do
  begin
    if CharInSet(C, ['*', '?', '[', ']', '\']) then
      Result := Result + '\';
    Result := Result + C;
  end;
end;

{ TSparse }

constructor TSparse.Create(const Lines: TArray<string>; IsCone: Boolean);
begin
  inherited Create;
  FWhole := THashSet<string>.Create;
  FParents := THashSet<string>.Create;
  FIsCone := IsCone and ParseCone(Lines);
  if not FIsCone then
    FRules := ParseIgnoreRules(string.Join(NewLine, Lines));
end;

destructor TSparse.Destroy;
begin
  FWhole.Free;
  FParents.Free;
  inherited Destroy;
end;

function TSparse.ParseCone(const Lines: TArray<string>): Boolean;
begin
  for var Line in Lines do
  begin
    if (Line = '') or Line.StartsWith('#') then
      Continue;
    if Line = '/*' then
      FParents.Add('')
    else if Line = '!/*/' then
      Continue
    else if Line.StartsWith('!/') and Line.EndsWith('/*/') and (Length(Line) > 5) then
    begin
      // Only the files of the directory itself
      var Name := Unescape(Line.Substring(2, Length(Line) - 5));
      FWhole.Remove(Name);
      FParents.Add(Name);
    end
    else if Line.StartsWith('/') and Line.EndsWith('/') and (Length(Line) > 2) and
        not Unescape(Line).Contains('//') then
      FWhole.Add(Unescape(Line.Substring(1, Length(Line) - 2)))
    else
    begin
      Note('warning: unrecognized pattern: ''' + Line + '''');
      Note('warning: disabling cone pattern matching');
      Exit(False);
    end;
  end;
  Result := True;
end;

function TSparse.Includes(const Path: string): Boolean;
begin
  if FIsCone then
  begin
    var Parent := ParentOf(Path);
    if FParents.Contains(Parent) then
      Exit(True);
    while Parent <> '' do
    begin
      if FWhole.Contains(Parent) then
        Exit(True);
      Parent := ParentOf(Parent);
    end;
    Exit(False);
  end;
  // The last rule for the file counts, and without one the last rule for a directory above it
  var Current := Path;
  while Current <> '' do
  begin
    for var I := High(FRules) downto 0 do
      if FRules[I].Matches(Current, NameOf(Current), Length(Current) < Length(Path)) then
        Exit(not FRules[I].Negated);
    Current := ParentOf(Current);
  end;
  Result := False;
end;

function TSparse.Directories: TArray<string>;
begin
  Result := FWhole.ToArray;
  TArray.Sort<string>(Result);
end;

{ The files }

function IsSparse(const Repo: TRepo): Boolean;
begin
  Result := Repo.Config.GetBool('core.sparsecheckout', False);
end;

function LoadSparse(const Repo: TRepo): TSparse;
begin
  if not IsSparse(Repo) or not IsFile(Repo.GitPath(SparseFile)) then
    Exit(nil);
  Result := TSparse.Create(
    ReadText(Repo.GitPath(SparseFile)).Split([NewLine]),
    Repo.Config.GetBool('core.sparsecheckoutcone', True)
  );
end;

function ConeLines(const Directories: TArray<string>): TArray<string>;
begin
  Result := ['/*', '!/*/'];
  var Whole := THashSet<string>.Create;
  var Parents := THashSet<string>.Create;
  try
    for var Name in Directories do
      Whole.Add(Name);
    // One below another is in it already
    for var Name in Directories do
    begin
      var Parent := ParentOf(Name);
      while Parent <> '' do
      begin
        if Whole.Contains(Parent) then
        begin
          Whole.Remove(Name);
          Break;
        end;
        Parent := ParentOf(Parent);
      end;
    end;
    for var Name in Whole.ToArray do
    begin
      var Parent := ParentOf(Name);
      while Parent <> '' do
      begin
        Parents.Add(Parent);
        Parent := ParentOf(Parent);
      end;
    end;
    var Names := Parents.ToArray;
    TArray.Sort<string>(Names);
    for var Name in Names do
      Result := Result + ['/' + Escape(Name) + '/', '!/' + Escape(Name) + '/*/'];
    Names := Whole.ToArray;
    TArray.Sort<string>(Names);
    for var Name in Names do
      Result := Result + ['/' + Escape(Name) + '/'];
  finally
    Whole.Free;
    Parents.Free;
  end;
end;

procedure SetSparseConfig(const Repo: TRepo; IsOn, IsCone: Boolean);
begin
  // Each work tree has its own
  if not Repo.Config.GetBool('extensions.worktreeconfig', False) then
  begin
    SetConfigValue(Repo.Config.LocalPath, 'extensions.worktreeConfig', 'true');
    // What is only true for the main one goes there, or it would count for all from now on
    var Shared := TConfig.Create;
    Shared.LoadFile(Repo.Config.LocalPath);
    var Main := Repo.CommonDir + '/config.worktree';
    if Shared.GetBool('core.bare', False) then
    begin
      SetConfigValue(Main, 'core.bare', 'true');
      UnsetConfigValue(Repo.Config.LocalPath, 'core.bare');
    end;
    if Shared.Get('core.worktree') <> '' then
    begin
      SetConfigValue(Main, 'core.worktree', Shared.Get('core.worktree'));
      UnsetConfigValue(Repo.Config.LocalPath, 'core.worktree');
    end;
  end;
  var Path := Repo.GitPath('config.worktree');
  SetConfigValue(Path, 'core.sparseCheckout', LowerCase(IsOn.ToString));
  SetConfigValue(Path, 'core.sparseCheckoutCone', LowerCase(IsCone.ToString));
end;

procedure SaveSparse(const Repo: TRepo; const Lines: TArray<string>);
begin
  MakeDirectories(ParentOf(Repo.GitPath(SparseFile)));
  WriteText(Repo.GitPath(SparseFile), string.Join(NewLine, Lines) + NewLine);
end;

{ TSparseGuard }

constructor TSparseGuard.Create(const Repo: TRepo; const Index: TIndex; IsOff: Boolean);
begin
  inherited Create;
  FIsOff := IsOff;
  FIndex := Index;
  FSparse := LoadSparse(Repo);
end;

function TSparseGuard.Allows(const Path: string): Boolean;
begin
  if FIsOff then
    Exit(True);
  var Entry: TIndexEntry;
  if FIndex.TryGet(Path, Entry) and Entry.SkipWorktree then
    Exit(False);
  Result := (FSparse = nil) or FSparse.Includes(Path);
end;

function TSparseGuard.InCheckout(const Path: string): Boolean;
begin
  Result := (FSparse = nil) or FSparse.Includes(Path);
end;

procedure TSparseGuard.Refuse(const Path: string);
begin
  if not TArray.Contains<string>(FRefused, Path) then
    FRefused := FRefused + [Path];
end;

procedure TSparseGuard.CheckItems(const Spec: TPathSpec; const Untracked: TArray<string>);
begin
  if FIsOff then
    Exit;
  var Names := TVec<string>.Create;
  for var Entry in FIndex.Entries do
    Names.Add(Entry.Path);
  Names.AddRange(Untracked);
  for var Item in Spec.Items do
  begin
    if Item.Excluded then
      Continue;
    var IsMatched := False;
    var IsAllowed := False;
    for var I := 0 to Names.Count - 1 do
    begin
      if not Item.Matches(Names[I]) then
        Continue;
      IsMatched := True;
      if Allows(Names[I]) then
      begin
        IsAllowed := True;
        Break;
      end;
    end;
    if IsMatched and not IsAllowed then
      Refuse(Item.Text);
  end;
end;

function TSparseGuard.Report: Boolean;
begin
  Result := Length(FRefused) > 0;
  if Result then
    Note(
      'The following paths and/or pathspecs matched paths that exist'#10 +
          'outside of your sparse-checkout definition, so will not be'#10 +
          'updated in the index:'#10 + string.Join(NewLine, FRefused) + #10 +
          'hint: If you intend to update such entries, try one of the following:'#10 +
          'hint: * Use the --sparse option.'#10 +
          'hint: * Disable or modify the sparsity rules.'#10 +
          'hint: Disable this message with "git config advice.updateSparsePath false"'
    );
end;

end.
