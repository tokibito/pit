unit Pit.Filters;

// Which objects a partial clone leaves out (git-rev-list, `--filter`).

interface

uses
  Pit.Pack;

type
  TObjectFilter = record
  private
    procedure Add(const Spec: string);
  public
    // As it is sent and kept; empty for no filter
    Text: string;
    HasBlobLimit: Boolean;
    // Blobs of this size and above are left out
    BlobLimit: Int64;
    HasTreeDepth: Boolean;
    // Files and directories this far below the root or further are left out
    TreeDepth: Integer;
    Kind: TObjectKind;
    class function Parse(const Spec: string): TObjectFilter; static;
    function IsEmpty: Boolean;
    function AllowsTree(Depth: Integer): Boolean;
    // Whether the answer depends on the size
    function NeedsSize: Boolean;
    function AllowsBlob(const Size: Int64; Depth: Integer): Boolean;
  end;

implementation

uses
  Pit.Base,
  Pit.Urls,
  System.Math,
  System.SysUtils;

function ParseSize(const Text: string; out Size: Int64): Boolean;
begin
  var Digits := Text;
  var Factor: Int64 := 1;
  if Text <> '' then
    case Text[Length(Text)] of
      'k', 'K': Factor := 1024;
      'm', 'M': Factor := 1024 * 1024;
      'g', 'G': Factor := 1024 * 1024 * 1024;
    end;
  if Factor > 1 then
    Digits := Text.Substring(0, Length(Text) - 1);
  Size := 0;
  Result := IsDigits(Digits) and Int64.TryParse(Digits, Size);
  Size := Size * Factor;
end;

procedure TObjectFilter.Add(const Spec: string);
begin
  if Spec = 'blob:none' then
  begin
    HasBlobLimit := True;
    BlobLimit := 0;
    Exit;
  end;
  if Spec.StartsWith('blob:limit=') then
  begin
    var Size: Int64;
    if ParseSize(Spec.Substring(11), Size) then
    begin
      if not HasBlobLimit or (Size < BlobLimit) then
        BlobLimit := Size;
      HasBlobLimit := True;
      Exit;
    end;
  end;
  if Spec.StartsWith('tree:') then
  begin
    var Depth: Int64;
    if not ParseSize(Spec.Substring(5), Depth) then
      raise EPit.Create('expected ''tree:<depth>''');
    if not HasTreeDepth or (Depth < TreeDepth) then
      TreeDepth := Integer(Min(Depth, Int64(High(Integer))));
    HasTreeDepth := True;
    Exit;
  end;
  if Spec.StartsWith('object:type=') then
  begin
    Kind := KindFromName(Spec.Substring(12));
    if Kind = TObjectKind.Unknown then
      raise EPit.CreateFmt(
        '''%s'' for ''object:type=<type>'' is not a valid object type',
        [Spec.Substring(12)]
      );
    Exit;
  end;
  if Spec.StartsWith('sparse:') then
    raise EPit.CreateFmt('filter ''%s'' is not supported', [Spec]);
  if Spec.StartsWith('combine:') then
  begin
    for var Part in Spec.Substring(8).Split(['+']) do
      Add(PercentDecode(Part));
    Exit;
  end;
  raise EPit.CreateFmt('invalid filter-spec ''%s''', [Spec]);
end;

class function TObjectFilter.Parse(const Spec: string): TObjectFilter;
begin
  Result := Default(TObjectFilter);
  if Spec = '' then
    Exit;
  Result.Add(Spec);
  Result.Text := Spec;
  // The other side only has to know plain numbers
  if Spec.StartsWith('blob:limit=') then
    Result.Text := 'blob:limit=' + Result.BlobLimit.ToString
  else if Spec.StartsWith('tree:') then
    Result.Text := 'tree:' + Result.TreeDepth.ToString;
end;

function TObjectFilter.IsEmpty: Boolean;
begin
  Result := Text = '';
end;

function TObjectFilter.AllowsTree(Depth: Integer): Boolean;
begin
  Result := (not HasTreeDepth or (Depth < TreeDepth)) and
      (Kind in [TObjectKind.Unknown, TObjectKind.Tree]);
end;

function TObjectFilter.NeedsSize: Boolean;
begin
  Result := HasBlobLimit and (BlobLimit > 0);
end;

function TObjectFilter.AllowsBlob(const Size: Int64; Depth: Integer): Boolean;
begin
  Result := (not HasBlobLimit or (Size < BlobLimit)) and
      (not HasTreeDepth or (Depth < TreeDepth)) and
      (Kind in [TObjectKind.Unknown, TObjectKind.Blob]);
end;

end.
