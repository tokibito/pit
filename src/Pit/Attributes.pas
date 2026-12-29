unit Pit.Attributes;

// The attributes of paths (gitattributes).

interface

uses
  Pit.Base,
  Pit.Index,
  Pit.Oid,
  Pit.Repo,
  System.Generics.Collections;

type
  TAttributeState = (Unspecified, IsSet, IsUnset, HasValue);

  TAttribute = record
    Name: string;
    State: TAttributeState;
    // Of `name=value`
    Value: string;
    // `set`, `unset`, `unspecified` or the value
    function Text: string;
  end;

  // Where the .gitattributes files are read
  TAttributeOrigin = (
    // To store files: the work tree, and the index for those that are missing there
    FromWorkTree,
    // To write files: the tree or index that is checked out, and then the work tree
    FromCheckout,
    FromIndex,
    FromTree
  );

  // A line of a file
  TAttributeRule = record
    // Of a definition `[attr]name`
    Macro: string;
    Pattern: string;
    DirectoryOnly: Boolean;
    // Matches the path from the directory of the file, not only the name
    Anchored: Boolean;
    Plain: Boolean;
    Items: TArray<TAttribute>;
    function Matches(const RelativePath, Name: string; IsDirectory: Boolean): Boolean;
  end;

  TAttributes = class(TRefObject)
  private
    FRepo: TRepo;
    FOrigin: TAttributeOrigin;
    FTree: TOid;
    // The caller has the index, and maybe its lock
    [weak]
    FIndex: TIndex;
    FOwnIndex: TIndex;
    FLoaded: Boolean;
    // From the lowest precedence to the highest, before and after the ones of the directories
    FGlobal, FInfo: TArray<TAttributeRule>;
    FByDirectory: TDictionary<string, TArray<TAttributeRule>>;
    FMacros: TDictionary<string, TArray<TAttribute>>;
    // The last directory whose files have no rules at all, with a `/` at its end
    FPlainFolder: string;
    FHasPlain: Boolean;
    procedure Load;
    procedure AddMacros(const Rules: TArray<TAttributeRule>);
    function ReadWorkTree(const Name: string; out Text: string): Boolean;
    function ReadIndex(const Name: string; out Text: string): Boolean;
    function ReadTree(const Name: string; out Text: string): Boolean;
    function RulesOf(const Directory: string): TArray<TAttributeRule>;
  public
    constructor Create(const ARepo: TRepo; Origin: TAttributeOrigin);
    destructor Destroy; override;
    // The attributes of a path, in the order in which their names were first seen, with the ones
    // that are not specified left out
    function All(const Path: string; IsDirectory: Boolean = False): TArray<TAttribute>;
    // Those with the names, in their order
    function Find(
      const Path: string;
      const Names: TArray<string>;
      IsDirectory: Boolean = False
    ): TArray<TAttribute>;
    function Get(const Path, Name: string; IsDirectory: Boolean = False): TAttribute;
    // Forgets what was read, after files have changed
    procedure Reset;
    procedure UseIndex(const Index: TIndex);
    procedure UseTree(const Tree: TOid);
  end;

function IsAttributeName(const Name: string): Boolean;

// The attributes as commands see them that store files. There is one object for each repository.
function AttributesOf(const Repo: TRepo): TAttributes;
// The ones for files that are written to the work tree
function CheckoutAttributes(const Repo: TRepo): TAttributes;
// How long the marks of conflicts in a file are
function MarkerSize(const Repo: TRepo; const Path: string): Integer;
// After .gitattributes files may have changed
procedure ResetAttributes(const Repo: TRepo);
// `--attr-source`, an empty string for none
procedure SetAttributeSource(const Name: string);

procedure RegisterAttributes;

implementation

uses
  Pit.Command,
  Pit.Config,
  Pit.Files,
  Pit.Input,
  Pit.Objects,
  Pit.Output,
  Pit.Pack,
  Pit.PathSpec,
  Pit.Platform,
  Pit.Revisions,
  Pit.Wild,
  Puy.Console,
  System.SysUtils;

const
  MaxLine = 2048;
  FileName = '.gitattributes';

var
  // The names in the order in which they were seen, and their positions
  Names: TVec<string>;
  Positions: TDictionary<string, Integer>;
  Warned: THashSet<string>;
  Source: string;

function PositionOf(const Name: string): Integer;
begin
  if not Positions.TryGetValue(Name, Result) then
  begin
    Result := Names.Count;
    Names.Add(Name);
    Positions.Add(Name, Result);
  end;
end;

function TAttribute.Text: string;
begin
  case State of
    TAttributeState.IsSet: Result := 'set';
    TAttributeState.IsUnset: Result := 'unset';
    TAttributeState.HasValue: Result := Value;
  else
    Result := 'unspecified';
  end;
end;

function TAttributeRule.Matches(
  const RelativePath, Name: string;
  IsDirectory: Boolean
): Boolean;
begin
  if (Pattern = '') or DirectoryOnly and not IsDirectory then
    Exit(False);
  var Text := Name;
  if Anchored then
    Text := RelativePath;
  if Plain then
    Result := Text = Pattern
  else
    Result := WildMatch(Pattern, Text, True);
end;

function IsAttributeName(const Name: string): Boolean;
begin
  Result := (Name <> '') and not Name.StartsWith('-');
  for var C in Name do
    if not CharInSet(C, ['A'..'Z', 'a'..'z', '0'..'9', '-', '_', '.']) then
      Exit(False);
end;

procedure Warn(const Text: string);
begin
  // A file can be read more than once
  if Warned.Add(Text) then
    Note(Text);
end;

// The words between spaces and tabs
function WordsOf(const Text: string): TArray<string>;
begin
  Result := [];
  for var Word in Text.Replace(#9, ' ').Replace(#13, ' ').Split([' ']) do
    if Word <> '' then
      Result := Result + [Word];
end;

function ParseRules(const Text, Origin: string; MayDefine: Boolean): TArray<TAttributeRule>;
begin
  var Found := TVec<TAttributeRule>.Create;
  var Number := 0;
  for var Line in Text.Split([NewLine]) do
  begin
    Inc(Number);
    var Rest := Line.TrimLeft([' ', #9, #13]);
    if (Rest = '') or Rest.StartsWith('#') then
      Continue;
    if Length(Line) >= MaxLine then
    begin
      Warn('warning: ignoring overly long attributes line ' + Number.ToString);
      Continue;
    end;
    var Place := Origin + ':' + Number.ToString;
    var Rule := Default(TAttributeRule);
    var Quoted: string;
    var Pattern := '';
    if Rest.StartsWith('"') and TakeQuoted(Rest, Quoted) then
      Pattern := Quoted
    else
    begin
      var Stop := Rest.IndexOfAny([' ', #9, #13]);
      if Stop < 0 then
        Stop := Length(Rest);
      Pattern := Rest.Substring(0, Stop);
      Rest := Rest.Substring(Stop);
    end;
    if Pattern.StartsWith('[attr]') then
    begin
      if not MayDefine then
      begin
        Warn(Line.TrimRight + ' not allowed: ' + Place);
        Continue;
      end;
      Rule.Macro := Pattern.Substring(6);
      if Rule.Macro = '' then
        Continue;
      if not IsAttributeName(Rule.Macro) then
      begin
        Warn(Rule.Macro + ' is not a valid attribute name: ' + Place);
        Continue;
      end;
    end
    else if Pattern.StartsWith('!') then
    begin
      Warn(
        'warning: Negative patterns are ignored in git attributes'#10 +
            'Use ''\!'' for literal leading exclamation.'
      );
      Continue;
    end
    else
    begin
      if Pattern.EndsWith('/') then
      begin
        Rule.DirectoryOnly := True;
        Pattern := Pattern.Substring(0, Length(Pattern) - 1);
      end;
      Rule.Anchored := Pattern.Contains('/');
      if Pattern.StartsWith('/') then
        Pattern := Pattern.Substring(1);
      Rule.Pattern := Pattern;
      Rule.Plain := not HasWildcards(Pattern);
    end;
    var Valid := True;
    if Rule.Macro <> '' then
      PositionOf(Rule.Macro);
    for var Word in WordsOf(Rest) do
    begin
      var Item := Default(TAttribute);
      Item.Name := Word;
      Item.State := TAttributeState.IsSet;
      if Word.StartsWith('-') then
      begin
        Item.State := TAttributeState.IsUnset;
        Item.Name := Word.Substring(1);
      end
      else if Word.StartsWith('!') then
      begin
        Item.State := TAttributeState.Unspecified;
        Item.Name := Word.Substring(1);
      end;
      var Equal := Item.Name.IndexOf('=');
      if Equal >= 0 then
      begin
        if Item.State = TAttributeState.IsSet then
        begin
          Item.State := TAttributeState.HasValue;
          Item.Value := Item.Name.Substring(Equal + 1);
        end;
        Item.Name := Item.Name.Substring(0, Equal);
      end;
      if not IsAttributeName(Item.Name) then
      begin
        Warn(Item.Name + ' is not a valid attribute name: ' + Place);
        Valid := False;
        Break;
      end;
      PositionOf(Item.Name);
      Rule.Items := Rule.Items + [Item];
    end;
    if Valid then
      Found.Add(Rule);
  end;
  Result := Found.ToArray;
end;

{ TAttributes }

constructor TAttributes.Create(const ARepo: TRepo; Origin: TAttributeOrigin);
begin
  inherited Create;
  FRepo := ARepo;
  FOrigin := Origin;
  FByDirectory := TDictionary<string, TArray<TAttributeRule>>.Create;
  FMacros := TDictionary<string, TArray<TAttribute>>.Create;
end;

destructor TAttributes.Destroy;
begin
  FByDirectory.Free;
  FMacros.Free;
  inherited Destroy;
end;

procedure TAttributes.Reset;
begin
  FHasPlain := False;
  FByDirectory.Clear;
  FMacros.Clear;
  FLoaded := False;
  FOwnIndex := nil;
end;

procedure TAttributes.UseIndex(const Index: TIndex);
begin
  FIndex := Index;
end;

procedure TAttributes.UseTree(const Tree: TOid);
begin
  FTree := Tree;
  Reset;
end;

procedure TAttributes.AddMacros(const Rules: TArray<TAttributeRule>);
begin
  for var Rule in Rules do
    if Rule.Macro <> '' then
      FMacros.AddOrSetValue(Rule.Macro, Rule.Items);
end;

procedure TAttributes.Load;
begin
  if FLoaded then
    Exit;
  FLoaded := True;
  AddMacros(ParseRules('[attr]binary -diff -merge -text', '[builtin]', True));
  var Global := ExpandHome(FRepo.Config.Get('core.attributesfile'));
  if Global = '' then
  begin
    Global := EnvVar('XDG_CONFIG_HOME');
    if (Global = '') and (HomeDirectory <> '') then
      Global := JoinPath(HomeDirectory, '.config');
    if Global <> '' then
      Global := Global + '/git/attributes';
  end;
  var Files: TArray<string> := [Global];
  if (EnvVar('GIT_ATTR_NOSYSTEM') = '') and (EnvVar('GIT_CONFIG_NOSYSTEM') = '') then
    Files := [ParentOf(SystemConfigPath) + '/gitattributes', Global];
  FGlobal := [];
  for var Name in Files do
    if (Name <> '') and IsFile(Name) then
      FGlobal := FGlobal + ParseRules(ReadText(Name), Name, True);
  AddMacros(FGlobal);
  AddMacros(RulesOf(''));
  FInfo := [];
  var Info := FRepo.GitPath('info/attributes');
  if IsFile(Info) then
    FInfo := ParseRules(ReadText(Info), Info, True);
  AddMacros(FInfo);
end;

function TAttributes.ReadWorkTree(const Name: string; out Text: string): Boolean;
begin
  Text := '';
  if FRepo.WorkTree = '' then
    Exit(False);
  var Path := FRepo.FullPath(Name);
  // A link is not followed
  Result := FileExists(Path, False) and (StateOf(Path).Kind = TFileKind.fkFile);
  if Result then
    Text := ReadText(Path);
end;

function TAttributes.ReadIndex(const Name: string; out Text: string): Boolean;
begin
  Text := '';
  var Index := FIndex;
  if Index = nil then
  begin
    if FOwnIndex = nil then
      FOwnIndex := TIndex.Create(FRepo.IndexPath, '');
    Index := FOwnIndex;
  end;
  var Entry: TIndexEntry;
  Result := Index.TryGet(Name, Entry) and (Entry.Mode <> ModeLink) and not Entry.IntentToAdd;
  if Result then
    Text := TextOf(FRepo.Objects.ReadBlob(Entry.Id));
end;

function TAttributes.ReadTree(const Name: string; out Text: string): Boolean;
begin
  Text := '';
  if FTree.IsZero then
    Exit(False);
  var Id := FTree;
  var Parts := Name.Split(['/']);
  for var I := 0 to High(Parts) do
  begin
    var Found := False;
    for var Entry in FRepo.Objects.ReadTree(Id) do
      if Entry.Name = Parts[I] then
      begin
        Found := Entry.IsTree = (I < High(Parts));
        Found := Found and (Entry.Mode <> ModeLink) and (Entry.Mode <> ModeSubmodule);
        Id := Entry.Id;
        Break;
      end;
    if not Found then
      Exit(False);
  end;
  Text := TextOf(FRepo.Objects.ReadBlob(Id));
  Result := True;
end;

function TAttributes.RulesOf(const Directory: string): TArray<TAttributeRule>;
begin
  if FByDirectory.TryGetValue(Directory, Result) then
    Exit;
  Result := [];
  var Name := JoinPath(Directory, FileName);
  var Text := '';
  var Found := False;
  case FOrigin of
    TAttributeOrigin.FromWorkTree: Found := ReadWorkTree(Name, Text) or ReadIndex(Name, Text);
    TAttributeOrigin.FromCheckout:
      if not FTree.IsZero then
        Found := ReadTree(Name, Text) or ReadWorkTree(Name, Text)
      else
        Found := ReadIndex(Name, Text) or ReadWorkTree(Name, Text);
    TAttributeOrigin.FromIndex: Found := ReadIndex(Name, Text);
    TAttributeOrigin.FromTree: Found := ReadTree(Name, Text);
  end;
  if Found then
    Result := ParseRules(Text, Name, Directory = '');
  FByDirectory.Add(Directory, Result);
end;

function TAttributes.All(const Path: string; IsDirectory: Boolean): TArray<TAttribute>;
begin
  Load;
  var Own := Path.Substring(0, Path.LastIndexOf('/') + 1);
  if FHasPlain and (Own = FPlainFolder) then
    Exit([]);
  var Values: TArray<TAttribute>;
  var Known: TArray<Boolean>;
  SetLength(Values, Names.Count);
  SetLength(Known, Names.Count);

  // The first one that is found counts: the highest precedence comes first
  var Take: TProc<TArray<TAttribute>> := nil;
  Take :=
      procedure(Items: TArray<TAttribute>)
      begin
        for var I := High(Items) downto 0 do
        begin
          var At := PositionOf(Items[I].Name);
          if At >= Length(Known) then
          begin
            SetLength(Values, Names.Count);
            SetLength(Known, Names.Count);
          end;
          if Known[At] then
            Continue;
          Known[At] := True;
          Values[At] := Items[I];
          var Below: TArray<TAttribute>;
          if (Items[I].State = TAttributeState.IsSet) and
              FMacros.TryGetValue(Items[I].Name, Below) then
            Take(Below);
        end;
      end;
  var Name := NameOf(Path);
  var Apply: TProc<TArray<TAttributeRule>, string> :=
      procedure(Rules: TArray<TAttributeRule>; Relative: string)
      begin
        for var I := High(Rules) downto 0 do
          if Rules[I].Matches(Relative, Name, IsDirectory) then
            Take(Rules[I].Items);
      end;

  // All files are read from the top on, as their names and warnings show
  var Folders: TArray<string> := [''];
  var Slash := Path.IndexOf('/');
  while Slash >= 0 do
  begin
    Folders := Folders + [Path.Substring(0, Slash)];
    Slash := Path.IndexOf('/', Slash + 1);
  end;
  var Count := Length(FInfo) + Length(FGlobal);
  for var Folder in Folders do
    Inc(Count, Length(RulesOf(Folder)));
  if Count = 0 then
  begin
    FPlainFolder := Own;
    FHasPlain := True;
    Exit([]);
  end;
  Apply(FInfo, Path);
  for var I := High(Folders) downto 0 do
  begin
    var Relative := Path;
    if I > 0 then
      Relative := Path.Substring(Length(Folders[I]) + 1);
    Apply(RulesOf(Folders[I]), Relative);
  end;
  Apply(FGlobal, Path);

  Result := [];
  for var I := 0 to High(Values) do
    if Known[I] and (Values[I].State <> TAttributeState.Unspecified) then
      Result := Result + [Values[I]];
end;

function TAttributes.Find(
  const Path: string;
  const Names: TArray<string>;
  IsDirectory: Boolean
): TArray<TAttribute>;
begin
  SetLength(Result, Length(Names));
  for var I := 0 to High(Names) do
    Result[I].Name := Names[I];
  for var Item in All(Path, IsDirectory) do
    for var I := 0 to High(Names) do
      if Item.Name = Names[I] then
        Result[I] := Item;
end;

function TAttributes.Get(const Path, Name: string; IsDirectory: Boolean): TAttribute;
begin
  Result := Find(Path, [Name], IsDirectory)[0];
end;

{ The ones of each repository }

type
  TKnownAttributes = record
    GitDir: string;
    Store, Checkout: TAttributes;
  end;

var
  Known: TArray<TKnownAttributes>;

procedure SetAttributeSource(const Name: string);
begin
  Source := Name;
end;

function KnownOf(const Repo: TRepo): Integer;
begin
  for var I := 0 to High(Known) do
    if Known[I].GitDir = Repo.GitDir then
      Exit(I);
  var Item := Default(TKnownAttributes);
  Item.GitDir := Repo.GitDir;
  // A tree that is given takes the place of the files
  var Given := Source;
  if Given = '' then
    Given := EnvVar('GIT_ATTR_SOURCE');
  var Tree := TOid.Zero;
  var HasTree := False;
  if Given <> '' then
  begin
    if not TryResolve(Repo, Given, Tree) or
        not Repo.Objects.TryPeel(Tree, TObjectKind.Tree, Tree) then
      raise EPit.Create('bad --attr-source or GIT_ATTR_SOURCE');
    HasTree := True;
  end
  else
  begin
    Given := Repo.Config.Get('attr.tree');
    HasTree := Given <> '';
    if not HasTree and Repo.Bare then
    begin
      Given := 'HEAD';
      HasTree := True;
    end;
    if HasTree and
        not (TryResolve(Repo, Given, Tree) and
        Repo.Objects.TryPeel(Tree, TObjectKind.Tree, Tree)) then
      Tree := TOid.Zero;
  end;
  if HasTree then
  begin
    Item.Store := TAttributes.Create(Repo, TAttributeOrigin.FromTree);
    Item.Store.UseTree(Tree);
    Item.Checkout := Item.Store;
  end
  else
  begin
    Item.Store := TAttributes.Create(Repo, TAttributeOrigin.FromWorkTree);
    Item.Checkout := TAttributes.Create(Repo, TAttributeOrigin.FromCheckout);
  end;
  Known := Known + [Item];
  Result := High(Known);
end;

function AttributesOf(const Repo: TRepo): TAttributes;
begin
  var At := KnownOf(Repo);
  Result := Known[At].Store;
end;

function MarkerSize(const Repo: TRepo; const Path: string): Integer;
begin
  var Items := AttributesOf(Repo).Find(Path, ['conflict-marker-size']);
  if (Items[0].State <> TAttributeState.HasValue) or not TryStrToInt(Items[0].Value, Result) or
      (Result <= 0) then
    Result := 7;
end;

function CheckoutAttributes(const Repo: TRepo): TAttributes;
begin
  var At := KnownOf(Repo);
  Result := Known[At].Checkout;
end;

procedure ResetAttributes(const Repo: TRepo);
begin
  var At := KnownOf(Repo);
  var Item := Known[At];
  Item.Store.Reset;
  Item.Checkout.Reset;
end;

{ check-attr }

function RunCheckAttr(const Context: TContext): Integer;
const
  Usage =
      'usage: pit check-attr [--source <tree-ish>] [-a | --all | <attr>...] [--] <pathname>...';
begin
  var Args := TArgs.Create(Context.Arguments, 'a|all cached stdin z source=');
  var Repo := Context.Repo;
  var Wanted: TArray<string> := [];
  var Paths := Args.AfterDashes;
  if Args.Has('all') then
  begin
    if Args.HasDashes and (Length(Args.Free) > 0) then
      raise EPit.CreateError('Attributes and --all both specified'#10 + Usage, 129);
    Paths := Args.All;
  end
  else if Length(Args.Free) = 0 then
    raise EPit.CreateError('No attribute specified'#10 + Usage, 129)
  else if Args.HasDashes or Args.Has('stdin') then
    Wanted := Args.Free
  else
  begin
    Wanted := [Args.Free[0]];
    Paths := Copy(Args.Free, 1, Length(Args.Free));
  end;
  if Args.Has('stdin') then
  begin
    if Length(Paths) > 0 then
      raise EPit.CreateError('Can''t specify files with --stdin'#10 + Usage, 129);
  end
  else if Length(Paths) = 0 then
    raise EPit.CreateError('No file specified'#10 + Usage, 129);
  for var Name in Wanted do
    if not IsAttributeName(Name) then
      raise EPit.CreateError(Name + ': not a valid attribute name', 255);

  var Attributes := AttributesOf(Repo);
  if Args.Has('source') then
  begin
    var Tree: TOid;
    if not TryResolve(Repo, Args.Get('source'), Tree) or
        not Repo.Objects.TryPeel(Tree, TObjectKind.Tree, Tree) then
      raise EPit.CreateFmt('%s: not a valid tree-ish source', [Args.Get('source')]);
    Attributes := TAttributes.Create(Repo, TAttributeOrigin.FromTree);
    Attributes.UseTree(Tree);
  end
  else if Args.Has('cached') then
    Attributes := TAttributes.Create(Repo, TAttributeOrigin.FromIndex);

  var Show: TProc<string> :=
      procedure(Text: string)
      begin
        var Path := RepoPath(Repo, Text);
        var Found: TArray<TAttribute>;
        // Only a slash at the end makes it a directory
        var IsDirectory := Text.EndsWith('/');
        if Args.Has('all') then
          Found := Attributes.All(Path, IsDirectory)
        else
          Found := Attributes.Find(Path, Wanted, IsDirectory);
        for var Item in Found do
          if Args.Has('z') then
            Emit(Text + #0 + Item.Name + #0 + Item.Text + #0)
          else
            EmitLine(QuotePath(Text) + ': ' + Item.Name + ': ' + Item.Text);
      end;
  if Args.Has('stdin') then
    for var Text in InputItems(Args.Has('z')) do
      Show(Text)
  else
    for var Text in Paths do
      Show(Text);
  Result := 0;
end;

// Whether a path meets the conditions of `:(attr:...)`, which are separated by spaces
function PathHasAttributes(const Repo: TRepo; const Path, Attributes: string): Boolean;
begin
  Result := True;
  for var Item in Attributes.Split([' ']) do
  begin
    if Item = '' then
      Continue;
    var Name := Item.TrimLeft(['-', '!']);
    var Wanted := TAttributeState.IsSet;
    var Value := '';
    if Item.StartsWith('-') then
      Wanted := TAttributeState.IsUnset
    else if Item.StartsWith('!') then
      Wanted := TAttributeState.Unspecified
    else if Item.Contains('=') then
    begin
      Name := Item.Substring(0, Item.IndexOf('='));
      Value := Item.Substring(Length(Name) + 1);
      Wanted := TAttributeState.HasValue;
    end;
    if not IsAttributeName(Name) then
      raise EPit.CreateFmt('invalid attribute name %s', [Name]);
    var Found := AttributesOf(Repo).Get(Path, Name);
    Result := Result and (Found.State = Wanted) and (Found.Value = Value);
  end;
end;

procedure RegisterAttributes;
begin
  MatchAttributes := PathHasAttributes;
  RegisterCommand('check-attr', 'Show the attributes of paths', RunCheckAttr);
end;

initialization
  Names := TVec<string>.Create;
  Positions := TDictionary<string, Integer>.Create;
  Warned := THashSet<string>.Create;
finalization
  Positions.Free;
  Warned.Free;
end.
