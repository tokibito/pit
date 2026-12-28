unit Pit.PathSpec;

// Path arguments (gitglossary, "pathspec"): names, directories, patterns, `:/` and `:!`.

interface

uses
  Pit.Base,
  Pit.Repo;

type
  TPathSpecItem = record
    // As given
    Text: string;
    Path: string;
    Wild: Boolean;
    Excluded: Boolean;
    Used: Boolean;
    function Matches(const Name: string): Boolean;
  end;

  TPathSpec = class(TRefObject)
  private
    FItems: TArray<TPathSpecItem>;
    FOnlyExcluded: Boolean;
  public
    constructor Create(const Repo: TRepo; const Args: TArray<string>);
    function IsEmpty: Boolean;
    // Remembers which arguments have matched
    function Matches(const Path: string): Boolean;
    // Whether something below the directory can match
    function CanMatchBelow(const Directory: string): Boolean;
    // The first argument that has not matched, or an empty string
    function Unmatched: string;
    procedure CheckAllMatched;
    property Items: TArray<TPathSpecItem> read FItems;
  end;

// An argument as a path from the top of the work tree
function RepoPath(const Repo: TRepo; const Argument: string): string;
// A path of the repository as seen from the current directory
function RelativeTo(const Prefix, Path: string): string;

implementation

uses
  Pit.Files,
  Pit.Platform,
  Pit.Wild,
  System.SysUtils;

function RepoPath(const Repo: TRepo; const Argument: string): string;
begin
  var Source := SlashPath(Argument);
  if IsRooted(Source) then
  begin
    Source := AbsolutePath(Source);
    if (Source = Repo.WorkTree) or Source.StartsWith(Repo.WorkTree + '/') then
      Source := Source.Substring(Length(Repo.WorkTree) + 1)
    else
      raise EPit.CreateFmt(
        '%s: ''%s'' is outside repository at ''%s''',
        [Argument, Argument, Repo.WorkTree]
      );
  end
  else
    Source := Repo.Prefix + Source;
  Result := '';
  for var Part in Source.Split(['/']) do
  begin
    if (Part = '') or (Part = '.') then
      Continue;
    if Part = '..' then
    begin
      if Result = '' then
        raise EPit.CreateFmt(
          '%s: ''%s'' is outside repository at ''%s''',
          [Argument, Argument, Repo.WorkTree]
        );
      Result := ParentOf(Result);
    end
    else
      Result := JoinPath(Result, Part);
  end;
end;

function RelativeTo(const Prefix, Path: string): string;
begin
  if Prefix = '' then
    Exit(Path);
  var Base := Prefix;
  var Up := '';
  while (Base <> '') and not Path.StartsWith(Base) do
  begin
    Base := ParentOf(ParentOf(Base + 'x'));
    if Base <> '' then
      Base := Base + '/';
    Up := Up + '../';
  end;
  Result := Up + Path.Substring(Length(Base));
  if Result = '' then
    Result := './';
end;

function TPathSpecItem.Matches(const Name: string): Boolean;
begin
  if Path = '' then
    Exit(True);
  if Name.StartsWith(Path) and
      ((Length(Name) = Length(Path)) or (Name[Length(Path) + 1] = '/')) then
    Exit(True);
  Result := Wild and WildMatch(Path, Name, False);
end;

constructor TPathSpec.Create(const Repo: TRepo; const Args: TArray<string>);
begin
  inherited Create;
  FOnlyExcluded := True;
  for var Argument in Args do
  begin
    var Item := Default(TPathSpecItem);
    Item.Text := Argument;
    var Source := Argument;
    if Source.StartsWith(':!') or Source.StartsWith(':^') then
    begin
      Item.Excluded := True;
      Source := Source.Substring(2);
    end;
    if Source.StartsWith(':/') then
      Item.Path := Source.Substring(2)
    else if Source.StartsWith(':(top)') then
      Item.Path := Source.Substring(6)
    else
    begin
      if Source = '' then
        raise EPit.Create(
          'empty string is not a valid pathspec. please use . instead if you meant to match all paths'
        );
      Item.Path := RepoPath(Repo, Source);
    end;
    Item.Wild := HasWildcards(Item.Path);
    if not Item.Excluded then
      FOnlyExcluded := False;
    FItems := FItems + [Item];
  end;
end;

function TPathSpec.IsEmpty: Boolean;
begin
  Result := Length(FItems) = 0;
end;

function TPathSpec.Matches(const Path: string): Boolean;
begin
  if Length(FItems) = 0 then
    Exit(True);
  Result := FOnlyExcluded;
  for var I := 0 to High(FItems) do
    if not FItems[I].Excluded and FItems[I].Matches(Path) then
    begin
      FItems[I].Used := True;
      Result := True;
    end;
  if Result then
    for var Item in FItems do
      if Item.Excluded and Item.Matches(Path) then
        Exit(False);
end;

function TPathSpec.CanMatchBelow(const Directory: string): Boolean;
begin
  if FOnlyExcluded then
    Exit(True);
  for var Item in FItems do
    if not Item.Excluded then
      if (Item.Path = '') or Item.Wild or Item.Matches(Directory) or
          Item.Path.StartsWith(Directory + '/') then
        Exit(True);
  Result := False;
end;

function TPathSpec.Unmatched: string;
begin
  for var Item in FItems do
    if not Item.Used and not Item.Excluded then
      Exit(Item.Text);
  Result := '';
end;

procedure TPathSpec.CheckAllMatched;
begin
  if Unmatched <> '' then
    raise EPit.CreateError(
      'pathspec ''' + Unmatched + ''' did not match any file(s) known to git'
    );
end;

end.
