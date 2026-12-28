unit Pit.RevParse;

// Finds out about names, paths and options for scripts (git-rev-parse).

interface

procedure RegisterRevParse;

implementation

uses
  Pit.Base,
  Pit.Command,
  Pit.Dates,
  Pit.Files,
  Pit.History,
  Pit.Input,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.PathSpec,
  Pit.Platform,
  Pit.Refs,
  Pit.Repo,
  Pit.Revisions,
  Pit.Submodules,
  Pit.Wild,
  Pit.Worktrees,
  System.SysUtils;

{ --sq-quote and --parseopt }

function QuoteArguments(const Arguments: TArray<string>): string;
begin
  Result := '';
  for var Text in Arguments do
    Result := Result + ' ' + QuoteForShell(Text);
end;

type
  TOptionSpec = record
    Short, Long: string;
    // `=`, `?`, `*` and `!` after the names
    TakesValue, IsOptional, IsHidden, NoNegation: Boolean;
    Hint: string;
    Help: string;
    // A heading and no option
    IsGroup: Boolean;
  end;

function OptionUsage(
  const Usage: TArray<string>;
  const Options: TArray<TOptionSpec>;
  WithHidden: Boolean
): string;
const
  Column = 26;
begin
  Result := '';
  for var I := 0 to High(Usage) do
    if I = 0 then
      Result := 'usage: ' + Usage[I] + NewLine
    else if Usage[I] = '' then
      Result := Result + NewLine
    else if Usage[I - 1] = '' then
      Result := Result + '    ' + Usage[I] + NewLine
    else
      Result := Result + '   or: ' + Usage[I] + NewLine;
  var NeedsLine := True;
  for var Item in Options do
  begin
    if Item.IsGroup then
    begin
      Result := Result + NewLine;
      NeedsLine := False;
      if Item.Help <> '' then
        Result := Result + Item.Help + NewLine;
      Continue;
    end;
    if Item.IsHidden and not WithHidden then
      Continue;
    if NeedsLine then
      Result := Result + NewLine;
    NeedsLine := False;
    var Line := '    ';
    if Item.Short <> '' then
      Line := Line + '-' + Item.Short;
    if (Item.Short <> '') and (Item.Long <> '') then
      Line := Line + ', ';
    if Item.Long <> '' then
      if Item.NoNegation then
        Line := Line + '--' + Item.Long
      else if Item.Long.StartsWith('no-') then
        Line := Line + '--' + Item.Long
      else
        Line := Line + '--[no-]' + Item.Long;
    if Item.TakesValue then
    begin
      var Hint := Item.Hint;
      if Hint = '' then
        Hint := '...';
      var IsPlain := Hint.IndexOfAny(['(', ')', '<', '>', '[', ']', '|']) >= 0;
      if (Item.Hint <> '') and not IsPlain then
        Hint := '<' + Hint + '>';
      if not Item.IsOptional then
        Line := Line + ' ' + Hint
      else if Item.Long <> '' then
        Line := Line + '[=' + Hint + ']'
      else
        Line := Line + '[' + Hint + ']';
    end;
    if Item.Help <> '' then
      if Length(Line) < Column - 1 then
        Line := Line.PadRight(Column) + Item.Help
      else
        Line := Line + NewLine + StringOfChar(' ', Column) + Item.Help;
    Result := Result + Line + NewLine;
  end;
  Result := Result + NewLine;
end;

function ParseOptions(const Arguments: TArray<string>): Integer;
begin
  var KeepDashes := False;
  var StopsAtFirst := False;
  var StuckLong := False;
  var At := 0;
  while (At < Length(Arguments)) and Arguments[At].StartsWith('--') and (Arguments[At] <> '--') do
  begin
    case Arguments[At] of
      '--keep-dashdash': KeepDashes := True;
      '--stop-at-non-option': StopsAtFirst := True;
      '--stuck-long': StuckLong := True;
    else
      raise EPit.CreateError('unknown option `' + Arguments[At].Substring(2) + '''', 129);
    end;
    Inc(At);
  end;
  if (At >= Length(Arguments)) or (Arguments[At] <> '--') then
    raise EPit.CreateError(
      'usage: pit rev-parse --parseopt [<options>] -- [<args>...]',
      129
    );
  var Given := Copy(Arguments, At + 1, Length(Arguments));

  var Usage: TArray<string> := [];
  var Options: TArray<TOptionSpec> := [];
  var InUsage := True;
  for var Line in InputLines do
  begin
    if InUsage then
    begin
      if Line = '--' then
        InUsage := False
      else
        Usage := Usage + [Line];
      Continue;
    end;
    if Line.Trim = '' then
      Continue;
    var Item := Default(TOptionSpec);
    var Space := Line.IndexOf(' ');
    if Space < 0 then
      Space := Length(Line);
    var Spec := Line.Substring(0, Space);
    Item.Help := Line.Substring(Space).Trim;
    if Spec = '' then
    begin
      Item.IsGroup := True;
      Options := Options + [Item];
      Continue;
    end;
    var Mark := Spec.IndexOfAny(['=', '?', '*', '!']);
    if Mark >= 0 then
    begin
      var Marks := Spec.Substring(Mark);
      Spec := Spec.Substring(0, Mark);
      while (Marks <> '') and CharInSet(Marks[1], ['=', '?', '*', '!']) do
      begin
        case Marks[1] of
          '=': Item.TakesValue := True;
          '?':
          begin
            Item.TakesValue := True;
            Item.IsOptional := True;
          end;
          '*': Item.IsHidden := True;
          '!': Item.NoNegation := True;
        end;
        Marks := Marks.Substring(1);
      end;
      Item.Hint := Marks;
    end;
    if Length(Spec) = 1 then
      Item.Short := Spec
    else if (Length(Spec) > 1) and (Spec[2] = ',') then
    begin
      Item.Short := Spec[1];
      Item.Long := Spec.Substring(2);
    end
    else
      Item.Long := Spec;
    Options := Options + [Item];
  end;
  if Length(Usage) = 0 then
    raise EPit.Create('no usage string given before the `--'' separator');

  var ShowUsage: TProc<Boolean> :=
      procedure(WithHidden: Boolean)
      begin
        EmitLine('cat <<\EOF');
        Emit(OptionUsage(Usage, Options, WithHidden));
        EmitLine('EOF');
        FlushOutput;
      end;
  var Fail: TProc<string> :=
      procedure(Text: string)
      begin
        Note('error: ' + Text);
        // The usage goes to the error output of the script
        Note(Chomp(OptionUsage(Usage, Options, False)));
        raise EPit.CreateSilent(129);
      end;
  // Quoted already
  var Parsed: TArray<string> := [];
  var Free: TArray<string> := [];
  var Store: TProc<TOptionSpec, Boolean, string, Boolean> :=
      procedure(Item: TOptionSpec; IsNegated: Boolean; Value: string; HasValue: Boolean)
      begin
        var Name := '';
        if IsNegated then
          Name := '--no-' + Item.Long
        else if (Item.Short <> '') and not StuckLong or (Item.Long = '') then
          Name := '-' + Item.Short
        else
          Name := '--' + Item.Long;
        if not HasValue then
          Parsed := Parsed + [Name]
        else if StuckLong then
          if Name.StartsWith('--') then
            Parsed := Parsed + [Name + '=' + QuoteForShell(Value)]
          else
            Parsed := Parsed + [Name + QuoteForShell(Value)]
        else
          Parsed := Parsed + [Name, QuoteForShell(Value)];
      end;
  var I := 0;
  while I < Length(Given) do
  begin
    var Text := Given[I];
    Inc(I);
    if Text = '--' then
    begin
      if KeepDashes then
        Free := Free + ['--'];
      Free := Free + Copy(Given, I, Length(Given));
      Break;
    end;
    if (Text = '-') or not Text.StartsWith('-') then
    begin
      Free := Free + [Text];
      if StopsAtFirst then
      begin
        Free := Free + Copy(Given, I, Length(Given));
        Break;
      end;
      Continue;
    end;
    if (Text = '-h') or (Text = '--help') or (Text = '--help-all') then
    begin
      ShowUsage(Text = '--help-all');
      Exit(129);
    end;
    if Text.StartsWith('--') then
    begin
      var Name := Text.Substring(2);
      var Value := '';
      var HasValue := Name.Contains('=');
      if HasValue then
      begin
        Value := Name.Substring(Name.IndexOf('=') + 1);
        Name := Name.Substring(0, Name.IndexOf('='));
      end;
      var Found := -1;
      var IsNegated := False;
      for var J := 0 to High(Options) do
        if (Options[J].Long <> '') and (Options[J].Long = Name) then
        begin
          Found := J;
          IsNegated := False;
          Break;
        end
        else if (Options[J].Long <> '') and ('no-' + Options[J].Long = Name) and
            not Options[J].NoNegation then
        begin
          Found := J;
          IsNegated := True;
        end;
      // The start of a name is enough when it fits only one
      if Found < 0 then
        for var J := 0 to High(Options) do
          if (Options[J].Long <> '') and Options[J].Long.StartsWith(Name) then
          begin
            if Found >= 0 then
              Fail(
                'ambiguous option: ' + Name + ' (could be --' + Options[Found].Long + ' or --' +
                    Options[J].Long + ')'
              );
            Found := J;
          end;
      if Found < 0 then
        Fail('unknown option `' + Name + '''');
      if IsNegated or not Options[Found].TakesValue then
      begin
        if HasValue then
          Fail('option `' + Name + ''' takes no value');
        Store(Options[Found], IsNegated, '', False);
        Continue;
      end;
      if not HasValue and not Options[Found].IsOptional then
      begin
        if I >= Length(Given) then
          Fail('option `' + Name + ''' requires a value');
        Value := Given[I];
        Inc(I);
        HasValue := True;
      end;
      Store(Options[Found], False, Value, HasValue or not StuckLong and Options[Found].IsOptional);
      Continue;
    end;
    var J := 2;
    while J <= Length(Text) do
    begin
      var Name := Text[J].ToString;
      Inc(J);
      var Found := -1;
      for var K := 0 to High(Options) do
        if Options[K].Short = Name then
          Found := K;
      if Found < 0 then
        Fail('unknown switch `' + Name + '''');
      if not Options[Found].TakesValue then
      begin
        Store(Options[Found], False, '', False);
        Continue;
      end;
      var Value := Copy(Text, J, Length(Text));
      var HasValue := Value <> '';
      if not HasValue and not Options[Found].IsOptional then
      begin
        if I >= Length(Given) then
          Fail('switch `' + Name + ''' requires a value');
        Value := Given[I];
        Inc(I);
        HasValue := True;
      end;
      Store(Options[Found], False, Value, HasValue or not StuckLong);
      Break;
    end;
  end;
  var Line := 'set --';
  for var Item in Parsed do
    Line := Line + ' ' + Item;
  EmitLine(Line + ' --' + QuoteArguments(Free));
  Result := 0;
end;

{ rev-parse }

type
  TNameMode = (Ids, Symbolic, Full, Short);

  TRevParser = class(TRefObject)
  private
    FContext: TContext;
    FMode: TNameMode;
    // -1 for the full names of objects
    FDigits: Integer;
    FVerify, FQuiet, FNegated: Boolean;
    // --flags, --no-flags, --revs-only, --no-revs
    FFlags, FNoFlags, FRevsOnly, FNoRevs: Boolean;
    FQuoted: Boolean;
    FDefault: string;
    FExclude: TArray<string>;
    // Of --path-format
    FAbsolute, FRelative: Boolean;
    FOutput: string;
    FCount: Integer;
    // Of --verify, shown at the end
    FFound: string;
    procedure Show(const Text: string);
    function PathText(const Path: string; PreferRelative: Boolean): string;
    procedure ShowId(const Id: TOid; const Name: string; IsHidden: Boolean);
    function ShowRevision(const Name: string): Boolean;
    procedure ShowRefs(const Prefix, Pattern: string);
    function ShowInfo(const Option: string): Boolean;
    function ShowOption(const Text: string): Boolean;
    procedure ShowPath(const Text: string);
  public
    constructor Create(const Context: TContext);
    function Run: Integer;
  end;

constructor TRevParser.Create(const Context: TContext);
begin
  inherited Create;
  FContext := Context;
  FDigits := -1;
end;

procedure TRevParser.Show(const Text: string);
begin
  if FQuoted then
    Emit(QuoteForShell(Text) + ' ')
  else
    EmitLine(Text);
end;

// A path of the repository as it is seen from the current directory
function TRevParser.PathText(const Path: string; PreferRelative: Boolean): string;
begin
  Result := Path;
  if FAbsolute or not PreferRelative and not FRelative then
    Exit;
  var Here := FContext.Directory;
  if Path = Here then
    Exit('.');
  if Path.StartsWith(Here + '/') then
    Exit(Path.Substring(Length(Here) + 1));
  if not FRelative then
    Exit;
  var Up := '';
  while (Here <> '') and not (Path + '/').StartsWith(Here + '/') do
  begin
    Here := ParentOf(Here);
    Up := Up + '../';
  end;
  Result := Up + Path.Substring(Length(Here) + 1);
end;

procedure TRevParser.ShowId(const Id: TOid; const Name: string; IsHidden: Boolean);
begin
  if FNoRevs then
    Exit;
  FDefault := '';
  Inc(FCount);
  var Text := '';
  var Repo := FContext.Repo;
  if (FMode <> TNameMode.Ids) and (Name <> '') then
  begin
    if FMode = TNameMode.Symbolic then
      Text := Name
    else
    begin
      var Ref := '';
      if Name.EndsWith('}') and Name.Contains('@{') then
        Ref := RefOfSuffix(Repo, Name)
      else
        Ref := FullRefName(Repo, Name);
      if Ref = '' then
        Exit;
      if IsAmbiguousRef(Repo, Name) then
      begin
        Note('error: refname ''' + Name + ''' is ambiguous');
        Exit;
      end;
      Ref := Repo.Refs.FinalName(Ref);
      Text := Ref;
      if FMode = TNameMode.Short then
        Text := UniqueRefName(Repo, Ref);
    end;
  end
  else if FDigits >= 0 then
    Text := Repo.Objects.Abbreviate(Id, FDigits)
  else
    Text := Id.ToHex;
  if IsHidden <> FNegated then
    Text := '^' + Text;
  if FVerify then
    FFound := Text
  else
    Show(Text);
end;

function TRevParser.ShowRevision(const Name: string): Boolean;
begin
  var Repo := FContext.Repo;
  var OrHead: TFunc<string, string> :=
      function(Text: string): string
      begin
        Result := Text;
        if Text = '' then
          Result := 'HEAD';
      end;
  if not FVerify then
  begin
    var Dots := Name.IndexOf('..');
    if (Dots >= 0) and (Name <> '..') and not Name.Contains(':') then
    begin
      var IsSymmetric := Name.Substring(Dots).StartsWith('...');
      var Left := OrHead(Name.Substring(0, Dots));
      var Right := OrHead(Name.Substring(Dots + 2 + Ord(IsSymmetric)));
      var A: TOid;
      var B: TOid;
      if TryResolve(Repo, Left, A) and TryResolve(Repo, Right, B) then
      begin
        ShowId(B, Right, False);
        ShowId(A, Left, not IsSymmetric);
        if IsSymmetric then
          for var Base in MergeBases(
            Repo.Objects,
            Repo.Objects.Peel(A, TObjectKind.Commit),
            Repo.Objects.Peel(B, TObjectKind.Commit)
          ) do
            ShowId(Base, '', True);
        Exit(True);
      end;
    end;
    for var Suffix in ['^@', '^!', '^-'] do
    begin
      var At := Name.LastIndexOf(Suffix);
      if At <= 0 then
        Continue;
      var Rest := Name.Substring(At + 2);
      var Number := 1;
      if (Rest <> '') and ((Suffix <> '^-') or not TryStrToInt(Rest, Number)) then
        Continue;
      var Id: TOid;
      if not TryResolveCommit(Repo, Name.Substring(0, At), Id) then
        Continue;
      var Parents := Repo.Objects.ReadCommit(Id).Parents;
      if Suffix <> '^@' then
        ShowId(Id, Name.Substring(0, At), False);
      for var I := 0 to High(Parents) do
        if (Suffix <> '^-') or (I = Number - 1) then
          ShowId(
            Parents[I],
            Name.Substring(0, At) + '^' + (I + 1).ToString,
            Suffix <> '^@'
          );
      Exit(True);
    end;
  end;
  var Text := Name;
  var IsHidden := Name.StartsWith('^');
  if IsHidden then
    Text := Name.Substring(1);
  var Id: TOid;
  Result := TryResolve(Repo, Text, Id);
  if Result then
    ShowId(Id, Text, IsHidden);
end;

procedure TRevParser.ShowRefs(const Prefix, Pattern: string);
begin
  var Repo := FContext.Repo;
  var Wanted := '';
  if Pattern <> '' then
  begin
    Wanted := Pattern;
    if not Wanted.StartsWith(Prefix) then
      Wanted := Prefix + Wanted;
    if not HasWildcards(Wanted) then
      Wanted := Wanted.TrimRight(['/']) + '/*';
  end;
  for var Item in Repo.Refs.List(Prefix) do
  begin
    if (Wanted <> '') and not WildMatch(Wanted, Item.Name, False) then
      Continue;
    var IsExcluded := False;
    for var Exclude in FExclude do
      IsExcluded := IsExcluded or WildMatch(Exclude, Item.Name, False) or
          WildMatch(Prefix + Exclude, Item.Name, False);
    if IsExcluded then
      Continue;
    // Symbolic names are without the part that is asked for
    var Name := Item.Name;
    if (FMode = TNameMode.Symbolic) and (Prefix <> 'refs/') and (Pattern = '') then
      Name := Name.Substring(Length(Prefix));
    ShowId(Item.Id, Name, False);
  end;
  FExclude := [];
end;

// The options that ask about the repository. False when it is none
function TRevParser.ShowInfo(const Option: string): Boolean;
begin
  Result := True;
  var Repo: TRepo := nil;
  var NeedsRepo := True;
  case Option of
    '--is-inside-work-tree', '--is-inside-git-dir', '--is-bare-repository', '--git-dir', '--absolute-git-dir', '--git-common-dir', '--show-toplevel', '--show-prefix', '--show-cdup', '--shared-index-path', '--show-superproject-working-tree', '--is-shallow-repository', '--show-object-format', '--show-ref-format': NeedsRepo :=
        True;
  else
    Exit(False);
  end;
  if NeedsRepo then
    Repo := FContext.Repo;
  var Here := FContext.Directory;
  var InGitDir := (Here = Repo.GitDir) or Here.StartsWith(Repo.GitDir + '/');
  var InWorkTree := (Repo.WorkTree <> '') and not InGitDir and
      ((Here = Repo.WorkTree) or Here.StartsWith(Repo.WorkTree + '/'));
  case Option of
    '--is-inside-work-tree': Show(LowerCase(InWorkTree.ToString));
    '--is-inside-git-dir': Show(LowerCase(InGitDir.ToString));
    '--is-bare-repository': Show(LowerCase(Repo.Bare.ToString));
    '--git-dir', '--git-common-dir':
      if (Option = '--git-common-dir') and Repo.IsLinked then
        Show(PathText(Repo.CommonDir, False))
      else if (EnvVar('GIT_DIR') <> '') and not FAbsolute and not FRelative then
        if Repo.Prefix = '' then
          Show(SlashPath(EnvVar('GIT_DIR')))
        else
          Show(Repo.GitDir)
      else if (Option = '--git-common-dir') and InWorkTree and not FAbsolute then
      begin
        var Old := FRelative;
        FRelative := True;
        Show(PathText(Repo.GitDir, True));
        FRelative := Old;
      end
      else
        Show(PathText(Repo.GitDir, True));
    '--absolute-git-dir': Show(Repo.GitDir);
    '--show-toplevel':
    begin
      if Repo.WorkTree = '' then
        raise EPit.Create('this operation must be run in a work tree');
      if FRelative then
        Show(PathText(Repo.WorkTree, True))
      else
        Show(Repo.WorkTree);
    end;
    '--show-prefix': Show(Repo.Prefix);
    '--show-cdup':
    begin
      if InGitDir then
        Exit;
      var Up := '';
      if not InWorkTree and (Repo.WorkTree <> '') and not InGitDir then
        Up := Repo.WorkTree
      else
        for var Part in Repo.Prefix.TrimRight(['/']).Split(['/']) do
          if Part <> '' then
            Up := Up + '../';
      Show(Up);
    end;
    '--is-shallow-repository': Show(
      LowerCase((Length(Repo.Objects.ShallowIds) > 0).ToString)
    );
    '--show-object-format': Show(ObjectFormat);
    '--show-ref-format': Show(Repo.Refs.Format);
    '--show-superproject-working-tree':
    begin
      var Outer := SuperprojectOf(Repo);
      if Outer <> '' then
        Show(Outer);
    end;
  end;
end;

function TRevParser.ShowOption(const Text: string): Boolean;
begin
  Result := True;
  var Name := Text;
  var Value := '';
  var HasValue := Text.StartsWith('--') and Text.Contains('=');
  if HasValue then
  begin
    Name := Text.Substring(0, Text.IndexOf('='));
    Value := Text.Substring(Text.IndexOf('=') + 1);
  end;
  case Name of
    '--verify':
    begin
      FFlags := False;
      FNoFlags := True;
      FRevsOnly := True;
      FVerify := True;
    end;
    '-q', '--quiet': FQuiet := True;
    '--short':
    begin
      FNoFlags := True;
      FRevsOnly := True;
      FVerify := True;
      FDigits := 0;
      if HasValue then
        FDigits := StrToIntDef(Value, 7);
      if HasValue and (FDigits < 4) then
        FDigits := 4;
    end;
    '--sq': FQuoted := True;
    '--not': FNegated := not FNegated;
    '--symbolic': FMode := TNameMode.Symbolic;
    '--symbolic-full-name': FMode := TNameMode.Full;
    '--abbrev-ref':
    begin
      FMode := TNameMode.Short;
      if HasValue and (Value <> 'strict') and (Value <> 'loose') then
        raise EPit.CreateFmt('unknown mode for --abbrev-ref: %s', [Value]);
    end;
    '--flags': FFlags := True;
    '--no-flags': FNoFlags := True;
    '--revs-only': FRevsOnly := True;
    '--no-revs': FNoRevs := True;
    '--path-format':
    begin
      if (Value <> 'absolute') and (Value <> 'relative') then
        raise EPit.CreateFmt('unknown argument to --path-format: %s', [Value]);
      FAbsolute := Value = 'absolute';
      FRelative := Value = 'relative';
    end;
    '--exclude': FExclude := FExclude + [Value];
    '--all': ShowRefs('refs/', '');
    '--branches': ShowRefs('refs/heads/', Value);
    '--tags': ShowRefs('refs/tags/', Value);
    '--remotes': ShowRefs('refs/remotes/', Value);
    '--glob': ShowRefs('refs/', Value);
    '--disambiguate':
      for var Id in FContext.Repo.Objects.FindByPrefix(Value) do
        ShowId(Id, '', False);
    '--since', '--after':
      Show('--max-age=' + ParseDate(Value).Split([' '])[0]);
    '--until', '--before':
      Show('--min-age=' + ParseDate(Value).Split([' '])[0]);
    '--local-env-vars':
      for var Variable in [
        'GIT_ALTERNATE_OBJECT_DIRECTORIES',
        'GIT_CONFIG',
        'GIT_CONFIG_PARAMETERS',
        'GIT_CONFIG_COUNT',
        'GIT_OBJECT_DIRECTORY',
        'GIT_DIR',
        'GIT_WORK_TREE',
        'GIT_IMPLICIT_WORK_TREE',
        'GIT_GRAFT_FILE',
        'GIT_INDEX_FILE',
        'GIT_NO_REPLACE_OBJECTS',
        'GIT_REPLACE_REF_BASE',
        'GIT_PREFIX',
        'GIT_SHALLOW_FILE',
        'GIT_COMMON_DIR'
      ] do
        Show(Variable);
  else
    if HasValue and (Name = '--show-object-format') then
      Show(ObjectFormat)
    else
      Result := ShowInfo(Name);
  end;
end;

procedure TRevParser.ShowPath(const Text: string);
begin
  if FRevsOnly or FFlags then
    Exit;
  Show(FOutput + Text);
end;

function TRevParser.Run: Integer;
begin
  Result := 0;
  var Arguments := FContext.Arguments;
  if Length(Arguments) > 0 then
    case Arguments[0] of
      '--parseopt': Exit(ParseOptions(Copy(Arguments, 1, Length(Arguments))));
      '--sq-quote':
      begin
        EmitLine(QuoteArguments(Copy(Arguments, 1, Length(Arguments))));
        Exit;
      end;
    end;
  var AsPaths := False;
  var I := 0;
  while I < Length(Arguments) do
  begin
    var Text := Arguments[I];
    Inc(I);
    if AsPaths then
    begin
      ShowPath(Text);
      Continue;
    end;
    var TakeNext: TFunc<string> :=
        function: string
        begin
          if I >= Length(Arguments) then
            raise EPit.CreateFmt('%s requires an argument', [Text]);
          Result := Arguments[I];
          Inc(I);
        end;
    if (Text = '--') or (Text = '--end-of-options') then
    begin
      AsPaths := Text = '--';
      if AsPaths and not FRevsOnly and not FNoFlags or AsPaths and FFlags then
        Show('--');
      Continue;
    end;
    if (Text = '-n') and not FVerify then
    begin
      // An option of the commands these are for, with its value
      if not FNoFlags and not FRevsOnly then
      begin
        Show('-n');
        Show(TakeNext());
      end
      else
        TakeNext();
      Continue;
    end;
    if Text.StartsWith('-') and (Text <> '-') then
    begin
      case Text of
        '--git-path':
        begin
          var Old := FRelative;
          FRelative := FRelative or not FAbsolute and not FContext.Repo.IsLinked;
          Show(PathText(FContext.Repo.GitPath(TakeNext()), True));
          FRelative := Old;
          Continue;
        end;
        '--resolve-git-dir':
        begin
          var Name := TakeNext();
          var Path := FContext.FullPath(Name);
          if IsFile(Path) and ReadText(Path).StartsWith('gitdir: ') then
            Name := AbsolutePath(
              JoinPath(ParentOf(Path), ReadText(Path).Trim.Substring(8))
            )
          else if not IsDirectory(Path + '/objects') or not IsFile(Path + '/HEAD') then
            raise EPit.CreateFmt('not a gitdir ''%s''', [Name]);
          Show(Name);
          Continue;
        end;
        '--default':
        begin
          FDefault := TakeNext();
          Continue;
        end;
        '--prefix':
        begin
          FOutput := TakeNext();
          Continue;
        end;
      end;
      if ShowOption(Text) then
        Continue;
      if FVerify then
      begin
        if FQuiet then
          Exit(1);
        raise EPit.Create('Needed a single revision');
      end;
      if not FNoFlags and not FRevsOnly or FFlags and not FNoRevs then
        if not FRevsOnly or FFlags then
          Show(Text);
      Continue;
    end;
    // A name or, when there is none, a path
    if ShowRevision(Text) then
      Continue;
    if FVerify then
    begin
      if FQuiet then
        Exit(1);
      raise EPit.Create('Needed a single revision');
    end;
    AsPaths := True;
    if FRevsOnly or FFlags then
      Continue;
    Show(FOutput + Text);
    FlushOutput;
    var Exists := StateOf(FContext.FullPath(FOutput + Text)).Exists or HasWildcards(Text);
    if not Exists then
      raise UnknownRevision(Text);
  end;
  if FVerify then
  begin
    if (FCount = 0) and (FDefault <> '') then
      ShowRevision(FDefault);
    if FCount = 1 then
    begin
      Show(FFound);
      Exit;
    end;
    if FQuiet then
      Exit(1);
    raise EPit.Create('Needed a single revision');
  end;
  if FDefault <> '' then
    ShowRevision(FDefault);
end;

function RunRevParse(const Context: TContext): Integer;
begin
  Result := TRevParser.Create(Context).Run;
end;

procedure RegisterRevParse;
begin
  RegisterCommand('rev-parse', 'Find names of objects and paths for scripts', RunRevParse);
end;

end.
