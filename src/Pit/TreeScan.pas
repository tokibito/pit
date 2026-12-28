unit Pit.TreeScan;

// Finds the entries of trees that are new when the trees of a history are read one after the
// other. Most of a tree is the same as in the one before at the same path, and is not looked at.

interface

uses
  Pit.Base,
  System.Generics.Collections,
  System.SysUtils;

type
  TTreeScan = class(TRefObject)
  private
    // The last tree of each path, and where its entries start
    FData: TDictionary<string, TBytes>;
    FStarts: TDictionary<string, TArray<Integer>>;
  public
    constructor Create;
    destructor Destroy; override;
    // Where the entries of the tree start that were not in the last one at this path
    function NewEntries(const Path: string; const Data: TBytes): TArray<Integer>;
  end;

// Where all entries of a tree start
function EntryStarts(const Data: TBytes): TArray<Integer>;

implementation

uses
  Pit.Delta,
  Pit.Oid,
  System.Math;

function EntryStarts(const Data: TBytes): TArray<Integer>;
begin
  var Found := TVec<Integer>.Create;
  var At := 0;
  while At < Length(Data) do
  begin
    Found.Add(At);
    var NameEnd := IndexOfByte(Data, 0, At);
    if (NameEnd < 0) or (NameEnd + OidSize >= Length(Data)) then
      raise EPit.Create('too-short tree object');
    At := NameEnd + 1 + OidSize;
  end;
  Result := Found.ToArray;
end;

constructor TTreeScan.Create;
begin
  inherited Create;
  FData := TDictionary<string, TBytes>.Create;
  FStarts := TDictionary<string, TArray<Integer>>.Create;
end;

destructor TTreeScan.Destroy;
begin
  FData.Free;
  FStarts.Free;
  inherited Destroy;
end;

// How many of the numbers are below the limit
function CountBelow(const Numbers: TArray<Integer>; Limit: Integer): Integer;
begin
  Result := 0;
  var High := Length(Numbers);
  while Result < High do
  begin
    var Middle := (Result + High) shr 1;
    if Numbers[Middle] < Limit then
      Result := Middle + 1
    else
      High := Middle;
  end;
end;

function TTreeScan.NewEntries(const Path: string; const Data: TBytes): TArray<Integer>;
begin
  var Size := Length(Data);
  var Old: TBytes;
  var OldStarts: TArray<Integer> := [];
  if FData.TryGetValue(Path, Old) then
    OldStarts := FStarts[Path]
  else
    Old := [];
  // The entries that end before the first difference, and those that start after the last one.
  // The places where the old entries start tell where entries start in what is the same.
  var Shorter := Min(Size, Length(Old));
  var Head := CommonRun(Old, 0, Data, 0, Shorter);
  var Before := CountBelow(OldStarts, Head + 1);
  if (Before > 0) and (Head < Length(Old)) then
    // The last one of them is not the same up to its end
    Dec(Before);
  var At := Head;
  if Before < Length(OldStarts) then
    At := OldStarts[Before];
  var Tail := CommonRunBefore(Old, Length(Old), Data, Size, Shorter - At);
  var After := CountBelow(OldStarts, Length(Old) - Tail);
  if After < Before then
    After := Before;
  var Stop := Size;
  if After < Length(OldStarts) then
    Stop := Size - (Length(Old) - OldStarts[After]);
  var Found := TVec<Integer>.Create;
  while At < Stop do
  begin
    Found.Add(At);
    var NameEnd := IndexOfByte(Data, 0, At);
    if (NameEnd < 0) or (NameEnd + OidSize >= Size) then
      raise EPit.Create('too-short tree object');
    At := NameEnd + 1 + OidSize;
  end;
  Result := Found.ToArray;
  if At > Stop then
  begin
    // Two entries of the old tree cannot be told apart here: all are taken for new
    Before := 0;
    After := Length(OldStarts);
    Result := EntryStarts(Data);
  end;
  var Starts := Copy(OldStarts, 0, Before) + Result + Copy(OldStarts, After, Length(OldStarts));
  var Shift := Size - Length(Old);
  if Shift <> 0 then
    for var I := Before + Length(Result) to High(Starts) do
      Starts[I] := Starts[I] + Shift;
  FData.AddOrSetValue(Path, Data);
  FStarts.AddOrSetValue(Path, Starts);
end;

end.
