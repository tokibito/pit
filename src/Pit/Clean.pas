unit Pit.Clean;

// The command clean: deletes files that are not tracked.

interface

procedure RegisterClean;

implementation

uses
  Pit.Base,
  Pit.Command,
  Pit.Files,
  Pit.Ignore,
  Pit.Index,
  Pit.Objects,
  Pit.Output,
  Pit.PathSpec,
  Pit.Repo,
  System.Generics.Collections,
  System.SysUtils;

type
  TCleaner = class(TRefObject)
  private
    FRepo: TRepo;
    FIndex: TIndex;
    FIgnore: TIgnore;
    FSpec: TPathSpec;
    // The patterns of -e, which count more than the files with patterns
    FExcluded: TArray<TIgnoreRule>;
    function IsIgnored(const Path: string; IsDirectory: Boolean): Boolean;
    // Adds what can go in a directory without tracked files. Returns whether all of it can
    function LookInto(
      const Directory: string;
      IsMatched: Boolean;
      const Found: TVec<string>
    ): Boolean;
  public
    // Also other directories, not only files next to tracked ones
    Directories: Boolean;
    // Ignored files too (-x), or only these (-X)
    WithIgnored, OnlyIgnored: Boolean;
    // -f given twice
    Repositories: Boolean;
    constructor Create(
      const ARepo: TRepo;
      const Paths: TArray<string>;
      const Excluded: TArray<string>
    );
    // Directories have a `/` at the end
    procedure Collect(const Directory: string; const Found: TVec<string>);
    // Returns False when something could not be deleted
    function Delete(const Path: string; DryRun, Quiet: Boolean): Boolean;
  end;

constructor TCleaner.Create(
  const ARepo: TRepo;
  const Paths: TArray<string>;
  const Excluded: TArray<string>
);
begin
  inherited Create;
  FRepo := ARepo;
  FIndex := TIndex.Create(ARepo.IndexPath, ARepo.WorkTree);
  FIgnore := TIgnore.Create(ARepo);
  FSpec := TPathSpec.Create(ARepo, Paths);
  for var Text in Excluded do
    FExcluded := FExcluded + ParseIgnoreRules(Text);
end;

function IsRepository(const Path: string): Boolean;
begin
  Result := StateOf(Path + '/.git').Exists;
end;

function TCleaner.IsIgnored(const Path: string; IsDirectory: Boolean): Boolean;
begin
  for var I := High(FExcluded) downto 0 do
    if FExcluded[I].Matches(Path, NameOf(Path), IsDirectory) then
      Exit(not FExcluded[I].Negated);
  Result := not WithIgnored and FIgnore.IsIgnoredHere(Path, IsDirectory);
end;

function TCleaner.LookInto(
  const Directory: string;
  IsMatched: Boolean;
  const Found: TVec<string>
): Boolean;
begin
  Result := not OnlyIgnored;
  var AnyKept := False;
  var AnyGone := False;
  for var Entry in TFileSystem.Host.ListDirectory(FRepo.FullPath(Directory)) do
  begin
    var Path := JoinPath(Directory, Entry.Name);
    var IsWanted := IsMatched or FSpec.Matches(Path);
    if Entry.Kind = TFileKind.fkDirectory then
    begin
      if not IsWanted and not FSpec.CanMatchBelow(Path) then
      begin
        AnyKept := True;
        Continue;
      end;
      if not Repositories and IsRepository(FRepo.FullPath(Path)) then
      begin
        // Is skipped when the directory is deleted
        if not IsWanted then
          AnyKept := True;
        Continue;
      end;
      if IsIgnored(Path, True) then
      begin
        if OnlyIgnored and IsWanted then
        begin
          Found.Add(Path + '/');
          AnyGone := True;
        end
        else
          AnyKept := True;
        Continue;
      end;
      var Below := TVec<string>.Create;
      if LookInto(Path, IsWanted, Below) and IsWanted then
      begin
        Found.Add(Path + '/');
        AnyGone := True;
      end
      else
      begin
        Found.AddRange(Below.ToArray);
        AnyKept := True;
      end;
    end
    else if IsWanted and (IsIgnored(Path, False) = OnlyIgnored) then
    begin
      Found.Add(Path);
      AnyGone := True;
    end
    else
      AnyKept := True;
  end;
  Result := not AnyKept and (AnyGone or not OnlyIgnored);
end;

procedure TCleaner.Collect(const Directory: string; const Found: TVec<string>);
begin
  // With paths given, directories they name go too
  var WithDirectories := Directories or not FSpec.IsEmpty;
  for var Entry in TFileSystem.Host.ListDirectory(FRepo.FullPath(Directory)) do
  begin
    if Entry.Name = '.git' then
      Continue;
    var Path := JoinPath(Directory, Entry.Name);
    if Entry.Kind <> TFileKind.fkDirectory then
    begin
      if not FIndex.Contains(Path) and FSpec.Matches(Path) and
          (IsIgnored(Path, False) = OnlyIgnored) then
        Found.Add(Path);
      Continue;
    end;
    if not FSpec.CanMatchBelow(Path) then
      Continue;
    if FIndex.HasBelow(Path) then
    begin
      Collect(Path, Found);
      Continue;
    end;
    var Entry_: TIndexEntry;
    if FIndex.TryGet(Path, Entry_) and (Entry_.Mode = ModeSubmodule) or
        not Repositories and IsRepository(FRepo.FullPath(Path)) then
      Continue;
    var IsWanted := FSpec.Matches(Path);
    if IsIgnored(Path, True) then
    begin
      if OnlyIgnored and WithDirectories and IsWanted then
        Found.Add(Path + '/');
      Continue;
    end;
    var Below := TVec<string>.Create;
    if LookInto(Path, IsWanted, Below) and IsWanted then
    begin
      if WithDirectories then
        Found.Add(Path + '/');
    end
    else if WithDirectories then
      Found.AddRange(Below.ToArray)
    else if OnlyIgnored then
      for var Name in Below.ToArray do
        if not Name.EndsWith('/') then
          Found.Add(Name);
  end;
end;

function TCleaner.Delete(const Path: string; DryRun, Quiet: Boolean): Boolean;
begin
  var Report: TProc<string, string, string> :=
      procedure(Would, Does, Name: string)
      begin
        if Quiet then
          Exit;
        if DryRun then
          EmitLine(Would + ' ' + QuotePath(RelativeTo(FRepo.Prefix, Name)))
        else
          EmitLine(Does + ' ' + QuotePath(RelativeTo(FRepo.Prefix, Name)));
      end;
  Result := True;
  if Path.EndsWith('/') then
  begin
    var Directory := Path.Substring(0, Length(Path) - 1);
    // Where the user is stays
    var IsHere := FRepo.Prefix.StartsWith(Path);
    if IsHere then
      Note('Refusing to remove current working directory');
    var HasRepository := False;
    var Inside := TVec<string>.Create;
    if IsHere or not Repositories then
    begin
      var Pending := TVec<string>.Create;
      Pending.Add(Directory);
      while Pending.Count > 0 do
      begin
        var Current := Pending.Pop;
        for var Entry in TFileSystem.Host.ListDirectory(FRepo.FullPath(Current)) do
        begin
          var Name := JoinPath(Current, Entry.Name);
          if Entry.Kind <> TFileKind.fkDirectory then
            Inside.Add(Name)
          else if not Repositories and IsRepository(FRepo.FullPath(Name)) then
          begin
            Report('Would skip repository', 'Skipping repository', Name);
            HasRepository := True;
          end
          else
          begin
            Inside.Add(Name + '/');
            Pending.Add(Name);
          end;
        end;
      end;
    end;
    if IsHere or HasRepository then
    begin
      // Everything else in it goes, the deepest first
      for var I := Inside.Count - 1 downto 0 do
      begin
        var Name := Inside[I];
        if not Name.EndsWith('/') then
        begin
          Report('Would remove', 'Removing', Name);
          if not DryRun then
            RemoveFile(FRepo.FullPath(Name));
        end
        else if not DryRun and not FRepo.Prefix.StartsWith(Name) and
            (Length(TFileSystem.Host.ListDirectory(FRepo.FullPath(Name))) = 0) then
          RemoveTree(FRepo.FullPath(Name));
      end;
      Exit;
    end;
  end;
  if not DryRun then
    try
      if Path.EndsWith('/') then
        RemoveTree(FRepo.FullPath(Path.Substring(0, Length(Path) - 1)))
      else
        RemoveFile(FRepo.FullPath(Path));
      if StateOf(FRepo.FullPath(Path.TrimRight(['/']))).Exists then
        raise EInOutError.Create('it is still there');
    except
      on E: EInOutError do
      begin
        Note(
          'warning: failed to remove ' + RelativeTo(FRepo.Prefix, Path) + ': ' + E.Message
        );
        Exit(False);
      end;
    end;
  Report('Would remove', 'Removing', Path);
end;

function RunClean(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'n|dry-run f|force d x X e|exclude= q|quiet'
  );
  var Repo := Context.Repo;
  Repo.NeedWorkTree;
  var DryRun := Args.Has('dry-run');
  if Args.Has('x') and Args.Has('X') then
    raise EPit.Create('-x and -X cannot be used together');
  if not DryRun and not Args.Has('force') and Repo.Config.GetBool('clean.requireforce', True) then
    if Repo.Config.Get('clean.requireforce') <> '' then
      raise EPit.Create(
        'clean.requireForce set to true and neither -i, -n, nor -f given; refusing to clean'
      )
    else
      raise EPit.Create(
        'clean.requireForce defaults to true and neither -i, -n, nor -f given; refusing to clean'
      );
  var Cleaner := TCleaner.Create(Repo, Args.All, Args.GetAll('exclude'));
  Cleaner.Directories := Args.Has('d');
  Cleaner.WithIgnored := Args.Has('x');
  Cleaner.OnlyIgnored := Args.Has('X');
  Cleaner.Repositories := Length(Args.GetAll('force')) > 1;
  var Found := TVec<string>.Create;
  // From a subdirectory only what is in it
  var Start := Repo.Prefix.TrimRight(['/']);
  if Length(Args.All) > 0 then
    Start := '';
  Cleaner.Collect(Start, Found);
  var Paths := Found.ToArray;
  TArray.Sort<string>(Paths);
  Result := 0;
  for var Path in Paths do
    if not Cleaner.Delete(Path, DryRun, Args.Has('quiet')) then
      Result := 1;
end;

procedure RegisterClean;
begin
  RegisterCommand('clean', 'Delete files that are not tracked', RunClean);
end;

end.
