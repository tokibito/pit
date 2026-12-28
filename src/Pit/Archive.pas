unit Pit.Archive;

// Archives of trees (git-archive): tar, tar.gz and zip.

interface

procedure RegisterArchive;

implementation

uses
  Pit.Attributes,
  Pit.Base,
  Pit.Command,
  Pit.Convert,
  Pit.Dates,
  Pit.Diff,
  Pit.Drivers,
  Pit.Files,
  Pit.Format,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.Packets,
  Pit.PathSpec,
  Pit.Platform,
  Pit.RefSpecs,
  Pit.Repo,
  Pit.Revisions,
  Pit.Serving,
  Pit.Transport,
  Pit.Urls,
  Puy.Console,
  Puy.OS,
  Puy.Process,
  System.Classes,
  System.Hash,
  System.IOUtils,
  System.SysUtils,
  System.ZLib;

type
  TArchiveEntry = record
    Path: string;
    Mode: Integer;
    // Names the entry where its path is too long
    Id: TOid;
    // For a link its target
    Data: TBytes;
    // Not text, as the attributes or the contents say
    IsBinary: Boolean;
  end;

  // Gets the entries in order
  TArchiveWriter = class(TRefObject)
  protected
    FTarget: TByteBuilder;
    FTime: Int64;
    // The commit, or zero when only a tree is known
    FCommit: TOid;
  public
    constructor Create(const Time: Int64; const Commit: TOid);
    procedure Start; virtual;
    procedure Add(const Entry: TArchiveEntry); virtual; abstract;
    function Finish: TBytes; virtual; abstract;
  end;

  TTarWriter = class(TArchiveWriter)
  private
    FMask: Integer;
    procedure Pad;
    procedure Header(
      const Name, Prefix, Link: string;
      Kind: Char;
      Mode, Size: Integer
    );
    procedure Extended(const Id: TOid; const Records: string);
  public
    constructor Create(const Time: Int64; const Commit: TOid; Mask: Integer);
    procedure Start; override;
    procedure Add(const Entry: TArchiveEntry); override;
    function Finish: TBytes; override;
  end;

  TZipWriter = class(TArchiveWriter)
  private
    FDirectory: TByteBuilder;
    FCount: Integer;
    FLevel: Integer;
  public
    constructor Create(const Time: Int64; const Commit: TOid; Level: Integer);
    procedure Add(const Entry: TArchiveEntry); override;
    function Finish: TBytes; override;
  end;

function LevelOf(Level: Integer): TZCompressionLevel;
begin
  if Level < 0 then
    Result := TZCompressionLevel.zcDefault
  else if Level = 0 then
    Result := TZCompressionLevel.zcNone
  else if Level < 4 then
    Result := TZCompressionLevel.zcFastest
  else if Level < 8 then
    Result := TZCompressionLevel.zcDefault
  else
    Result := TZCompressionLevel.zcMax;
end;

// The deflated data without the header and the checksum of zlib
function RawDeflate(const Data: TBytes; Level: Integer): TBytes;
begin
  var Packed_: TBytes;
  ZCompress(Data, Packed_, LevelOf(Level));
  Result := Copy(Packed_, 2, Length(Packed_) - 6);
end;

procedure AddLE16(const Target: TByteBuilder; Value: Integer);
begin
  Target.AddByte(Value and $FF);
  Target.AddByte(Value shr 8 and $FF);
end;

procedure AddLE32(const Target: TByteBuilder; const Value: Int64);
begin
  AddLE16(Target, Integer(Value and $FFFF));
  AddLE16(Target, Integer(Value shr 16 and $FFFF));
end;

{ TArchiveWriter }

constructor TArchiveWriter.Create(const Time: Int64; const Commit: TOid);
begin
  inherited Create;
  FTarget := TByteBuilder.Create;
  FTime := Time;
  FCommit := Commit;
end;

procedure TArchiveWriter.Start;
begin
end;

{ TTarWriter }

const
  BlockSize = 512;
  // Archives are filled up to whole records of tar
  RecordSize = 20 * BlockSize;

constructor TTarWriter.Create(const Time: Int64; const Commit: TOid; Mask: Integer);
begin
  inherited Create(Time, Commit);
  FMask := Mask;
end;

procedure TTarWriter.Pad;
begin
  var Rest := FTarget.Size mod BlockSize;
  if Rest = 0 then
    Exit;
  var Zeros: TBytes;
  SetLength(Zeros, BlockSize - Rest);
  FTarget.Add(Zeros);
end;

procedure TTarWriter.Header(
  const Name, Prefix, Link: string;
  Kind: Char;
  Mode, Size: Integer
);
begin
  var Block: TBytes;
  SetLength(Block, BlockSize);
  var Put: TProc<Integer, string> :=
      procedure(At: Integer; Text: string)
      begin
        for var B in BytesOf(Text) do
        begin
          Block[At] := B;
          Inc(At);
        end;
      end;
  Put(0, Name);
  Put(100, IntToOctal(Mode).PadLeft(7, '0'));
  Put(108, '0000000');
  Put(116, '0000000');
  Put(124, IntToOctal(Size).PadLeft(11, '0'));
  var Time := '';
  var Rest := FTime;
  repeat
    Time := (Rest and 7).ToString + Time;
    Rest := Rest shr 3;
  until Rest = 0;
  Put(136, Time.PadLeft(11, '0'));
  Put(156, Kind);
  Put(157, Link);
  Put(257, 'ustar'#0'00');
  Put(265, 'root');
  Put(297, 'root');
  Put(329, '0000000');
  Put(337, '0000000');
  Put(345, Prefix);
  // The checksum counts as spaces for itself
  var Sum := 8 * 32;
  for var B in Block do
    Inc(Sum, B);
  Put(148, IntToOctal(Sum).PadLeft(7, '0'));
  FTarget.Add(Block);
end;

// A line `SIZE NAME=VALUE` that counts itself
function PaxRecord(const Name, Value: string): string;
begin
  var Rest := ' ' + Name + '=' + Value + NewLine;
  var Size := Length(BytesOf(Rest));
  var Total := Size + Length(Size.ToString);
  while Size + Length(Total.ToString) <> Total do
    Total := Size + Length(Total.ToString);
  Result := Total.ToString + Rest;
end;

procedure TTarWriter.Extended(const Id: TOid; const Records: string);
begin
  var Data := BytesOf(Records);
  if Id.IsZero then
    Header('pax_global_header', '', '', 'g', $1B6, Length(Data))
  else
    Header(Id.ToHex + '.paxheader', '', '', 'x', $1B6, Length(Data));
  FTarget.Add(Data);
  Pad;
end;

procedure TTarWriter.Start;
begin
  if not FCommit.IsZero then
    Extended(TOid.Zero, PaxRecord('comment', FCommit.ToHex));
end;

procedure TTarWriter.Add(const Entry: TArchiveEntry);
begin
  var Kind := '0';
  var Mode := Entry.Mode;
  var Size := Length(Entry.Data);
  var Link := '';
  var Records := '';
  case Entry.Mode of
    ModeTree, ModeSubmodule:
    begin
      Kind := '5';
      Mode := $1FF and not FMask;
      Size := 0;
    end;
    ModeLink:
    begin
      Kind := '2';
      Mode := $1FF;
      Size := 0;
      Link := TextOf(Entry.Data);
    end;
  else
    // Everybody may read what the owner may
    if Entry.Mode and $49 <> 0 then
      Mode := $1FF and not FMask
    else
      Mode := $1B6 and not FMask;
  end;
  var Name := Entry.Path;
  var Prefix := '';
  if Length(BytesOf(Name)) > 100 then
  begin
    // A part of the directories goes into the prefix when both are short enough then
    var Bytes := BytesOf(Name);
    var Cut := 155;
    if Cut > High(Bytes) - 1 then
      Cut := High(Bytes) - 1;
    while (Cut > 0) and (Bytes[Cut] <> Ord('/')) do
      Dec(Cut);
    if (Cut > 0) and (Length(Bytes) - Cut - 1 <= 100) then
    begin
      Prefix := TextOf(Bytes, 0, Cut);
      Name := TextOf(Bytes, Cut + 1, Length(Bytes) - Cut - 1);
    end
    else
    begin
      Records := PaxRecord('path', Name);
      Name := Entry.Id.ToHex + '.data';
    end;
  end;
  if Length(BytesOf(Link)) > 100 then
  begin
    Records := Records + PaxRecord('linkpath', Link);
    Link := 'see ' + Entry.Id.ToHex + '.paxheader';
  end;
  if Records <> '' then
    Extended(Entry.Id, Records);
  Header(Name, Prefix, Link, Kind, Mode, Size);
  if Size > 0 then
  begin
    FTarget.Add(Entry.Data);
    Pad;
  end;
end;

function TTarWriter.Finish: TBytes;
begin
  // At least two empty blocks
  var Size := FTarget.Size + 2 * BlockSize;
  Size := (Size + RecordSize - 1) div RecordSize * RecordSize;
  var Zeros: TBytes;
  SetLength(Zeros, Size - FTarget.Size);
  FTarget.Add(Zeros);
  Result := FTarget.ToBytes;
end;

{ TZipWriter }

constructor TZipWriter.Create(const Time: Int64; const Commit: TOid; Level: Integer);
begin
  inherited Create(Time, Commit);
  FDirectory := TByteBuilder.Create;
  FLevel := Level;
end;

procedure TZipWriter.Add(const Entry: TArchiveEntry);
const
  Deflated = 8;
begin
  // The local time in the format of DOS
  var Date := FormatIsoDate(FTime, LocalZone(FTime));
  var Number: TFunc<Integer, Integer, Integer> :=
      function(At, Count: Integer): Integer
      begin
        Result := StrToInt(Date.Substring(At, Count));
      end;
  var DosDate := (Number(0, 4) - 1980) shl 9 or Number(5, 2) shl 5 or Number(8, 2);
  var DosTime := Number(11, 2) shl 11 or Number(14, 2) shl 5 or Number(17, 2) div 2;

  var IsFolder := (Entry.Mode = ModeTree) or (Entry.Mode = ModeSubmodule);
  var Data := Entry.Data;
  if IsFolder then
    Data := [];
  var Stored := Data;
  var Method := 0;
  if not IsFolder and (Entry.Mode <> ModeLink) and (FLevel <> 0) and (Length(Data) > 0) then
  begin
    var Packed_ := RawDeflate(Data, FLevel);
    if Length(Packed_) < Length(Data) then
    begin
      Stored := Packed_;
      Method := Deflated;
    end;
  end;
  var Name := BytesOf(Entry.Path);
  var Flags := 0;
  for var B in Name do
    if B > 127 then
      Flags := $800;
  var Common := TByteBuilder.Create;
  AddLE16(Common, 10);
  AddLE16(Common, Flags);
  AddLE16(Common, Method);
  AddLE16(Common, DosTime);
  AddLE16(Common, DosDate);
  AddLE32(Common, Int64(THashCRC32.GetHashValue(Data)));
  AddLE32(Common, Length(Stored));
  AddLE32(Common, Length(Data));
  AddLE16(Common, Length(Name));
  AddLE16(Common, 9);
  // The time in UTC
  var Extra := TByteBuilder.Create;
  Extra.AddText('UT');
  AddLE16(Extra, 5);
  Extra.AddByte(1);
  AddLE32(Extra, FTime);

  var Offset := FTarget.Size;
  FTarget.AddText('PK'#3#4);
  FTarget.Add(Common.ToBytes);
  FTarget.Add(Name);
  FTarget.Add(Extra.ToBytes);
  FTarget.Add(Stored);

  // Only programs and links need the mode of Unix
  var Creator := 0;
  var Attributes: Int64 := 0;
  if Entry.Mode = ModeLink then
  begin
    Creator := $317;
    Attributes := Int64($A1FF) shl 16;
  end
  else if IsFolder then
    Attributes := $10
  else if Entry.Mode and $49 <> 0 then
  begin
    Creator := $317;
    Attributes := Int64(Entry.Mode) shl 16;
  end;
  FDirectory.AddText('PK'#1#2);
  AddLE16(FDirectory, Creator);
  FDirectory.Add(Common.ToBytes);
  AddLE16(FDirectory, 0);
  AddLE16(FDirectory, 0);
  AddLE16(FDirectory, Ord(not IsFolder and not Entry.IsBinary));
  AddLE32(FDirectory, Attributes);
  AddLE32(FDirectory, Offset);
  FDirectory.Add(Name);
  FDirectory.Add(Extra.ToBytes);
  Inc(FCount);
end;

function TZipWriter.Finish: TBytes;
begin
  if FCount > $FFFF then
    raise EPit.Create('a zip file with more than 65535 entries is not supported');
  var Offset := FTarget.Size;
  FTarget.Add(FDirectory.ToBytes);
  FTarget.AddText('PK'#5#6);
  AddLE32(FTarget, 0);
  AddLE16(FTarget, FCount);
  AddLE16(FTarget, FCount);
  AddLE32(FTarget, FDirectory.Size);
  AddLE32(FTarget, Offset);
  if FCommit.IsZero then
    AddLE16(FTarget, 0)
  else
  begin
    AddLE16(FTarget, HexSize);
    FTarget.AddText(FCommit.ToHex);
  end;
  Result := FTarget.ToBytes;
end;

{ archive }

function Gzip(const Data: TBytes; Level: Integer): TBytes;
begin
  var Target := TByteBuilder.Create;
  Target.Add([$1F, $8B, 8, 0, 0, 0, 0, 0, 0, 3]);
  Target.Add(RawDeflate(Data, Level));
  AddLE32(Target, Int64(THashCRC32.GetHashValue(Data)));
  AddLE32(Target, Length(Data));
  Result := Target.ToBytes;
end;

// `$Format:...$` with the values of the commit
function Substitute(const Repo: TRepo; const Data: TBytes; const Commit: TCommit): TBytes;
const
  Mark = '$Format:';
begin
  var Utf8 := IsUtf8(Data);
  var Text := ToLossless(Data, Utf8);
  if not Text.Contains(Mark) then
    Exit(Data);
  var Target := TByteBuilder.Create;
  while True do
  begin
    var Start := Text.IndexOf(Mark);
    if Start < 0 then
      Break;
    var Stop := Text.IndexOf('$', Start + Length(Mark));
    if Stop < 0 then
      Break;
    Target.Add(FromLossless(Text.Substring(0, Start), Utf8));
    var Pattern := Text.Substring(Start + Length(Mark), Stop - Start - Length(Mark));
    Target.AddText(
      TCommitFormat.Create(Repo, 'format:' + Pattern, False, False, False).Show(Commit)
    );
    Text := Text.Substring(Stop + 1);
  end;
  Target.Add(FromLossless(Text, Utf8));
  Result := Target.ToBytes;
end;

function FormatsOf(const Repo: TRepo): TArray<string>;
begin
  Result := ['tar', 'tgz', 'tar.gz'];
  if Repo <> nil then
    for var Name in Repo.Config.Subsections('tar') do
      if (Repo.Config.Get('tar.' + Name + '.command') <> '') and (Name <> 'tgz') and
          (Name <> 'tar.gz') then
        Result := Result + [Name];
  Result := Result + ['zip'];
end;

function MaskOf(const Repo: TRepo): Integer;
begin
  var Text := Repo.Config.Get('tar.umask', '0002');
  // The mask of the process, which can not be asked for: what a new file gets
  if Text = 'user' then
  begin
    var Path := TempDirectory + '/.pit-umask-' + GetProcessId.ToString;
    MakeDirectories(Path);
    var Permissions := TFile.GetPermissions(Path);
    RemoveDir(Path);
    Result := $1FF;
    var Bits: TArray<TFilePermission> := [
      TFilePermission.fpOtherExecute,
      TFilePermission.fpOtherWrite,
      TFilePermission.fpOtherRead,
      TFilePermission.fpGroupExecute,
      TFilePermission.fpGroupWrite,
      TFilePermission.fpGroupRead,
      TFilePermission.fpOwnerExecute,
      TFilePermission.fpOwnerWrite,
      TFilePermission.fpOwnerRead
    ];
    for var I := 0 to High(Bits) do
      if Bits[I] in Permissions then
        Result := Result and not (1 shl I);
    Exit;
  end;
  Result := OctalToInt(Text);
end;

type
  TExtraFile = record
    Path: string;
    Data: TBytes;
    Mode: Integer;
  end;

// The files that are added need the prefix that was given before them
procedure ReadExtras(
  const Context: TContext;
  out Prefix: string;
  out Extras: TArray<TExtraFile>
);
begin
  Prefix := '';
  Extras := [];
  var I := 0;
  while I < Length(Context.Arguments) do
  begin
    var Text := Context.Arguments[I];
    Inc(I);
    if Text = '--' then
      Exit;
    var Name := Text;
    var Value := '';
    var Equal := Text.IndexOf('=');
    if Equal >= 0 then
    begin
      Name := Text.Substring(0, Equal);
      Value := Text.Substring(Equal + 1);
    end
    else if ((Name = '--prefix') or (Name = '--add-file') or (Name = '--add-virtual-file')) and
        (I < Length(Context.Arguments)) then
    begin
      Value := Context.Arguments[I];
      Inc(I);
    end;
    var Item := Default(TExtraFile);
    case Name of
      '--prefix': Prefix := Value;
      '--no-prefix': Prefix := '';
      '--add-file':
      begin
        var Path := Context.FullPath(Value);
        if not IsFile(Path) then
          raise EPit.CreateFmt('File not found: %s', [Value]);
        Item.Path := Prefix + NameOf(SlashPath(Value));
        Item.Data := ReadFile(Path);
        Item.Mode := ModeFile;
        if StateOf(Path).Executable then
          Item.Mode := ModeExecutable;
        Extras := Extras + [Item];
      end;
      '--add-virtual-file':
      begin
        var Rest := Value;
        if not TakeQuoted(Rest, Item.Path) then
        begin
          var Colon := Rest.IndexOf(':');
          if Colon < 0 then
            raise EPit.CreateFmt('missing colon: ''%s''', [Value]);
          Item.Path := Rest.Substring(0, Colon);
          Rest := Rest.Substring(Colon);
        end;
        if not Rest.StartsWith(':') then
          raise EPit.CreateFmt('missing colon: ''%s''', [Value]);
        if Item.Path = '' then
          raise EPit.CreateFmt('empty file name: ''%s''', [Value]);
        Item.Data := BytesOf(Rest.Substring(1));
        Item.Mode := ModeFile;
        Extras := Extras + [Item];
      end;
    end;
  end;
end;

// `archive --remote` for another computer. Returns the exit code
function FetchArchive(const Context: TContext; const Args: TArgs; const Url: string): Integer;
begin
  var Given: TArray<string> := [];
  var Skips := False;
  for var Text in Context.Arguments do
  begin
    // These are for this side
    if Skips then
    begin
      Skips := False;
      Continue;
    end;
    if (Text = '--remote') or (Text = '--exec') or (Text = '--output') or (Text = '-o') then
    begin
      Skips := True;
      Continue;
    end;
    if Text.StartsWith('--remote=') or Text.StartsWith('--exec=') or
        Text.StartsWith('--output=') or Text.StartsWith('-o') then
      Continue;
    Given := Given + [Text];
  end;
  var Output := Args.Get('output');
  if not Args.Has('format') then
    for var Name in ['tar.gz', 'tgz', 'zip'] do
      if Output.EndsWith('.' + Name) then
      begin
        Given := ['--format=' + Name] + Given;
        Break;
      end;
  var Options := Default(TRemoteOptions);
  Options.Program_ := Args.Get('exec');
  var Data: TBytes := [];
  try
    Data := RequestArchive(Url, Context.Directory, Context.Repo.Config, Options, Given);
  except
    on E: EPit do
    begin
      if not E.Message.StartsWith('remote error: git upload-archive') then
        raise;
      Note('remote: ' + E.Message.Substring(Length('remote error: ')));
      Exit(1);
    end;
  end;
  if Length(Data) = 0 then
    Exit(1);
  if (Output <> '') and (Output <> '-') then
    WriteFile(Context.FullPath(Output), Data)
  else
    EmitBytes(Data);
  Result := 0;
end;

var
  // The repository that a client asks for an archive of. nil otherwise
  Served: TRepo;

function RunArchive(const Context: TContext): Integer;
const
  Usage = 'usage: pit archive [<options>] <tree-ish> [<path>...]'#10'   or: pit archive --list';
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'format= prefix= add-file= add-virtual-file= o|output= worktree-attributes v|verbose ' +
        'mtime= # l|list remote= exec='
  );
  Result := 0;
  if (Served <> nil) and (Args.Has('output') or Args.Has('remote') or Args.Has('exec')) then
    raise EPit.Create('a client may not use --output, --remote or --exec');
  if Args.Has('remote') then
  begin
    var Url := RemoteSettings(Context.Repo.Config, Args.Get('remote')).Url;
    if (LocationOf(Url).Kind <> TTransportKind.Local) or Args.Has('exec') then
      Exit(FetchArchive(Context, Args, Url));
  end;
  if Args.Has('list') then
  begin
    var Repo: TRepo := Served;
    try
      if Repo = nil then
        Repo := Context.Repo;
    except
      on EPit do
        Repo := nil;
    end;
    for var Name in FormatsOf(Repo) do
      EmitLine(Name);
    Exit;
  end;
  var Prefix: string;
  var Extras: TArray<TExtraFile>;
  if Served <> nil then
    for var Text in Context.Arguments do
      if Text.StartsWith('--add-file') then
        raise EPit.Create('a client may not add files of the server');
  ReadExtras(Context, Prefix, Extras);
  var Names := Args.All;
  if Length(Names) = 0 then
    raise EPit.CreateError(Usage, 129);
  var IsRemote := Args.Has('remote') or (Served <> nil);
  var Repo := Served;
  if Args.Has('remote') then
    Repo := OpenServed(
      Context.FullPath(
        LocationOf(RemoteSettings(Context.Repo.Config, Args.Get('remote')).Url).Path
      ),
      False
    )
  else if Repo = nil then
    Repo := Context.Repo;
  // Others may only have what the references name
  if IsRemote and (FullRefName(Repo, Names[0].Split([':'])[0]) = '') and
      not Repo.Config.GetBool('uploadarchive.allowunreachable', False) then
    raise EPit.CreateFmt('no such ref: %s', [Names[0].Split([':'])[0]]);

  // The format, the name of the file tells it too
  var Output := Args.Get('output');
  var Format := Args.Get('format');
  if Format = '' then
    for var Name in FormatsOf(Repo) do
      if Output.EndsWith('.' + Name) then
        Format := Name;
  if Format = '' then
    Format := 'tar';
  var IsKnown := False;
  for var Name in FormatsOf(Repo) do
    IsKnown := IsKnown or (Name = Format);
  // Programs of the server only run when it wants that
  if IsRemote and (Repo.Config.Get('tar.' + Format + '.command') <> '') and
      not Repo.Config.GetBool(
        'tar.' + Format + '.remote',
        (Format = 'tgz') or (Format = 'tar.gz')
      ) then
    IsKnown := False;
  if not IsKnown then
    raise EPit.CreateFmt('Unknown archive format ''%s''', [Format]);
  var Level := Args.GetInt('#', -1);
  if (Format = 'tar') and (Level >= 0) then
    raise EPit.CreateFmt('Argument not supported for format ''tar'': -%d', [Level]);

  var Id: TOid;
  if not TryResolve(Repo, Names[0], Id) then
    raise EPit.CreateFmt('not a valid object name: %s', [Names[0]]);
  var CommitId: TOid;
  var Commit: TCommit := nil;
  var Time: Int64 := 0;
  if Repo.Objects.TryPeel(Id, TObjectKind.Commit, CommitId) then
  begin
    Commit := Repo.Objects.ReadCommit(CommitId);
    Time := Commit.Time;
  end
  else
  begin
    CommitId := TOid.Zero;
    Time := Int64.Parse(DateFrom('').Split([' '])[0]);
  end;
  if Args.Has('mtime') then
    Time := Int64.Parse(ParseDate(Args.Get('mtime')).Split([' '])[0]);
  var Tree: TOid;
  if not Repo.Objects.TryPeel(Id, TObjectKind.Tree, Tree) then
    raise EPit.CreateFmt('not a tree object: %s', [Id.ToHex]);
  // The attributes are the ones of the whole tree
  var Whole := Tree;
  // From a subdirectory only what is below it
  var Below := Repo.Prefix;
  if IsRemote then
    Below := '';
  for var Part in Below.Split(['/']) do
  begin
    if Part = '' then
      Continue;
    var Next := EmptyTree;
    for var Entry in Repo.Objects.ReadTree(Tree) do
      if (Entry.Name = Part) and Entry.IsTree then
        Next := Entry.Id;
    Tree := Next;
  end;

  var Attributes: TAttributes := nil;
  if Args.Has('worktree-attributes') then
    Attributes := AttributesOf(Repo)
  else
  begin
    Attributes := TAttributes.Create(Repo, TAttributeOrigin.FromTree);
    Attributes.UseTree(Whole);
  end;
  var Converter := ConverterOf(Repo);
  Converter.Source := Attributes;
  Converter.Treeish := CommitId;

  var Writer: TArchiveWriter := nil;
  if Format = 'zip' then
    Writer := TZipWriter.Create(Time, CommitId, Level)
  else
    Writer := TTarWriter.Create(Time, CommitId, MaskOf(Repo));
  Writer.Start;
  var Put: TProc<TArchiveEntry> :=
      procedure(Entry: TArchiveEntry)
      begin
        if Args.Has('verbose') then
          Note(Entry.Path);
        Writer.Add(Entry);
      end;
  if Prefix.EndsWith('/') then
  begin
    var Entry := Default(TArchiveEntry);
    Entry.Path := Prefix;
    Entry.Mode := ModeTree;
    Entry.Id := Tree;
    Put(Entry);
  end;

  var Spec := TPathSpec.Create(Repo, Copy(Names, 1, Length(Names)));
  // Directories that are only written when something in them is
  var Pending := TVec<TArchiveEntry>.Create;
  var AddTree: TProc<TOid, string> := nil;
  AddTree :=
      procedure(TreeId: TOid; Folder: string)
      begin
        for var Item in Repo.Objects.ReadTree(TreeId) do
        begin
          var Path := JoinPath(Folder, Item.Name);
          var IsFolder := Item.IsTree or (Item.Mode = ModeSubmodule);
          var Shown := Below + Path;
          if Item.IsTree and not Spec.IsEmpty and not Spec.CanMatchBelow(Shown) then
            Continue;
          if not Item.IsTree and not Spec.IsEmpty and not Spec.Matches(Shown) then
            Continue;
          var Rules := Attributes.Find(Shown, ['export-ignore', 'export-subst'], IsFolder);
          if Rules[0].State = TAttributeState.IsSet then
            Continue;
          var Entry := Default(TArchiveEntry);
          Entry.Path := Prefix + Path;
          Entry.Mode := Item.Mode;
          Entry.Id := Item.Id;
          if IsFolder then
            Entry.Path := Entry.Path + '/';
          if Item.IsTree then
          begin
            Pending.Add(Entry);
            var Depth := Pending.Count;
            // The directory itself was asked for
            if Spec.IsEmpty or Spec.Matches(Shown) then
            begin
              for var Parent in Pending.ToArray do
                Put(Parent);
              Pending.Clear;
              Depth := 0;
            end;
            AddTree(Item.Id, Path);
            if (Depth > 0) and (Pending.Count >= Depth) then
              Pending.Truncate(Depth - 1);
            Continue;
          end;
          for var Parent in Pending.ToArray do
            Put(Parent);
          Pending.Clear;
          if Item.Mode <> ModeSubmodule then
          begin
            Entry.Data := Repo.Objects.ReadBlob(Item.Id);
            if Item.Mode <> ModeLink then
            begin
              Entry.Data := Converter.ToWork(Shown, Entry.Data, Item.Id);
              if (Rules[1].State = TAttributeState.IsSet) and (Commit <> nil) then
                Entry.Data := Substitute(Repo, Entry.Data, Commit);
              var Driver := Attributes.Get(Shown, 'diff');
              Entry.IsBinary := (Driver.State = TAttributeState.IsUnset) or
                  (Driver.State <> TAttributeState.IsSet) and IsBinary(Entry.Data);
            end;
          end;
          Put(Entry);
        end;
      end;
  AddTree(Tree, '');
  for var Item in Spec.Items do
    if not Item.Used and not Item.Excluded then
      if not Item.Path.StartsWith(Below) then
        raise EPit.CreateFmt(
          'pathspec ''%s'' matches files outside the current directory',
          [Item.Text]
        )
      else
        raise EPit.CreateFmt('pathspec ''%s'' did not match any files', [Item.Text]);
  for var Extra in Extras do
  begin
    var Entry := Default(TArchiveEntry);
    Entry.Path := Extra.Path;
    Entry.Mode := Extra.Mode;
    Entry.Data := Extra.Data;
    Entry.Id := HashObject(TObjectKind.Blob, Extra.Data);
    Entry.IsBinary := IsBinary(Extra.Data);
    Put(Entry);
  end;

  var Data := Writer.Finish;
  if (Format <> 'tar') and (Format <> 'zip') then
  begin
    var Line := Repo.Config.Get('tar.' + Format + '.command');
    if (Line = '') or (Line = 'git archive gzip') then
      Data := Gzip(Data, Level)
    else
    begin
      if Level >= 0 then
        Line := Line + ' -' + Level.ToString;
      FlushOutput;
      var Made := ShellCommand(Line, []).Input(Data).Stderr(TStdio.Inherit).Output(False);
      if not Made.Status.Success then
        raise EPit.CreateFmt('''%s'' filter reported error', [Line]);
      Data := Made.Stdout;
    end;
  end;
  if (Output <> '') and (Output <> '-') then
    WriteFile(Context.FullPath(Output), Data)
  else
    EmitBytes(Data);
end;

// The other side of `archive --remote`
function RunUploadArchive(const Context: TContext): Integer;
begin
  if Length(Context.Arguments) <> 1 then
    raise EPit.CreateError('usage: pit upload-archive <repository>', 129);
  var Source := TPacketReader.Create(TConsole.Input);
  var Arguments: TArray<string> := [];
  var Line: string;
  while Source.NextLine(Line) do
  begin
    if not Line.StartsWith('argument ') then
      raise EPit.Create('''argument'' token or flush expected');
    if Length(Arguments) >= 63 then
      raise EPit.Create('Too many options (>63)');
    Arguments := Arguments + [Line.Substring(9)];
  end;
  var Target := TPacketWriter.Create;
  Target.Line('ACK');
  Target.Flush;
  Result := 0;
  try
    Served := OpenServed(Context.FullPath(Context.Arguments[0]), False);
    Context.Arguments := Arguments;
    Target.Band(
      1,
      CaptureOutput(
        procedure
        begin
          RunArchive(Context);
        end
      )
    );
  except
    on E: EPit do
    begin
      Target.Band(2, BytesOf(E.Prefix + E.Message + NewLine));
      Target.Band(3, BytesOf('git upload-archive: archiver died with error'));
      Result := 128;
    end;
  end;
  Target.Flush;
  EmitBytes(Target.ToBytes);
end;

procedure RegisterArchive;
begin
  RegisterCommand('upload-archive', 'Send an archive to a client', RunUploadArchive);
  RegisterCommand('archive', 'Make an archive of the files of a commit', RunArchive);
end;

end.
