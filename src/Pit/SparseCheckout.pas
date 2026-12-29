unit Pit.SparseCheckout;

// The command `sparse-checkout`.

interface

uses
  Pit.Repo;

// Starts a sparse checkout with only the files at the top, for `clone --sparse`. The caller fills
// the work tree. Repo has to be opened again after it.
procedure StartSparse(const Repo: TRepo);

procedure RegisterSparse;

implementation

uses
  Pit.Base,
  Pit.Checkout,
  Pit.Command,
  Pit.Config,
  Pit.Files,
  Pit.Ignore,
  Pit.Index,
  Pit.Output,
  Pit.PathSpec,
  Pit.Sparse,
  Pit.WorkTree,
  Puy.Console,
  System.Classes,
  System.Generics.Collections,
  System.SysUtils;

procedure StartSparse(const Repo: TRepo);
begin
  SetSparseConfig(Repo, True, True);
  SaveSparse(Repo, ConeLines([]));
end;

// `"a\303\244"` as git shows paths with special characters
function Unquote(const Text: string): string;
begin
  if (Length(Text) < 2) or not Text.StartsWith('"') or not Text.EndsWith('"') then
    Exit(Text);
  var Bytes := TByteBuilder.Create;
  var I := 2;
  while I < Length(Text) do
  begin
    if Text[I] <> '\' then
    begin
      Bytes.AddText(Text[I]);
      Inc(I);
      Continue;
    end;
    Inc(I);
    case Text[I] of
      'a': Bytes.AddByte(7);
      'b': Bytes.AddByte(8);
      't': Bytes.AddByte(9);
      'n': Bytes.AddByte(10);
      'v': Bytes.AddByte(11);
      'f': Bytes.AddByte(12);
      'r': Bytes.AddByte(13);
      '0'..'3':
      begin
        Bytes.AddByte(OctalToInt(Copy(Text, I, 3)));
        Inc(I, 2);
      end;
    else
      Bytes.AddText(Text[I]);
    end;
    Inc(I);
  end;
  Result := TextOf(Bytes.ToBytes);
end;

function ReadInput: string;
begin
  var Data := TMemoryStream.Create;
  var Buffer: TBytes;
  SetLength(Buffer, 65536);
  while True do
  begin
    var Count := TConsole.Input.Read(Buffer, Length(Buffer));
    if Count <= 0 then
      Break;
    Data.WriteBuffer(Buffer, Count);
  end;
  Result := TextOf(Data.ToBytes);
end;

function InputLines(HasZeros: Boolean = False): TArray<string>;
begin
  Result := [];
  var Stop := NewLine;
  if HasZeros then
    Stop := #0;
  for var Line in ReadInput.Split([Stop]) do
    if Line <> '' then
      if HasZeros then
        Result := Result + [Line]
      else
        Result := Result + [Unquote(Line)];
end;

// Removes what is ignored in the directories that are left out now. With other files a directory
// stays as it is.
procedure CleanLeftOut(const Repo: TRepo; const Index: TIndex; const Sparse: TSparse);
begin
  if not Sparse.IsCone then
    Exit;
  // Whether some file below is in the work tree, or could be
  var Used := TDictionary<string, Boolean>.Create;
  var Names := TVec<string>.Create;
  try
    var Mark: TProc<string, Boolean> :=
        procedure(Directory: string; IsPartly: Boolean)
        begin
          while Directory <> '' do
          begin
            var Before := False;
            if not Used.TryGetValue(Directory, Before) then
              Names.Add(Directory);
            Used.AddOrSetValue(Directory, Before or IsPartly);
            Directory := ParentOf(Directory);
          end;
        end;
    for var Entry in Index.Entries do
      Mark(ParentOf(Entry.Path), not Entry.SkipWorktree);
    for var Directory in Sparse.Directories do
      Mark(Directory, True);
    var Sorted := Names.ToArray;
    TArray.Sort<string>(Sorted);
    var Ignore := TIgnore.Create(Repo);
    var Files := TWorkTree.Create(Repo);
    var Done := '';
    for var Directory in Sorted do
    begin
      if Used[Directory] or (Done <> '') and Directory.StartsWith(Done) then
        Continue;
      Done := Directory + '/';
      if Files.KindOf(Directory) <> TFileKind.fkDirectory then
        Continue;
      var HasOthers := False;
      for var Path in Files.FilesBelow(Directory) do
        HasOthers := HasOthers or Path.Contains('/.git/') or Path.EndsWith('/.git') or
            not Index.Contains(Path) and not Ignore.IsIgnored(Path, False);
      if HasOthers then
        Note(
          'warning: directory ''' + Directory + '/'' contains untracked files, but is not in ' +
              'the sparse-checkout cone'
        )
      else
        RemoveTree(Repo.FullPath(Directory));
    end;
  finally
    Used.Free;
  end;
end;

// Changes the work tree to the lines, and stores them then
procedure Apply(const Repo: TRepo; const Lines: TArray<string>; IsOn, IsCone: Boolean);
begin
  Repo.NeedWorkTree;
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
  var Checkout := TCheckout.Create(Repo, Index);
  Checkout.Sparse := nil;
  if IsOn then
    Checkout.Sparse := TSparse.Create(Lines, IsCone);
  Checkout.ApplySparse;
  Checkout.WarnLeft;
  SetSparseConfig(Repo, IsOn, IsOn and IsCone);
  if IsOn then
    SaveSparse(Repo, Lines);
  Index.Save;
  if IsOn then
    CleanLeftOut(Repo, Index, Checkout.Sparse);
end;

// A directory of an argument from the top of the work tree
function DirectoryOf(const Repo: TRepo; const Text: string): string;
begin
  Result := '';
  for var Part in (Repo.Prefix + Text).Split(['/']) do
    if Part = '..' then
      Result := ParentOf(Result)
    else if (Part <> '') and (Part <> '.') then
      Result := JoinPath(Result, Part);
end;

// Checks the arguments as git does, and returns directories in cone mode
function CheckNames(
  const Repo: TRepo;
  const Names: TArray<string>;
  IsCone, IsChecked: Boolean
): TArray<string>;
begin
  if not IsCone and (Repo.Prefix <> '') then
    raise EPit.Create('please run from the toplevel directory in non-cone mode');
  Result := [];
  var Index: TIndex := nil;
  if IsChecked then
    Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
  for var Name in Names do
  begin
    if not IsCone then
    begin
      if IsChecked and not Name.StartsWith('/') and Index.Contains(Name) then
        Note(
          'warning: pass a leading slash before paths such as ''' + Name +
              ''' if you want a single file (see NON-CONE PROBLEMS in the git-sparse-checkout manual).'
        );
      Result := Result + [Name];
      Continue;
    end;
    if IsChecked then
    begin
      if Name.StartsWith('/') then
        raise EPit.Create('specify directories rather than patterns (no leading slash)');
      if Name.StartsWith('!') then
        raise EPit.Create(
          'specify directories rather than patterns.  If your directory starts with a ''!'', pass --skip-checks'
        );
      if Name.IndexOfAny(['*', '?', '[', ']', '\']) >= 0 then
        raise EPit.Create(
          'specify directories rather than patterns.  If your directory really has any of ''*?[]\'' in it, pass --skip-checks'
        );
    end;
    var Directory := DirectoryOf(Repo, Name);
    if IsChecked and Index.Contains(Directory) then
      raise EPit.CreateFmt(
        '''%s'' is not a directory; to treat it as a directory anyway, rerun with --skip-checks',
        [Name]
      );
    if Directory <> '' then
      Result := Result + [Directory];
  end;
end;

function SavedLines(const Repo: TRepo): TArray<string>;
begin
  Result := [];
  for var Line in ReadText(Repo.GitPath(SparseFile)).Split([NewLine]) do
    if Line <> '' then
      Result := Result + [Line];
end;

const
  SparseUsage =
      'usage: pit sparse-checkout (init | list | set | add | reapply | disable | check-rules) [<options>]';

function RunSparseCheckout(const Context: TContext): Integer;
begin
  if Length(Context.Arguments) = 0 then
    raise EPit.CreateError('need a subcommand'#10 + SparseUsage, 129);
  var Verb := Context.Arguments[0];
  if not TArray.Contains<string>(
    ['init', 'list', 'set', 'add', 'reapply', 'disable', 'check-rules'],
    Verb
  ) then
    raise EPit.CreateError('unknown subcommand: `' + Verb + ''''#10 + SparseUsage, 129);
  var Rest := Copy(Context.Arguments, 1, Length(Context.Arguments));
  var Options := '';
  case Verb of
    'init', 'reapply': Options := 'cone sparse-index';
    'set': Options := 'cone sparse-index stdin skip-checks';
    'add': Options := 'stdin skip-checks';
    'check-rules': Options := 'z cone rules-file=';
  end;
  var Args := TArgs.Create(Rest, Options);
  var Repo := Context.Repo;
  var IsOn := IsSparse(Repo);
  var HasFile := IsFile(Repo.GitPath(SparseFile));
  // The mode stays as it is while the checkout is sparse
  var IsCone := not IsOn or Repo.Config.GetBool('core.sparsecheckoutcone', True);
  for var Text in Rest do
    if Text = '--cone' then
      IsCone := True
    else if Text = '--no-cone' then
      IsCone := False;
  // git keeps the index sparse then. Here it is always written with all entries, which git takes
  // too.
  var SetSparseIndex: TProc :=
      procedure
      begin
        for var Text in Rest do
          if (Text = '--sparse-index') or (Text = '--no-sparse-index') then
            SetConfigValue(
              Repo.GitPath('config.worktree'),
              'index.sparse',
              LowerCase((Text = '--sparse-index').ToString)
            );
      end;
  Result := 0;
  case Verb of
    'list':
    begin
      if not IsOn then
        raise EPit.Create('this worktree is not sparse');
      if not HasFile then
      begin
        Note('warning: this worktree is not sparse (sparse-checkout file may not exist)');
        Exit;
      end;
      var Sparse := TSparse.Create(SavedLines(Repo), IsCone);
      if Sparse.IsCone then
        for var Name in Sparse.Directories do
          EmitLine(QuotePath(Name))
      else
        for var Line in SavedLines(Repo) do
          EmitLine(Line);
    end;
    'init':
    begin
      var Lines := ConeLines([]);
      if HasFile then
        Lines := SavedLines(Repo);
      Apply(Repo, Lines, True, IsCone);
      SetSparseIndex();
    end;
    'set':
    begin
      var Names := Args.All;
      if Args.Has('stdin') then
        Names := InputLines;
      Names := CheckNames(Repo, Names, IsCone, not Args.Has('skip-checks'));
      var Lines := Names;
      if IsCone or (Length(Names) = 0) then
        Lines := ConeLines(Names);
      Apply(Repo, Lines, True, IsCone);
      SetSparseIndex();
    end;
    'add':
    begin
      if not IsOn then
        raise EPit.Create('no sparse-checkout to add to');
      if not HasFile then
        raise EPit.Create('unable to load existing sparse-checkout patterns');
      var Names := Args.All;
      if Args.Has('stdin') then
        Names := InputLines;
      Names := CheckNames(Repo, Names, IsCone, not Args.Has('skip-checks'));
      var Lines := SavedLines(Repo) + Names;
      if IsCone then
      begin
        var Old := TSparse.Create(SavedLines(Repo), True);
        if not Old.IsCone then
          raise EPit.Create('existing sparse-checkout patterns do not use cone mode');
        Lines := ConeLines(Old.Directories + Names);
      end;
      Apply(Repo, Lines, True, IsCone);
    end;
    'reapply':
    begin
      if not IsOn then
        raise EPit.Create('must be in a sparse-checkout to reapply sparsity patterns');
      if HasFile then
        Apply(Repo, SavedLines(Repo), True, IsCone)
      else
      begin
        // No pattern, no file
        Apply(Repo, [], True, IsCone);
        RemoveFile(Repo.GitPath(SparseFile));
      end;
      SetSparseIndex();
    end;
    'disable':
    begin
      Apply(Repo, [], False, False);
      SetConfigValue(Repo.GitPath('config.worktree'), 'index.sparse', 'false');
    end;
  else
    var Lines: TArray<string> := [];
    if Args.Has('rules-file') then
    begin
      for var Line in ReadText(Context.FullPath(Args.Get('rules-file'))).Split([NewLine]) do
        if Line <> '' then
          Lines := Lines + [Line];
      if IsCone then
        Lines := ConeLines(CheckNames(Repo, Lines, True, False));
    end
    else
    begin
      if not IsOn then
        raise EPit.Create('this worktree is not sparse');
      if HasFile then
        Lines := SavedLines(Repo);
    end;
    var Sparse := TSparse.Create(Lines, IsCone);
    for var Path in InputLines(Args.Has('z')) do
      if Sparse.Includes(Path) then
        if Args.Has('z') then
          Emit(Path + #0)
        else
          EmitLine(QuotePath(Path));
  end;
end;

procedure RegisterSparse;
begin
  RegisterCommand(
    'sparse-checkout',
    'Have only a part of the files in the work tree',
    RunSparseCheckout
  );
end;

end.
