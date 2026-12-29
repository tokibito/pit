unit Pit.ObjectCommands;

// Commands that answer questions one after another over their standard input: cat-file --batch and
// update-ref --stdin.

interface

procedure RegisterObjectCommands;

implementation

uses
  Pit.Base,
  Pit.Command,
  Pit.Convert,
  Pit.Drivers,
  Pit.Files,
  Pit.Input,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.PatchText,
  Pit.Refs,
  Pit.Repo,
  Pit.Revisions,
  System.Generics.Collections,
  System.SysUtils;

{ cat-file }

type
  // What `--filters` and `--textconv` do with contents
  TBlobView = (Stored, Filtered, AsText);

// The contents as they would be in the work tree, or as the program of `diff` shows them
function ViewedBlob(
  const Repo: TRepo;
  const Path: string;
  const Id: TOid;
  View: TBlobView
): TBytes;
begin
  Result := Repo.Objects.ReadBlob(Id);
  if View = TBlobView.AsText then
    Result := ConvertToText(Repo, DiffDriverOf(Repo, Path), Result, Id)
  else if View = TBlobView.Filtered then
    Result := ConverterOf(Repo).ToWork(Path, Result, Id);
end;

// Every object once, in the order of the names
function AllObjects(const Objects: TObjectStore): TArray<TOid>;
begin
  var Names := THashSet<string>.Create;
  try
    for var Id in Objects.LooseIds do
      Names.Add(Id.ToHex);
    for var Pack in Objects.Packs do
      for var I := 0 to Pack.Count - 1 do
        Names.Add(Pack.IdAt(I).ToHex);
    var Sorted := Names.ToArray;
    TArray.Sort<string>(Sorted);
    SetLength(Result, Length(Sorted));
    for var I := 0 to High(Sorted) do
      Result[I] := TOid.Parse(Sorted[I]);
  finally
    Names.Free;
  end;
end;

type
  TBatch = class(TRefObject)
  private
    FRepo: TRepo;
    FParts: TArray<string>;
    // The rest of a line belongs to %(rest)
    FSplits: Boolean;
  public
    View: TBlobView;
    IsBuffered: Boolean;
    constructor Create(const ARepo: TRepo; const Format: string);
    procedure Show(const Line: string; WithContents: Boolean);
    procedure ShowId(const Id: TOid; const Rest: string; WithContents: Boolean);
    procedure Answered;
  end;

constructor TBatch.Create(const ARepo: TRepo; const Format: string);
begin
  inherited Create;
  FRepo := ARepo;
  var Template := Format;
  if Template = '' then
    Template := '%(objectname) %(objecttype) %(objectsize)';
  // Literal text and names of fields take turns
  var Text := '';
  var I := 1;
  while I <= Length(Template) do
  begin
    if (Template[I] = '%') and (I < Length(Template)) then
      if Template[I + 1] = '%' then
      begin
        Text := Text + '%';
        Inc(I, 2);
        Continue;
      end
      else if Template[I + 1] = '(' then
      begin
        var Close := Template.IndexOf(')', I) + 1;
        if Close = 0 then
          raise EPit.CreateFmt(
            'format element ''%s'' does not end in '')''',
            [Copy(Template, I, Length(Template))]
          );
        var Name := Copy(Template, I + 2, Close - I - 2);
        case Name of
          'objectname', 'objecttype', 'objectsize', 'objectsize:disk', 'deltabase': ;
          'rest': FSplits := True;
        else
          raise EPit.CreateFmt('unknown format element: %s', [Name]);
        end;
        FParts := FParts + [Text, Name];
        Text := '';
        I := Close + 1;
        Continue;
      end;
    Text := Text + Template[I];
    Inc(I);
  end;
  FParts := FParts + [Text];
end;

procedure TBatch.Answered;
begin
  // Whoever asks waits for the answer
  if not IsBuffered then
    FlushOutput;
end;

procedure TBatch.ShowId(const Id: TOid; const Rest: string; WithContents: Boolean);
begin
  var Kind: TObjectKind;
  var Size: Integer;
  FRepo.Objects.TryHead(Id, Kind, Size);
  var Text := '';
  for var I := 0 to High(FParts) do
    if not Odd(I) then
      Text := Text + FParts[I]
    else
      case FParts[I] of
        'objectname': Text := Text + Id.ToHex;
        'objecttype': Text := Text + KindNames[Kind];
        'objectsize': Text := Text + Size.ToString;
        'objectsize:disk': Text := Text + FRepo.Objects.DiskSize(Id).ToString;
        'deltabase': Text := Text + FRepo.Objects.DeltaBase(Id).ToHex;
      else
        Text := Text + Rest;
      end;
  EmitLine(Text);
  if WithContents then
  begin
    if (View <> TBlobView.Stored) and (Kind = TObjectKind.Blob) then
    begin
      if Rest = '' then
        raise EPit.CreateFmt('missing path for ''%s''', [Id.ToHex]);
      EmitBytes(ViewedBlob(FRepo, Rest, Id, View));
    end
    else
      EmitBytes(FRepo.Objects.Read(Id).Data);
    EmitLine('');
  end;
end;

procedure TBatch.Show(const Line: string; WithContents: Boolean);
begin
  var Name := Line;
  var Rest := '';
  if FSplits or (View <> TBlobView.Stored) then
  begin
    var Space := Line.IndexOfAny([' ', #9]);
    if Space >= 0 then
    begin
      Name := Line.Substring(0, Space);
      Rest := Line.Substring(Space).TrimLeft;
    end;
  end;
  var Id: TOid;
  var Kind: TObjectKind;
  var Size: Integer;
  var IsFound := False;
  try
    IsFound := TryResolve(FRepo, Name, Id) and FRepo.Objects.TryHead(Id, Kind, Size);
  except
    on E: EPit do
    begin
      if not E.Message.Contains('ambiguous') then
        raise;
      EmitLine(Name + ' ambiguous');
      Answered;
      Exit;
    end;
  end;
  if IsFound then
    ShowId(Id, Rest, WithContents)
  else
    EmitLine(Name + ' missing');
  Answered;
end;

procedure RunBatchCommands(const Batch: TBatch; WithZeros: Boolean);
begin
  var Pending: TArray<string> := [];
  var Answer: TProc<string> :=
      procedure(Line: string)
      begin
        var Space := Line.IndexOf(' ');
        Batch.Show(Line.Substring(Space + 1), Line.StartsWith('contents '));
      end;
  var Line: string;
  while ReadInputItem(WithZeros, Line) do
  begin
    if Line = '' then
      raise EPit.Create('empty command in input');
    if Line.StartsWith(' ') or Line.StartsWith(#9) then
      raise EPit.CreateFmt('whitespace before command: ''%s''', [Line]);
    if Line = 'flush' then
    begin
      if not Batch.IsBuffered then
        raise EPit.Create('flush is only for --buffer mode');
      for var Item in Pending do
        Answer(Item);
      Pending := [];
      FlushOutput;
      Continue;
    end;
    if not Line.StartsWith('info ') and not Line.StartsWith('contents ') then
    begin
      var Word := Line.Split([' '])[0];
      if (Word = 'info') or (Word = 'contents') then
        raise EPit.CreateFmt('%s requires arguments', [Word]);
      raise EPit.CreateFmt('unknown command: ''%s''', [Line]);
    end;
    if Batch.IsBuffered then
      Pending := Pending + [Line]
    else
      Answer(Line);
  end;
  for var Item in Pending do
    Answer(Item);
end;

function TreeText(const Data: TBytes): string;
begin
  Result := '';
  for var Entry in ParseTree(Data) do
  begin
    var Kind := 'blob';
    if Entry.IsTree then
      Kind := 'tree'
    else if Entry.Mode = ModeSubmodule then
      Kind := 'commit';
    Result := Result + IntToOctal(Entry.Mode).PadLeft(6, '0') + ' ' + Kind + ' ' + Entry.Id.ToHex +
        #9 + QuotePath(Entry.Name) + NewLine;
  end;
end;

function RunCatFile(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    't s p e batch=? batch-check=? batch-command=? batch-all-objects buffer unordered z Z ' +
        'allow-unknown-type filters textconv path='
  );
  var Repo := Context.Repo;
  Result := 0;
  var View := TBlobView.Stored;
  if Args.Has('filters') and Args.Has('textconv') then
    raise EPit.CreateError('switch `textconv'' is incompatible with --filters', 129);
  if Args.Has('filters') then
    View := TBlobView.Filtered
  else if Args.Has('textconv') then
    View := TBlobView.AsText;
  if Args.Has('path') and (View = TBlobView.Stored) then
    raise EPit.CreateError(
      '''--path=<path|tree-ish>'' needs ''--filters'' or ''--textconv''',
      129
    );
  var Mode := '';
  for var Name in ['batch', 'batch-check', 'batch-command'] do
    if Args.Has(Name) then
    begin
      if Mode <> '' then
        raise EPit.CreateError('only one batch option may be specified', 129);
      Mode := Name;
    end;
  if Mode <> '' then
  begin
    if Length(Args.All) > 0 then
      raise EPit.CreateError('batch modes take no arguments', 129);
    var Batch := TBatch.Create(Repo, Args.Get(Mode));
    Batch.View := View;
    Batch.IsBuffered := Args.Has('buffer') or Args.Has('batch-all-objects');
    if Args.Has('batch-all-objects') then
    begin
      for var Id in AllObjects(Repo.Objects) do
        Batch.ShowId(Id, '', Mode = 'batch');
      Exit;
    end;
    if Mode = 'batch-command' then
    begin
      RunBatchCommands(Batch, Args.Has('z') or Args.Has('Z'));
      Exit;
    end;
    var Line: string;
    while ReadInputItem(Args.Has('z') or Args.Has('Z'), Line) do
      Batch.Show(Line, Mode = 'batch');
    Exit;
  end;
  for var Name in ['batch-all-objects', 'buffer', 'unordered', 'z'] do
    if Args.Has(Name) then
      raise EPit.CreateError('''--' + Name + ''' requires a batch mode', 129);
  var Names := Args.All;
  var Asked := Ord(Args.Has('t')) + Ord(Args.Has('s')) + Ord(Args.Has('p')) + Ord(Args.Has('e'));
  if Asked > 1 then
  begin
    var Pair: TArray<string> := [];
    for var Name in ['e', 'p', 't', 's'] do
      if Args.Has(Name) then
        Pair := Pair + [Name];
    raise EPit.CreateError(
      'switch `' + Pair[1] + ''' is incompatible with -' + Pair[0],
      129
    );
  end;
  if (Length(Names) <> 1 + Ord((Asked = 0) and (View = TBlobView.Stored))) then
    raise EPit.CreateError('usage: pit cat-file (-t | -s | -e | -p | <type>) <object>', 129);
  var Id: TOid;
  if not TryResolve(Repo, Names[High(Names)], Id) then
    raise EPit.CreateFmt('Not a valid object name %s', [Names[High(Names)]]);
  if View <> TBlobView.Stored then
  begin
    var Path := Args.Get('path');
    if (Path = '') and (Names[0].IndexOf(':') >= 0) then
      Path := Names[0].Substring(Names[0].IndexOf(':') + 1);
    if Path = '' then
      raise EPit.CreateFmt('<object>:<path> required, only <object> ''%s'' given', [Names[0]]);
    if Repo.Objects.Read(Id).Kind = TObjectKind.Blob then
      EmitBytes(ViewedBlob(Repo, Path, Id, View))
    else
      EmitBytes(Repo.Objects.Read(Id).Data);
    Exit;
  end;
  if Asked = 0 then
  begin
    var Kind := KindFromName(Names[0]);
    if Kind = TObjectKind.Unknown then
      raise EPit.CreateFmt('invalid object type "%s"', [Names[0]]);
    if not Repo.Objects.TryPeel(Id, Kind, Id) then
      raise EPit.CreateFmt('git cat-file %s: bad file', [Names[1]]);
    EmitBytes(Repo.Objects.Read(Id).Data);
    Exit;
  end;
  if Args.Has('e') then
  begin
    // In a partial clone this gets it
    var Kind: TObjectKind;
    var Size: Integer;
    Exit(Ord(not Repo.Objects.TryHead(Id, Kind, Size)));
  end;
  var Item: TRawObject;
  if not Repo.Objects.TryRead(Id, Item) then
    if Args.Has('p') then
      raise EPit.CreateFmt('Not a valid object name %s', [Names[0]])
    else
      raise EPit.Create('git cat-file: could not get object info');
  if Args.Has('t') then
    EmitLine(KindNames[Item.Kind])
  else if Args.Has('s') then
    EmitLine(Length(Item.Data).ToString)
  else if Item.Kind = TObjectKind.Tree then
    Emit(TreeText(Item.Data))
  else
    EmitBytes(Item.Data);
end;

{ update-ref }

type
  TRefChange = record
    // update, create, delete or verify
    Verb: string;
    Name: string;
    NewId: TOid;
    HasOld: Boolean;
    OldId: TOid;
    NoDeref: Boolean;
  end;

  TRefTransaction = class(TRefObject)
  private
    FRepo: TRepo;
    FMessage: string;
    // The hook has seen the changes
    FIsPrepared: Boolean;
    FChanges: TArray<TRefChange>;
    procedure Read(const Verb: string; const Parts: TArray<string>; NoDeref, WithZeros: Boolean);
    procedure Check;
    function Lines: string;
    procedure Prepare;
    procedure Drop;
    procedure ApplyChanges;
    procedure Apply;
  public
    constructor Create(const ARepo: TRepo; const Message: string);
    procedure Run(WithZeros, NoDeref: Boolean);
  end;

constructor TRefTransaction.Create(const ARepo: TRepo; const Message: string);
begin
  inherited Create;
  FRepo := ARepo;
  FMessage := Message;
end;

function IsZeroText(const Text: string): Boolean;
begin
  Result := (Text <> '') and (Text.Trim(['0']) = '');
end;

// The words of a line, where each one can be in quotes
function WordsOf(const Text: string): TArray<string>;
begin
  Result := [];
  var At := 1;
  while At <= Length(Text) do
  begin
    if Text[At] = '"' then
      Result := Result + [UnquoteName(Text, At)]
    else
    begin
      var Start := At;
      while (At <= Length(Text)) and (Text[At] <> ' ') do
        Inc(At);
      Result := Result + [Copy(Text, Start, At - Start)];
    end;
    if At <= Length(Text) then
      Inc(At);
  end;
end;

procedure TRefTransaction.Read(
  const Verb: string;
  const Parts: TArray<string>;
  NoDeref, WithZeros: Boolean
);
begin
  if Length(Parts) = 0 then
    raise EPit.CreateFmt('%s: missing <ref>', [Verb]);
  var Change := Default(TRefChange);
  Change.Verb := Verb;
  Change.Name := Parts[0];
  Change.NoDeref := NoDeref;
  if not IsValidRefName(Change.Name) and (Change.Name <> 'HEAD') then
    raise EPit.CreateFmt('invalid ref format: %s', [Change.Name]);
  var MaxCount := 2;
  if Verb = 'update' then
    MaxCount := 3;
  if Length(Parts) > MaxCount then
    raise EPit.CreateFmt('%s %s: extra input:  %s', [Verb, Change.Name, Parts[MaxCount]]);
  var OldAt := 1;
  case Verb of
    'update', 'create':
    begin
      if Length(Parts) < 2 then
        raise EPit.CreateFmt('%s %s: missing <newvalue>', [Verb, Change.Name]);
      if not IsZeroText(Parts[1]) and (Parts[1] <> '') and
          not TryResolve(FRepo, Parts[1], Change.NewId) then
        raise EPit.CreateFmt('%s %s: invalid <newvalue>: %s', [Verb, Change.Name, Parts[1]]);
      if (Verb = 'create') and Change.NewId.IsZero then
        raise EPit.CreateFmt('create %s: zero <newvalue>', [Change.Name]);
      OldAt := 2;
    end;
  end;
  if Verb = 'create' then
    Change.HasOld := True
  else if (Length(Parts) > OldAt) and (Parts[OldAt] <> '') then
  begin
    Change.HasOld := True;
    if not IsZeroText(Parts[OldAt]) and not TryResolve(FRepo, Parts[OldAt], Change.OldId) then
      raise EPit.CreateFmt('%s %s: invalid <oldvalue>: %s', [Verb, Change.Name, Parts[OldAt]]);
    if (Verb = 'delete') and Change.OldId.IsZero then
      raise EPit.CreateFmt('delete %s: zero <oldvalue>', [Change.Name]);
  end
  else if Verb = 'verify' then
    Change.HasOld := True;
  FChanges := FChanges + [Change];
end;

// Everything that can be known before the first change
procedure TRefTransaction.Check;
begin
  var Seen := THashSet<string>.Create;
  try
    for var Change in FChanges do
    begin
      if not Seen.Add(Change.Name) then
        raise EPit.CreateFmt(
          'multiple updates for ref ''%s'' not allowed',
          [Change.Name]
        );
    end;
    for var Change in FChanges do
    begin
      var Current: TOid;
      if not FRepo.Refs.TryRead(Change.Name, Current) then
        Current := TOid.Zero;
      var Reason := 'cannot lock ref ''' + Change.Name + ''': ';
      if Change.HasOld and (Current <> Change.OldId) then
        if Change.OldId.IsZero then
          raise EPit.Create(Reason + 'reference already exists')
        else if Current.IsZero then
          raise EPit.Create(
            Reason + 'unable to resolve reference ''' + Change.Name + ''''
          )
        else
          raise EPit.Create(
            Reason + 'is at ' + Current.ToHex + ' but expected ' + Change.OldId.ToHex
          );
      if Change.NewId.IsZero then
        Continue;
      // A reference and a directory of the same name can not both be there
      for var Item in FRepo.Refs.List do
        if Item.Name.StartsWith(Change.Name + '/') or Change.Name.StartsWith(Item.Name + '/') then
        begin
          var IsLeaving := False;
          for var Other in FChanges do
            IsLeaving := IsLeaving or (Other.Name = Item.Name) and (Other.Verb = 'delete');
          if not IsLeaving then
            raise EPit.Create(
              Reason + '''' + Item.Name + ''' exists; cannot create ''' + Change.Name + ''''
            );
        end;
    end;
  finally
    Seen.Free;
  end;
end;

// What the hook reference-transaction gets
function TRefTransaction.Lines: string;
begin
  Result := '';
  var Branch := FRepo.Refs.SymbolicTarget('HEAD');
  var Extra := '';
  for var Change in FChanges do
  begin
    var Values := Change.OldId.ToHex + ' ' + Change.NewId.ToHex + ' ';
    Result := Result + Values + Change.Name + NewLine;
    if (Change.Name = Branch) and not Change.NoDeref then
      Extra := Values + 'HEAD' + NewLine;
  end;
  Result := Result + Extra;
end;

procedure TRefTransaction.Prepare;
begin
  Check;
  FRepo.Refs.Prepare(Lines);
  FIsPrepared := True;
end;

procedure TRefTransaction.Drop;
begin
  if FIsPrepared or (Length(FChanges) > 0) then
    FRepo.Refs.Finish(Lines, False);
  FIsPrepared := False;
  FChanges := [];
end;

procedure TRefTransaction.Apply;
begin
  if not FIsPrepared then
    Prepare;
  var IsDone := False;
  FRepo.Refs.BeginBatch;
  try
    ApplyChanges;
    IsDone := True;
  finally
    FRepo.Refs.EndBatch;
    FRepo.Refs.Finish(Lines, IsDone);
    FIsPrepared := False;
    FChanges := [];
  end;
end;

procedure TRefTransaction.ApplyChanges;
begin
  // The value of each one is checked again once it is locked. Deletions make room for others.
  for var Pass := 1 to 2 do
    for var Change in FChanges do
    begin
      var Name := Change.Name;
      if not Change.NoDeref then
        Name := FRepo.Refs.FinalName(Name);
      var IsDelete := (Change.Verb = 'delete') or
          (Change.Verb = 'update') and Change.NewId.IsZero;
      if (Change.Verb = 'verify') or (IsDelete <> (Pass = 1)) then
        Continue;
      if IsDelete then
      begin
        if Change.HasOld then
          FRepo.Refs.DeleteFrom(Name, Change.OldId)
        else if FRepo.Refs.Exists(Name) then
          FRepo.Refs.Delete(Name);
      end
      else if Change.NoDeref then
        if Change.HasOld then
          FRepo.Refs.UpdateDirectFrom(Name, Change.OldId, Change.NewId, FMessage)
        else
          FRepo.Refs.UpdateDirect(Name, Change.NewId, FMessage)
      else if Change.HasOld then
        FRepo.Refs.UpdateFrom(Change.Name, Change.OldId, Change.NewId, FMessage)
      else
        FRepo.Refs.Update(Change.Name, Change.NewId, FMessage);
    end;
end;

procedure TRefTransaction.Run(WithZeros, NoDeref: Boolean);
begin
  // open, started, prepared or closed
  var State := 'open';
  var IsNoDeref := NoDeref;
  var Line: string;
  while ReadInputItem(WithZeros, Line) do
  begin
    if Line = '' then
      raise EPit.Create('empty command in input');
    if Line.StartsWith(' ') then
      raise EPit.CreateFmt('whitespace before command: %s', [Line]);
    var Verb := Line.Split([' '])[0];
    var Rest := Line.Substring(Length(Verb) + 1);
    case Verb of
      'start', 'prepare', 'commit', 'abort':
      begin
        if Rest <> '' then
          raise EPit.CreateFmt('%s: extra input:  %s', [Verb, Rest]);
        case Verb of
          'start':
          begin
            if State = 'started' then
              raise EPit.Create('cannot restart ongoing transaction');
            if State = 'prepared' then
              raise EPit.Create('prepared transactions can only be closed');
            State := 'started';
            FChanges := [];
          end;
          'prepare':
          begin
            if State = 'closed' then
              raise EPit.Create('transaction is closed');
            Prepare;
            State := 'prepared';
          end;
          'commit':
          begin
            if State = 'closed' then
              raise EPit.Create('transaction is closed');
            Apply;
            State := 'closed';
          end;
        else
          if State = 'closed' then
            raise EPit.Create('transaction is closed');
          Drop;
          State := 'closed';
        end;
        EmitLine(Verb + ': ok');
        FlushOutput;
        Continue;
      end;
      'option':
      begin
        if Rest <> 'no-deref' then
          raise EPit.CreateFmt('option unknown: %s', [Rest]);
        IsNoDeref := True;
        Continue;
      end;
      'update', 'create', 'delete', 'verify': ;
    else
      raise EPit.CreateFmt('unknown command: %s', [Line]);
    end;
    if State = 'prepared' then
      raise EPit.Create('prepared transactions can only be closed');
    if State = 'closed' then
      raise EPit.Create('transaction is closed');
    var Parts: TArray<string> := [];
    if WithZeros then
    begin
      Parts := [Rest];
      var Count := 1 + Ord(Verb = 'update');
      for var I := 1 to Count do
      begin
        var Item: string;
        if not ReadInputItem(True, Item) then
          raise EPit.CreateFmt(
            '%s %s: unexpected end of input when reading <oldvalue>',
            [Verb, Rest]
          );
        Parts := Parts + [Item];
      end;
    end
    else
      Parts := WordsOf(Rest);
    Read(Verb, Parts, IsNoDeref, WithZeros);
    // It counts for the next command only
    IsNoDeref := NoDeref;
  end;
  if State = 'open' then
    Apply;
end;

function RunUpdateRef(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'd m= no-deref deref z stdin create-reflog');
  var Repo := Context.Repo;
  var Names := Args.All;
  Result := 0;
  if Args.Has('m') and (Args.Get('m') = '') then
    raise EPit.Create('Refusing to perform update with empty message.');
  if Args.Has('stdin') then
  begin
    if (Length(Names) > 0) or Args.Has('d') then
      raise EPit.CreateError('usage: pit update-ref [<options>] --stdin [-z]', 129);
    TRefTransaction.Create(Repo, Args.Get('m')).Run(Args.Has('z'), Args.Has('no-deref'));
    Exit;
  end;
  if Args.Has('z') then
    raise EPit.CreateError('usage: pit update-ref [<options>] --stdin [-z]', 129);
  var OldAt := 2 - Ord(Args.Has('d'));
  if (Length(Names) < OldAt) or (Length(Names) > OldAt + 1) then
    raise EPit.CreateError('usage: pit update-ref [-d] [-m <reason>] <ref> <new> [<old>]', 129);
  var Name := Names[0];
  var NewId := TOid.Zero;
  if not Args.Has('d') then
    if not IsZeroText(Names[1]) and not TryResolve(Repo, Names[1], NewId) then
      raise EPit.CreateFmt('%s: not a valid SHA1', [Names[1]]);
  if not IsValidRefName(Name) then
    raise EPit.CreateFmt(
      'update_ref failed for ref ''%s'': refusing to update ref with bad name ''%s''',
      [Name, Name]
    );
  var Current: TOid;
  if not Repo.Refs.TryRead(Name, Current) then
    Current := TOid.Zero;
  var HasExpected := (Length(Names) > OldAt) and (Names[OldAt] <> '');
  var Expected := TOid.Zero;
  var IsDelete := Args.Has('d') or NewId.IsZero;
  var Fail: TProc<string> :=
      procedure(Reason: string)
      begin
        Reason := 'cannot lock ref ''' + Name + ''': ' + Reason;
        if IsDelete then
          raise EPit.CreateError(Reason);
        raise EPit.CreateFmt('update_ref failed for ref ''%s'': %s', [Name, Reason]);
      end;
  if HasExpected then
  begin
    if not IsZeroText(Names[OldAt]) and not TryResolve(Repo, Names[OldAt], Expected) then
      raise EPit.CreateFmt('%s: not a valid old SHA1', [Names[OldAt]]);
    if Expected <> Current then
      if Expected.IsZero then
        Fail('reference already exists')
      else if Current.IsZero then
        Fail('unable to resolve reference ''' + Name + '''')
      else
        Fail('is at ' + Current.ToHex + ' but expected ' + Expected.ToHex);
  end;
  var Target := Name;
  if not Args.Has('no-deref') then
    Target := Repo.Refs.FinalName(Name);
  // The value is checked again once the reference is locked
  if IsDelete then
  begin
    if HasExpected then
      Repo.Refs.DeleteFrom(Target, Expected)
    else if Repo.Refs.Exists(Target) then
      Repo.Refs.Delete(Target);
    Exit;
  end;
  // An empty log is enough for it to be kept
  if Args.Has('create-reflog') and not Repo.Refs.HasLog(Target) then
    Repo.Refs.LoggedToo := Target;
  if Args.Has('no-deref') then
    if HasExpected then
      Repo.Refs.UpdateDirectFrom(Name, Expected, NewId, Args.Get('m'))
    else
      Repo.Refs.UpdateDirect(Name, NewId, Args.Get('m'))
  else if HasExpected then
    Repo.Refs.UpdateFrom(Name, Expected, NewId, Args.Get('m'))
  else
    Repo.Refs.Update(Name, NewId, Args.Get('m'));
end;

procedure RegisterObjectCommands;
begin
  RegisterCommand('cat-file', 'Show objects', RunCatFile);
  RegisterCommand('update-ref', 'Change references', RunUpdateRef);
end;

end.
