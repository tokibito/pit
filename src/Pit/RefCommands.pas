unit Pit.RefCommands;

// The commands about references themselves: refs, symbolic-ref, show-ref, pack-refs and replace.

interface

procedure RegisterRefCommands;

implementation

uses
  Pit.Base,
  Pit.Command,
  Pit.Committing,
  Pit.Config,
  Pit.Files,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.Platform,
  Pit.Refs,
  Pit.Repo,
  Pit.Revisions,
  Pit.Wild,
  Puy.Console,
  System.Classes,
  System.Generics.Collections,
  System.SysUtils;

procedure RaiseUsage(const Text: string);
begin
  raise EPit.CreateError('usage: pit ' + Text, 129);
end;

function InputLines: TArray<string>;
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
  var Text := Chomp(TextOf(Data.ToBytes));
  if Text = '' then
    Exit([]);
  Result := Text.Split([NewLine]);
end;

{ symbolic-ref }

function RunSymbolicRef(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'short q|quiet d|delete m= recurse no-recurse');
  var Repo := Context.Repo;
  var Names := Args.All;
  Result := 0;
  if Args.Has('m') and (Args.Get('m') = '') then
    raise EPit.Create('Refusing to perform update with empty message');
  if (Length(Names) = 0) or (Length(Names) > 2) or Args.Has('delete') and (Length(Names) > 1) then
    RaiseUsage('symbolic-ref [-m <reason>] <name> [<ref>] | [-d] [-q] [--short] <name>');
  var Name := Names[0];
  if Args.Has('delete') then
  begin
    if Repo.Refs.SymbolicTarget(Name) = '' then
      raise EPit.CreateFmt('Cannot delete %s, not a symbolic ref', [Name]);
    if Name = 'HEAD' then
      raise EPit.CreateFmt('deleting ''%s'' is not allowed', [Name]);
    Repo.Refs.Delete(Name);
    Exit;
  end;
  if Length(Names) = 1 then
  begin
    var Target := Repo.Refs.SymbolicTarget(Name);
    if Target = '' then
    begin
      if Args.Has('quiet') then
        Exit(1);
      raise EPit.CreateFmt('ref %s is not a symbolic ref', [Name]);
    end;
    if not Args.Has('no-recurse') then
      Target := Repo.Refs.FinalName(Name);
    if Args.Has('short') then
      EmitLine(ShortRefName(Target))
    else
      EmitLine(Target);
    Exit;
  end;
  if (Name = 'HEAD') and not Names[1].StartsWith('refs/') then
    raise EPit.Create('Refusing to point HEAD outside of refs/');
  // A single name such as `ORIG_HEAD` will do too
  if not IsValidRefName('refs/' + Names[1]) then
    raise EPit.CreateFmt('Refusing to set ''%s'' to invalid ref ''%s''', [Name, Names[1]]);
  var OldId: TOid;
  if not Repo.Refs.TryRead(Name, OldId) then
    OldId := TOid.Zero;
  Repo.Refs.SetSymbolic(Name, Names[1]);
  var NewId: TOid;
  if Repo.Refs.TryRead(Name, NewId) and (Args.Has('m') or (OldId <> NewId)) then
    Repo.Refs.LogOnly(Name, OldId, NewId, Args.Get('m'));
end;

{ show-ref }

// The references of the input that do not exist here yet
function ExcludeExisting(const Repo: TRepo; const Prefix: string): Integer;
begin
  Result := 0;
  var Known := THashSet<string>.Create;
  try
    for var Name in Repo.Refs.ListNames do
      Known.Add(Name);
    for var Line in InputLines do
    begin
      var Shown := Line;
      if Shown.EndsWith('^{}') then
        Shown := Shown.Substring(0, Length(Shown) - 3);
      var Name := Shown.Substring(Shown.LastIndexOfAny([' ', #9]) + 1);
      if not Name.StartsWith(Prefix) then
        Continue;
      if not Name.Contains('/') or not IsValidRefName(Name) then
        Note('warning: ref ''' + Name + ''' ignored')
      else if not Known.Contains(Name) then
        EmitLine(Shown);
    end;
  finally
    Known.Free;
  end;
end;

// Whether the reference is there, also one that stands for nothing
function CheckExists(const Repo: TRepo; const Names: TArray<string>): Integer;
begin
  if Length(Names) = 0 then
    raise EPit.Create('--exists requires a reference');
  if Length(Names) > 1 then
    raise EPit.Create('--exists requires exactly one reference');
  if Repo.Refs.HasEntry(Names[0]) then
    Exit(0);
  if (Repo.Refs.Format = 'files') and IsDirectory(Repo.GitPath(Names[0])) then
  begin
    Note('error: failed to look up reference: Is a directory');
    Exit(1);
  end;
  Note('error: reference does not exist');
  Result := 2;
end;

function RunShowRef(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'head heads|branches tags verify exists q|quiet s|hash=? abbrev=? d|dereference ' +
        'exclude-existing=?'
  );
  var Repo := Context.Repo;
  if Ord(Args.Has('verify')) + Ord(Args.Has('exists')) + Ord(Args.Has('exclude-existing')) > 1 then
    raise EPit.Create(
      'only one of ''--exclude-existing'', ''--verify'' or ''--exists'' can be given'
    );
  if Args.Has('exclude-existing') then
    Exit(ExcludeExisting(Repo, Args.Get('exclude-existing')));
  if Args.Has('exists') then
    Exit(CheckExists(Repo, Args.All));

  var Digits := HexSize;
  if Args.Get('hash') <> '' then
    Digits := Args.GetInt('hash', Digits)
  else if Args.Get('abbrev') <> '' then
    Digits := Args.GetInt('abbrev', Digits)
  else if Args.Has('abbrev') then
    Digits := 7;
  // A closure cannot set Result
  var Shown := False;
  var ShowLine: TProc<string, TOid> :=
      procedure(Name: string; Id: TOid)
      begin
        var Text := Id.ToHex;
        if Digits < HexSize then
          Text := Repo.Objects.Abbreviate(Id, Digits);
        if not Args.Has('hash') then
          Text := Text + ' ' + Name;
        EmitLine(Text);
      end;
  var Show: TProc<string, TOid> :=
      procedure(Name: string; Id: TOid)
      begin
        Shown := True;
        if Args.Has('quiet') then
          Exit;
        ShowLine(Name, Id);
        if Args.Has('dereference') then
        begin
          var Peeled := Repo.Refs.Peel(Id);
          if not Peeled.IsZero then
            ShowLine(Name + '^{}', Peeled);
        end;
      end;
  if Args.Has('verify') then
  begin
    if Length(Args.All) = 0 then
      raise EPit.Create('--verify requires a reference');
    for var Name in Args.All do
    begin
      var Id: TOid;
      if not (Name.StartsWith('refs/') or (Name = 'HEAD')) or not IsValidRefName(Name) or
          not Repo.Refs.TryRead(Name, Id) then
      begin
        if Args.Has('quiet') then
          Exit(1);
        raise EPit.CreateFmt('''%s'' - not a valid ref', [Name]);
      end;
      Show(Name, Id);
    end;
    Exit(0);
  end;
  if Args.Has('head') and not Repo.HeadCommit.IsZero then
    Show('HEAD', Repo.HeadCommit);
  for var Item in Repo.Refs.List do
  begin
    if (Args.Has('branches') or Args.Has('tags')) and
        not (Args.Has('branches') and Item.Name.StartsWith('refs/heads/')) and
        not (Args.Has('tags') and Item.Name.StartsWith('refs/tags/')) then
      Continue;
    var Wanted := Length(Args.All) = 0;
    for var Name in Args.All do
      Wanted := Wanted or (Item.Name = Name) or Item.Name.EndsWith('/' + Name);
    if Wanted then
      Show(Item.Name, Item.Id);
  end;
  Result := 1;
  if Shown then
    Result := 0;
end;

{ pack-refs }

function PackRefs(const Repo: TRepo; const Arguments: TArray<string>): Integer;
begin
  var Args := TArgs.Create(Arguments, 'all prune no-prune include= exclude= auto');
  if Length(Args.All) > 0 then
    RaiseUsage('pack-refs [--all] [--no-prune] [--include <pattern>] [--exclude <pattern>]');
  var Choice := Default(TPackChoice);
  Choice.All := Args.Has('all');
  Choice.KeepLoose := Args.Has('no-prune');
  Choice.Includes := Args.GetAll('include');
  Choice.Excludes := Args.GetAll('exclude');
  Repo.Refs.Pack(Choice);
  Result := 0;
end;

function RunPackRefs(const Context: TContext): Integer;
begin
  Result := PackRefs(Context.Repo, Context.Arguments);
end;

{ refs }

// Everything a store has, read before the first change
procedure ReadAll(
  const Refs: TRefStore;
  WithLogs: Boolean;
  out Names: TArray<string>;
  out Values: TArray<TRefValue>;
  out Logs: TArray<TArray<TReflogEntry>>
);
begin
  Names := [];
  Values := [];
  Logs := [];
  var All := THashSet<string>.Create;
  var Roots: TArray<string> := [
    'HEAD',
    'ORIG_HEAD',
    'CHERRY_PICK_HEAD',
    'REVERT_HEAD',
    'REBASE_HEAD',
    'BISECT_HEAD',
    'AUTO_MERGE'
  ];
  try
    for var Name in Roots do
      if Refs.HasEntry(Name) then
        All.Add(Name);
    for var Name in Refs.ListNames do
      All.Add(Name);
    if WithLogs then
      for var Name in Refs.LogNames do
        All.Add(Name);
    Names := All.ToArray;
  finally
    All.Free;
  end;
  TArray.Sort<string>(Names);
  SetLength(Values, Length(Names));
  SetLength(Logs, Length(Names));
  for var I := 0 to High(Names) do
  begin
    var Target := Refs.SymbolicTarget(Names[I]);
    if Target <> '' then
      Values[I].Target := Target
    else
      Refs.TryRead(Names[I], Values[I].Id);
    Logs[I] := [];
    if WithLogs then
      Logs[I] := Refs.ReadLog(Names[I]);
  end;
end;

function Migrate(const Context: TContext; const Arguments: TArray<string>): Integer;
begin
  var Args := TArgs.Create(Arguments, 'ref-format|ref-storage-format= dry-run no-reflog reflog');
  if Length(Args.All) > 0 then
    raise EPit.CreateError('too many arguments', 129);
  var Format := Args.Get('ref-storage-format');
  if Format = '' then
    raise EPit.CreateError('missing --ref-format=<format>', 129);
  if (Format <> 'files') and (Format <> 'reftable') then
    raise EPit.CreateError('unknown ref storage format ''' + Format + '''');
  var Repo := Context.Repo;
  if Repo.Refs.Format = Format then
    raise EPit.CreateError('repository already uses ''' + Format + ''' format');
  if IsDirectory(Repo.CommonDir + '/worktrees') and
      (Length(TFileSystem.Host.ListDirectory(Repo.CommonDir + '/worktrees')) > 0) then
    raise EPit.CreateError('migrating repositories with worktrees is not supported yet');

  var Names: TArray<string>;
  var Values: TArray<TRefValue>;
  var Logs: TArray<TArray<TReflogEntry>>;
  ReadAll(Repo.Refs, not Args.Has('no-reflog'), Names, Values, Logs);
  // First into a directory of its own, so that a failure leaves everything as it was
  var Folder := Repo.CommonDir + '/ref_migration.' + Repo.HeadCommit.ToHex.Substring(0, 6);
  RemoveTree(Folder);
  MakeDirectories(Folder + '/refs/heads');
  if Format = 'reftable' then
  begin
    RemoveTree(Folder + '/refs');
    MarkRefFormat(Folder, Format);
  end;
  var New := OpenRefStore(Format, Folder, Folder, Repo.Config, Repo.Who, Repo.Objects);
  New.Import(Names, Values, Logs);
  Result := 0;
  if Args.Has('dry-run') then
  begin
    EmitLine('Finished dry-run migration of refs, the result can be found at ''' + Folder + '''');
    Exit;
  end;

  // The files of the old format are only gone after the new ones are in place
  var Old := Folder + '.old';
  RemoveTree(Old);
  MakeDirectories(Old);
  // What the two formats keep in the directory of the repository
  var Parts: TArray<string> := ['refs', 'logs', 'packed-refs', 'reftable'];
  var ConfigPath := Repo.CommonDir + '/config';
  for var Name in Parts do
    if StateOf(Repo.CommonDir + '/' + Name).Exists then
      TFileSystem.Host.Rename(Repo.CommonDir + '/' + Name, Old + '/' + Name);
  for var Name in Parts do
    if StateOf(Folder + '/' + Name).Exists then
      TFileSystem.Host.Rename(Folder + '/' + Name, Repo.CommonDir + '/' + Name);
  WriteText(Repo.CommonDir + '/HEAD', ReadText(Folder + '/HEAD'));
  if Format = 'reftable' then
  begin
    SetConfigValue(ConfigPath, 'core.repositoryformatversion', '1');
    SetConfigValue(ConfigPath, 'extensions.refstorage', Format);
    for var Name in Names do
      if not Name.Contains('/') and (Name <> 'HEAD') then
        RemoveFile(Repo.CommonDir + '/' + Name);
  end
  else
  begin
    for var Name in Names do
      if not Name.Contains('/') and (Name <> 'HEAD') then
        WriteText(Repo.CommonDir + '/' + Name, ReadText(Folder + '/' + Name));
    UnsetConfigValue(ConfigPath, 'extensions.refstorage');
    if ObjectFormat = 'sha1' then
    begin
      // An empty section is not left behind, and without extensions the version is 0 again
      var Config := TConfig.Create;
      Config.LoadFile(ConfigPath);
      var HasOther := False;
      for var Entry in Config.Entries do
        HasOther := HasOther or Entry.Key.StartsWith('extensions.');
      if not HasOther then
      begin
        RemoveConfigSection(ConfigPath, 'extensions');
        SetConfigValue(ConfigPath, 'core.repositoryformatversion', '0');
      end;
    end;
  end;
  RemoveTree(Old);
  RemoveTree(Folder);
  Context.Reopen;
end;

function VerifyRefs(const Repo: TRepo; const Arguments: TArray<string>): Integer;
begin
  var Args := TArgs.Create(Arguments, 'strict verbose');
  if Length(Args.All) > 0 then
    raise EPit.CreateError('''pit refs verify'' takes no arguments', 129);
  if Args.Has('verbose') then
    Note('Checking references consistency');
  var Failed := False;
  Repo.Refs.Verify(
    procedure(Severity, Text: string)
    begin
      var Level := Severity;
      if Args.Has('strict') then
        Level := 'error';
      Note(Level + ': ' + Text);
      Failed := Failed or (Level = 'error');
    end
  );
  Result := 0;
  if Failed then
    Result := 255;
end;

function ObjectOf(const Text: string; const What: string): TOid;
begin
  if not TOid.TryParse(Text, Result) then
    raise EPit.CreateFmt('invalid %sobject ID: ''%s''', [What, Text]);
end;

// create, update, delete and rename
function ChangeRef(const Repo: TRepo; const Verb: string; const Arguments: TArray<string>): Integer;
begin
  var Args := TArgs.Create(Arguments, 'message= deref no-deref create-reflog');
  var Names := Args.All;
  if Args.Has('message') and (Args.Get('message') = '') then
    raise EPit.Create('Refusing to perform update with empty message.');
  var Count := Length(Names);
  var Direct := Args.Has('no-deref');
  Result := 0;
  case Verb of
    'create':
    begin
      if Count <> 2 then
        raise EPit.CreateError('create requires reference name and an object ID', 129);
      var NewId := ObjectOf(Names[1], '');
      if NewId.IsZero then
        raise EPit.Create('cannot create reference with null new object ID');
      if Direct then
        Repo.Refs.UpdateDirectFrom(Names[0], TOid.Zero, NewId, Args.Get('message'))
      else
        Repo.Refs.UpdateFrom(Names[0], TOid.Zero, NewId, Args.Get('message'));
    end;
    'update':
    begin
      if (Count < 2) or (Count > 3) then
        raise EPit.CreateError(
          'update requires reference name, new value and an optional old value',
          129
        );
      var NewId := ObjectOf(Names[1], 'new ');
      var Name := Names[0];
      if NewId.IsZero then
      begin
        if not Direct then
          Name := Repo.Refs.FinalName(Name);
        if Count = 3 then
          Repo.Refs.DeleteFrom(Name, ObjectOf(Names[2], 'old '))
        else
          Repo.Refs.Delete(Name);
      end
      else if Direct then
        if Count = 3 then
          Repo.Refs.UpdateDirectFrom(
            Name,
            ObjectOf(Names[2], 'old '),
            NewId,
            Args.Get('message')
          )
        else
          Repo.Refs.UpdateDirect(Name, NewId, Args.Get('message'))
      else if Count = 3 then
        Repo.Refs.UpdateFrom(Name, ObjectOf(Names[2], 'old '), NewId, Args.Get('message'))
      else
        Repo.Refs.Update(Name, NewId, Args.Get('message'));
    end;
    'delete':
    begin
      if (Count < 1) or (Count > 2) then
        raise EPit.CreateError('delete requires reference name and an optional old object ID', 129);
      var Name := Names[0];
      if not Direct then
        Name := Repo.Refs.FinalName(Name);
      if Count = 2 then
      begin
        var OldId := ObjectOf(Names[1], 'old ');
        if OldId.IsZero then
          raise EPit.Create('cannot delete reference with null old object ID');
        Repo.Refs.DeleteFrom(Name, OldId);
      end
      else
        Repo.Refs.Delete(Name);
    end;
    'rename':
    begin
      if Count <> 2 then
        raise EPit.CreateError('rename requires old and new reference name', 129);
      for var Name in Names do
        if not Name.StartsWith('refs/') or not IsValidRefName(Name) then
          raise EPit.CreateFmt('invalid ref format: ''%s''', [Name]);
      if not Repo.Refs.HasEntry(Names[0]) then
        raise EPit.CreateFmt('reference does not exist: ''%s''', [Names[0]]);
      if Repo.Refs.HasEntry(Names[1]) then
        raise EPit.CreateFmt('reference already exists: ''%s''', [Names[1]]);
      Repo.Refs.Rename(Names[0], Names[1], Args.Get('message'));
    end;
  end;
end;

// Runs another command with the rest of the arguments
function Delegate(const Context: TContext; const Name: string): Integer;
begin
  var Proc: TCommandProc;
  if not FindCommand(Name, Proc) then
    raise EPit.CreateError('unknown subcommand: `' + Name + '''', 129);
  Result := Proc(Context);
end;

function RunRefs(const Context: TContext): Integer;
begin
  if Length(Context.Arguments) = 0 then
    raise EPit.CreateError('need a subcommand', 129);
  var Verb := Context.Arguments[0];
  Context.Arguments := Copy(Context.Arguments, 1, Length(Context.Arguments));
  case Verb of
    'migrate': Result := Migrate(Context, Context.Arguments);
    'verify': Result := VerifyRefs(Context.Repo, Context.Arguments);
    'exists': Result := CheckExists(Context.Repo, TArgs.Create(Context.Arguments, '').All);
    'optimize': Result := PackRefs(Context.Repo, Context.Arguments);
    'list': Result := Delegate(Context, 'for-each-ref');
    'create', 'update', 'delete', 'rename':
      Result := ChangeRef(Context.Repo, Verb, Context.Arguments);
  else
    raise EPit.CreateError('unknown subcommand: `' + Verb + '''', 129);
  end;
end;

{ replace }

function ReplaceError(const Text: string): EPit;
begin
  Result := EPit.CreateError(Text, 255);
end;

procedure PutReplacement(const Repo: TRepo; const OldId, NewId: TOid; Force: Boolean);
begin
  var Name := ReplaceBase + OldId.ToHex;
  var Known: TOid;
  if Repo.Refs.TryRead(Name, Known) then
  begin
    if not Force then
      raise ReplaceError('replace ref ''' + Name + ''' already exists');
    Repo.Refs.UpdateFrom(Name, Known, NewId, '');
  end
  else
    Repo.Refs.UpdateFrom(Name, TOid.Zero, NewId, '');
end;

function ObjectNamed(const Repo: TRepo; const Text: string): TOid;
begin
  if not TryResolve(Repo, Text, Result) then
    raise ReplaceError('failed to resolve ''' + Text + ''' as a valid ref');
end;

function KindOf(const Repo: TRepo; const Id: TOid): TObjectKind;
begin
  var Size: Integer;
  if not Repo.Objects.TryHead(Id, Result, Size) then
    Result := TObjectKind.Unknown;
end;

// Makes a commit with other parents take the place of a commit
procedure GraftCommit(
  const Repo: TRepo;
  const Name: string;
  const Parents: TArray<string>;
  Force, Gentle: Boolean
);
begin
  var OldId := ObjectNamed(Repo, Name);
  if KindOf(Repo, OldId) <> TObjectKind.Commit then
    raise ReplaceError('could not parse ' + Name + ' as a commit');
  var Lines := TextOf(Repo.Objects.ReadKind(OldId, TObjectKind.Commit));
  var At := Lines.IndexOf(NewLine) + 1;
  var Result_ := Lines.Substring(0, At);
  for var Parent in Parents do
  begin
    var Id := ObjectNamed(Repo, Parent);
    if not Repo.Objects.TryPeel(Id, TObjectKind.Commit, Id) then
      raise ReplaceError('could not parse ' + Parent + ' as a commit');
    Result_ := Result_ + 'parent ' + Id.ToHex + NewLine;
  end;
  while Lines.Substring(At, 7) = 'parent ' do
    At := Lines.IndexOf(NewLine, At) + 1;
  Result_ := Result_ + Lines.Substring(At);
  // A signature is not one of the new commit
  var Signature := Result_.IndexOf(#10'gpgsig');
  if (Signature >= 0) and (Signature < Result_.IndexOf(#10#10)) then
  begin
    Note(
      'warning: the original commit ''' + Name + ''' has a gpg signature'#10 +
          'warning: the signature will be removed in the replacement commit!'
    );
    var Stop := Signature + 1;
    repeat
      Stop := Result_.IndexOf(NewLine, Stop) + 1;
    until Result_.Substring(Stop, 1) <> ' ';
    Result_ := Result_.Substring(0, Signature + 1) + Result_.Substring(Stop);
  end;
  var NewId := Repo.Objects.Write(TObjectKind.Commit, BytesOf(Result_));
  if NewId = OldId then
  begin
    if not Gentle then
      raise ReplaceError('new commit is the same as the old one: ''' + OldId.ToHex + '''');
    Note('warning: graft for ''' + OldId.ToHex + ''' unnecessary');
    Exit;
  end;
  PutReplacement(Repo, OldId, NewId, Force);
end;

procedure ConvertGrafts(const Repo: TRepo; Force: Boolean);
begin
  var Path := Repo.GitPath('info/grafts');
  if not IsFile(Path) then
    Exit;
  var Failed := '';
  for var Line in ReadText(Path).Split([NewLine]) do
  begin
    var Words := Line.Trim.Split([' ']);
    if (Words[0] = '') or Words[0].StartsWith('#') then
      Continue;
    try
      GraftCommit(Repo, Words[0], Copy(Words, 1, Length(Words)), Force, True);
    except
      on EPit do
        Failed := Failed + #10#9 + Line;
    end;
  end;
  if Failed <> '' then
    raise ReplaceError('could not convert the following graft(s):' + Failed);
  RemoveFile(Path);
end;

procedure EditObject(const Repo: TRepo; const Name: string; Force, Raw: Boolean);
begin
  var OldId := ObjectNamed(Repo, Name);
  var Item := Repo.Objects.Read(OldId);
  if not Force and Repo.Refs.HasEntry(ReplaceBase + OldId.ToHex) then
    raise ReplaceError('replace ref ''' + ReplaceBase + OldId.ToHex + ''' already exists');
  var IsTree := (Item.Kind = TObjectKind.Tree) and not Raw;
  var Text := '';
  if IsTree then
    for var Entry in ParseTree(Item.Data) do
      Text := Text + IntToOctal(Entry.Mode).PadLeft(6, '0') + ' ' +
          KindNames[KindOf(Repo, Entry.Id)] + ' ' + Entry.Id.ToHex + #9 +
          QuotePath(Entry.Name) + NewLine
  else if IsUtf8(Item.Data) then
    Text := TextOf(Item.Data)
  else
    raise ReplaceError('object ' + OldId.ToHex + ' is not text');
  var Path := Repo.GitPath('REPLACE_EDITOBJ');
  Text := EditText(Repo, Path, Text);
  RemoveFile(Path);
  var Data := BytesOf(Text);
  try
    if IsTree then
    begin
      var Entries: TArray<TTreeEntry> := [];
      for var Line in Chomp(Text).Split([NewLine]) do
      begin
        if Line = '' then
          Continue;
        var Tab := Line.IndexOf(#9);
        var Words := Line.Substring(0, Tab).Split([' ']);
        if (Tab < 0) or (Length(Words) <> 3) then
          raise EPit.Create('input format error: ' + Line);
        var Entry := Default(TTreeEntry);
        Entry.Mode := OctalToInt(Words[0]);
        if not TOid.TryParse(Words[2], Entry.Id) then
          raise EPit.Create('input format error: ' + Line);
        Entry.Name := Line.Substring(Tab + 1);
        Entries := Entries + [Entry];
      end;
      SortTree(Entries);
      Data := BuildTree(Entries);
    end;
    case Item.Kind of
      TObjectKind.Tree: ParseTree(Data);
      TObjectKind.Commit:
      begin
        ParseCommit(OldId, Data);
        for var Line in ['author', 'committer'] do
          if not Text.Contains(#10 + Line + ' ') then
            raise EPit.CreateFmt(
              'missing%s: invalid format - expected ''%s'' line',
              [Line.Substring(0, 1).ToUpper + Line.Substring(1), Line]
            );
      end;
      TObjectKind.Tag:
        if ParseTag(Data).Target.IsZero then
          raise EPit.Create('missingObject: invalid format - expected ''object'' line');
    end;
  except
    on E: EPit do
    begin
      Note('error: object fails fsck: ' + E.Message);
      raise EPit.Create('refusing to create malformed object');
    end;
  end;
  var NewId := Repo.Objects.Write(Item.Kind, Data);
  if NewId = OldId then
    raise ReplaceError('new object is the same as the old one: ''' + OldId.ToHex + '''');
  PutReplacement(Repo, OldId, NewId, Force);
end;

function UsageError(const Text: string): EPit;
begin
  Result := EPit.Create(Text);
  Result.ExitCode := 129;
end;

function OptionOf(const Verb: string): string;
begin
  if Verb = 'convert-graft-file' then
    Result := '--' + Verb
  else
    Result := '-' + Verb[1];
end;

function RunReplace(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'l|list d|delete e|edit g|graft convert-graft-file f|force raw format='
  );
  var Repo := Context.Repo;
  var Names := Args.All;
  Result := 0;
  var Verbs: TArray<string> := [];
  for var Verb in ['list', 'delete', 'edit', 'graft', 'convert-graft-file'] do
    if Args.Has(Verb) then
      Verbs := Verbs + [Verb];
  if Length(Verbs) > 1 then
    raise EPit.CreateError(OptionOf(Verbs[0]) + ' is incompatible with ' + OptionOf(Verbs[1]), 129);
  var Verb := 'replace';
  if Length(Verbs) > 0 then
    Verb := Verbs[0]
  else if Length(Names) = 0 then
    Verb := 'list';
  if Args.Has('format') and (Verb <> 'list') then
    raise UsageError('--format cannot be used when not listing');
  // The names and kinds are those of the objects themselves
  Repo.Objects.IgnoresReplacements := True;
  case Verb of
    'list':
    begin
      if Length(Names) > 1 then
        raise UsageError('only one pattern can be given with -l');
      var Format := Args.Get('format', 'short');
      if (Format <> 'short') and (Format <> 'medium') and (Format <> 'long') then
        raise ReplaceError(
          'invalid replace format ''' + Format +
              '''' +
              #10'valid formats are ''short'', ''medium'' and ''long'''
        );
      for var Item in Repo.Refs.List(ReplaceBase) do
      begin
        var Name := Item.Name.Substring(Length(ReplaceBase));
        if (Length(Names) > 0) and not WildMatch(Names[0], Name, False) then
          Continue;
        var OldId: TOid;
        if Format = 'medium' then
          Name := Name + ' -> ' + Item.Id.ToHex
        else if (Format = 'long') and TOid.TryParse(Name, OldId) then
          Name := Name + ' (' + KindNames[KindOf(Repo, OldId)] + ') -> ' + Item.Id.ToHex + ' (' +
              KindNames[KindOf(Repo, Item.Id)] + ')';
        EmitLine(Name);
      end;
    end;
    'delete':
    begin
      if Length(Names) = 0 then
        raise UsageError('-d needs at least one argument');
      for var Name in Names do
      begin
        var Id: TOid;
        if not TryResolve(Repo, Name, Id) then
        begin
          Note('error: failed to resolve ''' + Name + ''' as a valid ref');
          Result := 1;
          Continue;
        end;
        var Known: TOid;
        if not Repo.Refs.TryRead(ReplaceBase + Id.ToHex, Known) then
        begin
          Note('error: replace ref ''' + Id.ToHex + ''' not found');
          Result := 1;
          Continue;
        end;
        Repo.Refs.DeleteFrom(ReplaceBase + Id.ToHex, Known);
        EmitLine('Deleted replace ref ''' + Id.ToHex + '''');
      end;
    end;
    'edit':
    begin
      if Length(Names) <> 1 then
        raise UsageError('-e needs exactly one argument');
      EditObject(Repo, Names[0], Args.Has('force'), Args.Has('raw'));
    end;
    'graft':
    begin
      if Length(Names) = 0 then
        raise UsageError('-g needs at least one argument');
      GraftCommit(Repo, Names[0], Copy(Names, 1, Length(Names)), Args.Has('force'), False);
    end;
    'convert-graft-file':
    begin
      if Length(Names) > 0 then
        raise UsageError('--convert-graft-file takes no argument');
      ConvertGrafts(Repo, Args.Has('force'));
    end;
  else
    if Length(Names) <> 2 then
      raise UsageError('bad number of arguments');
    var OldId := ObjectNamed(Repo, Names[0]);
    var NewId := ObjectNamed(Repo, Names[1]);
    if not Args.Has('force') and (KindOf(Repo, OldId) <> KindOf(Repo, NewId)) then
      raise ReplaceError(
        'Objects must be of the same type.'#10 + '''' + Names[0] +
            ''' points to a replaced object of type ''' + KindNames[KindOf(Repo, OldId)] +
            '''' + #10'while ''' + Names[1] +
            ''' points to a replacement object of type ''' + KindNames[KindOf(Repo, NewId)] +
            '''.'
      );
    PutReplacement(Repo, OldId, NewId, Args.Has('force'));
  end;
end;

procedure RegisterRefCommands;
begin
  RegisterCommand('refs', 'Check, change and convert the storage of references', RunRefs);
  RegisterCommand('symbolic-ref', 'Show and change symbolic references', RunSymbolicRef);
  RegisterCommand('show-ref', 'List references', RunShowRef);
  RegisterCommand('pack-refs', 'Put references into one file', RunPackRefs);
  RegisterCommand('replace', 'Let other objects stand in for some', RunReplace);
end;

end.
