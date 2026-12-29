unit Pit.PathSpec;

// Path arguments (gitglossary, "pathspec"): names, directories, patterns and the magic words after
// `:`.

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
    // `*` does not match `/`
    Glob: Boolean;
    IgnoresCase: Boolean;
    // What has to hold for the attributes of the path, or empty
    Attributes: string;
    Used: Boolean;
    function Matches(const Name: string): Boolean;
  end;

  TPathSpec = class(TRefObject)
  private
    FRepo: TRepo;
    FItems: TArray<TPathSpecItem>;
    FOnlyExcluded: Boolean;
    function Fits(const Item: TPathSpecItem; const Path: string): Boolean;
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

var
  // Tells whether a path has the attributes of `:(attr:...)`
  MatchAttributes: function(const Repo: TRepo; const Path, Attributes: string): Boolean;

// An argument as a path from the top of the work tree
function RepoPath(const Repo: TRepo; const Argument: string): string;
// A path of the repository as seen from the current directory
function RelativeTo(const Prefix, Path: string): string;

implementation

uses
  Pit.Config,
  Pit.Files,
  Pit.Platform,
  Pit.Wild,
  System.SysUtils;

// A path from the top without `.` and `..`
function CleanPath(const Source, Argument: string; const Repo: TRepo): string;
begin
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
  Result := CleanPath(Source, Argument, Repo);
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
  var Wanted := Path;
  var Given := Name;
  if IgnoresCase then
  begin
    Wanted := Wanted.ToLower;
    Given := Given.ToLower;
  end;
  if Given.StartsWith(Wanted) and
      ((Length(Given) = Length(Wanted)) or (Given[Length(Wanted) + 1] = '/')) then
    Exit(True);
  Result := Wild and WildMatch(Wanted, Given, Glob);
end;

function IsSet(const Variable: string): Boolean;
begin
  var Flag: Boolean;
  Result := (EnvVar(Variable) <> '') and ParseConfigBool(EnvVar(Variable), Flag) and Flag;
end;

// Takes the magic words off an argument. Returns the rest
function ReadMagic(
  const Argument: string;
  var Item: TPathSpecItem;
  out IsLiteral, FromTop: Boolean
): string;
begin
  FromTop := False;
  IsLiteral := False;
  if IsSet('GIT_LITERAL_PATHSPECS') then
  begin
    IsLiteral := True;
    if IsSet('GIT_GLOB_PATHSPECS') or IsSet('GIT_NOGLOB_PATHSPECS') or
        IsSet('GIT_ICASE_PATHSPECS') then
      raise EPit.Create(
        'global ''literal'' pathspec setting is incompatible with all other global pathspec settings'
      );
    Exit(Argument);
  end;
  if IsSet('GIT_GLOB_PATHSPECS') and IsSet('GIT_NOGLOB_PATHSPECS') then
    raise EPit.Create('global ''glob'' and ''noglob'' pathspec settings are incompatible');
  Item.Glob := IsSet('GIT_GLOB_PATHSPECS');
  Item.IgnoresCase := IsSet('GIT_ICASE_PATHSPECS');
  IsLiteral := IsSet('GIT_NOGLOB_PATHSPECS');
  if not Argument.StartsWith(':') then
    Exit(Argument);
  if Argument.StartsWith(':(') then
  begin
    var Close := Argument.IndexOf(')');
    if Close < 0 then
      raise EPit.CreateFmt('Missing '')'' at the end of pathspec magic in ''%s''', [Argument]);
    var HasGlob := False;
    var HasLiteral := False;
    for var Word in Argument.Substring(2, Close - 2).Split([',']) do
      case Word of
        '': ;
        'top': FromTop := True;
        'exclude': Item.Excluded := True;
        'icase': Item.IgnoresCase := True;
        'glob': HasGlob := True;
        'literal': HasLiteral := True;
      else
        if Word.StartsWith('attr:') then
        begin
          if Item.Attributes <> '' then
            raise EPit.Create('Only one ''attr:'' specification is allowed.');
          Item.Attributes := Word.Substring(5);
          if Item.Attributes = '' then
            raise EPit.Create('attr spec must not be empty');
        end
        else if Word.StartsWith('prefix:') then
          // Made by git for itself: the path is from the top already
          FromTop := True
        else
          raise EPit.CreateFmt(
            'Invalid pathspec magic ''%s'' in ''%s''',
            [Word, Argument]
          );
      end;
    if HasGlob and HasLiteral then
      raise EPit.CreateFmt('%s: ''literal'' and ''glob'' are incompatible', [Argument]);
    if HasGlob then
    begin
      Item.Glob := True;
      IsLiteral := False;
    end;
    if HasLiteral then
    begin
      IsLiteral := True;
      Item.Glob := False;
    end;
    Exit(Argument.Substring(Close + 1));
  end;
  var At := 2;
  while At <= Length(Argument) do
  begin
    case Argument[At] of
      '/': FromTop := True;
      '!', '^': Item.Excluded := True;
      ':':
      begin
        Inc(At);
        Break;
      end;
    else
      // Other signs are kept for later use
      if CharInSet(
        Argument[At],
        ['"', '#', '%', '&', '''', ',', '-', ';', '<', '=', '>', '@', '_', '`', '~']
      ) then
        raise EPit.CreateFmt(
          'Unimplemented pathspec magic ''%s'' in ''%s''',
          [Argument[At].ToString, Argument]
        );
      Break;
    end;
    Inc(At);
  end;
  Result := Copy(Argument, At, Length(Argument));
end;

constructor TPathSpec.Create(const Repo: TRepo; const Args: TArray<string>);
begin
  inherited Create;
  FRepo := Repo;
  FOnlyExcluded := True;
  for var Argument in Args do
  begin
    // Stands for no path at all
    if (Argument = ':') and not IsSet('GIT_LITERAL_PATHSPECS') then
      Continue;
    if Argument = '' then
      raise EPit.Create(
        'empty string is not a valid pathspec. please use . instead if you meant to match all paths'
      );
    var Item := Default(TPathSpecItem);
    Item.Text := Argument;
    var IsLiteral: Boolean;
    var FromTop: Boolean;
    var Source := ReadMagic(Argument, Item, IsLiteral, FromTop);
    if Item.Attributes <> '' then
      // Tells about names that are wrong
      MatchAttributes(Repo, 'x', Item.Attributes);
    if FromTop then
    begin
      // `..` and `.` count there too
      if Source <> '' then
        Item.Path := CleanPath(Source, Argument, Repo);
    end
    else if Source <> '' then
      Item.Path := RepoPath(Repo, Source)
    else
      Item.Path := Repo.Prefix.TrimRight(['/']);
    Item.Wild := not IsLiteral and HasWildcards(Item.Path);
    if not Item.Excluded then
      FOnlyExcluded := False;
    FItems := FItems + [Item];
  end;
end;

function TPathSpec.IsEmpty: Boolean;
begin
  Result := Length(FItems) = 0;
end;

function TPathSpec.Fits(const Item: TPathSpecItem; const Path: string): Boolean;
begin
  Result := Item.Matches(Path) and
      ((Item.Attributes = '') or MatchAttributes(FRepo, Path, Item.Attributes));
end;

function TPathSpec.Matches(const Path: string): Boolean;
begin
  if Length(FItems) = 0 then
    Exit(True);
  Result := FOnlyExcluded;
  for var I := 0 to High(FItems) do
    if not FItems[I].Excluded and Fits(FItems[I], Path) then
    begin
      FItems[I].Used := True;
      Result := True;
    end;
  if Result then
    for var Item in FItems do
      if Item.Excluded and Fits(Item, Path) then
        Exit(False);
end;

function TPathSpec.CanMatchBelow(const Directory: string): Boolean;
begin
  if FOnlyExcluded then
    Exit(True);
  for var Item in FItems do
    if not Item.Excluded then
      if (Item.Path = '') or Item.Wild or Item.IgnoresCase or Item.Matches(Directory) or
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
