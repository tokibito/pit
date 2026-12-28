unit Pit.Grep;

// The command grep: lines that match, in the work tree, the index or commits.

interface

procedure RegisterGrep;

implementation

uses
  Pit.Base,
  Pit.Changes,
  Pit.Color,
  Pit.Command,
  Pit.Diff,
  Pit.Drivers,
  Pit.Files,
  Pit.Index,
  Pit.Input,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.Pager,
  Pit.PathSpec,
  Pit.Regex,
  Pit.Repo,
  Pit.Revisions,
  Pit.Submodules,
  Pit.WorkTree,
  System.Generics.Collections,
  System.Math,
  System.SysUtils;

type
  TTermKind = (Pattern, All, Any, Not_);

  // A condition of patterns with --and, --or and --not
  TTerm = class(TRefObject)
  public
    Kind: TTermKind;
    Pattern: TPattern;
    // The same for a text of many lines
    Quick: TPattern;
    Items: TArray<TTerm>;
  end;

  TGrepOptions = record
    Kind: TPatternKind;
    IgnoreCase, Words, Inverted: Boolean;
    LineNumbers, Columns: Boolean;
    // -h, -H
    HideNames, ShowNames: Boolean;
    FullNames: Boolean;
    // -l, -L, -c, -o, -q
    NamesOnly, WithoutMatch, Counts, MatchOnly, Quiet: Boolean;
    Zeros: Boolean;
    Before, After: Integer;
    ShowFunction, WholeFunctions: Boolean;
    Heading, FileBreak: Boolean;
    AllMatch: Boolean;
    SkipBinary, AsText, TextConv: Boolean;
    MaxCount: Integer;
    // -1 for no limit
    MaxDepth: Integer;
    Cached, Untracked, NoIndex: Boolean;
    // Into submodules
    Recurses: Boolean;
    // --exclude-standard: 0 when not given, else 1 for yes and 2 for no
    Exclude: Integer;
    Color: string;
  end;

  TGrep = class(TRefObject)
  private
    FRepo: TRepo;
    FOptions: TGrepOptions;
    FColors: TColors;
    // For text in UTF-8, and for other text with a character for each byte
    FTextTerm, FByteTerm: TTerm;
    // The one for the current file
    FTerm: TTerm;
    // The terms that match a file as a whole for --all-match
    FTops: TArray<TTerm>;
    FFound: Boolean;
    // Something was written, so that a separator may be needed
    FHasOutput: Boolean;
    function Fits(const Term: TTerm; const Line: string): Boolean;
    function FindMatch(
      const Pattern: TPattern;
      const Line: string;
      From: Integer;
      out At, Size: Integer
    ): Boolean;
    // The first match of any pattern from a place on
    function NextMatch(const Line: string; From: Integer; out At, Size: Integer): Boolean;
    function MayMatch(const Term: TTerm; const Text: string): Boolean;
    procedure Separator(const Mark: string);
    procedure ShowLine(
      const Name: string;
      const Line: string;
      Number: Integer;
      Mark: Char;
      Utf8: Boolean
    );
    // Prefix is the revision. Name is as it is shown, Path is the one for the attributes
    procedure Search(const Prefix, Name, Path: string; const Data: TBytes);
  end;

function TGrep.FindMatch(
  const Pattern: TPattern;
  const Line: string;
  From: Integer;
  out At, Size: Integer
): Boolean;
begin
  var Start := From;
  while Pattern.Find(Line, Start, At, Size) do
  begin
    if not FOptions.Words then
      Exit(True);
    // Both ends have to be at the edge of a word
    var IsWord: TFunc<Integer, Boolean> :=
        function(Place: Integer): Boolean
        begin
          Result := (Place >= 1) and (Place <= Length(Line)) and
              CharInSet(Line[Place], ['a'..'z', 'A'..'Z', '0'..'9', '_']);
        end;
    if (Size > 0) and not IsWord(At - 1) and not IsWord(At + Size) then
      Exit(True);
    Start := At + 1;
    if Start > Length(Line) then
      Break;
  end;
  Result := False;
end;

function TGrep.Fits(const Term: TTerm; const Line: string): Boolean;
begin
  var At: Integer;
  var Size: Integer;
  case Term.Kind of
    TTermKind.Pattern:
      if FOptions.Words then
        Result := FindMatch(Term.Pattern, Line, 1, At, Size)
      else
        Result := Term.Pattern.Matches(Line);
    TTermKind.Not_: Result := not Fits(Term.Items[0], Line);
    TTermKind.All:
    begin
      for var Item in Term.Items do
        if not Fits(Item, Line) then
          Exit(False);
      Result := True;
    end;
  else
    for var Item in Term.Items do
      if Fits(Item, Line) then
        Exit(True);
    Result := False;
  end;
end;

// Whether a line of the text can match, for a fast look at files that have none
function TGrep.MayMatch(const Term: TTerm; const Text: string): Boolean;
begin
  case Term.Kind of
    TTermKind.Pattern: Result := Term.Quick.Matches(Text);
    TTermKind.Not_: Result := True;
    TTermKind.All:
    begin
      for var Item in Term.Items do
        if not MayMatch(Item, Text) then
          Exit(False);
      Result := True;
    end;
  else
    for var Item in Term.Items do
      if MayMatch(Item, Text) then
        Exit(True);
    Result := False;
  end;
end;

procedure CollectPatterns(const Term: TTerm; const Found: TVec<TPattern>);
begin
  if Term.Kind = TTermKind.Pattern then
    Found.Add(Term.Pattern)
  else if Term.Kind <> TTermKind.Not_ then
    for var Item in Term.Items do
      CollectPatterns(Item, Found);
end;

function TGrep.NextMatch(const Line: string; From: Integer; out At, Size: Integer): Boolean;
begin
  At := MaxInt;
  Size := 0;
  var Patterns := TVec<TPattern>.Create;
  CollectPatterns(FTerm, Patterns);
  for var Pattern in Patterns.ToArray do
  begin
    var Place: Integer;
    var Count: Integer;
    if FindMatch(Pattern, Line, From, Place, Count) then
      if (Place < At) or (Place = At) and (Count > Size) then
      begin
        At := Place;
        Size := Count;
      end;
  end;
  Result := At < MaxInt;
end;

procedure TGrep.Separator(const Mark: string);
begin
  if FOptions.Zeros and (Mark <> '--') then
    Emit(#0)
  else
    Emit(FColors.Paint('grep.separator', Mark));
end;

procedure TGrep.ShowLine(
  const Name: string;
  const Line: string;
  Number: Integer;
  Mark: Char;
  Utf8: Boolean
);
begin
  var IsMatch := Mark = ':';
  var Column := 0;
  var At := 0;
  var Size := 0;
  var HasMatch := IsMatch and not FOptions.Inverted and NextMatch(Line, 1, At, Size);
  // In bytes
  var BytesIn: TFunc<Integer, Integer, Integer> :=
      function(First, Count: Integer): Integer
      begin
        Result := Length(FromLossless(Copy(Line, First, Count), Utf8));
      end;
  if HasMatch then
    Column := BytesIn(1, At - 1) + 1;
  if IsMatch and FOptions.Inverted then
    Column := 1;
  var ShowHead: TProc :=
      procedure
      begin
        if Name <> '' then
        begin
          Emit(FColors.Paint('grep.filename', Name));
          Separator(Mark);
        end;
        if FOptions.LineNumbers then
        begin
          Emit(FColors.Paint('grep.linenumber', Number.ToString));
          Separator(Mark);
        end;
        if FOptions.Columns and (Column > 0) then
        begin
          Emit(FColors.Paint('grep.column', Column.ToString));
          Separator(Mark);
        end;
      end;
  if FOptions.MatchOnly then
  begin
    if not IsMatch then
      Exit;
    var Start := 1;
    while HasMatch do
    begin
      if Size > 0 then
      begin
        ShowHead();
        Emit(FColors.Start('grep.matchselected'));
        EmitBytes(FromLossless(Copy(Line, At, Size), Utf8));
        Emit(FColors.Stop + NewLine);
      end;
      var Next := At + Max(Size, 1);
      if Next > Length(Line) then
        Break;
      // git counts the column of a further match in this way
      Inc(Column, BytesIn(Start, Next - Start));
      Start := Next;
      HasMatch := NextMatch(Line, Next, At, Size);
    end;
    Exit;
  end;
  ShowHead();
  var Slot := 'grep.context';
  if IsMatch then
    Slot := 'grep.selected'
  else if Mark = '=' then
    Slot := 'grep.function';
  var AddText: TProc<string> :=
      procedure(Text: string)
      begin
        if Text = '' then
          Exit;
        var Color := FColors.Start(Slot);
        Emit(Color);
        EmitBytes(FromLossless(Text, Utf8));
        if Color <> '' then
          Emit(ColorReset);
      end;
  var From := 1;
  if FColors.Enabled then
    while HasMatch and (Size > 0) do
    begin
      AddText(Copy(Line, From, At - From));
      Emit(FColors.Start('grep.matchselected'));
      EmitBytes(FromLossless(Copy(Line, At, Size), Utf8));
      Emit(FColors.Stop);
      From := At + Size;
      if From > Length(Line) then
        Break;
      HasMatch := NextMatch(Line, From, At, Size);
    end;
  AddText(Copy(Line, From, Length(Line)));
  Emit(NewLine);
end;

procedure TGrep.Search(const Prefix, Name, Path: string; const Data: TBytes);
begin
  if FOptions.Quiet and FFound then
    Exit;
  var Shown := Name;
  if not FOptions.Zeros then
    Shown := QuotePath(Name);
  Shown := Prefix + Shown;
  var Utf8 := IsUtf8(Data);
  FTerm := FByteTerm;
  if Utf8 then
    FTerm := FTextTerm;
  FTops := [FTerm];
  if FTerm.Kind = TTermKind.Any then
    FTops := FTerm.Items;
  var Text := ToLossless(Data, Utf8);
  var HasLines := FOptions.Inverted or MayMatch(FTerm, Text);
  if not HasLines and not FOptions.WithoutMatch then
    Exit;
  var Lines := TTextLines.Create(Data, Utf8);
  var Count := Lines.Count;
  var Plain: TArray<string>;
  SetLength(Plain, Count);
  for var I := 0 to Count - 1 do
    Plain[I] := Lines.Items[I];
  if Lines.NoNewLine then
    Plain[Count - 1] := Lines.LineText(Count - 1);

  // The lines that match
  var Hits := TVec<Integer>.Create;
  if HasLines then
  begin
    var Seen: TArray<Boolean>;
    SetLength(Seen, Length(FTops));
    for var I := 0 to Count - 1 do
    begin
      if FOptions.AllMatch then
        for var T := 0 to High(FTops) do
          Seen[T] := Seen[T] or Fits(FTops[T], Plain[I]);
      if Fits(FTerm, Plain[I]) = FOptions.Inverted then
        Continue;
      if (FOptions.MaxCount >= 0) and (Hits.Count >= FOptions.MaxCount) then
        if not FOptions.AllMatch then
          Break
        else
          Continue;
      Hits.Add(I);
      // One is enough to know
      if (FOptions.NamesOnly or FOptions.WithoutMatch or FOptions.Quiet) and
          not FOptions.AllMatch then
        Break;
    end;
    if FOptions.AllMatch then
      for var IsSeen in Seen do
        if not IsSeen then
          Hits.Clear;
  end;

  var LineEnd := NewLine;
  if FOptions.Zeros then
    LineEnd := #0;
  if FOptions.WithoutMatch then
  begin
    if Hits.Count = 0 then
    begin
      FFound := True;
      if not FOptions.Quiet then
        Emit(FColors.Paint('grep.filename', Shown) + LineEnd);
    end;
    Exit;
  end;
  if Hits.Count = 0 then
    Exit;
  var Driver := DiffDriverOf(FRepo, Path);
  var Binary := not FOptions.AsText and Driver.IsBinary(Data);
  if Binary and FOptions.SkipBinary then
    Exit;
  FFound := True;
  if FOptions.Quiet then
    Exit;
  if FOptions.NamesOnly then
  begin
    Emit(FColors.Paint('grep.filename', Shown) + LineEnd);
    Exit;
  end;
  if FOptions.Counts then
  begin
    if not FOptions.HideNames then
    begin
      Emit(FColors.Paint('grep.filename', Shown));
      Separator(':');
    end;
    EmitLine(Hits.Count.ToString);
    Exit;
  end;
  if Binary then
  begin
    EmitLine('Binary file ' + FColors.Paint('grep.filename', Shown) + ' matches');
    Exit;
  end;

  var HasContext := (FOptions.Before > 0) or (FOptions.After > 0) or FOptions.WholeFunctions;
  if FOptions.FileBreak and FHasOutput then
    EmitLine('')
  else if HasContext and FHasOutput then
  begin
    Separator('--');
    EmitLine('');
  end;
  FHasOutput := True;
  var LineName := Shown;
  if FOptions.HideNames then
    LineName := '';
  if FOptions.Heading and not FOptions.HideNames then
  begin
    EmitLine(FColors.Paint('grep.filename', Shown));
    LineName := '';
  end;
  var IsHeadingLine: TFunc<Integer, Boolean> :=
      function(At: Integer): Boolean
      begin
        Result := IsHeading(Lines, At, Driver.Heading);
      end;
  // The last line that was shown
  var Last := -1;
  var LastFunction := -1;
  for var H := 0 to Hits.Count - 1 do
  begin
    var Hit := Hits[H];
    var First := Max(Hit - FOptions.Before, 0);
    var Stop := Min(Hit + FOptions.After, Count - 1);
    if FOptions.WholeFunctions then
    begin
      var Start := Hit;
      while (Start > 0) and not IsHeadingLine(Start) do
        Dec(Start);
      if not IsHeadingLine(Start) then
        Start := 0;
      // With the comment before it
      while (Start > 0) and (Plain[Start - 1].Trim <> '') and not IsHeadingLine(Start - 1) do
        Dec(Start);
      First := Min(First, Start);
      var After := Hit + 1;
      while (After < Count) and not IsHeadingLine(After) do
        Inc(After);
      if After < Count then
        while (After > Hit + 1) and (Plain[After - 1].Trim = '') do
          Dec(After);
      Stop := Max(Stop, After - 1);
    end;
    if H < Hits.Count - 1 then
      Stop := Min(Stop, Hits[H + 1] - 1);
    var Gap: TProc<Integer> :=
        procedure(Line: Integer)
        begin
          if not HasContext or (Last < 0) or (Line <= Last + 1) then
            Exit;
          Separator('--');
          EmitLine('');
        end;
    var Heading := -1;
    if FOptions.ShowFunction and not FOptions.WholeFunctions then
    begin
      // The heading above, when it was not shown yet
      var Above := Hit - 1;
      while (Above > LastFunction) and not IsHeadingLine(Above) do
        Dec(Above);
      if Above > LastFunction then
      begin
        LastFunction := Above;
        Heading := Above;
        if (Above < First) and (Above > Last) then
        begin
          Gap(Above);
          ShowLine(LineName, Plain[Above], Above + 1, '=', Utf8);
          Last := Above;
        end;
      end;
      if IsHeadingLine(Hit) then
        LastFunction := Hit;
    end;
    Gap(First);
    var MarkOf: TFunc<Integer, Char> :=
        function(At: Integer): Char
        begin
          Result := '-';
          if (At = Heading) or FOptions.WholeFunctions and IsHeadingLine(At) then
            Result := '=';
        end;
    for var I := Max(First, Last + 1) to Hit - 1 do
      ShowLine(LineName, Plain[I], I + 1, MarkOf(I), Utf8);
    ShowLine(LineName, Plain[Hit], Hit + 1, ':', Utf8);
    for var I := Hit + 1 to Stop do
      ShowLine(LineName, Plain[I], I + 1, MarkOf(I), Utf8);
    Last := Stop;
  end;
end;

{ Arguments }

type
  TToken = record
    // `(`, `)`, `&`, `|`, `!` or `e` for a pattern
    Kind: Char;
    Text: string;
  end;

  TExpressionParser = class(TRefObject)
  private
    FTokens: TArray<TToken>;
    FAt: Integer;
    FOptions: TGrepOptions;
    function Has(Kind: Char): Boolean;
    function ParseAny: TTerm;
    function ParseAll: TTerm;
    function ParseOne: TTerm;
  end;

function TExpressionParser.Has(Kind: Char): Boolean;
begin
  Result := (FAt < Length(FTokens)) and (FTokens[FAt].Kind = Kind);
end;

function MakeTerm(Kind: TTermKind; const Items: TArray<TTerm>): TTerm;
begin
  Result := TTerm.Create;
  Result.Kind := Kind;
  Result.Items := Items;
end;

function TExpressionParser.ParseAny: TTerm;
begin
  Result := ParseAll;
  while (FAt < Length(FTokens)) and not Has(')') do
  begin
    if Has('|') then
      Inc(FAt);
    var Next := ParseAll;
    if Result.Kind = TTermKind.Any then
      Result.Items := Result.Items + [Next]
    else
      Result := MakeTerm(TTermKind.Any, [Result, Next]);
  end;
end;

function TExpressionParser.ParseAll: TTerm;
begin
  Result := ParseOne;
  while Has('&') do
  begin
    Inc(FAt);
    if FAt >= Length(FTokens) then
      raise EPit.Create('--and not followed by pattern expression');
    Result := MakeTerm(TTermKind.All, [Result, ParseOne]);
  end;
end;

function TExpressionParser.ParseOne: TTerm;
begin
  if FAt >= Length(FTokens) then
    raise EPit.Create('not a pattern expression');
  var Token := FTokens[FAt];
  Inc(FAt);
  case Token.Kind of
    '!':
    begin
      if FAt >= Length(FTokens) then
        raise EPit.Create('--not not followed by pattern expression');
      Result := MakeTerm(TTermKind.Not_, [ParseOne]);
    end;
    '(':
    begin
      Result := ParseAny;
      if not Has(')') then
        raise EPit.Create('unmatched ( for expression group');
      Inc(FAt);
    end;
    'e':
    begin
      Result := MakeTerm(TTermKind.Pattern, []);
      Result.Pattern := TPattern.Create(Token.Text, FOptions.Kind, FOptions.IgnoreCase);
      Result.Quick := TPattern.Create(Token.Text, FOptions.Kind, FOptions.IgnoreCase, True);
    end;
  else
    raise EPit.CreateFmt('not a pattern expression %s', [Token.Text]);
  end;
end;

procedure RaiseUsage(const Message: string);
begin
  raise EPit.CreateError(Message, 129);
end;

// Reads the options, whose order counts for the patterns
procedure ReadArguments(
  const Context: TContext;
  var Options: TGrepOptions;
  out Tokens: TArray<TToken>;
  out Rest, AfterDashes: TArray<string>
);
begin
  Rest := [];
  AfterDashes := [];
  var Found := TVec<TToken>.Create;
  var Arguments := Context.Arguments;
  var I := 0;
  var Value := '';
  var HasValue := False;
  var AddToken: TProc<Char, string> :=
      procedure(Kind: Char; Text: string)
      begin
        var Token := Default(TToken);
        Token.Kind := Kind;
        Token.Text := Text;
        Found.Add(Token);
      end;
  var TakeValue: TFunc<string, string> :=
      function(Name: string): string
      begin
        if HasValue then
          Exit(Value);
        if I >= Length(Arguments) then
          RaiseUsage('option `' + Name + ''' requires a value');
        Result := Arguments[I];
        Inc(I);
      end;
  var TakeNumber: TFunc<string, Integer> :=
      function(Name: string): Integer
      begin
        if not TryStrToInt(TakeValue(Name), Result) then
          RaiseUsage('option `' + Name + ''' expects a numerical value');
      end;
  while I < Length(Arguments) do
  begin
    var Text := Arguments[I];
    Inc(I);
    if Text = '--' then
    begin
      AfterDashes := Copy(Arguments, I, Length(Arguments));
      Break;
    end;
    if (Text = '(') or (Text = ')') then
    begin
      AddToken(Text[1], Text);
      Continue;
    end;
    if (Text = '-') or not Text.StartsWith('-') then
    begin
      Rest := Rest + [Text];
      // Only names follow
      while (I < Length(Arguments)) and (Arguments[I] <> '--') do
      begin
        if Arguments[I].StartsWith('-') and (Arguments[I] <> '-') then
          raise EPit.CreateFmt(
            'option ''%s'' must come before non-option arguments',
            [Arguments[I]]
          );
        Rest := Rest + [Arguments[I]];
        Inc(I);
      end;
      Continue;
    end;
    // The options as long names
    var Names: TArray<string> := [];
    if Text.StartsWith('--') then
    begin
      var Name := Text.Substring(2);
      var Equal := Name.IndexOf('=');
      HasValue := Equal >= 0;
      if HasValue then
      begin
        Value := Name.Substring(Equal + 1);
        Name := Name.Substring(0, Equal);
      end;
      Names := [Name];
    end
    else if IsDigits(Text.Substring(1)) then
    begin
      Names := ['context'];
      HasValue := True;
      Value := Text.Substring(1);
    end
    else
    begin
      HasValue := False;
      var At := 2;
      while At <= Length(Text) do
      begin
        var C := Text[At];
        Inc(At);
        Names := Names + [C.ToString];
        if CharInSet(C, ['e', 'f', 'A', 'B', 'C', 'm', 'O']) then
        begin
          if At <= Length(Text) then
          begin
            HasValue := True;
            Value := Copy(Text, At, Length(Text));
          end;
          Break;
        end;
      end;
    end;
    for var Name in Names do
      case Name of
        'e': AddToken('e', TakeValue('e'));
        'f':
        begin
          var FileName := TakeValue('f');
          var Data: TBytes;
          if FileName = '-' then
            Data := ReadInput
          else if not IsFile(Context.FullPath(FileName)) then
            raise EPit.CreateFmt(
              'cannot open ''%s'': No such file or directory',
              [FileName]
            )
          else
            Data := ReadFile(Context.FullPath(FileName));
          for var Line in Chomp(TextOf(Data)).Split([NewLine]) do
            AddToken('e', Line);
        end;
        'and': AddToken('&', '--and');
        'or': AddToken('|', '--or');
        'not': AddToken('!', '--not');
        'all-match': Options.AllMatch := True;
        'n', 'line-number': Options.LineNumbers := True;
        'no-line-number': Options.LineNumbers := False;
        'column': Options.Columns := True;
        'no-column': Options.Columns := False;
        'i', 'ignore-case': Options.IgnoreCase := True;
        'no-ignore-case': Options.IgnoreCase := False;
        'w', 'word-regexp': Options.Words := True;
        'v', 'invert-match': Options.Inverted := True;
        'no-invert-match': Options.Inverted := False;
        'E', 'extended-regexp': Options.Kind := TPatternKind.Extended;
        'G', 'basic-regexp': Options.Kind := TPatternKind.Basic;
        'F', 'fixed-strings': Options.Kind := TPatternKind.Fixed;
        'P', 'perl-regexp': Options.Kind := TPatternKind.Perl;
        'l', 'files-with-matches', 'name-only': Options.NamesOnly := True;
        'L', 'files-without-match': Options.WithoutMatch := True;
        'c', 'count': Options.Counts := True;
        'o', 'only-matching': Options.MatchOnly := True;
        'q', 'quiet': Options.Quiet := True;
        'h': Options.HideNames := True;
        'H': Options.HideNames := False;
        'full-name': Options.FullNames := True;
        'no-full-name': Options.FullNames := False;
        'z', 'null': Options.Zeros := True;
        'p', 'show-function': Options.ShowFunction := True;
        'W', 'function-context': Options.WholeFunctions := True;
        'A', 'after-context': Options.After := TakeNumber(Name);
        'B', 'before-context': Options.Before := TakeNumber(Name);
        'C', 'context':
        begin
          Options.After := TakeNumber(Name);
          Options.Before := Options.After;
        end;
        'm', 'max-count': Options.MaxCount := TakeNumber(Name);
        'heading': Options.Heading := True;
        'no-heading': Options.Heading := False;
        'break': Options.FileBreak := True;
        'no-break': Options.FileBreak := False;
        'a', 'text': Options.AsText := True;
        'I': Options.SkipBinary := True;
        'textconv': Options.TextConv := True;
        'no-textconv': Options.TextConv := False;
        'max-depth': Options.MaxDepth := TakeNumber(Name);
        'r', 'recursive': Options.MaxDepth := -1;
        'no-recursive': Options.MaxDepth := 0;
        'cached': Options.Cached := True;
        'recurse-submodules': Options.Recurses := True;
        'no-recurse-submodules': Options.Recurses := False;
        'untracked': Options.Untracked := True;
        'no-untracked': Options.Untracked := False;
        'no-index': Options.NoIndex := True;
        'index': Options.NoIndex := False;
        'exclude-standard': Options.Exclude := 1;
        'no-exclude-standard': Options.Exclude := 2;
        'threads': TakeNumber(Name);
        'color', 'colour':
          if not HasValue then
            Options.Color := 'always'
          else if (Value = 'always') or (Value = 'never') or (Value = 'auto') then
            Options.Color := Value
          else
            RaiseUsage('option `color'' expects "always", "auto", or "never"');
        'no-color': Options.Color := 'never';
      else
        if Length(Name) = 1 then
          RaiseUsage('unknown switch `' + Name + '''');
        RaiseUsage('unknown option `' + Name + '''');
      end;
  end;
  Tokens := Found.ToArray;
end;

// Files below a directory that belong to no repository, in the order of their names
procedure CollectFiles(const Top, Path: string; const Found: TVec<string>);
begin
  for var Item in TFileSystem.Host.ListDirectory(JoinPath(Top, Path)) do
  begin
    if Item.Name = '.git' then
      Continue;
    var Name := JoinPath(Path, Item.Name);
    if IsDirectory(JoinPath(Top, Name)) then
      CollectFiles(Top, Name, Found)
    else
      Found.Add(Name);
  end;
end;

type
  // Which files are searched. All paths are those of the outer repository
  TGrepScope = record
    IsWanted: TFunc<string, Boolean>;
    CanBeIn: TFunc<string, Boolean>;
    NameOf: TFunc<string, string>;
  end;

// The repository of a submodule to search in, or nil
function ModuleAt(
  const Grep: TGrep;
  const Repo: TRepo;
  const Path, Prefix: string;
  const Scope: TGrepScope
): TRepo;
begin
  Result := nil;
  if not Grep.FOptions.Recurses or not Scope.CanBeIn(Prefix + Path) then
    Exit;
  var Module: TSubmodule;
  if TSubmodules.Create(Repo).TryFind(Path, Module) and IsActive(Repo, Module) and
      IsPopulated(Repo, Path) then
    Result := OpenSubmodule(Repo, Path);
end;

procedure SearchTree(
  const Grep: TGrep;
  const Repo: TRepo;
  const Tree: TOid;
  const Name, Prefix: string;
  const Scope: TGrepScope
);
begin
  var Files := FlattenTree(Repo.Objects, Tree);
  var Ids := TVec<TOid>.Create;
  if Repo.Objects.Promisor <> nil then
    for var Item in Files do
      if (Item.Mode <> ModeSubmodule) and (Item.Mode <> ModeLink) and
          Scope.IsWanted(Prefix + Item.Path) then
        Ids.Add(Item.Id);
  // All at once from the other side
  Repo.Objects.Prefetch(Ids.ToArray);
  for var Item in Files do
  begin
    var Path := Prefix + Item.Path;
    Grep.FRepo := Repo;
    if Item.Mode = ModeSubmodule then
    begin
      var Inner := ModuleAt(Grep, Repo, Item.Path, Prefix, Scope);
      if (Inner <> nil) and Inner.Objects.Exists(Item.Id) then
        SearchTree(
          Grep,
          Inner,
          Inner.Objects.Peel(Item.Id, TObjectKind.Tree),
          Name,
          Path + '/',
          Scope
        );
    end
    else if (Item.Mode <> ModeLink) and Scope.IsWanted(Path) then
      Grep.Search(Name, Scope.NameOf(Path), Item.Path, Repo.Objects.ReadBlob(Item.Id));
  end;
end;

procedure SearchIndex(
  const Grep: TGrep;
  const Repo: TRepo;
  const Prefix: string;
  // nil in submodules
  const Spec: TPathSpec;
  const Scope: TGrepScope
);
begin
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
  var Names := TVec<string>.Create;
  var Blobs := TDictionary<string, TIndexEntry>.Create;
  try
    for var Entry in Index.Entries do
      if (Entry.Mode <> ModeLink) and
          ((Entry.Mode = ModeSubmodule) or Scope.IsWanted(Prefix + Entry.Path)) and
          not Blobs.ContainsKey(Entry.Path) then
      begin
        Blobs.Add(Entry.Path, Entry);
        Names.Add(Entry.Path);
      end;
    var List := Names.ToArray;
    if Grep.FOptions.Untracked then
    begin
      var Ignored: TVec<string> := nil;
      if Grep.FOptions.Exclude = 2 then
        Ignored := TVec<string>.Create;
      var Others := TWorkTree.Create(Repo).Untracked(Index, Spec, TUntrackedMode.All, Ignored);
      if Ignored <> nil then
        Others := Others + Ignored.ToArray;
      for var Path in Others do
        if Scope.IsWanted(Path) then
          List := List + [Path];
      TArray.Sort<string>(List);
    end;
    if (Repo.Objects.Promisor <> nil) and Grep.FOptions.Cached then
    begin
      var Ids := TVec<TOid>.Create;
      for var Entry in Blobs.Values do
        if Entry.Mode <> ModeSubmodule then
          Ids.Add(Entry.Id);
      Repo.Objects.Prefetch(Ids.ToArray);
    end;
    for var Path in List do
    begin
      Grep.FRepo := Repo;
      var Entry: TIndexEntry;
      if Blobs.TryGetValue(Path, Entry) and (Entry.Mode = ModeSubmodule) then
      begin
        var Inner := ModuleAt(Grep, Repo, Path, Prefix, Scope);
        if Inner <> nil then
          SearchIndex(Grep, Inner, Prefix + Path + '/', nil, Scope);
        Continue;
      end;
      if Grep.FOptions.Cached then
      begin
        Grep.Search('', Scope.NameOf(Prefix + Path), Path, Repo.Objects.ReadBlob(Entry.Id));
        Continue;
      end;
      var Full := Repo.FullPath(Path);
      var State := StateOf(Full);
      if State.Exists and (State.Kind = TFileKind.fkFile) then
        Grep.Search('', Scope.NameOf(Prefix + Path), Path, ReadFile(Full));
    end;
  finally
    Blobs.Free;
  end;
end;

function RunGrep(const Context: TContext): Integer;
begin
  var Options := Default(TGrepOptions);
  Options.MaxCount := -1;
  Options.MaxDepth := -1;
  var HasRepo := False;
  try
    HasRepo := Context.Repo <> nil;
  except
    on EPit do
    begin
    end;
  end;
  var Repo: TRepo;
  if HasRepo then
    Repo := Context.Repo
  else
    Repo := TRepo.Create(JoinPath(Context.Directory, '.git'), '', '', Context.Overrides);
  var Config := Repo.Config;
  Options.Kind := DefaultPatternKind(Config);
  Options.LineNumbers := Config.GetBool('grep.linenumber', False);
  Options.Columns := Config.GetBool('grep.column', False);
  Options.FullNames := Config.GetBool('grep.fullname', False);
  Options.Recurses := Config.GetBool('submodule.recurse', False);
  var Tokens: TArray<TToken>;
  var Rest: TArray<string>;
  var Paths: TArray<string>;
  ReadArguments(Context, Options, Tokens, Rest, Paths);
  if not HasRepo and not Options.NoIndex then
    if Config.GetBool('grep.fallbacktonoindex', False) then
      Options.NoIndex := True
    else
      raise EPit.Create('not a git repository (or any of the parent directories): .git');
  var HasPattern := False;
  for var Token in Tokens do
    HasPattern := HasPattern or (Token.Kind = 'e');
  if not HasPattern and (Length(Rest) > 0) then
  begin
    var Token := Default(TToken);
    Token.Kind := 'e';
    Token.Text := Rest[0];
    Tokens := Tokens + [Token];
    Rest := Copy(Rest, 1, Length(Rest));
    HasPattern := True;
  end;
  if not HasPattern then
    raise EPit.Create('no pattern given');
  // Each line of a pattern is one of its own
  var Split: TArray<TToken> := [];
  for var Token in Tokens do
    if (Token.Kind = 'e') and Token.Text.Contains(NewLine) then
      for var Line in Token.Text.Split([NewLine]) do
      begin
        var Part := Token;
        Part.Text := Line;
        Split := Split + [Part];
      end
    else
      Split := Split + [Token];
  var Parser := TExpressionParser.Create;
  Parser.FTokens := Split;
  Parser.FOptions := Options;
  var Grep := TGrep.Create;
  Grep.FTextTerm := Parser.ParseAny;
  if Parser.FAt < Length(Split) then
    raise EPit.CreateFmt('incomplete pattern expression group: %s', [Split[Parser.FAt].Text]);
  for var T := 0 to High(Parser.FTokens) do
    Parser.FTokens[T].Text := ToLossless(BytesOf(Parser.FTokens[T].Text), False);
  Parser.FAt := 0;
  Grep.FByteTerm := Parser.ParseAny;
  if not Options.Quiet then
    StartPager(Config, 'grep');
  Grep.FRepo := Repo;
  Grep.FColors := TColors.Create(Config, WantsColor(Config, 'grep', Options.Color));
  Grep.FOptions := Options;

  // Revisions come before paths
  var Revisions: TArray<string> := [];
  var I := 0;
  if not Options.NoIndex and not Options.Untracked then
    while I < Length(Rest) do
    begin
      var Id: TOid;
      if not TryResolve(Repo, Rest[I], Id) then
      begin
        if Length(Paths) > 0 then
          raise EPit.CreateFmt('unable to resolve revision: %s', [Rest[I]]);
        Break;
      end;
      Revisions := Revisions + [Rest[I]];
      Inc(I);
    end;
  var Given := Copy(Rest, I, Length(Rest));
  if (Length(Context.Arguments) > 0) and (Length(Paths) = 0) and not Options.NoIndex then
    for var Path in Given do
      if not Path.StartsWith(':') and not StateOf(Repo.FullPath(RepoPath(Repo, Path))).Exists and
          (Path.IndexOfAny(['*', '?', '[']) < 0) then
        raise UnknownRevision(Path);
  Paths := Given + Paths;
  if Options.Cached and (Length(Revisions) > 0) then
    raise EPit.Create('--cached cannot be used with revisions');
  if Options.Recurses and Options.Untracked then
    raise EPit.Create('--untracked not supported with --recurse-submodules');
  if Options.Cached and (Options.NoIndex or Options.Untracked) then
    raise EPit.Create('--no-index or --untracked cannot be used with --cached');

  var ShownName: TFunc<string, string> :=
      function(Path: string): string
      begin
        if Options.FullNames then
          Result := Path
        else
          Result := RelativeTo(Repo.Prefix, Path);
      end;

  if Options.NoIndex then
  begin
    var Tops := Paths;
    if Length(Tops) = 0 then
      Tops := ['.'];
    for var Top in Tops do
    begin
      var Full := Context.FullPath(Top);
      if not StateOf(Full).Exists then
        raise EPit.CreateFmt('%s: no such path in the working tree', [Top]);
      if not IsDirectory(Full) then
      begin
        Grep.Search('', Top, Top, ReadFile(Full));
        Continue;
      end;
      var Found := TVec<string>.Create;
      CollectFiles(Full, '', Found);
      var Names := Found.ToArray;
      TArray.Sort<string>(Names);
      for var Name in Names do
      begin
        var Shown := Name;
        if (Top <> '.') and (Top <> './') then
          Shown := Top.TrimRight(['/']) + '/' + Name;
        if StateOf(JoinPath(Full, Name)).Kind = TFileKind.fkFile then
          Grep.Search('', Shown, Shown, ReadFile(JoinPath(Full, Name)));
      end;
    end;
    Exit(Ord(not Grep.FFound));
  end;

  // Without paths it is about the current directory
  var Limits := Paths;
  if (Length(Limits) = 0) and (Repo.Prefix <> '') then
    Limits := ['.'];
  var Spec := TPathSpec.Create(Repo, Limits);
  var IsWanted: TFunc<string, Boolean> :=
      function(Path: string): Boolean
      begin
        if not Spec.Matches(Path) then
          Exit(False);
        if Options.MaxDepth < 0 then
          Exit(True);
        // The directories below the paths that were given
        if Spec.IsEmpty then
          Exit(Length(Path.Split(['/'])) - 1 <= Options.MaxDepth);
        for var Item in Spec.Items do
        begin
          if Item.Wild then
            Exit(True);
          if Item.Excluded or not Item.Matches(Path) then
            Continue;
          var Below := Path.Substring(Length(Item.Path)).TrimLeft(['/']);
          if Length(Below.Split(['/'])) - 1 <= Options.MaxDepth then
            Exit(True);
        end;
        Result := False;
      end;
  var Scope := Default(TGrepScope);
  Scope.IsWanted := IsWanted;
  Scope.NameOf := ShownName;
  Scope.CanBeIn :=
      function(Path: string): Boolean
      begin
        Result := Spec.IsEmpty or Spec.Matches(Path) or Spec.CanMatchBelow(Path);
      end;

  if Length(Revisions) > 0 then
  begin
    for var Name in Revisions do
    begin
      var Id := Resolve(Repo, Name);
      if Repo.Objects.Read(Id).Kind = TObjectKind.Blob then
      begin
        Grep.Search('', Name, Name, Repo.Objects.ReadBlob(Id));
        Continue;
      end;
      var Prefix := Name + ':';
      if Name.EndsWith(':') then
        Prefix := Name;
      SearchTree(Grep, Repo, Repo.Objects.Peel(Id, TObjectKind.Tree), Prefix, '', Scope);
    end;
    Exit(Ord(not Grep.FFound));
  end;
  if not Options.Cached then
    Repo.NeedWorkTree;
  SearchIndex(Grep, Repo, '', Spec, Scope);
  Result := Ord(not Grep.FFound);
end;

procedure RegisterGrep;
begin
  RegisterCommand('grep', 'Show lines that match a pattern', RunGrep);
end;

end.
