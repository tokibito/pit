unit Pit.RefList;

// Which references a listing shows, and in which order: the options that `branch`, `tag` and
// `for-each-ref` share.

interface

uses
  Pit.Output,
  Pit.RefFormat,
  Pit.Refs,
  Pit.Repo;

const
  RefListFlags =
      ' merged=* no-merged=* contains=* no-contains=* points-at= sort= format= ignore-case omit-empty no-color color=? ';

function HasRefFilter(const Args: TArgs): Boolean;
// Raises when a commit that is named does not exist, even without references
// The format of --format, or Default
function RefFormatFrom(
  const Repo: TRepo;
  const Args: TArgs;
  const Default: string
): TRefFormat;
// SortSetting is the name of a setting with the order when no option gives one
function SelectRefs(
  const Repo: TRepo;
  const Args: TArgs;
  const Refs: TArray<TRef>;
  const SortSetting: string = ''
): TArray<TRef>;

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
    Keys: TArray<TFieldValue>;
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

function RefFormatFrom(
  const Repo: TRepo;
  const Args: TArgs;
  const Default: string
): TRefFormat;
begin
  var Quoting := TQuoting.None;
  if Args.Has('shell') then
    Quoting := TQuoting.Shell
  else if Args.Has('perl') then
    Quoting := TQuoting.Perl
  else if Args.Has('python') then
    Quoting := TQuoting.Python
  else if Args.Has('tcl') then
    Quoting := TQuoting.Tcl;
  Result := TRefFormat.Create(Repo, Args.Get('format', Default), Quoting);
end;

function SelectRefs(
  const Repo: TRepo;
  const Args: TArgs;
  const Refs: TArray<TRef>;
  const SortSetting: string
): TArray<TRef>;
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
  var Fields: TArray<string> := [];
  // The last key given is the first one to compare; the name decides at the end
  var Given := Args.GetAll('sort');
  if (Length(Given) = 0) and (SortSetting <> '') then
    Given := Repo.Config.GetAll(SortSetting);
  for var Text in Given do
    Fields := [Text] + Fields;
  if (Length(Fields) = 0) and not Args.Has('ignore-case') then
    Exit;
  var Format := TRefFormat.Create(Repo, '');
  var Keyed: TArray<TKeyedRef>;
  SetLength(Keyed, Length(Result));
  var Names := Copy(Fields, 0, Length(Fields));
  for var I := 0 to High(Names) do
  begin
    Names[I] := Names[I].TrimLeft(['-']);
    if Names[I].StartsWith('version:') then
      Names[I] := Names[I].Substring(8)
    else if Names[I].StartsWith('v:') then
      Names[I] := Names[I].Substring(2);
  end;
  for var I := 0 to High(Result) do
  begin
    Keyed[I].Item := Result[I];
    var Keys: TArray<TFieldValue> := [];
    for var Name in Names do
      Keys := Keys + [Format.FieldOf(Result[I], Name)];
    Keyed[I].Keys := Keys;
  end;
  var NoCase := Args.Has('ignore-case');
  TArray.Sort<TKeyedRef>(
    Keyed,
    TComparer<TKeyedRef>.Construct(
      function(const X, Y: TKeyedRef): Integer
      begin
        for var I := 0 to High(Fields) do
        begin
          var A := X.Keys[I];
          var B := Y.Keys[I];
          Result := 0;
          if A.IsNumber or B.IsNumber then
            Result := Ord(A.Number > B.Number) - Ord(A.Number < B.Number)
          else if Fields[I].TrimLeft(['-']).StartsWith('v') and
              Fields[I].Contains(':') and (Names[I] <> Fields[I].TrimLeft(['-'])) then
            Result := CompareVersions(A.Text, B.Text)
          else if NoCase then
            Result := Ord(A.Text.ToLower > B.Text.ToLower) - Ord(A.Text.ToLower < B.Text.ToLower)
          else
            Result := Ord(A.Text > B.Text) - Ord(A.Text < B.Text);
          if Fields[I].StartsWith('-') then
            Result := -Result;
          if Result <> 0 then
            Exit;
        end;
        if NoCase and (X.Item.Name.ToLower <> Y.Item.Name.ToLower) then
          Exit(Ord(X.Item.Name.ToLower > Y.Item.Name.ToLower) * 2 - 1);
        Result := Ord(X.Item.Name > Y.Item.Name) - Ord(X.Item.Name < Y.Item.Name);
      end
    )
  );
  for var I := 0 to High(Keyed) do
    Result[I] := Keyed[I].Item;
end;

end.
