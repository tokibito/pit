unit Pit.MultiPackWriter;

// Writes the multi-pack-index (gitformat-pack) and the command `multi-pack-index`.

interface

uses
  Pit.Base,
  Pit.Repo,
  System.SysUtils;

// Makes the index of all packs, or of those with the names (without extension). Preferred wins when
// several packs have an object, then the newest one. Returns False when there are no packs.
function WriteMultiPack(const Repo: TRepo): Boolean; overload;
function WriteMultiPack(
  const Repo: TRepo;
  const Names: TArray<string>;
  const Preferred: string = ''
): Boolean; overload;
function MultiPackPath(const Repo: TRepo): string;

procedure RegisterMultiPack;

implementation

uses
  Pit.Command,
  Pit.Files,
  Pit.MultiPack,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.PackWriter,
  Puy.Console,
  System.Generics.Collections;

function MultiPackPath(const Repo: TRepo): string;
begin
  Result := Repo.Objects.Directory + '/pack/multi-pack-index';
end;

function WriteMultiPack(const Repo: TRepo): Boolean;
begin
  Result := WriteMultiPack(Repo, nil, '');
end;

type
  TPackedObject = record
    Id: TOid;
    Pack: Integer;
    Offset: Int64;
  end;

function WriteMultiPack(
  const Repo: TRepo;
  const Names: TArray<string>;
  const Preferred: string
): Boolean;
begin
  var Packs: TArray<TPack> := [];
  var Sorted: TArray<string> := [];
  var ByName := TDictionary<string, TPack>.Create;
  var Taken := TDictionary<TOid, Integer>.Create;
  try
    for var Pack in Repo.Objects.Packs do
      if (Names = nil) or TArray.Contains<string>(Names, NameOf(Pack.Path)) then
      begin
        ByName.Add(NameOf(Pack.Path), Pack);
        Sorted := Sorted + [NameOf(Pack.Path)];
      end;
    if Length(Sorted) = 0 then
      Exit(False);
    TArray.Sort<string>(Sorted);
    // One that is up to date knows which pack was preferred
    if (Names = nil) and (Preferred = '') and IsFile(MultiPackPath(Repo)) and
        (string.Join('/', TMultiPack.Create(MultiPackPath(Repo)).PackNames) =
        string.Join('/', Sorted)) then
      Exit(True);
    for var Name in Sorted do
      Packs := Packs + [ByName[Name]];

    // The packs in the order in which they win
    var Order: TArray<Integer> := [];
    var Times: TArray<Int64> := [];
    for var I := 0 to High(Packs) do
    begin
      // git compares seconds. Among equal ones it takes the first of the directory, which can be
      // any; here it is the first by the name.
      var Time := StateOf(Packs[I].Path + '.pack').Modified div 1000000000;
      if (Preferred <> '') and (NameOf(Packs[I].Path) = Preferred) then
        Time := High(Int64);
      Times := Times + [Time];
      Order := Order + [I];
      var At := High(Order);
      while (At > 0) and (Times[Order[At - 1]] < Time) do
      begin
        Exchange(Order, At - 1, At);
        Dec(At);
      end;
    end;
    var Found := TVec<TPackedObject>.Create;
    for var Number in Order do
      for var I := 0 to Packs[Number].Count - 1 do
      begin
        var Item := Default(TPackedObject);
        Item.Id := Packs[Number].IdAt(I);
        if not Taken.TryAdd(Item.Id, Found.Count) then
          Continue;
        Item.Pack := Number;
        Item.Offset := Packs[Number].OffsetAt(I);
        Found.Add(Item);
      end;
    var Items := Found.ToArray;
    var Ids: TArray<TOid>;
    SetLength(Ids, Length(Items));
    for var I := 0 to High(Items) do
      Ids[I] := Items[I].Id;

    var PackNames := TByteBuilder.Create;
    for var Name in Sorted do
      PackNames.AddText(Name + '.idx'#0);
    while PackNames.Size mod 4 <> 0 do
      PackNames.AddByte(0);
    var Fanout := TByteBuilder.Create;
    var NameTable := TByteBuilder.Create;
    var Offsets := TByteBuilder.Create;
    var Large := TByteBuilder.Create;
    var LargeCount := 0;
    // The table of large offsets is only there when one does not fit into 32 bits
    var NeedsLarge := False;
    for var Item in Items do
      NeedsLarge := NeedsLarge or (Item.Offset > $FFFFFFFF);
    var At := 0;
    var ById := SortedOrder(Ids);
    for var First := 0 to 255 do
    begin
      while (At < Length(ById)) and (Integer(Ids[ById[At]].A shr 56) <= First) do
        Inc(At);
      Fanout.AddBE32(At);
    end;
    for var Position in ById do
    begin
      var Item := Items[Position];
      Item.Id.AppendTo(NameTable);
      Offsets.AddBE32(Item.Pack);
      if NeedsLarge and (Item.Offset >= $80000000) then
      begin
        Offsets.AddBE32($80000000 + LargeCount);
        Large.AddBE64(Item.Offset);
        Inc(LargeCount);
      end
      else
        Offsets.AddBE32(Item.Offset);
    end;
    var ChunkNames: TArray<string> := ['PNAM', 'OIDF', 'OIDL', 'OOFF'];
    var Chunks: TArray<TBytes> := [
      PackNames.ToBytes,
      Fanout.ToBytes,
      NameTable.ToBytes,
      Offsets.ToBytes
    ];
    if NeedsLarge then
    begin
      ChunkNames := ChunkNames + ['LOFF'];
      Chunks := Chunks + [Large.ToBytes];
    end;

    var Target := TByteBuilder.Create;
    Target.AddBE32(MultiPackSignature);
    Target.AddByte(1);
    if OidSize = 32 then
      Target.AddByte(2)
    else
      Target.AddByte(1);
    Target.AddByte(Length(Chunks));
    Target.AddByte(0);
    Target.AddBE32(Length(Packs));
    var Offset := Int64(12 + 12 * (Length(Chunks) + 1));
    for var I := 0 to High(Chunks) do
    begin
      Target.AddText(ChunkNames[I]);
      Target.AddBE64(Offset);
      Inc(Offset, Length(Chunks[I]));
    end;
    Target.AddBE32(0);
    Target.AddBE64(Offset);
    for var Chunk in Chunks do
      Target.Add(Chunk);
    Target.Add(ChecksumOf(Target.ToBytes));
    var Lock := TLockFile.Create(MultiPackPath(Repo));
    // The bitmap belongs to the old one
    for var Entry in TFileSystem.Host.ListDirectory(Repo.Objects.Directory + '/pack') do
      if Entry.Name.StartsWith('multi-pack-index-') then
        RemoveFile(Repo.Objects.Directory + '/pack/' + Entry.Name);
    Lock.Commit(Target.ToBytes);
  finally
    ByName.Free;
    Taken.Free;
  end;
  Repo.Objects.Reload;
  Result := True;
end;

function LoadMulti(const Repo: TRepo): TMultiPack;
begin
  Result := nil;
  if IsFile(MultiPackPath(Repo)) then
    Result := TMultiPack.Create(MultiPackPath(Repo));
end;

function FindPack(const Repo: TRepo; const Name: string): TPack;
begin
  for var Pack in Repo.Objects.Packs do
    if NameOf(Pack.Path) = Name then
      Exit(Pack);
  Result := nil;
end;

function Verify(const Repo: TRepo): Integer;
begin
  Result := 0;
  var Problems := 0;
  var Report: TProc<string> :=
      procedure(Text: string)
      begin
        Note('error: ' + Text);
        Inc(Problems);
      end;
  var Multi: TMultiPack := nil;
  try
    Multi := LoadMulti(Repo);
  except
    on E: EPit do
    begin
      Report(E.Message);
      Exit(1);
    end;
  end;
  if Multi = nil then
    Exit;
  var Hash := THasher.Create;
  Hash.Update(Multi.Data, Length(Multi.Data) - OidSize);
  if Hash.Id <> TOid.FromBytes(Multi.Data, Length(Multi.Data) - OidSize) then
    Report('incorrect checksum');
  var Packs: TArray<TPack> := [];
  for var I := 0 to High(Multi.PackNames) do
  begin
    var Pack := FindPack(Repo, Multi.PackNames[I]);
    if Pack = nil then
      Report('failed to load pack in position ' + I.ToString);
    Packs := Packs + [Pack];
  end;
  for var I := 0 to Multi.Count - 1 do
  begin
    var Id := Multi.IdAt(I);
    if (I > 0) and not (Multi.IdAt(I - 1) < Id) then
      Report(
        'oid lookup out of order: oid[' + (I - 1).ToString + '] = ' +
            Multi.IdAt(I - 1).ToHex + ' >= ' + Id.ToHex + ' = oid[' + I.ToString + ']'
      );
    var Number: Integer;
    var Offset: Int64;
    try
      Multi.LocationOf(I, Number, Offset);
    except
      on E: EPit do
      begin
        Report(E.Message);
        Continue;
      end;
    end;
    if Packs[Number] = nil then
      Continue;
    var Position := Packs[Number].Find(Id);
    if Position < 0 then
      Report('failed to load pack entry for oid[' + I.ToString + '] = ' + Id.ToHex)
    else if Packs[Number].OffsetAt(Position) <> Offset then
      Report(
        'incorrect object offset for oid[' + I.ToString + '] = ' + Id.ToHex + ': ' +
            LowerCase(IntToHex(Offset, 1)) + ' != ' +
            LowerCase(IntToHex(Packs[Number].OffsetAt(Position), 1))
      );
  end;
  if Problems > 0 then
    Result := 1;
end;

// How many objects of each pack the index refers to
function CountUses(const Multi: TMultiPack): TArray<Integer>;
begin
  SetLength(Result, Length(Multi.PackNames));
  for var I := 0 to Multi.Count - 1 do
  begin
    var Number: Integer;
    var Offset: Int64;
    Multi.LocationOf(I, Number, Offset);
    Result[Number] := Result[Number] + 1;
  end;
end;

// Deletes packs of which the index uses nothing
procedure Expire(const Repo: TRepo);
const
  Extensions: array[0..5] of string = (
    '.idx',
    '.pack',
    '.rev',
    '.bitmap',
    '.mtimes',
    '.promisor'
  );
begin
  var Multi := LoadMulti(Repo);
  if Multi = nil then
    Exit;
  var Uses_ := CountUses(Multi);
  var Kept: TArray<string> := [];
  var Expired: TArray<string> := [];
  for var I := 0 to High(Uses_) do
  begin
    var Path := Repo.Objects.Directory + '/pack/' + Multi.PackNames[I];
    if (Uses_[I] > 0) or IsFile(Path + '.keep') or IsFile(Path + '.mtimes') then
      Kept := Kept + [Multi.PackNames[I]]
    else
      Expired := Expired + [Path];
  end;
  if Length(Expired) = 0 then
    Exit;
  // Nobody finds the packs any more once the index is written
  Repo.Objects.Reload;
  if Length(Kept) > 0 then
    WriteMultiPack(Repo, Kept)
  else
    RemoveFile(MultiPackPath(Repo));
  for var Path in Expired do
    for var Extension in Extensions do
      RemoveFile(Path + Extension);
  Repo.Objects.Reload;
end;

// Joins small packs into one. The old ones stay until they expire
procedure JoinPacks(const Repo: TRepo; const BatchSize: Int64);
begin
  var Multi := LoadMulti(Repo);
  if Multi = nil then
    Exit;
  var Uses_ := CountUses(Multi);
  var Chosen: TArray<Boolean>;
  SetLength(Chosen, Length(Uses_));
  // From the oldest on
  var Order: TArray<Integer> := [];
  var Times: TArray<Int64> := [];
  for var I := 0 to High(Uses_) do
  begin
    var Path := Repo.Objects.Directory + '/pack/' + Multi.PackNames[I];
    Times := Times + [StateOf(Path + '.pack').Modified div 1000000000];
    if (FindPack(Repo, Multi.PackNames[I]) = nil) or IsFile(Path + '.keep') or
        IsFile(Path + '.mtimes') or IsFile(Path + '.promisor') then
      Continue;
    Order := Order + [I];
    var At := High(Order);
    while (At > 0) and (Times[Order[At - 1]] > Times[I]) do
    begin
      Exchange(Order, At - 1, At);
      Dec(At);
    end;
  end;
  var Total: Int64 := 0;
  var Count := 0;
  for var I in Order do
  begin
    if (BatchSize > 0) and (Total >= BatchSize) then
      Break;
    var Pack := FindPack(Repo, Multi.PackNames[I]);
    if (BatchSize > 0) and (Pack.Count > 0) then
    begin
      var Expected := Pack.Size * Uses_[I] div Pack.Count;
      if Expected >= BatchSize then
        Continue;
      Inc(Total, Expected);
    end;
    Chosen[I] := True;
    Inc(Count);
  end;
  if (Count < 2) or (BatchSize > 0) and (Total < BatchSize) then
    Exit;
  var Items := TVec<TPackItem>.Create;
  for var I := 0 to Multi.Count - 1 do
  begin
    var Number: Integer;
    var Offset: Int64;
    Multi.LocationOf(I, Number, Offset);
    if not Chosen[Number] then
      Continue;
    var Item := Default(TPackItem);
    Item.Id := Multi.IdAt(I);
    Items.Add(Item);
  end;
  if Items.Count = 0 then
    Exit;
  var Pack := WritePackFiles(
    Repo.Objects,
    Items.ToArray,
    TPackSettings.Default,
    Repo.Objects.Directory + '/pack/pack'
  )[0];
  Repo.Objects.Reload;
  // The objects are found in the new pack from now on
  WriteMultiPack(Repo, Multi.PackNames + [NameOf(Pack.Path)], NameOf(Pack.Path));
end;

const
  MultiUsage =
      'usage: pit multi-pack-index [<options>] write [--preferred-pack=<pack>][--refs-snapshot=<path>]'#10 +
      '   or: pit multi-pack-index [<options>] verify'#10 +
      '   or: pit multi-pack-index [<options>] expire'#10 +
      '   or: pit multi-pack-index [<options>] repack [--batch-size=<size>]';

// `10`, `10k`, `10m` or `10g`
function SizeOf_(const Text: string): Int64;
begin
  var Digits := Text.ToLower;
  var Factor: Int64 := 1;
  if Digits.EndsWith('k') then
    Factor := 1024
  else if Digits.EndsWith('m') then
    Factor := 1024 * 1024
  else if Digits.EndsWith('g') then
    Factor := 1024 * 1024 * 1024;
  if Factor > 1 then
    Digits := Digits.Substring(0, Length(Digits) - 1);
  if not Int64.TryParse(Digits, Result) then
    raise EPit.CreateError(
      'option `batch-size'' expects a non-negative integer value with an optional k/m/g suffix',
      129
    );
  Result := Result * Factor;
end;

function RunMultiPack(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'object-dir= preferred-pack= refs-snapshot= stdin-packs batch-size= progress'
  );
  if Length(Args.All) = 0 then
    raise EPit.CreateError('need a subcommand'#10 + MultiUsage, 129);
  var Repo := Context.Repo;
  if Args.Has('object-dir') and
      (Context.FullPath(Args.Get('object-dir')) <> Repo.Objects.Directory) then
    raise EPit.CreateFmt(
      'could not find object directory matching %s',
      [Args.Get('object-dir')]
    );
  Result := 0;
  case Args.All[0] of
    'write':
    begin
      var Names: TArray<string> := nil;
      if Args.Has('stdin-packs') then
      begin
        Names := [''];
        while not Eof do
          Names := Names +
              [NameOf(TConsole.ReadLine).Replace('.idx', '').Replace('.pack', '')];
      end;
      var Preferred := Args.Get('preferred-pack').Replace('.idx', '').Replace('.pack', '');
      if (Preferred <> '') and (FindPack(Repo, Preferred) = nil) then
      begin
        Note('warning: unknown preferred pack: ''' + Args.Get('preferred-pack') + '''');
        Preferred := '';
      end;
      if not WriteMultiPack(Repo, Names, Preferred) then
        raise EPit.CreateError('no pack files to index.');
    end;
    'verify': Result := Verify(Repo);
    'expire': Expire(Repo);
    'repack': JoinPacks(Repo, SizeOf_(Args.Get('batch-size', '0')));
  else
    raise EPit.CreateError(
      'unknown subcommand: `' + Args.All[0] + ''''#10 + MultiUsage,
      129
    );
  end;
end;

procedure RegisterMultiPack;
begin
  RegisterCommand('multi-pack-index', 'Make one index for many packs', RunMultiPack);
end;

end.
