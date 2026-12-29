unit Pit.Convert;

// The contents of files as they are stored and as they are in the work tree: line breaks,
// `ident`, `working-tree-encoding` and filters (gitattributes, "EFFECTS").

interface

uses
  Pit.Attributes,
  Pit.Base,
  Pit.FilterProcess,
  Pit.Index,
  Pit.Oid,
  Pit.Repo,
  System.Generics.Collections,
  System.SysUtils;

type
  TTextMode = (
    // Not converted
    Binary,
    Text,
    // Text unless the contents look binary
    Auto
  );

  // What the attributes and the configuration say about a path
  TConversion = record
    Mode: TTextMode;
    // Line breaks of the work tree are CR LF
    Crlf: Boolean;
    Ident: Boolean;
    // Empty for UTF-8
    Encoding: string;
    // The name of a filter, or empty
    Filter: string;
    function IsNone: Boolean;
  end;

  TStoreMode = (
    Quiet,
    // Tells about line breaks that a checkout would not bring back
    Warns,
    // For files that are stored: the setting core.safecrlf decides
    Checked
  );

  TLineCounts = record
    // CR without LF, LF without CR, and both together
    Cr, Lf, CrLf: Integer;
    IsBinary: Boolean;
  end;

  TConverter = class(TRefObject)
  private
    FRepo: TRepo;
    [weak]
    FIndex: TIndex;
    FAutoCrlf: string;
    FEol: string;
    // What Resolve says for a path without attributes
    FPlain: TConversion;
    FHasPlain: Boolean;
    FProcesses: TDictionary<string, TFilterProcess>;
    function Resolve(const Attributes: TAttributes; const Path: string): TConversion;
    function Setting(const Filter, Name: string): string;
    function RunFilter(
      const Path, Filter, Action: string;
      const Data: TBytes;
      const Id: TOid;
      MayDelay: Boolean;
      out IsDelayed: Boolean
    ): TBytes;
    function Start(const Line, Path: string): TFilterProcess;
    function StoredHasCrlf(const Path: string): Boolean;
    procedure CheckLines(
      const Path: string;
      const Rule: TConversion;
      const Counts: TLineCounts;
      Converts: Boolean;
      Mode: TStoreMode
    );
  public
    // Convert line breaks even when the stored version has CR LF (`--renormalize`)
    Renormalize: Boolean;
    // What is checked out, for the filters. May be empty
    RefName: string;
    // Attributes in place of the usual ones for files that are written, or nil
    Source: TAttributes;
    Treeish: TOid;
    constructor Create(const ARepo: TRepo);
    destructor Destroy; override;
    procedure UseIndex(const Index: TIndex);
    // How a path is stored, or how it is written
    function ToStoreRule(const Path: string): TConversion;
    function ToWriteRule(const Path: string): TConversion;
    // From the work tree to the object database
    function ToStored(
      const Path: string;
      const Data: TBytes;
      Mode: TStoreMode = TStoreMode.Quiet
    ): TBytes;
    // From the object database to the work tree. Id is the name of the blob.
    function ToWork(const Path: string; const Data: TBytes; const Id: TOid): TBytes;
    // As ToWork, but a filter may put the file off. Finish gives those then
    function TryToWork(
      const Path: string;
      const Data: TBytes;
      const Id: TOid;
      out Converted: TBytes
    ): Boolean;
    // The paths that were put off and are ready now; an empty list when none is left
    function ReadyFiles: TArray<string>;
    // Ends the filters that are still running
    procedure Close;
  end;

// There is one for each repository
function ConverterOf(const Repo: TRepo): TConverter;
// At the end of the program
procedure CloseConverters;

function CountLines(const Data: TBytes): TLineCounts;
// `$Id$` in place of `$Id: ...$`, and the other way round
function CollapseIdent(const Data: TBytes): TBytes;
function ExpandIdent(const Data: TBytes; const Id: TOid): TBytes;
// `none`, `lf`, `crlf`, `mixed` or `-text`, as `ls-files --eol` shows it
function EolText(const Data: TBytes): string;
// The attributes as `ls-files --eol` shows them
function EolAttributeText(const Repo: TRepo; const Path: string): string;

implementation

uses
  Pit.Config,
  Pit.Encodings,
  Pit.Objects,
  Pit.Output,
  Pit.Pack,
  Pit.Platform,
  Puy.Process;

const
  Cr = 13;
  Lf = 10;

function TConversion.IsNone: Boolean;
begin
  Result := (Mode = TTextMode.Binary) and not Ident and (Encoding = '') and (Filter = '');
end;

{ Contents }

// What counts as text was found by trying git: all but one byte in 128 must be printable, and
// neither a zero nor a CR of its own may be there
function CountLines(const Data: TBytes): TLineCounts;
begin
  Result := Default(TLineCounts);
  var Printable := 0;
  var Other := 0;
  var HasZero := False;
  var Size := Length(Data);
  for var I := 0 to Size - 1 do
  begin
    var B := Data[I];
    if (B >= 32) and (B <> 127) then
      Inc(Printable)
    else
      case B of
        Cr:
          if (I + 1 < Size) and (Data[I + 1] = Lf) then
            Inc(Result.CrLf)
          else
            Inc(Result.Cr);
        Lf:
          if (I = 0) or (Data[I - 1] <> Cr) then
            Inc(Result.Lf);
        8, 9, 12, 27: Inc(Printable);
        0:
        begin
          HasZero := True;
          Inc(Other);
        end;
      else
        Inc(Other);
      end;
  end;
  // The mark for the end of a file of DOS
  if (Size > 0) and (Data[Size - 1] = 26) then
    Dec(Other);
  Result.IsBinary := HasZero or (Result.Cr > 0) or (Printable div 128 < Other);
end;

function DropCr(const Data: TBytes): TBytes;
begin
  SetLength(Result, Length(Data));
  var Count := 0;
  for var I := 0 to High(Data) do
    if (Data[I] <> Cr) or (I = High(Data)) or (Data[I + 1] <> Lf) then
    begin
      Result[Count] := Data[I];
      Inc(Count);
    end;
  SetLength(Result, Count);
end;

function AddCr(const Data: TBytes; Lines: Integer): TBytes;
begin
  SetLength(Result, Length(Data) + Lines);
  var Count := 0;
  for var I := 0 to High(Data) do
  begin
    if (Data[I] = Lf) and ((I = 0) or (Data[I - 1] <> Cr)) then
    begin
      Result[Count] := Cr;
      Inc(Count);
    end;
    Result[Count] := Data[I];
    Inc(Count);
  end;
end;

const
  DollarSign = 36;
  Colon = 58;

// Finds `$Id$` or `$Id: ...$` in one line from At on. Stop is after it
function FindIdent(const Data: TBytes; var At: Integer; out Stop: Integer): Boolean;
begin
  Result := False;
  Stop := 0;
  while True do
  begin
    At := IndexOfByte(Data, DollarSign, At);
    if (At < 0) or (At + 3 >= Length(Data)) then
      Exit;
    if (Data[At + 1] = Ord('I')) and (Data[At + 2] = Ord('d')) then
    begin
      if Data[At + 3] = DollarSign then
      begin
        Stop := At + 4;
        Exit(True);
      end;
      if Data[At + 3] = Colon then
      begin
        var I := At + 4;
        while (I < Length(Data)) and (Data[I] <> DollarSign) and (Data[I] <> Lf) do
          Inc(I);
        if (I < Length(Data)) and (Data[I] = DollarSign) then
        begin
          Stop := I + 1;
          Exit(True);
        end;
      end;
    end;
    Inc(At);
  end;
end;

function CollapseIdent(const Data: TBytes): TBytes;
begin
  var At := 0;
  var Stop: Integer;
  if not FindIdent(Data, At, Stop) then
    Exit(Data);
  var Target := TByteBuilder.Create;
  var Done := 0;
  repeat
    Target.Add(Data, Done, At - Done);
    Target.AddText('$Id$');
    Done := Stop;
    At := Stop;
  until not FindIdent(Data, At, Stop);
  Target.Add(Data, Done, Length(Data) - Done);
  Result := Target.ToBytes;
end;

function ExpandIdent(const Data: TBytes; const Id: TOid): TBytes;
begin
  var At := 0;
  var Stop: Integer;
  if not FindIdent(Data, At, Stop) then
    Exit(Data);
  var Name := Id;
  if Name.IsZero then
    Name := HashObject(TObjectKind.Blob, Data);
  var Target := TByteBuilder.Create;
  var Done := 0;
  repeat
    // One with a space inside is of another version control system
    var IsForeign := False;
    for var I := At + 6 to Stop - 3 do
      IsForeign := IsForeign or (Data[I] = 32);
    if not IsForeign then
    begin
      Target.Add(Data, Done, At - Done);
      Target.AddText('$Id: ' + Name.ToHex + ' $');
      Done := Stop;
    end;
    At := Stop;
  until not FindIdent(Data, At, Stop);
  Target.Add(Data, Done, Length(Data) - Done);
  Result := Target.ToBytes;
end;

{ TConverter }

constructor TConverter.Create(const ARepo: TRepo);
begin
  inherited Create;
  FRepo := ARepo;
  FProcesses := TDictionary<string, TFilterProcess>.Create;
  FAutoCrlf := ARepo.Config.Get('core.autocrlf').ToLower;
  var Flag: Boolean;
  if (FAutoCrlf <> 'input') and ParseConfigBool(FAutoCrlf, Flag) then
    if Flag then
      FAutoCrlf := 'true'
    else
      FAutoCrlf := '';
  FEol := ARepo.Config.Get('core.eol').ToLower;
  if (FEol <> 'lf') and (FEol <> 'crlf') then
  begin
    FEol := 'lf';
    if IsWindows then
      FEol := 'crlf';
  end;
  if FAutoCrlf = 'true' then
    FEol := 'crlf'
  else if FAutoCrlf = 'input' then
    FEol := 'lf';
end;

destructor TConverter.Destroy;
begin
  FProcesses.Free;
  inherited Destroy;
end;

procedure TConverter.UseIndex(const Index: TIndex);
begin
  FIndex := Index;
  AttributesOf(FRepo).UseIndex(Index);
  CheckoutAttributes(FRepo).UseIndex(Index);
end;

function TConverter.Setting(const Filter, Name: string): string;
begin
  Result := FRepo.Config.Get('filter.' + Filter + '.' + Name);
end;

function TConverter.Resolve(const Attributes: TAttributes; const Path: string): TConversion;
begin
  // Without attributes it is always the same
  var IsPlain := Length(Attributes.All(Path)) = 0;
  if IsPlain and FHasPlain then
    Exit(FPlain);
  Result := Default(TConversion);
  var Items := Attributes.Find(
    Path,
    ['text', 'eol', 'crlf', 'ident', 'filter', 'working-tree-encoding']
  );
  var Mode := Items[0];
  if (Mode.State = TAttributeState.Unspecified) or
      (Mode.State = TAttributeState.HasValue) and (Mode.Value <> 'auto') then
  begin
    // The old name, which also knows `input`
    if Items[2].State <> TAttributeState.Unspecified then
      Mode := Items[2];
  end;
  var Eol := '';
  case Mode.State of
    TAttributeState.IsSet: Result.Mode := TTextMode.Text;
    TAttributeState.IsUnset: Result.Mode := TTextMode.Binary;
  else
    if (Mode.State = TAttributeState.HasValue) and (Mode.Value = 'auto') then
      Result.Mode := TTextMode.Auto
    else if (Mode.State = TAttributeState.HasValue) and (Mode.Value = 'input') then
    begin
      Result.Mode := TTextMode.Text;
      Eol := 'lf';
    end
    else
      Mode.State := TAttributeState.Unspecified;
  end;
  if (Items[1].State = TAttributeState.HasValue) and
      ((Items[1].Value = 'lf') or (Items[1].Value = 'crlf')) and
      (Mode.State <> TAttributeState.IsUnset) then
  begin
    Eol := Items[1].Value;
    if Mode.State = TAttributeState.Unspecified then
      Result.Mode := TTextMode.Text;
  end
  else if (Mode.State = TAttributeState.Unspecified) and (FAutoCrlf <> '') then
    Result.Mode := TTextMode.Auto;
  if Eol = '' then
    Eol := FEol;
  Result.Crlf := (Result.Mode <> TTextMode.Binary) and (Eol = 'crlf');
  Result.Ident := Items[3].State = TAttributeState.IsSet;
  if Items[4].State = TAttributeState.HasValue then
    Result.Filter := Items[4].Value;
  case Items[5].State of
    TAttributeState.IsSet:
      raise EPit.Create('true/false are no valid working-tree-encodings');
    TAttributeState.HasValue:
      if CharsetOf(Items[5].Value) <> TCharset.Utf8 then
        Result.Encoding := Items[5].Value;
  end;
  if IsPlain then
  begin
    FPlain := Result;
    FHasPlain := True;
  end;
end;

function TConverter.ToStoreRule(const Path: string): TConversion;
begin
  Result := Resolve(AttributesOf(FRepo), Path);
end;

function TConverter.ToWriteRule(const Path: string): TConversion;
begin
  if Source <> nil then
    Exit(Resolve(Source, Path));
  Result := Resolve(CheckoutAttributes(FRepo), Path);
end;

function FilterCommand(const Repo: TRepo; const Line, Path: string): TCommand;
begin
  var Text := Line.Replace('%%', #1).Replace('%f', QuoteForShell(Path)).Replace(#1, '%');
  Result := ShellCommand(Text, []);
  if Repo.WorkTree <> '' then
    Result.Dir(Repo.WorkTree);
  Result.Env('GIT_PREFIX', Repo.Prefix);
end;

function TConverter.Start(const Line, Path: string): TFilterProcess;
begin
  if FProcesses.TryGetValue(Line, Result) then
    Exit;
  Result := nil;
  FlushOutput;
  try
    Result := TFilterProcess.Create(FilterCommand(FRepo, Line, Path));
  except
    on E: Exception do
      Note('error: initialization for subprocess ''' + Line + ''' failed: ' + E.Message);
  end;
  if Result <> nil then
    FProcesses.Add(Line, Result);
end;

function TConverter.RunFilter(
  const Path, Filter, Action: string;
  const Data: TBytes;
  const Id: TOid;
  MayDelay: Boolean;
  out IsDelayed: Boolean
): TBytes;
begin
  IsDelayed := False;
  Result := Data;
  var IsRequired := FRepo.Config.GetBool('filter.' + Filter + '.required', False);
  var Done := False;
  var Line := Setting(Filter, 'process');
  if Line <> '' then
  begin
    var Process := Start(Line, Path);
    if (Process <> nil) and Process.CanDo(Action) then
    begin
      var Lines: TArray<string> := ['pathname=' + Path];
      if Action = 'smudge' then
      begin
        if RefName <> '' then
          Lines := Lines + ['ref=' + RefName];
        if not Treeish.IsZero then
          Lines := Lines + ['treeish=' + Treeish.ToHex];
        if not Id.IsZero then
          Lines := Lines + ['blob=' + Id.ToHex];
        if MayDelay and Process.CanDo('delay') then
          Lines := Lines + ['can-delay=1'];
      end;
      var Converted: TBytes;
      case Process.Convert(Action, Lines, Data, Converted) of
        TFilterStatus.Success:
        begin
          Result := Converted;
          Done := True;
        end;
        TFilterStatus.Delayed:
        begin
          IsDelayed := True;
          Exit;
        end;
      end;
      if Process.Broken then
      begin
        Note('error: external filter ''' + Line + ''' failed');
        Process.Close;
        FProcesses.Remove(Line);
      end;
    end;
  end
  else
  begin
    Line := Setting(Filter, Action);
    if Line <> '' then
    begin
      FlushOutput;
      var Output := FilterCommand(FRepo, Line, Path)
          .Input(Data)
          .Stderr(TStdio.Inherit)
          .Output(
            False
          );
      Done := Output.Status.Success;
      if Done then
        Result := Output.Stdout
      else
      begin
        Note('error: external filter ''' + Line + ''' failed ' + Output.Status.Code.ToString);
        Note('error: external filter ''' + Line + ''' failed');
      end;
    end;
  end;
  if IsRequired and not Done then
    raise EPit.Create(Path + ': ' + Action + ' filter ''' + Filter + ''' failed');
end;

// Whether the version in the index has CR LF: such a file is left as it is
function TConverter.StoredHasCrlf(const Path: string): Boolean;
begin
  Result := False;
  var Index := FIndex;
  if Index = nil then
    Index := TIndex.Create(FRepo.IndexPath, '');
  var Entry: TIndexEntry;
  if not Index.TryGet(Path, Entry) and not Index.TryGetStage(Path, 2, Entry) then
    Exit;
  if (Entry.Mode = ModeSubmodule) or not FRepo.Objects.Exists(Entry.Id) then
    Exit;
  var Counts := CountLines(FRepo.Objects.ReadBlob(Entry.Id));
  Result := not Counts.IsBinary and (Counts.CrLf > 0);
end;

// Whether LF becomes CR LF in the work tree
function AddsCr(const Rule: TConversion; const Counts: TLineCounts): Boolean;
begin
  Result := Rule.Crlf and (Counts.Lf > 0);
  if Rule.Mode = TTextMode.Auto then
    // It would not be reversible otherwise
    Result := Result and not Counts.IsBinary and (Counts.Cr = 0) and (Counts.CrLf = 0);
end;

procedure TConverter.CheckLines(
  const Path: string;
  const Rule: TConversion;
  const Counts: TLineCounts;
  Converts: Boolean;
  Mode: TStoreMode
);
begin
  if (Mode = TStoreMode.Quiet) or Renormalize then
    Exit;
  var Setting := FRepo.Config.Get('core.safecrlf', 'warn').ToLower;
  var Fails := False;
  if Setting <> 'warn' then
  begin
    if not FRepo.Config.GetBool('core.safecrlf', False) then
      Exit;
    Fails := Mode = TStoreMode.Checked;
  end;
  // What storing and writing it would make of the file
  var After := Counts;
  if Converts then
  begin
    Inc(After.Lf, After.CrLf);
    After.CrLf := 0;
  end;
  if AddsCr(Rule, After) then
  begin
    Inc(After.CrLf, After.Lf);
    After.Lf := 0;
  end;
  if (Counts.CrLf > 0) and (After.CrLf = 0) then
  begin
    if Fails then
      raise EPit.CreateFmt('CRLF would be replaced by LF in %s', [Path]);
    Note(
      'warning: in the working copy of ''' + Path +
          ''', CRLF will be replaced by LF the next time Git touches it'
    );
  end
  else if (Counts.Lf > 0) and (After.Lf = 0) then
  begin
    if Fails then
      raise EPit.CreateFmt('LF would be replaced by CRLF in %s', [Path]);
    Note(
      'warning: in the working copy of ''' + Path +
          ''', LF will be replaced by CRLF the next time Git touches it'
    );
  end;
end;

// Reads a file with a `working-tree-encoding`. Returns what is wrong with it, or an empty string
function DecodeFile(
  const Path, Encoding: string;
  const Data: TBytes;
  out Text: TBytes
): string;
begin
  Result := '';
  Text := [];
  var Charset := CharsetOf(Encoding);
  var Bom := BomOf(Data, Encoding.Contains('32'));
  var Family := 'UTF-' +
      Encoding.ToUpper.Replace('UTF', '').Replace('-', '').Substring(0, 2);
  if (Charset in [TCharset.Utf16LE, TCharset.Utf16BE, TCharset.Utf32LE, TCharset.Utf32BE]) and
      (Bom <> TCharset.Unknown) then
  begin
    Note(
      'hint: The file ''' + Path + ''' contains a byte order mark (BOM). Please use ' + Family +
          ' as working-tree-encoding.'
    );
    Exit('BOM is prohibited in ''' + Path + ''' if encoded as ' + Encoding);
  end;
  if (Charset in [TCharset.Utf16, TCharset.Utf32]) and (Bom = TCharset.Unknown) then
  begin
    Note(
      'hint: The file ''' + Path + ''' is missing a byte order mark (BOM). Please use ' + Family +
          'BE or ' + Family + 'LE (depending on the byte order) as working-tree-encoding.'
    );
    Exit('BOM is required in ''' + Path + ''' if encoded as ' + Encoding);
  end;
  if not DecodeText(Data, Charset, Text) then
    Result := 'failed to encode ''' + Path + ''' from ' + Encoding + ' to UTF-8';
end;

function TConverter.ToStored(const Path: string; const Data: TBytes; Mode: TStoreMode): TBytes;
begin
  Result := Data;
  var Rule := ToStoreRule(Path);
  if Rule.IsNone then
    Exit;
  if Rule.Filter <> '' then
  begin
    var UnusedDelay: Boolean;
    Result := RunFilter(Path, Rule.Filter, 'clean', Data, TOid.Zero, False, UnusedDelay);
  end;
  if (Rule.Encoding <> '') and (Length(Result) > 0) then
  begin
    var Text: TBytes;
    var Problem := DecodeFile(Path, Rule.Encoding, Result, Text);
    if Problem = '' then
      Result := Text
    else if Mode = TStoreMode.Checked then
      raise EPit.Create(Problem)
    else
      Note('error: ' + Problem);
  end;
  if (Rule.Mode <> TTextMode.Binary) and (Length(Result) > 0) then
  begin
    var Counts := CountLines(Result);
    if (Rule.Mode = TTextMode.Text) or not Counts.IsBinary then
    begin
      var Converts := Counts.CrLf > 0;
      if Converts and (Rule.Mode = TTextMode.Auto) and not Renormalize then
        Converts := not StoredHasCrlf(Path);
      CheckLines(Path, Rule, Counts, Converts, Mode);
      if Converts then
        Result := DropCr(Result);
    end;
  end;
  if Rule.Ident then
    Result := CollapseIdent(Result);
end;

function TConverter.TryToWork(
  const Path: string;
  const Data: TBytes;
  const Id: TOid;
  out Converted: TBytes
): Boolean;
begin
  Converted := Data;
  var Rule := ToWriteRule(Path);
  if Rule.IsNone then
    Exit(True);
  if Rule.Ident then
    Converted := ExpandIdent(Converted, Id);
  if Rule.Crlf then
  begin
    var Counts := CountLines(Converted);
    if AddsCr(Rule, Counts) then
      Converted := AddCr(Converted, Counts.Lf);
  end;
  if (Rule.Encoding <> '') and (Length(Converted) > 0) then
  begin
    var Encoded: TBytes;
    if EncodeText(Converted, CharsetOf(Rule.Encoding), Encoded) then
      Converted := Encoded
    else
      Note('error: failed to encode ''' + Path + ''' from UTF-8 to ' + Rule.Encoding);
  end;
  Result := True;
  if Rule.Filter <> '' then
  begin
    var IsDelayed: Boolean;
    Converted := RunFilter(Path, Rule.Filter, 'smudge', Converted, Id, True, IsDelayed);
    Result := not IsDelayed;
  end;
end;

function TConverter.ToWork(const Path: string; const Data: TBytes; const Id: TOid): TBytes;
begin
  if TryToWork(Path, Data, Id, Result) then
    Exit;
  // The filter is waited for
  repeat
    var Ready := ReadyFiles;
    if Length(Ready) = 0 then
      raise EPit.Create(Path + ': the filter did not give the file it has put off');
    for var Name in Ready do
      if (Name = Path) and TryToWork(Path, [], Id, Result) then
        Exit;
  until False;
end;

function TConverter.ReadyFiles: TArray<string>;
begin
  Result := [];
  for var Process in FProcesses.Values.ToArray do
    if Process.CanDo('delay') then
      Result := Result + Process.ReadyFiles;
end;

procedure TConverter.Close;
begin
  for var Process in FProcesses.Values.ToArray do
    Process.Close;
  FProcesses.Clear;
end;

{ ls-files --eol }

function EolText(const Data: TBytes): string;
begin
  var Counts := CountLines(Data);
  if Counts.IsBinary then
    Result := '-text'
  else if (Counts.Lf > 0) and (Counts.CrLf > 0) then
    Result := 'mixed'
  else if Counts.CrLf > 0 then
    Result := 'crlf'
  else if Counts.Lf > 0 then
    Result := 'lf'
  else
    Result := 'none';
end;

function EolAttributeText(const Repo: TRepo; const Path: string): string;
begin
  Result := '';
  var Items := AttributesOf(Repo).Find(Path, ['text', 'eol', 'crlf']);
  var Mode := Items[0];
  if (Mode.State = TAttributeState.Unspecified) or
      (Mode.State = TAttributeState.HasValue) and (Mode.Value <> 'auto') then
    if Items[2].State <> TAttributeState.Unspecified then
      Mode := Items[2];
  var Eol := '';
  if (Items[1].State = TAttributeState.HasValue) and
      ((Items[1].Value = 'lf') or (Items[1].Value = 'crlf')) then
    Eol := ' eol=' + Items[1].Value;
  case Mode.State of
    TAttributeState.IsUnset: Exit('-text');
    TAttributeState.IsSet: Exit('text' + Eol);
    TAttributeState.HasValue:
      if Mode.Value = 'auto' then
        Exit('text=auto' + Eol)
      else if Mode.Value = 'input' then
        Exit('text eol=lf');
  end;
  if Eol <> '' then
    Result := 'text' + Eol;
end;

{ The ones of each repository }

var
  Known: TArray<TPair<string, TConverter>>;

function ConverterOf(const Repo: TRepo): TConverter;
begin
  for var Item in Known do
    if Item.Key = Repo.GitDir then
      Exit(Item.Value);
  Result := TConverter.Create(Repo);
  Known := Known + [TPair<string, TConverter>.Create(Repo.GitDir, Result)];
end;

procedure CloseConverters;
begin
  for var Item in Known do
    Item.Value.Close;
  Known := [];
end;

end.
