unit Pit.Notes;

// Notes: texts kept beside objects, in a tree with the names of the objects as paths (git-notes).

interface

uses
  Pit.Base,
  Pit.Oid,
  Pit.Repo,
  System.Generics.Collections,
  System.SysUtils;

type
  // The notes of one reference
  TNotes = class(TRefObject)
  private
    FRepo: TRepo;
    FRef: string;
    FItems: TDictionary<TOid, TOid>;
    // Entries that are no notes, by their path
    FOther: TDictionary<string, TOid>;
    FTip: TOid;
    // The names were split into directories
    FHasFanout: Boolean;
    procedure Load(const Tree: TOid; const Prefix: string);
  public
    // Ref is a full name or the name of a commit
    constructor Create(const ARepo: TRepo; const ARef: string);
    destructor Destroy; override;
    // The object of the note, which is a blob
    function TryGet(const Id: TOid; out Note: TOid): Boolean;
    procedure Put(const Id, Note: TOid);
    procedure Remove(const Id: TOid);
    // The objects that have notes, in order
    function Ids: TArray<TOid>;
    function WriteTree: TOid;
    // Stores a commit and moves the reference to it
    procedure Save(const Message: string);
    property Tip: TOid read FTip;
  end;

// The reference that is changed: GIT_NOTES_REF, core.notesRef or refs/notes/commits
function NotesRef(const Repo: TRepo): string;
// `x` as `refs/notes/x`
function ExpandNotesRef(const Name: string): string;
// The references that `log` and `show` take notes from. With ShowDefault there is the one of
// NotesRef and those of notes.displayRef; Extra are the ones of `--notes=REF`.
function DisplayedNotesRefs(
  const Repo: TRepo;
  ShowDefault: Boolean;
  const Extra: TArray<string>
): TArray<string>;

type
  // Finds the notes of commits for `log` and the like
  TNotesReader = class(TRefObject)
  private
    FRepo: TRepo;
    FRefs: TArray<string>;
    FNotes: TArray<TNotes>;
  public
    constructor Create(const ARepo: TRepo; const Refs: TArray<string>);
    // As `log` shows them after a message: an empty line, `Notes:` and the indented text for each
    // reference. An empty string when there are none.
    function Describe(const Id: TOid): string;
    // Only the texts, as `%N` shows them
    function Plain(const Id: TOid): string;
  end;

procedure RegisterNotes;

implementation

uses
  Pit.Command,
  Pit.CommitPatch,
  Pit.Committing,
  Pit.Diff,
  Pit.Files,
  Pit.Format,
  Pit.History,
  Pit.Input,
  Pit.Merge,
  Pit.Objects,
  Pit.Output,
  Pit.Pack,
  Pit.Patch,
  Pit.Refs,
  Pit.Revisions,
  Pit.Wild,
  Puy.OS;

{ TNotes }

constructor TNotes.Create(const ARepo: TRepo; const ARef: string);
begin
  inherited Create;
  FRepo := ARepo;
  FRef := ARef;
  FItems := TDictionary<TOid, TOid>.Create;
  FOther := TDictionary<string, TOid>.Create;
  if TOid.TryParse(ARef, FTip) or ARepo.Refs.TryRead(ARef, FTip) then
    Load(ARepo.Objects.Peel(FTip, TObjectKind.Tree), '');
end;

destructor TNotes.Destroy;
begin
  FItems.Free;
  FOther.Free;
  inherited Destroy;
end;

procedure TNotes.Load(const Tree: TOid; const Prefix: string);
begin
  for var Entry in FRepo.Objects.ReadTree(Tree) do
  begin
    var Name := Prefix.Replace('/', '') + Entry.Name;
    var Id: TOid;
    if Entry.IsTree and (Length(Entry.Name) = 2) and IsHex(Entry.Name) then
    begin
      FHasFanout := True;
      Load(Entry.Id, Prefix + Entry.Name + '/');
    end
    else if not Entry.IsTree and TOid.TryParse(Name, Id) then
      FItems.AddOrSetValue(Id, Entry.Id)
    else
      FOther.AddOrSetValue(IntToOctal(Entry.Mode) + ' ' + Prefix + Entry.Name, Entry.Id);
  end;
end;

function TNotes.TryGet(const Id: TOid; out Note: TOid): Boolean;
begin
  Result := FItems.TryGetValue(Id, Note);
end;

procedure TNotes.Put(const Id, Note: TOid);
begin
  FItems.AddOrSetValue(Id, Note);
end;

procedure TNotes.Remove(const Id: TOid);
begin
  FItems.Remove(Id);
end;

function TNotes.Ids: TArray<TOid>;
begin
  var Names: TArray<string> := [];
  for var Id in FItems.Keys.ToArray do
    Names := Names + [Id.ToHex];
  TArray.Sort<string>(Names);
  SetLength(Result, Length(Names));
  for var I := 0 to High(Names) do
    Result[I] := TOid.Parse(Names[I]);
end;

function TNotes.WriteTree: TOid;
const
  // From about this number on directories make the changes smaller
  FanoutCount = 256;
begin
  var Top := TVec<TTreeEntry>.Create;
  var MakeItem: TFunc<Integer, string, TOid, TTreeEntry> :=
      function(Mode: Integer; Name: string; Id: TOid): TTreeEntry
      begin
        Result := Default(TTreeEntry);
        Result.Mode := Mode;
        Result.Name := Name;
        Result.Id := Id;
      end;
  var UseFanout := FItems.Count > FanoutCount;
  var Folder := TVec<TTreeEntry>.Create;
  var FolderName := '';
  var Finish: TProc :=
      procedure
      begin
        if Folder.Count > 0 then
          Top.Add(
            MakeItem(
              ModeTree,
              FolderName,
              FRepo.Objects.Write(TObjectKind.Tree, BuildTree(Folder.ToArray))
            )
          );
        Folder.Clear;
      end;
  for var Id in Ids do
  begin
    var Name := Id.ToHex;
    if not UseFanout then
    begin
      Top.Add(MakeItem(ModeFile, Name, FItems[Id]));
      Continue;
    end;
    if Name.Substring(0, 2) <> FolderName then
      Finish();
    FolderName := Name.Substring(0, 2);
    Folder.Add(MakeItem(ModeFile, Name.Substring(2), FItems[Id]));
  end;
  Finish();
  for var Key in FOther.Keys.ToArray do
  begin
    var Space := Key.IndexOf(' ');
    var Path := Key.Substring(Space + 1);
    if not Path.Contains('/') then
      Top.Add(MakeItem(OctalToInt(Key.Substring(0, Space)), Path, FOther[Key]));
  end;
  var Entries := Top.ToArray;
  SortTree(Entries);
  Result := FRepo.Objects.Write(TObjectKind.Tree, BuildTree(Entries));
end;

procedure TNotes.Save(const Message: string);
begin
  var Parents: TArray<TOid> := [];
  if not FTip.IsZero then
    Parents := [FTip];
  var Data := BuildCommit(
    WriteTree,
    Parents,
    FRepo.AuthorIdent,
    FRepo.CommitterIdent,
    Message + NewLine
  );
  var Id := FRepo.Objects.Write(TObjectKind.Commit, Data);
  FRepo.Refs.UpdateFrom(FRef, FTip, Id, 'notes: ' + Message);
  FTip := Id;
end;

{ References }

function ExpandNotesRef(const Name: string): string;
begin
  if Name.StartsWith('refs/notes/') then
    Result := Name
  else if Name.StartsWith('notes/') then
    Result := 'refs/' + Name
  else
    Result := 'refs/notes/' + Name;
end;

function NotesRef(const Repo: TRepo): string;
begin
  Result := EnvVar('GIT_NOTES_REF');
  if Result = '' then
    Result := Repo.Config.Get('core.notesref', 'refs/notes/commits');
end;

function DisplayedNotesRefs(
  const Repo: TRepo;
  ShowDefault: Boolean;
  const Extra: TArray<string>
): TArray<string>;
begin
  Result := [];
  var Patterns: TArray<string> := [];
  if ShowDefault then
  begin
    Patterns := [NotesRef(Repo)];
    if EnvVar('GIT_NOTES_DISPLAY_REF') <> '' then
      Patterns := Patterns + EnvVar('GIT_NOTES_DISPLAY_REF').Split([':'])
    else
      Patterns := Patterns + Repo.Config.GetAll('notes.displayref');
  end;
  for var Name in Extra do
    Patterns := Patterns + [ExpandNotesRef(Name)];
  for var Pattern in Patterns do
  begin
    var Found: TArray<string> := [Pattern];
    if HasWildcards(Pattern) then
    begin
      Found := [];
      for var Item in Repo.Refs.List('refs/') do
        if WildMatch(Pattern, Item.Name, False) then
          Found := Found + [Item.Name];
    end;
    for var Name in Found do
      if (Name <> '') and not TArray.Contains<string>(Result, Name) then
        Result := Result + [Name];
  end;
end;

{ TNotesReader }

constructor TNotesReader.Create(const ARepo: TRepo; const Refs: TArray<string>);
begin
  inherited Create;
  FRepo := ARepo;
  FRefs := Refs;
  for var Name in Refs do
    FNotes := FNotes + [TNotes.Create(ARepo, Name)];
end;

function TNotesReader.Describe(const Id: TOid): string;
begin
  Result := '';
  for var I := 0 to High(FRefs) do
  begin
    var Note: TOid;
    if not FNotes[I].TryGet(Id, Note) then
      Continue;
    var Text := TextOf(FRepo.Objects.ReadBlob(Note));
    if Text = '' then
      Continue;
    var Title := 'Notes';
    if FRefs[I] <> 'refs/notes/commits' then
    begin
      Title := FRefs[I];
      if Title.StartsWith('refs/notes/') then
        Title := Title.Substring(11)
      else if Title.StartsWith('refs/') then
        Title := Title.Substring(5);
      Title := 'Notes (' + Title + ')';
    end;
    Result := Result + NewLine + Title + ':' + NewLine + IndentText(Text, '    ');
  end;
end;

function TNotesReader.Plain(const Id: TOid): string;
begin
  Result := '';
  for var Item in FNotes do
  begin
    var Note: TOid;
    if not Item.TryGet(Id, Note) then
      Continue;
    var Text := TextOf(FRepo.Objects.ReadBlob(Note));
    if (Text <> '') and not Text.EndsWith(NewLine) then
      Text := Text + NewLine;
    Result := Result + Text;
  end;
end;

{ The command }

const
  WorkFolder = 'NOTES_MERGE_WORKTREE';
  PartialRef = 'NOTES_MERGE_PARTIAL';
  TargetRef = 'NOTES_MERGE_REF';

function ObjectOf(const Repo: TRepo; const Name: string): TOid;
begin
  if not TryResolve(Repo, Name, Result) then
    raise EPit.CreateFmt('failed to resolve ''%s'' as a valid ref.', [Name]);
end;

function ObjectAt(const Repo: TRepo; const Names: TArray<string>): TOid;
begin
  if Length(Names) > 1 then
    raise EPit.CreateError('too many arguments', 129);
  if Length(Names) = 1 then
    Result := ObjectOf(Repo, Names[0])
  else
    Result := ObjectOf(Repo, 'HEAD');
end;

// What the comments in the editor say about the object
function AboutObject(const Repo: TRepo; const Id: TOid): string;
begin
  Result := NewLine + 'Write/edit the notes for the following object:' + NewLine + NewLine;
  var Item := Repo.Objects.Read(Id);
  if Item.Kind = TObjectKind.Commit then
  begin
    var Commit := Repo.Objects.ReadCommit(Id);
    Result := Result + TCommitFormat.Create(Repo, 'medium', False, False, False).Show(Commit);
    var Options := TShowOptions.Default;
    Options.Stat := True;
    var Text := '';
    if Length(Commit.Parents) < 2 then
      Text := TextOf(
        ChangesText(Repo, ChangesOf(Repo, Commit, nil, Options.RenameScore), Options)
      );
    if Text <> '' then
      Result := Result + NewLine + Text;
  end
  else if Item.Kind <> TObjectKind.Tree then
    Result := Result + TextOf(Item.Data);
  Result := NewLine + Result;
  var Lines := Chomp(Result).Split([NewLine]);
  for var I := 1 to High(Lines) do
    if Lines[I] = '' then
      Lines[I] := '#'
    else
      Lines[I] := '# ' + Lines[I];
  Result := string.Join(NewLine, Lines) + NewLine;
end;

procedure SetNote(
  const Repo: TRepo;
  const Notes: TNotes;
  const Id: TOid;
  const Text, Verb: string;
  AllowEmpty: Boolean
);
begin
  if (Text = '') and not AllowEmpty then
  begin
    Note('Removing note for object ' + Id.ToHex);
    var Old: TOid;
    if Notes.TryGet(Id, Old) then
    begin
      Notes.Remove(Id);
      Notes.Save('Notes removed by ''git notes ' + Verb + '''');
    end;
    Exit;
  end;
  Notes.Put(Id, Repo.Objects.Write(TObjectKind.Blob, BytesOf(Text)));
  Notes.Save('Notes added by ''git notes ' + Verb + '''');
end;

// `add`, `append` and `edit`
function ChangeNote(
  const Context: TContext;
  const Arguments: TArray<string>;
  const Verb: string
): Integer;
const
  // Told apart from text in the list of parts
  EditMark = #1;
begin
  // The parts are joined in the order they are given in
  var Rest: TArray<string> := [];
  var Parts: TArray<string> := [];
  var Separator: string := NewLine;
  var HasSeparator := True;
  var ReusesBlob := '';
  var Edits := False;
  var Repo := Context.Repo;
  var I := 0;
  while I < Length(Arguments) do
  begin
    var Text := Arguments[I];
    Inc(I);
    if Text = '--' then
    begin
      Rest := Rest + Copy(Arguments, I - 1, Length(Arguments));
      Break;
    end;
    if (Text = '--separator') or Text.StartsWith('--separator=') then
    begin
      Separator := NewLine;
      HasSeparator := True;
      if Text.Contains('=') then
        Separator := Text.Substring(12);
      if not Separator.EndsWith(NewLine) then
        Separator := Separator + NewLine;
      Continue;
    end;
    if Text = '--no-separator' then
    begin
      HasSeparator := False;
      Continue;
    end;
    var Kind := '';
    var Value := '';
    var HasValue := False;
    for var Pair in [
      'm|message',
      'F|file',
      'C|reuse-message',
      'c|reedit-message'
    ] do
    begin
      var Long := '--' + Pair.Substring(2);
      if Text.StartsWith('-' + Pair[1]) then
      begin
        Kind := Pair[1];
        Value := Text.Substring(2);
        HasValue := Value <> '';
      end
      else if (Text = Long) or Text.StartsWith(Long + '=') then
      begin
        Kind := Pair[1];
        HasValue := Text <> Long;
        Value := Text.Substring(Length(Long) + 1);
      end;
    end;
    if Kind = '' then
    begin
      Rest := Rest + [Text];
      Continue;
    end;
    if not HasValue then
    begin
      if I >= Length(Arguments) then
        raise EPit.CreateError('switch `' + Kind + ''' requires a value', 129);
      Value := Arguments[I];
      Inc(I);
    end;
    case Kind of
      'm':
        if Value <> '' then
          Parts := Parts + [Value];
      'F':
        if Value = '-' then
          Parts := Parts + [TextOf(ReadInput)]
        else
        begin
          if not StateOf(Context.FullPath(Value)).Exists then
            raise EPit.CreateFmt(
              'could not open or read ''%s'': No such file or directory',
              [Value]
            );
          Parts := Parts + [TextOf(ReadFile(Context.FullPath(Value)))];
        end;
    else
      var Id := ObjectOf(Repo, Value);
      var Item := Repo.Objects.Read(Id);
      if Item.Kind <> TObjectKind.Blob then
        raise EPit.CreateFmt(
          'cannot read note data from non-blob object ''%s''.',
          [Value]
        );
      Parts := Parts + [TextOf(Item.Data)];
      ReusesBlob := Value;
      Edits := Edits or (Kind = 'c');
    end;
  end;
  var Args := TArgs.Create(Rest, 'f|force allow-empty stripspace no-stripspace');
  var Id := ObjectAt(Repo, Args.All);
  var Notes := TNotes.Create(Repo, NotesRef(Repo));
  var OldNote: TOid;
  var HasOld := Notes.TryGet(Id, OldNote);
  var OldText := '';
  if HasOld then
    OldText := TextOf(Repo.Objects.ReadBlob(OldNote));
  var Given := Length(Parts) > 0;
  var Action := Verb;
  if (Verb = 'add') and HasOld then
  begin
    if not Args.Has('force') then
    begin
      if Given then
        raise EPit.CreateError(
          'Cannot add notes. Found existing notes for object ' + Id.ToHex +
              '. Use ''-f'' to overwrite existing notes'
        );
      Action := 'edit';
    end
    else
      Note('Overwriting existing notes for object ' + Id.ToHex);
  end;
  var Strip := not Args.Has('no-stripspace') and ((ReusesBlob = '') or Args.Has('stripspace'));
  var Text := '';
  for var J := 0 to High(Parts) do
  begin
    var Part := Parts[J];
    if (J > 0) and HasSeparator then
    begin
      if not Text.EndsWith(NewLine) then
        Text := Text + NewLine;
      Text := Text + Separator;
    end;
    Text := Text + Part;
    if Strip and not Text.EndsWith(NewLine) then
      Text := Text + NewLine;
  end;
  if Strip then
    Text := CleanMessage(Text);
  if not Given or Edits then
  begin
    if not Given and (Verb <> 'append') then
      Text := OldText;
    Text := CleanMessage(
      EditText(Repo, Repo.GitPath('NOTES_EDITMSG'), Text + AboutObject(Repo, Id)),
      True
    );
    RemoveFile(Repo.GitPath('NOTES_EDITMSG'));
  end;
  if (Verb = 'append') and HasOld then
  begin
    if Text = '' then
      Text := OldText
    else if OldText <> '' then
    begin
      if not OldText.EndsWith(NewLine) then
        OldText := OldText + NewLine;
      if HasSeparator then
        OldText := OldText + Separator;
      Text := OldText + Text;
    end;
  end;
  SetNote(Repo, Notes, Id, Text, Action, Args.Has('allow-empty'));
  Result := 0;
end;

function CopyNotes(const Context: TContext; const Arguments: TArray<string>): Integer;
begin
  var Args := TArgs.Create(Arguments, 'f|force stdin for-rewrite=');
  var Repo := Context.Repo;
  var Notes := TNotes.Create(Repo, NotesRef(Repo));
  Result := 0;
  if Args.Has('stdin') or Args.Has('for-rewrite') then
  begin
    var Changed := False;
    for var Line in InputLines do
    begin
      var Words := Line.Split([' ']);
      if Length(Words) < 2 then
        raise EPit.CreateFmt('malformed input line: ''%s''.', [Line]);
      var Source := ObjectOf(Repo, Words[0]);
      var Target := ObjectOf(Repo, Words[1]);
      var Item: TOid;
      var Old: TOid;
      if Notes.TryGet(Target, Old) and not Args.Has('force') then
      begin
        Note('error: failed to copy notes from ''' + Words[0] + ''' to ''' + Words[1] + '''');
        Result := 1;
        Continue;
      end;
      if Notes.TryGet(Source, Item) then
        Notes.Put(Target, Item)
      else
        Notes.Remove(Target);
      Changed := True;
    end;
    if Changed then
      Notes.Save('Notes added by ''git notes copy''');
    Exit;
  end;
  var Names := Args.All;
  if Length(Names) = 0 then
    raise EPit.CreateError('too few arguments', 129);
  if Length(Names) > 2 then
    raise EPit.CreateError('too many arguments', 129);
  var Source := ObjectOf(Repo, Names[0]);
  var Target := ObjectAt(Repo, Copy(Names, 1, 1));
  var Item: TOid;
  var Old: TOid;
  if Notes.TryGet(Target, Old) then
  begin
    if not Args.Has('force') then
      raise EPit.CreateError(
        'Cannot copy notes. Found existing notes for object ' + Target.ToHex +
            '. Use ''-f'' to overwrite existing notes'
      );
    Note('Overwriting existing notes for object ' + Target.ToHex);
  end;
  if not Notes.TryGet(Source, Item) then
    raise EPit.CreateError(
      'missing notes on source object ' + Source.ToHex + '. Cannot copy.'
    );
  Notes.Put(Target, Item);
  Notes.Save('Notes added by ''git notes copy''');
end;

function RemoveNotes(const Context: TContext; const Arguments: TArray<string>): Integer;
begin
  var Args := TArgs.Create(Arguments, 'ignore-missing stdin');
  var Repo := Context.Repo;
  var Notes := TNotes.Create(Repo, NotesRef(Repo));
  var Names := Args.All;
  if Args.Has('stdin') then
    for var Line in InputLines do
      Names := Names + [Line.TrimRight]
  else if Length(Names) = 0 then
    Names := ['HEAD'];
  Result := 0;
  for var Name in Names do
  begin
    var Id := ObjectOf(Repo, Name);
    var Item: TOid;
    if Notes.TryGet(Id, Item) then
      Note('Removing note for object ' + Name)
    else
    begin
      Note('Object ' + Name + ' has no note');
      if not Args.Has('ignore-missing') then
        Result := 1;
    end;
    Notes.Remove(Id);
  end;
  if (Result = 0) and (Length(Names) > 0) and
      (Notes.Tip.IsZero or
      (Repo.Objects.Peel(Notes.Tip, TObjectKind.Tree) <> Notes.WriteTree)) then
    Notes.Save('Notes removed by ''git notes remove''');
end;

function PruneNotes(const Context: TContext; const Arguments: TArray<string>): Integer;
begin
  var Args := TArgs.Create(Arguments, 'n|dry-run v|verbose');
  var Repo := Context.Repo;
  var Notes := TNotes.Create(Repo, NotesRef(Repo));
  var Removed := False;
  for var Id in Notes.Ids do
    if not Repo.Objects.Exists(Id) then
    begin
      if Args.Has('dry-run') or Args.Has('verbose') then
        EmitLine(Id.ToHex);
      Notes.Remove(Id);
      Removed := True;
    end;
  if Removed and not Args.Has('dry-run') then
    Notes.Save('Notes removed by ''git notes prune''');
  Result := 0;
end;

{ notes merge }

procedure EndMerge(const Repo: TRepo);
begin
  for var Name in [PartialRef, TargetRef] do
    RemoveFile(Repo.GitPath(Name));
  // The directory itself stays
  if IsDirectory(Repo.GitPath(WorkFolder)) then
    for var Entry in TFileSystem.Host.ListDirectory(Repo.GitPath(WorkFolder)) do
      RemoveFile(Repo.GitPath(WorkFolder + '/' + Entry.Name));
end;

function CommitMerge(const Repo: TRepo): Integer;
begin
  var Partial: TOid;
  if not IsFile(Repo.GitPath(PartialRef)) or
      not TOid.TryParse(ReadText(Repo.GitPath(PartialRef)).Trim, Partial) then
    raise EPit.Create('failed to read ref NOTES_MERGE_PARTIAL');
  var Commit := Repo.Objects.ReadCommit(Partial);
  var Notes := TNotes.Create(Repo, Partial.ToHex);
  for var Entry in TFileSystem.Host.ListDirectory(Repo.GitPath(WorkFolder)) do
  begin
    var Id: TOid;
    if TOid.TryParse(Entry.Name, Id) then
      Notes.Put(
        Id,
        Repo.Objects.Write(
          TObjectKind.Blob,
          ReadFile(Repo.GitPath(WorkFolder + '/' + Entry.Name))
        )
      );
  end;
  var Target := ReadText(Repo.GitPath(TargetRef)).Trim;
  if Target.StartsWith('ref: ') then
    Target := Target.Substring(5);
  var Data := BuildCommit(
    Notes.WriteTree,
    Commit.Parents,
    Commit.Author,
    Repo.CommitterIdent,
    Commit.Message
  );
  var Id := Repo.Objects.Write(TObjectKind.Commit, Data);
  Repo.Refs.UpdateFrom(Target, Commit.FirstParent, Id, 'notes: ' + Commit.Subject);
  EndMerge(Repo);
  Result := 0;
end;

function MergeNotes(const Context: TContext; const Arguments: TArray<string>): Integer;
begin
  var Args := TArgs.Create(Arguments, 'v|verbose q|quiet s|strategy= commit abort');
  var Repo := Context.Repo;
  if Args.Has('abort') then
  begin
    EndMerge(Repo);
    Exit(0);
  end;
  if Args.Has('commit') then
    Exit(CommitMerge(Repo));
  if Length(Args.All) <> 1 then
    raise EPit.CreateError('must specify a notes ref to merge', 129);
  var Local := NotesRef(Repo);
  var Remote := ExpandNotesRef(Args.All[0]);
  var Strategy := Args.Get('strategy');
  if Strategy = '' then
    Strategy := Repo.Config.Get(
      'notes.' + Local.Substring(11) + '.mergestrategy',
      Repo.Config.Get('notes.mergestrategy', 'manual')
    );
  case Strategy of
    'manual', 'ours', 'theirs', 'union', 'cat_sort_uniq': ;
  else
    raise EPit.CreateError('unknown -s/--strategy: ' + Strategy, 129);
  end;
  var Show: TProc<string> :=
      procedure(Text: string)
      begin
        if not Args.Has('quiet') then
          EmitLine(Text);
      end;
  var OursId: TOid;
  var TheirsId: TOid;
  if not Repo.Refs.TryRead(Remote, TheirsId) then
    // Nothing to merge
    Exit(0);
  var Log := 'notes: Merged notes from ' + Remote + ' into ' + Local;
  if not Repo.Refs.TryRead(Local, OursId) then
  begin
    Repo.Refs.UpdateFrom(Local, TOid.Zero, TheirsId, Log);
    Exit(0);
  end;
  var Bases := MergeBases(Repo.Objects, OursId, TheirsId);
  var BaseId := TOid.Zero;
  if Length(Bases) > 0 then
    BaseId := Bases[0];
  if BaseId = TheirsId then
  begin
    Show('Already up to date.');
    Exit(0);
  end;
  if BaseId = OursId then
  begin
    Show('Fast-forward');
    Repo.Refs.UpdateFrom(Local, OursId, TheirsId, Log);
    Exit(0);
  end;
  var Ours := TNotes.Create(Repo, OursId.ToHex);
  var Theirs := TNotes.Create(Repo, TheirsId.ToHex);
  var Base := TNotes.Create(Repo, EmptyTree.ToHex);
  if not BaseId.IsZero then
    Base := TNotes.Create(Repo, BaseId.ToHex);
  var Merged := TNotes.Create(Repo, OursId.ToHex);
  // What theirs has changed
  var Names := TDictionary<TOid, Boolean>.Create;
  var Conflicts: TArray<TOid> := [];
  try
    for var Id in Base.Ids + Theirs.Ids do
      Names.AddOrSetValue(Id, True);
    var Sorted: TArray<string> := [];
    for var Id in Names.Keys.ToArray do
      Sorted := Sorted + [Id.ToHex];
    TArray.Sort<string>(Sorted);
    for var Hex in Sorted do
    begin
      var Id := TOid.Parse(Hex);
      var A := TOid.Zero;
      var B := TOid.Zero;
      var O := TOid.Zero;
      if not Base.TryGet(Id, O) then
        O := TOid.Zero;
      if not Ours.TryGet(Id, A) then
        A := TOid.Zero;
      if not Theirs.TryGet(Id, B) then
        B := TOid.Zero;
      if (B = O) or (A = B) then
        Continue;
      if A = O then
      begin
        if B.IsZero then
          Merged.Remove(Id)
        else
          Merged.Put(Id, B);
        Continue;
      end;
      var TextFrom: TFunc<TOid, string> :=
          function(Note: TOid): string
          begin
            Result := '';
            if not Note.IsZero then
              Result := TextOf(Repo.Objects.ReadBlob(Note));
          end;
      case Strategy of
        'ours': Show('Using local notes for ' + Hex);
        'theirs':
        begin
          Show('Using remote notes for ' + Hex);
          if B.IsZero then
            Merged.Remove(Id)
          else
            Merged.Put(Id, B);
        end;
        'union':
        begin
          Show('Concatenating local and remote notes for ' + Hex);
          var Text := TextFrom(A);
          if (Text <> '') and not B.IsZero then
            Text := Chomp(Text) + NewLine + NewLine;
          Merged.Put(Id, Repo.Objects.Write(TObjectKind.Blob, BytesOf(Text + TextFrom(B))));
        end;
        'cat_sort_uniq':
        begin
          Show('Concatenating unique lines in local and remote notes for ' + Hex);
          if A.IsZero or B.IsZero then
          begin
            // The one that is there stays as it is
            if A.IsZero then
              Merged.Put(Id, B);
            Continue;
          end;
          var Lines: TArray<string> := [];
          if TextFrom(A) <> '' then
            Lines := Chomp(TextFrom(A)).Split([NewLine]);
          if TextFrom(B) <> '' then
            Lines := Lines + Chomp(TextFrom(B)).Split([NewLine]);
          TArray.Sort<string>(Lines);
          var Text := '';
          for var I := 0 to High(Lines) do
            if (Lines[I] <> '') and ((I = 0) or (Lines[I] <> Lines[I - 1])) then
              Text := Text + Lines[I] + NewLine;
          Merged.Put(Id, Repo.Objects.Write(TObjectKind.Blob, BytesOf(Text)));
        end;
      else
        if (Length(Conflicts) = 0) and IsFile(Repo.GitPath(PartialRef)) then
        begin
          Show('Auto-merging notes for ' + Hex);
          raise EPit.Create(
            'You have not concluded your previous notes merge (.git/NOTES_MERGE_* exists).'#10 +
                'Please, use ''git notes merge --commit'' or ''git notes merge --abort'' to ' +
                'commit/abort the previous merge before you start a new notes merge.'
          );
        end;
        MakeDirectories(Repo.GitPath(WorkFolder));
        Show('Auto-merging notes for ' + Hex);
        var Contents: TBytes := [];
        if A.IsZero or B.IsZero then
        begin
          var Gone := Local;
          var Left := Remote;
          Contents := BytesOf(TextFrom(B));
          if B.IsZero then
          begin
            Gone := Remote;
            Left := Local;
            Contents := BytesOf(TextFrom(A));
          end;
          Show(
            'CONFLICT (delete/modify): Notes for object ' + Hex + ' deleted in ' + Gone +
                ' and modified in ' + Left + '. Version from ' + Left + ' left in tree.'
          );
        end
        else
        begin
          var Reason := 'content';
          if O.IsZero then
            Reason := 'add/add';
          var Settings := Default(TMergeOptions);
          Settings.Labels.Ours := Local;
          Settings.Labels.Theirs := Remote;
          var Outcome := MergeTexts(
            BytesOf(TextFrom(O)),
            BytesOf(TextFrom(A)),
            BytesOf(TextFrom(B)),
            Settings
          );
          Contents := Outcome.Contents;
          if Outcome.Conflicts = 0 then
          begin
            Merged.Put(Id, Repo.Objects.Write(TObjectKind.Blob, Contents));
            Continue;
          end;
          Show('CONFLICT (' + Reason + '): Merge conflict in notes for object ' + Hex);
        end;
        WriteFile(Repo.GitPath(WorkFolder + '/' + Hex), Contents);
        Merged.Remove(Id);
        Conflicts := Conflicts + [Id];
      end;
    end;
  finally
    Names.Free;
  end;
  var Message := 'Merged notes from ' + Remote + ' into ' + Local;
  if Length(Conflicts) > 0 then
  begin
    Message := Message + NewLine + NewLine + 'Conflicts:' + NewLine;
    for var Id in Conflicts do
      Message := Message + #9 + Id.ToHex + NewLine;
  end;
  var Id := Repo.Objects.Write(
    TObjectKind.Commit,
    BuildCommit(
      Merged.WriteTree,
      [OursId, TheirsId],
      Repo.AuthorIdent,
      Repo.CommitterIdent,
      Message
    )
  );
  if Length(Conflicts) = 0 then
  begin
    Repo.Refs.UpdateFrom(Local, OursId, Id, Log);
    Exit(0);
  end;
  WriteText(Repo.GitPath(PartialRef), Id.ToHex + NewLine);
  WriteText(Repo.GitPath(TargetRef), 'ref: ' + Local + NewLine);
  Note(
    'Automatic notes merge failed. Fix conflicts in ' + '.git/' + WorkFolder +
        ' and commit the result with ''git notes merge --commit'', or abort the merge with ' +
        '''git notes merge --abort''.'
  );
  Result := 1;
end;

function RunNotes(const Context: TContext): Integer;
begin
  var Arguments := Context.Arguments;
  var Repo := Context.Repo;
  // `--ref` goes before the verb
  while (Length(Arguments) > 0) and Arguments[0].StartsWith('--ref') do
  begin
    var Name := '';
    if Arguments[0].StartsWith('--ref=') then
    begin
      Name := Arguments[0].Substring(6);
      Arguments := Copy(Arguments, 1, Length(Arguments));
    end
    else if (Arguments[0] = '--ref') and (Length(Arguments) > 1) then
    begin
      Name := Arguments[1];
      Arguments := Copy(Arguments, 2, Length(Arguments));
    end
    else
      raise EPit.CreateError('option `ref'' requires a value', 129);
    SetEnvironmentVariable('GIT_NOTES_REF', ExpandNotesRef(Name));
  end;
  var Verb := 'list';
  if Length(Arguments) > 0 then
  begin
    Verb := Arguments[0];
    Arguments := Copy(Arguments, 1, Length(Arguments));
  end;
  Result := 0;
  if not NotesRef(Repo).StartsWith('refs/notes/') then
    case Verb of
      'add', 'copy', 'append', 'edit', 'merge', 'remove', 'prune':
        raise EPit.CreateFmt(
          'refusing to %s notes in %s (outside of refs/notes/)',
          [Verb, NotesRef(Repo)]
        );
    end;
  case Verb of
    'add', 'append', 'edit': Result := ChangeNote(Context, Arguments, Verb);
    'copy': Result := CopyNotes(Context, Arguments);
    'remove': Result := RemoveNotes(Context, Arguments);
    'prune': Result := PruneNotes(Context, Arguments);
    'merge': Result := MergeNotes(Context, Arguments);
    'get-ref': EmitLine(NotesRef(Repo));
    'show', 'list':
    begin
      var Args := TArgs.Create(Arguments, '');
      var Notes := TNotes.Create(Repo, NotesRef(Repo));
      if (Verb = 'list') and (Length(Args.All) = 0) then
      begin
        for var Id in Notes.Ids do
        begin
          var Item: TOid;
          if Notes.TryGet(Id, Item) then
            EmitLine(Item.ToHex + ' ' + Id.ToHex);
        end;
        Exit;
      end;
      var Id := ObjectAt(Repo, Args.All);
      var Item: TOid;
      if not Notes.TryGet(Id, Item) then
        raise EPit.CreateError('no note found for object ' + Id.ToHex + '.');
      if Verb = 'list' then
        EmitLine(Item.ToHex)
      else
        EmitBytes(Repo.Objects.Read(Item).Data);
    end;
  else
    raise EPit.CreateError('unknown subcommand: `' + Verb + '''', 129);
  end;
end;

procedure RegisterNotes;
begin
  RegisterCommand('notes', 'Add texts to objects without changing them', RunNotes);
end;

end.
