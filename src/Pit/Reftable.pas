unit Pit.Reftable;

// One table of references and logs (the reftable format of the documentation of git). Where git
// 2.56 and the text differ, it is as git writes it: the zone of a log record is the number of its
// digits (+0930 is 930) and not minutes, and a table with only logs has its first log block count
// from the start of the file, with 0 as its position.

interface

uses
  Pit.Base,
  Pit.Oid,
  Pit.Refs,
  System.Generics.Collections,
  System.SysUtils;

type
  TTableRef = record
    Name: string;
    UpdateIndex: Int64;
    // Neither an object nor a target when it is gone
    IsDeleted: Boolean;
    Value: TRefValue;
    // What an annotated tag stands for, or zero
    Peeled: TOid;
  end;

  TTableLog = record
    Name: string;
    UpdateIndex: Int64;
    IsDeleted: Boolean;
    // Changes an entry that is there, and so has its update index
    IsKnown: Boolean;
    Entry: TReflogEntry;
    // Only tells that there is a log
    function IsMarker: Boolean;
  end;

  TTableOptions = record
    BlockSize: Integer;
    RestartInterval: Integer;
    // Write the blocks that lead from objects to references
    IndexObjects: Boolean;
    class function Default: TTableOptions; static;
  end;

  TTableBlock = class;

  TReftable = class(TRefObject)
  private
    FPath: string;
    FBytes: TBytes;
    FHeaderSize: Integer;
    FBlockSize: Integer;
    FMinIndex, FMaxIndex: Int64;
    // Where the footer starts
    FStop: Integer;
    FRefIndex, FObjects, FObjectIndex, FLogs, FLogIndex: Integer;
    FAbbreviation: Integer;
    FHasRefs, FHasLogs: Boolean;
    function Damaged(const Reason: string): EPit;
    function PositionAt(Offset: Integer): Integer;
    function EndOfSection(Position: Integer): Integer;
    // The block at a position, or nil when there is none of the kind
    function BlockAt(Position: Integer; Kind: Char): TTableBlock;
    // The first block that can have the key, or nil
    function Seek(Kind: Char; First, IndexAt: Integer; const Key: TBytes): TTableBlock;
    function CheckBlockKeys(const Block: TTableBlock): TBytes;
    function RefSection(Position: Integer): TTableBlock;
  public
    constructor Create(const APath: string);
    function TryFind(const Name: string; out Item: TTableRef): Boolean;
    // The references from Prefix on that start with it
    function Refs(const Prefix: string = ''): TArray<TTableRef>;
    // The records of one log, the newest first
    function Log(const Name: string): TArray<TTableLog>;
    function Logs: TArray<TTableLog>;
    // Checks every block and record
    procedure Verify;
    property Path: string read FPath;
    property MinIndex: Int64 read FMinIndex;
    property MaxIndex: Int64 read FMaxIndex;
  end;

  TTableBlock = class(TRefObject)
  private
    FTable: TReftable;
    FKind: Char;
    FData: TBytes;
    FPosition: Integer;
    // To which the offsets in the block are relative
    FBase: Integer;
    FFirst, FStop: Integer;
    FRestarts: Integer;
    FNext: Integer;
    // The record that was read last
    FAt: Integer;
    FKey: TBytes;
    FKeySize: Integer;
    FKindOfValue: Integer;
    function GetByte: Integer;
    function GetVarint: Int64;
    function GetText: string;
    function GetId: TOid;
    function RestartAt(I: Integer): Integer;
    // Compares the key of the record with another one
    function CompareKey(const Key: TBytes): Integer;
    procedure SkipIndex(out Position: Integer);
  public
    // Reads the key of the next record. Its value has to be read before the next one
    function NextRecord: Boolean;
    // Moves in front of the last restart point before the key
    procedure SeekRestart(const Key: TBytes);
    procedure ReadRef(out Item: TTableRef);
    procedure ReadLog(out Item: TTableLog);
  end;

// The contents of a table. Refs are in the order of their names, logs in the order of their names
// and within one the newest first.
function BuildTable(
  const MinIndex, MaxIndex: Int64;
  const Refs: TArray<TTableRef>;
  const Logs: TArray<TTableLog>;
  const Options: TTableOptions
): TBytes;

// The bytes of UTF-8 decide the order, which is the one of the characters
function CompareLogs(const X, Y: TTableLog): Integer;

implementation

uses
  Pit.Files,
  Pit.Zlib,
  System.Classes,
  System.Generics.Defaults,
  System.Hash,
  System.Math;

const
  MaxBlockSize = 16777215;
  MaxKey: UInt64 = $FFFFFFFFFFFFFFFF;

class function TTableOptions.Default: TTableOptions;
begin
  Result := System.Default(TTableOptions);
  Result.BlockSize := 4096;
  Result.RestartInterval := 16;
  Result.IndexObjects := True;
end;

function TTableLog.IsMarker: Boolean;
begin
  Result := not IsDeleted and Entry.OldId.IsZero and Entry.NewId.IsZero;
end;

function CompareLogs(const X, Y: TTableLog): Integer;
begin
  if X.Name <> Y.Name then
    if X.Name < Y.Name then
      Exit(-1)
    else
      Exit(1);
  if X.UpdateIndex > Y.UpdateIndex then
    Exit(-1);
  Result := Ord(X.UpdateIndex < Y.UpdateIndex);
end;

function LogKey(const Name: string; const UpdateIndex: Int64): TBytes;
begin
  var Target := TByteBuilder.Create;
  Target.AddText(Name);
  Target.AddByte(0);
  var Reverse := MaxKey - UInt64(UpdateIndex);
  for var I := 7 downto 0 do
    Target.AddByte(Integer((Reverse shr (8 * I)) and $FF));
  Result := Target.ToBytes;
end;

{ TReftable }

constructor TReftable.Create(const APath: string);
begin
  inherited Create;
  FPath := APath;
  FBytes := ReadFile(APath);
  FHeaderSize := 24;
  if (Length(FBytes) < 2 * 24 + 44) or (TextOf(FBytes, 0, 4) <> 'REFT') then
    raise Damaged('it does not start as one');
  var Version := Integer(FBytes[4]);
  if Version = 2 then
    FHeaderSize := 28
  else if Version <> 1 then
    raise Damaged('unknown version ' + Version.ToString);
  var Hash := 'sha1';
  if Version = 2 then
    case TextOf(FBytes, 24, 4) of
      'sha1': Hash := 'sha1';
      's256': Hash := 'sha256';
    else
      raise Damaged('unknown hash');
    end;
  if Hash <> ObjectFormat then
    raise Damaged('it has names of ' + Hash);
  FStop := Length(FBytes) - FHeaderSize - 44;
  if FStop < FHeaderSize then
    raise Damaged('it is too short');
  for var I := 0 to FHeaderSize - 1 do
    if FBytes[I] <> FBytes[FStop + I] then
      raise Damaged('header and footer differ');
  if Int64(THashCRC32.GetHashValue(FBytes, FStop, FHeaderSize + 40)) <>
      BE32(FBytes, Length(FBytes) - 4) then
    raise Damaged('wrong checksum of the footer');
  FBlockSize := Integer(BE32(FBytes, 4) and $FFFFFF);
  FMinIndex := Int64(BE64(FBytes, 8));
  FMaxIndex := Int64(BE64(FBytes, 16));
  var At := FStop + FHeaderSize;
  FRefIndex := PositionAt(At);
  var Objects := BE64(FBytes, At + 8);
  FAbbreviation := Integer(Objects and 31);
  if (Objects shr 5) >= UInt64(FStop) then
    raise Damaged('a position is outside of the file');
  FObjects := Integer(Objects shr 5);
  FObjectIndex := PositionAt(At + 16);
  FLogs := PositionAt(At + 24);
  FLogIndex := PositionAt(At + 32);
  if FStop > FHeaderSize then
  begin
    FHasRefs := Chr(FBytes[FHeaderSize]) = 'r';
    FHasLogs := (FLogs > 0) or (Chr(FBytes[FHeaderSize]) = 'g');
    // Some may give the position after the header
    if FLogs = FHeaderSize then
      FLogs := 0;
  end;
end;

function TReftable.Damaged(const Reason: string): EPit;
begin
  Result := EPit.CreateFmt('invalid reftable ''%s'': %s', [FPath, Reason]);
end;

function TReftable.PositionAt(Offset: Integer): Integer;
begin
  var Value := BE64(FBytes, Offset);
  if Value >= UInt64(Max(FStop, 1)) then
    raise Damaged('a position is outside of the file');
  Result := Integer(Value);
end;

function TReftable.EndOfSection(Position: Integer): Integer;
begin
  Result := FStop;
  for var Start in [FRefIndex, FObjects, FObjectIndex, FLogs, FLogIndex] do
    if (Start > Position) and (Start < Result) then
      Result := Start;
end;

function TReftable.BlockAt(Position: Integer; Kind: Char): TTableBlock;
begin
  Result := nil;
  var At := Position;
  if Position = 0 then
    At := FHeaderSize;
  if (At + 4 > FStop) or (Chr(FBytes[At]) <> Kind) then
    Exit;
  Result := TTableBlock.Create;
  Result.FTable := Self;
  Result.FKind := Kind;
  Result.FPosition := Position;
  var Size := Integer(BE32(FBytes, At) and $FFFFFF);
  if Size < At - Position + 6 then
    raise Damaged('a block is too short');
  if Kind = 'g' then
  begin
    // The contents, with room for the header that the offsets count too
    var Body: TBytes := [];
    var Head := At - Position + 4;
    Result.FNext := At + 4;
    try
      Body := InflateAt(FBytes, Result.FNext, FStop, Size - Head);
    except
      on EPit do
      begin
        if Position > 0 then
          raise;
        // The first block without the header of the file, as the documentation has it
        Head := 4;
        Result.FNext := At + 4;
        Body := InflateAt(FBytes, Result.FNext, FStop, Size - Head);
      end;
    end;
    var Target := TByteBuilder.Create;
    for var I := 1 to Head do
      Target.AddByte(0);
    Target.Add(Body);
    Result.FData := Target.ToBytes;
    Result.FBase := 0;
    Result.FFirst := Head;
    Result.FStop := Size;
  end
  else
  begin
    if Position + Size > FStop then
      raise Damaged('a block goes over the end');
    Result.FData := FBytes;
    Result.FBase := Position;
    Result.FFirst := At + 4;
    Result.FStop := Position + Size;
    Result.FNext := Position + Size;
    if (FLogs = 0) and FHasRefs or (Position < FLogs) then
      Result.FNext := Position + Max(Size, FBlockSize);
  end;
  // What follows the last block of a section need not be aligned
  if Result.FNext >= EndOfSection(Position) then
    Result.FNext := FStop;
  Result.FRestarts := BE16(Result.FData, Result.FStop - 2);
  Dec(Result.FStop, 2 + 3 * Result.FRestarts);
  if (Result.FRestarts = 0) or (Result.FStop < Result.FFirst) then
    raise Damaged('a block has no restart points');
  Result.FAt := Result.FFirst;
end;

function TReftable.Seek(
  Kind: Char;
  First, IndexAt: Integer;
  const Key: TBytes
): TTableBlock;
begin
  if IndexAt > 0 then
  begin
    var Position := IndexAt;
    for var Depth := 1 to 16 do
    begin
      var Index := BlockAt(Position, 'i');
      if Index = nil then
      begin
        Result := BlockAt(Position, Kind);
        if Result = nil then
          raise Damaged('the index does not lead to a block');
        Exit;
      end;
      // The first record whose key is not before the wanted one; the root can have several blocks
      var Found := False;
      while not Found do
      begin
        Index.SeekRestart(Key);
        while not Found and Index.NextRecord do
        begin
          var Next: Integer;
          Index.SkipIndex(Next);
          if Index.CompareKey(Key) >= 0 then
          begin
            Position := Next;
            Found := True;
          end;
        end;
        if Found then
          Break;
        Index := BlockAt(Index.FNext, 'i');
        if Index = nil then
          Exit(nil);
      end;
    end;
    raise Damaged('the index has too many levels');
  end;
  // The last block whose first key is not after the wanted one, or the first block
  Result := BlockAt(First, Kind);
  while Result <> nil do
  begin
    var Next := BlockAt(Result.FNext, Kind);
    if Next = nil then
      Break;
    Next.NextRecord;
    if Next.CompareKey(Key) > 0 then
      Break;
    Next.FAt := Next.FFirst;
    Next.FKeySize := 0;
    Result := Next;
  end;
end;

function TReftable.RefSection(Position: Integer): TTableBlock;
begin
  Result := nil;
  if FHasRefs then
    Result := BlockAt(Position, 'r');
end;

function TReftable.TryFind(const Name: string; out Item: TTableRef): Boolean;
begin
  Item := Default(TTableRef);
  if not FHasRefs then
    Exit(False);
  var Key := BytesOf(Name);
  var Block := Seek('r', 0, FRefIndex, Key);
  if Block = nil then
    Exit(False);
  Block.SeekRestart(Key);
  while Block.NextRecord do
  begin
    var Order := Block.CompareKey(Key);
    if Order > 0 then
      Exit(False);
    Block.ReadRef(Item);
    if Order = 0 then
      Exit(True);
  end;
  Result := False;
end;

function TReftable.Refs(const Prefix: string): TArray<TTableRef>;
begin
  var Found := TVec<TTableRef>.Create;
  var Key := BytesOf(Prefix);
  var Block := RefSection(0);
  if (Prefix <> '') and FHasRefs then
    Block := Seek('r', 0, FRefIndex, Key);
  if (Block <> nil) and (Prefix <> '') then
    Block.SeekRestart(Key);
  while Block <> nil do
  begin
    while Block.NextRecord do
    begin
      var Item: TTableRef;
      Block.ReadRef(Item);
      if Item.Name.StartsWith(Prefix) then
        Found.Add(Item)
      else if Block.CompareKey(Key) > 0 then
        Exit(Found.ToArray);
    end;
    Block := RefSection(Block.FNext);
  end;
  Result := Found.ToArray;
end;

function TReftable.Log(const Name: string): TArray<TTableLog>;
begin
  if not FHasLogs then
    Exit([]);
  var Found := TVec<TTableLog>.Create;
  // The newest possible record
  var Block := Seek('g', FLogs, FLogIndex, LogKey(Name, High(Int64)));
  while Block <> nil do
  begin
    while Block.NextRecord do
    begin
      var Item: TTableLog;
      Block.ReadLog(Item);
      if Item.Name = Name then
        Found.Add(Item)
      else if Item.Name > Name then
        Exit(Found.ToArray);
    end;
    Block := BlockAt(Block.FNext, 'g');
  end;
  Result := Found.ToArray;
end;

function TReftable.Logs: TArray<TTableLog>;
begin
  var Found := TVec<TTableLog>.Create;
  var Block: TTableBlock := nil;
  if FHasLogs then
    Block := BlockAt(FLogs, 'g');
  while Block <> nil do
  begin
    while Block.NextRecord do
    begin
      var Item: TTableLog;
      Block.ReadLog(Item);
      Found.Add(Item);
    end;
    Block := BlockAt(Block.FNext, 'g');
  end;
  Result := Found.ToArray;
end;

procedure TReftable.Verify;
begin
  // The last key of each block, and which blocks have an object
  var LastKeys := TDictionary<Integer, string>.Create;
  var Holders := TDictionary<string, TVec<Integer>>.Create;
  try
    var CheckRestarts: TProc<TTableBlock, THashSet<Integer>> :=
        procedure(Block: TTableBlock; Whole: THashSet<Integer>)
        begin
          var Last := -1;
          for var I := 0 to Block.FRestarts - 1 do
          begin
            var At := Block.RestartAt(I);
            if At <= Last then
              raise Damaged('restart points are not in order');
            if not Whole.Contains(At) then
              raise Damaged('a restart point is not at a whole key');
            Last := At;
          end;
          if Block.RestartAt(0) <> Block.FFirst then
            raise Damaged('the first restart point is not the first record');
        end;
    var CheckBlock: TFunc<TTableBlock, TBytes, TBytes> :=
        function(Block: TTableBlock; Previous: TBytes): TBytes
        begin
          var Whole := THashSet<Integer>.Create;
          var Last := Previous;
          try
            while Block.FAt < Block.FStop do
            begin
              var At := Block.FAt;
              // Its first byte is the length of what the key shares with the one before
              if Block.FData[At] = 0 then
                Whole.Add(At);
              Block.NextRecord;
              if (Length(Last) > 0) and (Block.CompareKey(Last) <= 0) then
                raise Damaged('keys are not in order');
              Last := Copy(Block.FKey, 0, Block.FKeySize);
              case Block.FKind of
                'r':
                begin
                  var Item: TTableRef;
                  Block.ReadRef(Item);
                  if not IsValidRefName(Item.Name) then
                    raise Damaged('invalid name ''' + Item.Name + '''');
                  if (Item.UpdateIndex < FMinIndex) or (Item.UpdateIndex > FMaxIndex) then
                    raise Damaged('a reference has an update index of another table');
                  for var Id in [Item.Value.Id, Item.Peeled] do
                    if not Id.IsZero then
                    begin
                      var Short := Id.ToHex.Substring(0, 2 * FAbbreviation);
                      var Places: TVec<Integer>;
                      if not Holders.TryGetValue(Short, Places) then
                      begin
                        Places := TVec<Integer>.Create;
                        Holders.Add(Short, Places);
                      end;
                      if (Places.Count = 0) or (Places.Last <> Block.FPosition) then
                        Places.Add(Block.FPosition);
                    end;
                end;
                'g':
                begin
                  var Item: TTableLog;
                  Block.ReadLog(Item);
                end;
              end;
            end;
            if Block.FAt <> Block.FStop then
              raise Damaged('a record goes into the restart points');
            CheckRestarts(Block, Whole);
          finally
            Whole.Free;
          end;
          LastKeys.AddOrSetValue(Block.FPosition, BytesToHex(Last));
          Result := Last;
        end;
    // Every index has to have the last key of the blocks below it
    var CheckIndex: TProc<Integer, Char> :=
        procedure(Root: Integer; Kind: Char)
        begin
          var Seen := 0;
          var Pending := TVec<Integer>.Create;
          var Block := BlockAt(Root, 'i');
          if Block = nil then
            raise Damaged('there is no index at its position');
          while Block <> nil do
          begin
            Pending.Add(Block.FPosition);
            Block := BlockAt(Block.FNext, 'i');
          end;
          var Done := 0;
          while Done < Pending.Count do
          begin
            Block := BlockAt(Pending[Done], 'i');
            Inc(Done);
            while Block.NextRecord do
            begin
              var Position: Integer;
              Block.SkipIndex(Position);
              var Key := BytesToHex(Copy(Block.FKey, 0, Block.FKeySize));
              var Known: string;
              if not LastKeys.TryGetValue(Position, Known) then
              begin
                var Lower := BlockAt(Position, 'i');
                if Lower = nil then
                  raise Damaged('the index leads nowhere');
                Known := BytesToHex(CheckBlockKeys(Lower));
                Pending.Add(Position);
              end
              else if BlockAt(Position, Kind) <> nil then
                Inc(Seen);
              if Known <> Key then
                raise Damaged('the index has a wrong key');
            end;
          end;
          var Wanted := 0;
          for var Position in LastKeys.Keys do
            if BlockAt(Position, Kind) <> nil then
              Inc(Wanted);
          if Seen <> Wanted then
            raise Damaged('the index does not have every block');
        end;

    var Last: TBytes := [];
    var Count := 0;
    var Block := RefSection(0);
    while Block <> nil do
    begin
      if (FBlockSize > 0) and (Block.FStop - Block.FBase > FBlockSize) then
        raise Damaged('a block is larger than the block size');
      Last := CheckBlock(Block, Last);
      Inc(Count);
      Block := RefSection(Block.FNext);
    end;
    if FRefIndex > 0 then
      CheckIndex(FRefIndex, 'r')
    else if (FBlockSize = 0) and (Count > 1) then
      raise Damaged('an unaligned file has no index');

    if FObjects > 0 then
    begin
      Last := [];
      Block := BlockAt(FObjects, 'o');
      if Block = nil then
        raise Damaged('there are no objects at their position');
      while Block <> nil do
      begin
        while Block.NextRecord do
        begin
          var Short := BytesToHex(Copy(Block.FKey, 0, Block.FKeySize));
          if (Length(Last) > 0) and (Block.CompareKey(Last) <= 0) then
            raise Damaged('objects are not in order');
          Last := Copy(Block.FKey, 0, Block.FKeySize);
          var Places: TVec<Integer>;
          if not Holders.TryGetValue(Short, Places) then
            raise Damaged('there is an object without a reference');
          var Total := Int64(Block.FKindOfValue);
          if Total = 0 then
            Total := Block.GetVarint;
          if (Total <> 0) and (Total <> Places.Count) then
            raise Damaged('the references of an object are not complete');
          var Position: Int64 := 0;
          for var I := 0 to Integer(Total) - 1 do
          begin
            Position := Position + Block.GetVarint;
            if Position <> Places[I] then
              raise Damaged('an object leads to the wrong block');
          end;
          Holders.Remove(Short);
        end;
        LastKeys.AddOrSetValue(Block.FPosition, BytesToHex(Last));
        Block := BlockAt(Block.FNext, 'o');
      end;
      if Holders.Count > 0 then
        raise Damaged('an object is missing');
      if FObjectIndex > 0 then
        CheckIndex(FObjectIndex, 'o');
    end;

    Last := [];
    Count := 0;
    Block := nil;
    if FHasLogs then
      Block := BlockAt(FLogs, 'g');
    while Block <> nil do
    begin
      Last := CheckBlock(Block, Last);
      Inc(Count);
      Block := BlockAt(Block.FNext, 'g');
    end;
    if FHasLogs and (Count = 0) then
      raise Damaged('there are no logs at their position');
    if FLogIndex > 0 then
      CheckIndex(FLogIndex, 'g')
    else if Count > 1 then
      raise Damaged('the logs have no index');
  finally
    LastKeys.Free;
    Holders.Free;
  end;
end;

// Reads over a block and returns its last key
function TReftable.CheckBlockKeys(const Block: TTableBlock): TBytes;
begin
  Result := [];
  while Block.NextRecord do
  begin
    var Position: Integer;
    Block.SkipIndex(Position);
    if (Length(Result) > 0) and (Block.CompareKey(Result) <= 0) then
      raise Damaged('an index is not in order');
    Result := Copy(Block.FKey, 0, Block.FKeySize);
  end;
end;

{ TTableBlock }

function TTableBlock.GetByte: Integer;
begin
  if FAt >= FStop then
    raise FTable.Damaged('a record goes over the end of its block');
  Result := FData[FAt];
  Inc(FAt);
end;

function TTableBlock.GetVarint: Int64;
begin
  var Value := GetByte;
  Result := Value and $7F;
  while Value and $80 <> 0 do
  begin
    if Result > Int64(1) shl 55 then
      raise FTable.Damaged('a number is too large');
    Value := GetByte;
    Result := ((Result + 1) shl 7) or Int64(Value and $7F);
  end;
end;

function TTableBlock.GetText: string;
begin
  var Size := GetVarint;
  if Size > FStop - FAt then
    raise FTable.Damaged('a text goes over the end of its block');
  Result := TextOf(FData, FAt, Integer(Size));
  Inc(FAt, Integer(Size));
end;

function TTableBlock.GetId: TOid;
begin
  if OidSize > FStop - FAt then
    raise FTable.Damaged('an object name goes over the end of its block');
  Result := TOid.FromBytes(FData, FAt);
  Inc(FAt, OidSize);
end;

function TTableBlock.RestartAt(I: Integer): Integer;
begin
  var At := FStop + 3 * I;
  Result := FBase + (Integer(FData[At]) shl 16 or Integer(FData[At + 1]) shl 8 or FData[At + 2]);
end;

function TTableBlock.CompareKey(const Key: TBytes): Integer;
begin
  for var I := 0 to Min(FKeySize, Length(Key)) - 1 do
    if FKey[I] <> Key[I] then
      Exit(Integer(FKey[I]) - Integer(Key[I]));
  Result := FKeySize - Length(Key);
end;

function TTableBlock.NextRecord: Boolean;
begin
  if FAt >= FStop then
    Exit(False);
  var Shared := GetVarint;
  var Rest := GetVarint;
  FKindOfValue := Integer(Rest and 7);
  Rest := Rest shr 3;
  if (Shared > FKeySize) or (Rest > FStop - FAt) then
    raise FTable.Damaged('a key goes over the end of its block');
  FKeySize := Integer(Shared + Rest);
  if Length(FKey) < FKeySize then
    SetLength(FKey, 2 * FKeySize);
  for var I := Integer(Shared) to FKeySize - 1 do
  begin
    FKey[I] := FData[FAt];
    Inc(FAt);
  end;
  Result := True;
end;

procedure TTableBlock.SeekRestart(const Key: TBytes);
begin
  var Low := 0;
  var High_ := FRestarts - 1;
  // The last restart point whose key is not after the wanted one
  while Low < High_ do
  begin
    var Middle := (Low + High_ + 1) div 2;
    FAt := RestartAt(Middle);
    if (FAt < FFirst) or (FAt >= FStop) then
      raise FTable.Damaged('a restart point is outside of its block');
    FKeySize := 0;
    NextRecord;
    if CompareKey(Key) <= 0 then
      Low := Middle
    else
      High_ := Middle - 1;
  end;
  FAt := RestartAt(Low);
  if Low = 0 then
    FAt := FFirst;
  FKeySize := 0;
end;

procedure TTableBlock.SkipIndex(out Position: Integer);
begin
  var Value := GetVarint;
  if Value >= FTable.FStop then
    raise FTable.Damaged('the index leads outside of the file');
  Position := Integer(Value);
end;

procedure TTableBlock.ReadRef(out Item: TTableRef);
begin
  Item := Default(TTableRef);
  Item.Name := TextOf(FKey, 0, FKeySize);
  Item.UpdateIndex := FTable.FMinIndex + GetVarint;
  case FKindOfValue of
    0: Item.IsDeleted := True;
    1: Item.Value.Id := GetId;
    2:
    begin
      Item.Value.Id := GetId;
      Item.Peeled := GetId;
    end;
    3: Item.Value.Target := GetText;
  else
    raise FTable.Damaged('unknown kind of reference');
  end;
end;

procedure TTableBlock.ReadLog(out Item: TTableLog);
begin
  Item := Default(TTableLog);
  if (FKeySize < 10) or (FKey[FKeySize - 9] <> 0) then
    raise FTable.Damaged('a log has a wrong key');
  Item.Name := TextOf(FKey, 0, FKeySize - 9);
  Item.UpdateIndex := Int64(MaxKey - BE64(FKey, FKeySize - 8));
  if FKindOfValue = 0 then
  begin
    Item.IsDeleted := True;
    Exit;
  end;
  if FKindOfValue <> 1 then
    raise FTable.Damaged('unknown kind of log');
  Item.Entry.OldId := GetId;
  Item.Entry.NewId := GetId;
  var Name := GetText;
  var Email := GetText;
  var Time := GetVarint;
  var Zone := GetByte shl 8 or GetByte;
  if Zone > $7FFF then
    Dec(Zone, $10000);
  var Sign := '+';
  if Zone < 0 then
    Sign := '-';
  Item.Entry.Who := Name + ' <' + Email + '> ' + Time.ToString + ' ' + Sign +
      PadNumber(Abs(Zone), 4);
  Item.Entry.Message := Chomp(GetText);
end;

{ Writing }

type
  // The last key of a block, and where it is
  TBlockPlace = record
    Key: TBytes;
    Position: Integer;
  end;

  TTableWriter = class(TRefObject)
  private
    FOptions: TTableOptions;
    FOutput: TByteBuilder;
    FHeader: TBytes;
    FKind: Char;
    // Logs and their index are not
    FIsAligned: Boolean;
    FRecords: TByteBuilder;
    FRestarts: TArray<Integer>;
    FCount: Integer;
    FLastKey: TBytes;
    // Of the section that is written
    FPlaces: TVec<TBlockPlace>;
    // The room before the records: the header of the block, and that of the file in the first one
    function HeadSize: Integer;
    function Encode(
      const Key: TBytes;
      ValueKind: Integer;
      const Value: TBytes;
      Whole: Boolean
    ): TBytes;
    procedure Pad;
  public
    constructor Create(const AOptions: TTableOptions; const AHeader: TBytes);
    procedure Start(Kind: Char);
    // Returns the position of the block that has the record
    function Add(const Key: TBytes; ValueKind: Integer; const Value: TBytes): Integer;
    procedure Flush;
    // Writes the index of the section, and returns where it is
    function AddIndex(MinBlocks: Integer): Integer;
    property Output: TByteBuilder read FOutput;
    property Places: TVec<TBlockPlace> read FPlaces;
  end;

  ERecordTooLarge = class(Exception);

procedure PutVarint(const Target: TByteBuilder; const Value: Int64);
begin
  var Bytes: TArray<Integer> := [Integer(Value and $7F)];
  var Rest := Value shr 7;
  while Rest > 0 do
  begin
    Dec(Rest);
    Bytes := [$80 or Integer(Rest and $7F)] + Bytes;
    Rest := Rest shr 7;
  end;
  for var Item in Bytes do
    Target.AddByte(Item);
end;

procedure PutBE24(const Target: TByteBuilder; Value: Integer);
begin
  Target.AddByte(Value shr 16 and $FF);
  Target.AddByte(Value shr 8 and $FF);
  Target.AddByte(Value and $FF);
end;

procedure PutText(const Target: TByteBuilder; const Text: string);
begin
  var Bytes := BytesOf(Text);
  PutVarint(Target, Length(Bytes));
  Target.Add(Bytes);
end;

constructor TTableWriter.Create(const AOptions: TTableOptions; const AHeader: TBytes);
begin
  inherited Create;
  FOptions := AOptions;
  FHeader := AHeader;
  FOutput := TByteBuilder.Create;
  FOutput.Add(AHeader);
  FRecords := TByteBuilder.Create;
  FPlaces := TVec<TBlockPlace>.Create;
end;

procedure TTableWriter.Start(Kind: Char);
begin
  FKind := Kind;
  if Kind <> 'i' then
    FIsAligned := Kind <> 'g';
  FPlaces := TVec<TBlockPlace>.Create;
end;

function TTableWriter.HeadSize: Integer;
begin
  Result := 4;
  if FOutput.Size = Length(FHeader) then
    Inc(Result, Length(FHeader));
end;

function TTableWriter.Encode(
  const Key: TBytes;
  ValueKind: Integer;
  const Value: TBytes;
  Whole: Boolean
): TBytes;
begin
  var Shared := 0;
  if not Whole then
    while (Shared < Length(Key)) and (Shared < Length(FLastKey)) and
        (Key[Shared] = FLastKey[Shared]) do
      Inc(Shared);
  var Target := TByteBuilder.Create;
  PutVarint(Target, Shared);
  PutVarint(Target, Int64(Length(Key) - Shared) shl 3 or ValueKind);
  Target.Add(Key, Shared, Length(Key) - Shared);
  Target.Add(Value);
  Result := Target.ToBytes;
end;

// Up to the next multiple of the block size
procedure TTableWriter.Pad;
begin
  if FOutput.Size = Length(FHeader) then
    Exit;
  var Rest := FOutput.Size mod FOptions.BlockSize;
  if Rest > 0 then
  begin
    var Zeros: TBytes;
    SetLength(Zeros, FOptions.BlockSize - Rest);
    FOutput.Add(Zeros);
  end;
end;

function TTableWriter.Add(const Key: TBytes; ValueKind: Integer; const Value: TBytes): Integer;
begin
  var Whole := FCount mod FOptions.RestartInterval = 0;
  var Bytes := Encode(Key, ValueKind, Value, Whole);
  var Restarts := Length(FRestarts) + Ord(Whole);
  if (FCount > 0) and
      (HeadSize + FRecords.Size + Length(Bytes) + 3 * Restarts + 2 > FOptions.BlockSize) then
  begin
    Flush;
    Whole := True;
    Bytes := Encode(Key, ValueKind, Value, True);
  end;
  if FCount = 0 then
  begin
    if FIsAligned then
      Pad;
    if (FKind <> 'g') and (HeadSize + Length(Bytes) + 5 > FOptions.BlockSize) then
      raise ERecordTooLarge.Create('');
  end;
  if Whole then
    FRestarts := FRestarts + [HeadSize + FRecords.Size];
  FRecords.Add(Bytes);
  FLastKey := Key;
  Inc(FCount);
  Result := FOutput.Size;
  if Result = Length(FHeader) then
    Result := 0;
end;

procedure TTableWriter.Flush;
begin
  if FCount = 0 then
    Exit;
  var Place := Default(TBlockPlace);
  Place.Key := FLastKey;
  Place.Position := FOutput.Size;
  if Place.Position = Length(FHeader) then
    Place.Position := 0;
  FPlaces.Add(Place);
  var Head := HeadSize;
  for var Item in FRestarts do
    PutBE24(FRecords, Item);
  FRecords.AddBE16(Length(FRestarts));
  FOutput.AddByte(Ord(FKind));
  PutBE24(FOutput, Head + FRecords.Size);
  if FKind = 'g' then
    FOutput.Add(Deflate(FRecords.ToBytes))
  else
    FOutput.Add(FRecords.ToBytes);
  FRecords.Clear;
  FRestarts := [];
  FCount := 0;
  FLastKey := [];
end;

function TTableWriter.AddIndex(MinBlocks: Integer): Integer;
begin
  Result := 0;
  if FPlaces.Count < MinBlocks then
    Exit;
  // Further levels until the root is one block
  while (FPlaces.Count > 1) or (Result = 0) do
  begin
    var Lower := FPlaces.ToArray;
    Start('i');
    for var Item in Lower do
    begin
      var Value := TByteBuilder.Create;
      PutVarint(Value, Item.Position);
      Add(Item.Key, 0, Value.ToBytes);
    end;
    Flush;
    Result := FPlaces[0].Position;
  end;
end;

type
  TObjectPlace = record
    Id: TOid;
    Position: Integer;
  end;

// The blocks from objects to the blocks with their references. Returns the length of the keys
function AddObjects(const Writer: TTableWriter; var Places: TArray<TObjectPlace>): Integer;
begin
  TArray.Sort<TObjectPlace>(
    Places,
    TComparer<TObjectPlace>.Construct(
      function(const X, Y: TObjectPlace): Integer
      begin
        Result := X.Id.CompareTo(Y.Id);
        if Result = 0 then
          Result := X.Position - Y.Position;
      end
    )
  );
  var Keys: TArray<TBytes>;
  SetLength(Keys, Length(Places));
  Result := 2;
  for var I := 0 to High(Places) do
  begin
    var Target := TByteBuilder.Create;
    Places[I].Id.AppendTo(Target);
    Keys[I] := Target.ToBytes;
    if (I > 0) and (Places[I].Id <> Places[I - 1].Id) then
    begin
      var Shared := 0;
      while Keys[I][Shared] = Keys[I - 1][Shared] do
        Inc(Shared);
      Result := Max(Result, Shared + 1);
    end;
  end;
  // The footer has 5 bits for the length
  Result := Min(Result, 31);
  Writer.Start('o');
  var At := 0;
  while At < Length(Places) do
  begin
    var Key := Copy(Keys[At], 0, Result);
    var Positions: TArray<Integer> := [];
    while (At < Length(Places)) and SameBytes(Copy(Keys[At], 0, Result), Key) do
    begin
      if (Length(Positions) = 0) or (Positions[High(Positions)] <> Places[At].Position) then
        Positions := Positions + [Places[At].Position];
      Inc(At);
    end;
    TArray.Sort<Integer>(Positions);
    var Value := TByteBuilder.Create;
    var Count := Length(Positions);
    if Count > 7 then
    begin
      PutVarint(Value, Count);
      Count := 0;
    end;
    var Last := 0;
    for var Position in Positions do
    begin
      PutVarint(Value, Position - Last);
      Last := Position;
    end;
    try
      Writer.Add(Key, Count, Value.ToBytes);
    except
      on ERecordTooLarge do
        // Too many: the reader has to look through all references
        Writer.Add(Key, 0, [0]);
    end;
  end;
  Writer.Flush;
end;

function TryBuild(
  const MinIndex, MaxIndex: Int64;
  const Refs: TArray<TTableRef>;
  const Logs: TArray<TTableLog>;
  const Options: TTableOptions
): TBytes;
begin
  var Header := TByteBuilder.Create;
  Header.AddText('REFT');
  Header.AddByte(1 + Ord(OidSize = 32));
  PutBE24(Header, Options.BlockSize);
  Header.AddBE64(MinIndex);
  Header.AddBE64(MaxIndex);
  if OidSize = 32 then
    Header.AddText('s256');
  var Writer := TTableWriter.Create(Options, Header.ToBytes);

  var Places := TVec<TObjectPlace>.Create;
  Writer.Start('r');
  for var Item in Refs do
  begin
    var Value := TByteBuilder.Create;
    PutVarint(Value, Item.UpdateIndex - MinIndex);
    var Kind := 1;
    if Item.IsDeleted then
      Kind := 0
    else if Item.Value.Target <> '' then
    begin
      Kind := 3;
      PutText(Value, Item.Value.Target);
    end
    else
    begin
      Item.Value.Id.AppendTo(Value);
      if not Item.Peeled.IsZero then
      begin
        Kind := 2;
        Item.Peeled.AppendTo(Value);
      end;
    end;
    var Place := Default(TObjectPlace);
    Place.Position := Writer.Add(BytesOf(Item.Name), Kind, Value.ToBytes);
    for var Id in [Item.Value.Id, Item.Peeled] do
      if not Id.IsZero then
      begin
        Place.Id := Id;
        Places.Add(Place);
      end;
  end;
  Writer.Flush;
  var RefIndex := Writer.AddIndex(4);
  var Objects := 0;
  var Abbreviation := 0;
  var ObjectIndex := 0;
  if (RefIndex > 0) and Options.IndexObjects and (Places.Count > 0) then
  begin
    var Items := Places.ToArray;
    Abbreviation := AddObjects(Writer, Items);
    Objects := Writer.Places[0].Position;
    ObjectIndex := Writer.AddIndex(4);
  end;

  Writer.Start('g');
  for var Item in Logs do
  begin
    var Value := TByteBuilder.Create;
    if not Item.IsDeleted then
    begin
      Item.Entry.OldId.AppendTo(Value);
      Item.Entry.NewId.AppendTo(Value);
      // `Name <email> seconds zone`
      var Who := Item.Entry.Who;
      var Open := Who.IndexOf('<');
      var Close := Who.LastIndexOf('>');
      var Seconds: Int64 := 0;
      var Zone := 0;
      if (Open < 0) or (Close < Open) then
      begin
        PutText(Value, Who);
        PutText(Value, '');
      end
      else
      begin
        PutText(Value, Who.Substring(0, Open).TrimRight);
        PutText(Value, Who.Substring(Open + 1, Close - Open - 1));
        var Words := Who.Substring(Close + 1).Trim.Split([' ']);
        if not Int64.TryParse(Words[0], Seconds) or (Seconds < 0) then
          Seconds := 0;
        if (Length(Words) > 1) and not TryStrToInt(Words[1].TrimLeft(['+']), Zone) then
          Zone := 0;
      end;
      PutVarint(Value, Seconds);
      Value.AddBE16(Zone and $FFFF);
      PutText(Value, Item.Entry.Message + NewLine);
    end;
    Writer.Add(LogKey(Item.Name, Item.UpdateIndex), Ord(not Item.IsDeleted), Value.ToBytes);
  end;
  Writer.Flush;
  var LogPosition := 0;
  if Writer.Places.Count > 0 then
    LogPosition := Writer.Places[0].Position;
  var LogIndex := Writer.AddIndex(2);

  var Footer := TByteBuilder.Create;
  Footer.Add(Header.ToBytes);
  Footer.AddBE64(RefIndex);
  Footer.AddBE64(Int64(Objects) shl 5 or Abbreviation);
  Footer.AddBE64(ObjectIndex);
  Footer.AddBE64(LogPosition);
  Footer.AddBE64(LogIndex);
  Footer.AddBE32(Int64(THashCRC32.GetHashValue(Footer.ToBytes)));
  Writer.Output.Add(Footer.ToBytes);
  Result := Writer.Output.ToBytes;
end;

function BuildTable(
  const MinIndex, MaxIndex: Int64;
  const Refs: TArray<TTableRef>;
  const Logs: TArray<TTableLog>;
  const Options: TTableOptions
): TBytes;
begin
  var Current := Options;
  while True do
  begin
    try
      Exit(TryBuild(MinIndex, MaxIndex, Refs, Logs, Current));
    except
      // A block has to have room for the longest record
      on ERecordTooLarge do
        if Current.BlockSize >= MaxBlockSize then
          raise EPit.Create('a reference is too long for a reftable');
    end;
    Current.BlockSize := Min(2 * Current.BlockSize, MaxBlockSize);
  end;
  Result := [];
end;

end.
