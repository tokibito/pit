unit Pit.RefList;

// Which references a listing shows, and in which order: the options that `branch`, `tag` and
// `for-each-ref` share.

interface

uses
  Pit.Output,
  Pit.Refs,
  Pit.Repo;

const
  RefListFlags = ' merged=* no-merged=* contains=* no-contains=* points-at= sort= ';

function HasRefFilter(const Args: TArgs): Boolean;
// Raises when a commit that is named does not exist, even without references
function SelectRefs(const Repo: TRepo; const Args: TArgs; const Refs: TArray<TRef>): TArray<TRef>;

implementation

uses
  Pit.Base,
  Pit.History,
  Pit.Objects,
  Pit.Oid,
  Pit.Pack,
  Pit.Revisions,
  System.Generics.Collections,
  System.Generics.Defaults,
  System.SysUtils;

type
  TKeyedRef = record
    Item: TRef;
    Keys: TArray<string>;
  end;

function HasRefFilter(const Args: TArgs): Boolean;
begin
  Result := Args.Has('merged') or Args.Has('no-merged') or Args.Has('contains') or
      Args.Has('no-contains') or Args.Has('points-at');
end;

function CommitOf(const Repo: TRepo; const Args: TArgs; const Option: string; Code: Integer): TOid;
begin
  var Name := Args.Get(Option);
  if Name = '' then
    Name := 'HEAD';
  var Id: TOid;
  if not TryResolve(Repo, Name, Id) then
    if Code = 129 then
      raise EPit.CreateError('malformed object name ' + Name, Code)
    else
      raise EPit.Create('malformed object name ' + Name);
  Result := ResolveCommit(Repo, Name);
end;

// Seconds since 1970 of `Name <email> seconds zone`
function SecondsOf(const Who: string): Int64;
begin
  Result := 0;
  var Words := Who.Split([' ']);
  if Length(Words) > 1 then
    Result := Int64.Parse(Words[High(Words) - 1]);
end;

function KeyOf(const Repo: TRepo; const Item: TRef; const Field: string): string;
begin
  case Field of
    'refname': Exit(Item.Name);
    'objectname': Exit(Item.Id.ToHex);
  end;
  var Raw := Repo.Objects.Read(Item.Id);
  var Time: Int64 := 0;
  case Field of
    'objecttype': Exit(KindNames[Raw.Kind]);
    'creatordate':
      if Raw.Kind = TObjectKind.Tag then
        Time := SecondsOf(ParseTag(Raw.Data).Tagger)
      else if Raw.Kind = TObjectKind.Commit then
        Time := Repo.Objects.ReadCommit(Item.Id).Time;
    'committerdate':
      if Raw.Kind = TObjectKind.Commit then
        Time := Repo.Objects.ReadCommit(Item.Id).Time;
    'authordate':
      if Raw.Kind = TObjectKind.Commit then
        Time := SecondsOf(Repo.Objects.ReadCommit(Item.Id).Author);
    'taggerdate':
      if Raw.Kind = TObjectKind.Tag then
        Time := SecondsOf(ParseTag(Raw.Data).Tagger);
  else
    raise EPit.Create('unknown field name: ' + Field);
  end;
  Result := Time.ToString.PadLeft(20, '0');
end;

function SelectRefs(const Repo: TRepo; const Args: TArgs; const Refs: TArray<TRef>): TArray<TRef>;
begin
  var Holds := TOid.Zero;
  var Lacks := TOid.Zero;
  var Within := TOid.Zero;
  var Outside := TOid.Zero;
  var Target := TOid.Zero;
  if Args.Has('contains') then
    Holds := CommitOf(Repo, Args, 'contains', 129);
  if Args.Has('no-contains') then
    Lacks := CommitOf(Repo, Args, 'no-contains', 129);
  if Args.Has('merged') then
    Within := CommitOf(Repo, Args, 'merged', 128);
  if Args.Has('no-merged') then
    Outside := CommitOf(Repo, Args, 'no-merged', 128);
  if Args.Has('points-at') then
  begin
    var Name := Args.Get('points-at');
    if not TryResolve(Repo, Name, Target) then
      raise EPit.CreateError('malformed object name ''' + Name + '''', 129);
  end;

  var Found := TVec<TRef>.Create;
  for var Item in Refs do
  begin
    if HasRefFilter(Args) then
    begin
      if not Target.IsZero and (Item.Id <> Target) and
          (Repo.Objects.Peel(Item.Id, TObjectKind.Unknown) <> Target) then
        Continue;
      var Id := TOid.Zero;
      if not Repo.Objects.TryPeel(Item.Id, TObjectKind.Commit, Id) and Target.IsZero then
        Continue;
      if not Holds.IsZero and not IsAncestor(Repo.Objects, Holds, Id) or
          not Lacks.IsZero and IsAncestor(Repo.Objects, Lacks, Id) or
          not Within.IsZero and not IsAncestor(Repo.Objects, Id, Within) or
          not Outside.IsZero and IsAncestor(Repo.Objects, Id, Outside) then
        Continue;
    end;
    Found.Add(Item);
  end;
  Result := Found.ToArray;
  if not Args.Has('sort') then
    Exit;

  // The last key given is the first one to compare; the name decides at the end
  var Fields: TArray<string> := [];
  for var Text in Args.GetAll('sort') do
    Fields := [Text] + Fields;
  var Keyed: TArray<TKeyedRef>;
  SetLength(Keyed, Length(Result));
  for var I := 0 to High(Result) do
  begin
    Keyed[I].Item := Result[I];
    var Keys: TArray<string> := [];
    for var Field in Fields do
      Keys := Keys + [KeyOf(Repo, Result[I], Field.TrimLeft(['-']))];
    Keyed[I].Keys := Keys;
  end;
  TArray.Sort<TKeyedRef>(
    Keyed,
    TComparer<TKeyedRef>.Construct(
      function(const X, Y: TKeyedRef): Integer
      begin
        for var I := 0 to High(Fields) do
          if X.Keys[I] <> Y.Keys[I] then
          begin
            var Order := 1;
            if X.Keys[I] < Y.Keys[I] then
              Order := -1;
            if Fields[I].StartsWith('-') then
              Order := -Order;
            Exit(Order);
          end;
        if X.Item.Name < Y.Item.Name then
          Exit(-1);
        Result := Ord(X.Item.Name > Y.Item.Name);
      end
    )
  );
  for var I := 0 to High(Keyed) do
    Result[I] := Keyed[I].Item;
end;

end.
