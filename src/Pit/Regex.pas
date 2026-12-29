unit Pit.Regex;

// The patterns of git: basic and extended regular expressions (POSIX, with the additions of GNU),
// the ones of Perl, and fixed texts. The library matches most of them; a small engine of its own is
// for references to groups and for looking around, and finds the longest match POSIX asks for.

interface

uses
  Pit.Base,
  Pit.Config,
  System.RegularExpressions;

type
  TPatternKind = (Basic, Extended, Fixed, Perl);

  TNodeKind = (
    Empty,
    Text,
    AnyChar,
    CharSet,
    LineStart,
    LineEnd,
    WordEdge,
    NoWordEdge,
    WordStart,
    WordEnd,
    Sequence,
    Choice,
    Loop,
    Group,
    Reference,
    Ahead,
    NotAhead,
    Behind,
    NotBehind
  );

  TPatternNode = class(TRefObject)
  public
    Kind: TNodeKind;
    // Of Text the character; of CharSet the expression in brackets for the library
    Value: string;
    Expression: TRegEx;
    Items: TArray<TPatternNode>;
    // Of Loop; Highest is -1 for no limit
    Lowest, Highest: Integer;
    Lazy: Boolean;
    // Of Group and Reference
    Number: Integer;
  end;

  TPattern = class(TRefObject)
  private
    FFixed: string;
    FIsFixed: Boolean;
    FIgnoreCase: Boolean;
    FExpression: TRegEx;
    FTree: TPatternNode;
    // The own engine is needed
    FIsSlow: Boolean;
    // The library may find a match that is not the longest
    FNeedsLongest: Boolean;
    FGroups: TArray<Integer>;
    FGroupEnds: TArray<Integer>;
    function MatchSlow(const Line: string; Start: Integer; out Size: Integer): Boolean;
    function Try_(
      const Node: TPatternNode;
      const Line: string;
      At: Integer;
      const Next: TFunc<
        Integer,
        Boolean
      >
    ): Boolean;
    function EndsOf(
      const Node: TPatternNode;
      const Line: string;
      const Starts: TArray<Integer>
    ): TArray<Integer>;
    function IsSame(const X, Y: string): Boolean;
  public
    // With MultiLine the text has several lines, each with a start and an end
    constructor Create(
      const Source: string;
      Kind: TPatternKind;
      IgnoreCase: Boolean = False;
      MultiLine: Boolean = False
    );
    function Matches(const Line: string): Boolean;
    // The first match from the character Start (1-based) on
    function Find(const Line: string; Start: Integer; out At, Size: Integer): Boolean;
  end;

// grep.patternType and grep.extendedRegexp
function DefaultPatternKind(const Config: TConfig): TPatternKind;

implementation

uses
  System.Generics.Collections,
  System.SysUtils;

function DefaultPatternKind(const Config: TConfig): TPatternKind;
begin
  case Config.Get('grep.patterntype', 'default').ToLower of
    'basic': Result := TPatternKind.Basic;
    'extended': Result := TPatternKind.Extended;
    'fixed': Result := TPatternKind.Fixed;
    'perl': Result := TPatternKind.Perl;
  else
    Result := TPatternKind.Basic;
    if Config.GetBool('grep.extendedregexp', False) then
      Result := TPatternKind.Extended;
  end;
end;

type
  // Reads a pattern
  TPatternParser = class(TRefObject)
  private
    FSource: string;
    FAt: Integer;
    FKind: TPatternKind;
    FGroups: Integer;
    FNames: TArray<string>;
    function Peek(const Text: string): Boolean;
    function Take(const Text: string): Boolean;
    function ParseChoice(Depth: Integer): TPatternNode;
    function ParseSequence(Depth: Integer): TPatternNode;
    function ParseAtom(Depth: Integer; IsFirst: Boolean): TPatternNode;
    function ParseSet: TPatternNode;
    function ParseBounds(const Item: TPatternNode; const Close: string): TPatternNode;
  public
    HasSpecial: Boolean;
    HasChoice: Boolean;
    constructor Create(const Source: string; Kind: TPatternKind);
    function Parse: TPatternNode;
  end;

function MakeNode(Kind: TNodeKind; const Value: string = ''): TPatternNode;
begin
  Result := TPatternNode.Create;
  Result.Kind := Kind;
  Result.Value := Value;
end;

function Invalid(const Text: string): EPit;
begin
  Result := EPit.CreateFmt('command line, ''%s''', [Text]);
end;

constructor TPatternParser.Create(const Source: string; Kind: TPatternKind);
begin
  inherited Create;
  FSource := Source;
  FAt := 1;
  FKind := Kind;
end;

function TPatternParser.Peek(const Text: string): Boolean;
begin
  Result := Copy(FSource, FAt, Length(Text)) = Text;
end;

function TPatternParser.Take(const Text: string): Boolean;
begin
  Result := Peek(Text);
  if Result then
    Inc(FAt, Length(Text));
end;

function TPatternParser.Parse: TPatternNode;
begin
  Result := ParseChoice(0);
  if FAt <= Length(FSource) then
    raise EPit.CreateFmt('command line, ''%s'': Unmatched ) or \)', [FSource]);
end;

function TPatternParser.ParseChoice(Depth: Integer): TPatternNode;
begin
  Result := ParseSequence(Depth);
  var Bar: string := '|';
  if FKind = TPatternKind.Basic then
    Bar := '\|';
  while Take(Bar) do
  begin
    HasChoice := True;
    if Result.Kind <> TNodeKind.Choice then
    begin
      var Choice := MakeNode(TNodeKind.Choice);
      Choice.Items := [Result];
      Result := Choice;
    end;
    Result.Items := Result.Items + [ParseSequence(Depth)];
  end;
end;

function TPatternParser.ParseSequence(Depth: Integer): TPatternNode;
begin
  Result := MakeNode(TNodeKind.Sequence);
  while FAt <= Length(FSource) do
  begin
    if FKind = TPatternKind.Basic then
    begin
      if Peek('\|') or (Depth > 0) and Peek('\)') then
        Break;
      if Peek('\)') then
        raise EPit.CreateFmt('command line, ''%s'': Unmatched ) or \)', [FSource]);
    end
    else if Peek('|') or (Depth > 0) and Peek(')') then
      Break;
    var Item := ParseAtom(Depth, Length(Result.Items) = 0);
    // What follows may be repeated
    while FAt <= Length(FSource) do
    begin
      var Low := 0;
      var High := -1;
      if Take('*') then
      else if (FKind <> TPatternKind.Basic) and Take('+') or
          (FKind = TPatternKind.Basic) and Take('\+') then
        Low := 1
      else if (FKind <> TPatternKind.Basic) and Take('?') or
          (FKind = TPatternKind.Basic) and Take('\?') then
        High := 1
      else if (FKind = TPatternKind.Basic) and Take('\{') then
      begin
        Item := ParseBounds(Item, '\}');
        Continue;
      end
      else if (FKind <> TPatternKind.Basic) and Peek('{') and (FAt < Length(FSource)) and
          CharInSet(FSource[FAt + 1], ['0'..'9', ',']) then
      begin
        Inc(FAt);
        Item := ParseBounds(Item, '}');
        Continue;
      end
      else
        Break;
      var Loop := MakeNode(TNodeKind.Loop);
      Loop.Items := [Item];
      Loop.Lowest := Low;
      Loop.Highest := High;
      if FKind = TPatternKind.Perl then
        Loop.Lazy := Take('?');
      Item := Loop;
    end;
    Result.Items := Result.Items + [Item];
  end;
end;

function TPatternParser.ParseBounds(const Item: TPatternNode; const Close: string): TPatternNode;
begin
  var Stop := FSource.IndexOf(Close, FAt - 1);
  if Stop < 0 then
    raise EPit.CreateFmt('command line, ''%s'': Unmatched \{', [FSource]);
  var Text := Copy(FSource, FAt, Stop - FAt + 1);
  FAt := Stop + 1 + Length(Close);
  var Parts := Text.Split([',']);
  Result := MakeNode(TNodeKind.Loop);
  Result.Items := [Item];
  Result.Lowest := StrToIntDef(Parts[0], 0);
  if Length(Parts) = 1 then
    Result.Highest := Result.Lowest
  else
    Result.Highest := StrToIntDef(Parts[1], -1);
  if (Length(Parts) > 2) or (Result.Highest >= 0) and (Result.Highest < Result.Lowest) or
      (Parts[0] <> '') and not IsDigits(Parts[0]) then
    raise EPit.CreateFmt('command line, ''%s'': Invalid content of \{\}', [FSource]);
  if FKind = TPatternKind.Perl then
    Result.Lazy := Take('?');
end;

// `[...]` as the library writes it
function TPatternParser.ParseSet: TPatternNode;
begin
  var Text: string := '[';
  Inc(FAt);
  if Take('^') then
    Text := Text + '^';
  var First := True;
  while True do
  begin
    if FAt > Length(FSource) then
      raise EPit.CreateFmt(
        'command line, ''%s'': Unmatched [, [^, [:, [., or [=',
        [FSource]
      );
    var C := FSource[FAt];
    if (C = ']') and not First then
      Break;
    First := False;
    if (C = '[') and (Peek('[:') or Peek('[.') or Peek('[=')) then
    begin
      var Mark := FSource[FAt + 1];
      var Stop := FSource.IndexOf(Mark + ']', FAt + 1);
      if Stop > 0 then
      begin
        var Name := Copy(FSource, FAt + 2, Stop - FAt - 1);
        if Mark = ':' then
          Text := Text + '[:' + Name + ':]'
        else
          Text := Text + '\x{' + IntToHex(Ord(Name[1]), 1) + '}';
        FAt := Stop + 3;
        Continue;
      end;
    end;
    if (C = '\') and (FKind = TPatternKind.Perl) and (FAt < Length(FSource)) then
    begin
      Text := Text + Copy(FSource, FAt, 2);
      Inc(FAt, 2);
      Continue;
    end;
    if (C = '-') and (FAt < Length(FSource)) and (FSource[FAt + 1] <> ']') and
        (Text <> '[') and (Text <> '[^') then
      Text := Text + '-'
    else if CharInSet(C, ['a'..'z', 'A'..'Z', '0'..'9', ' ']) or (C >= #128) then
      Text := Text + C
    else
      Text := Text + '\x{' + IntToHex(Ord(C), 1) + '}';
    Inc(FAt);
  end;
  Inc(FAt);
  Result := MakeNode(TNodeKind.CharSet, Text + ']');
end;

function TPatternParser.ParseAtom(Depth: Integer; IsFirst: Boolean): TPatternNode;
begin
  var C := FSource[FAt];
  var IsBasic := FKind = TPatternKind.Basic;
  if C = '[' then
    Exit(ParseSet);
  if C = '.' then
  begin
    Inc(FAt);
    Exit(MakeNode(TNodeKind.AnyChar));
  end;
  if (C = '^') and (not IsBasic or IsFirst) then
  begin
    Inc(FAt);
    Exit(MakeNode(TNodeKind.LineStart));
  end;
  if C = '$' then
    if not IsBasic or (FAt = Length(FSource)) or (Copy(FSource, FAt + 1, 2) = '\)') or
        (Copy(FSource, FAt + 1, 2) = '\|') then
    begin
      Inc(FAt);
      Exit(MakeNode(TNodeKind.LineEnd));
    end;
  if IsBasic and Peek('\(') or not IsBasic and (C = '(') then
  begin
    if IsBasic then
      Inc(FAt);
    Inc(FAt);
    var Kind := TNodeKind.Group;
    var Name := '';
    if FKind = TPatternKind.Perl then
      if Take('?:') then
        Kind := TNodeKind.Sequence
      else if Take('?=') then
        Kind := TNodeKind.Ahead
      else if Take('?!') then
        Kind := TNodeKind.NotAhead
      else if Take('?<=') then
        Kind := TNodeKind.Behind
      else if Take('?<!') then
        Kind := TNodeKind.NotBehind
      else if Take('?<') or Take('?P<') then
      begin
        var Stop := FSource.IndexOf('>', FAt);
        if Stop < 0 then
          raise Invalid(FSource);
        Name := Copy(FSource, FAt, Stop - FAt + 1);
        FAt := Stop + 2;
      end
      else if Peek('?') then
        raise EPit.CreateFmt(
          'command line, ''%s'': this kind of group is not supported',
          [FSource]
        );
    Result := MakeNode(Kind);
    if Kind = TNodeKind.Group then
    begin
      Inc(FGroups);
      Result.Number := FGroups;
      FNames := FNames + [Name];
    end
    else if Kind <> TNodeKind.Sequence then
      HasSpecial := True;
    Result.Items := [ParseChoice(Depth + 1)];
    if IsBasic and not Take('\)') or not IsBasic and not Take(')') then
      raise EPit.CreateFmt('command line, ''%s'': Unmatched ( or \(', [FSource]);
    Exit;
  end;
  if (C = '\') and (FAt < Length(FSource)) then
  begin
    var Mark := FSource[FAt + 1];
    Inc(FAt, 2);
    case Mark of
      '1'..'9':
      begin
        Result := MakeNode(TNodeKind.Reference);
        Result.Number := Ord(Mark) - Ord('0');
        if Result.Number > FGroups then
          raise EPit.CreateFmt('command line, ''%s'': Invalid back reference', [FSource]);
        HasSpecial := True;
        Exit;
      end;
      'b': Exit(MakeNode(TNodeKind.WordEdge));
      'B': Exit(MakeNode(TNodeKind.NoWordEdge));
      '<':
        if FKind <> TPatternKind.Perl then
          Exit(MakeNode(TNodeKind.WordStart));
      '>':
        if FKind <> TPatternKind.Perl then
          Exit(MakeNode(TNodeKind.WordEnd));
      'w', 'W', 's', 'S': Exit(MakeNode(TNodeKind.CharSet, '\' + Mark));
      'd', 'D':
        if FKind = TPatternKind.Perl then
          Exit(MakeNode(TNodeKind.CharSet, '\' + Mark));
      't':
        if FKind = TPatternKind.Perl then
          Exit(MakeNode(TNodeKind.Text, #9));
      'n':
        if FKind = TPatternKind.Perl then
          Exit(MakeNode(TNodeKind.Text, #10));
      '`':
        if FKind <> TPatternKind.Perl then
          Exit(MakeNode(TNodeKind.LineStart));
      '''':
        if FKind <> TPatternKind.Perl then
          Exit(MakeNode(TNodeKind.LineEnd));
      'k':
        if FKind = TPatternKind.Perl then
        begin
          var Stop := FSource.IndexOf(
            FSource[FAt].ToString.Replace('<', '>').Replace('{', '}'),
            FAt
          );
          var Name := Copy(FSource, FAt + 1, Stop - FAt);
          for var I := 0 to High(FNames) do
            if FNames[I] = Name then
            begin
              FAt := Stop + 2;
              Result := MakeNode(TNodeKind.Reference);
              Result.Number := I + 1;
              HasSpecial := True;
              Exit;
            end;
          raise Invalid(FSource);
        end;
    end;
    Exit(MakeNode(TNodeKind.Text, Mark));
  end;
  if C = '\' then
    raise EPit.CreateFmt('command line, ''%s'': Trailing backslash', [FSource]);
  if (FKind = TPatternKind.Perl) and CharInSet(C, ['*', '+', '?']) then
    raise EPit.CreateFmt(
      'command line, ''%s'': quantifier does not follow a repeatable item',
      [FSource]
    );
  Inc(FAt);
  Result := MakeNode(TNodeKind.Text, C);
end;

// The expression of the library for a tree without references and looking around
function ExpressionOf(const Node: TPatternNode): string;
begin
  Result := '';
  case Node.Kind of
    TNodeKind.Text: Result := TRegEx.Escape(Node.Value);
    TNodeKind.AnyChar: Result := '.';
    TNodeKind.CharSet: Result := Node.Value;
    TNodeKind.LineStart: Result := '^';
    TNodeKind.LineEnd: Result := '$';
    TNodeKind.WordEdge: Result := '\b';
    TNodeKind.NoWordEdge: Result := '\B';
    TNodeKind.WordStart: Result := '\<';
    TNodeKind.WordEnd: Result := '\>';
    TNodeKind.Sequence:
    begin
      for var Item in Node.Items do
        if Item.Kind = TNodeKind.Choice then
          Result := Result + '(?:' + ExpressionOf(Item) + ')'
        else
          Result := Result + ExpressionOf(Item);
    end;
    TNodeKind.Choice:
      for var I := 0 to High(Node.Items) do
      begin
        if I > 0 then
          Result := Result + '|';
        Result := Result + ExpressionOf(Node.Items[I]);
      end;
    TNodeKind.Group: Result := '(?:' + ExpressionOf(Node.Items[0]) + ')';
    TNodeKind.Loop:
    begin
      Result := '(?:' + ExpressionOf(Node.Items[0]) + ')';
      if (Node.Lowest = 0) and (Node.Highest < 0) then
        Result := Result + '*'
      else if (Node.Lowest = 1) and (Node.Highest < 0) then
        Result := Result + '+'
      else
      begin
        Result := Result + '{' + Node.Lowest.ToString;
        if Node.Highest <> Node.Lowest then
          Result := Result + ',';
        if Node.Highest > Node.Lowest then
          Result := Result + Node.Highest.ToString;
        Result := Result + '}';
      end;
      if Node.Lazy then
        Result := Result + '?';
    end;
  end;
end;

procedure Prepare(const Node: TPatternNode; const Options: TRegExOptions);
begin
  if Node.Kind = TNodeKind.CharSet then
    Node.Expression := TRegEx.Create('^' + Node.Value, Options);
  for var Item in Node.Items do
    Prepare(Item, Options);
end;

{ TPattern }

constructor TPattern.Create(
  const Source: string;
  Kind: TPatternKind;
  IgnoreCase, MultiLine: Boolean
);
begin
  inherited Create;
  FIgnoreCase := IgnoreCase;
  var Options: TRegExOptions := [];
  if IgnoreCase then
    Options := [TRegExOption.roIgnoreCase];
  // With the option of the library a carriage return would end a line too
  var Mode := '';
  if MultiLine then
    Mode := '(?m-R)';
  if (Kind = TPatternKind.Fixed) or
      (Source.IndexOfAny(['\', '[', '.', '*', '^', '$', '(', ')', '|', '+', '?', '{', '}']) <
      0) then
  begin
    FIsFixed := True;
    FFixed := Source;
    if IgnoreCase then
      FExpression := TRegEx.Create(TRegEx.Escape(Source), Options);
    Exit;
  end;
  if Kind = TPatternKind.Perl then
    try
      FExpression := TRegEx.Create(Mode + Source, Options);
      Exit;
    except
      // One of what the library does not have
      on Exception do
      begin
      end;
    end;
  var Parser := TPatternParser.Create(Source, Kind);
  FTree := Parser.Parse;
  FIsSlow := Parser.HasSpecial;
  FNeedsLongest := Parser.HasChoice and (Kind <> TPatternKind.Perl);
  if FIsSlow or FNeedsLongest then
    Prepare(FTree, Options);
  if not FIsSlow then
    try
      FExpression := TRegEx.Create(Mode + ExpressionOf(FTree), Options);
    except
      on E: ERegularExpressionError do
        raise EPit.CreateFmt('command line, ''%s'': %s', [Source, E.Message]);
    end;
end;

function TPattern.IsSame(const X, Y: string): Boolean;
begin
  Result := (X = Y) or FIgnoreCase and (X.ToLower = Y.ToLower);
end;

function IsWordAt(const Line: string; At: Integer): Boolean;
begin
  Result := (At >= 1) and (At <= Length(Line)) and
      (Line[At].IsLetterOrDigit or (Line[At] = '_'));
end;

function IsEdge(const Node: TPatternNode; const Line: string; At: Integer): Boolean;
begin
  var Before := IsWordAt(Line, At - 1);
  var After := IsWordAt(Line, At);
  case Node.Kind of
    TNodeKind.LineStart: Result := (At = 1) or (Line[At - 1] = #10);
    TNodeKind.LineEnd: Result := (At = Length(Line) + 1) or (Line[At] = #10);
    TNodeKind.WordEdge: Result := Before <> After;
    TNodeKind.NoWordEdge: Result := Before = After;
    TNodeKind.WordStart: Result := not Before and After;
  else
    Result := Before and not After;
  end;
end;

function TPattern.Try_(
  const Node: TPatternNode;
  const Line: string;
  At: Integer;
  const Next: TFunc<Integer, Boolean>
): Boolean;
begin
  case Node.Kind of
    TNodeKind.Empty: Result := Next(At);
    TNodeKind.Text:
      Result := (At <= Length(Line)) and IsSame(Line[At], Node.Value) and Next(At + 1);
    TNodeKind.AnyChar:
      Result := (At <= Length(Line)) and (Line[At] <> #10) and Next(At + 1);
    TNodeKind.CharSet:
      Result := (At <= Length(Line)) and Node.Expression.IsMatch(Line[At]) and Next(At + 1);
    TNodeKind.Sequence:
    begin
      var Items := Node.Items;
      var Step: TFunc<Integer, Integer, Boolean> := nil;
      Step :=
          function(Index, Place: Integer): Boolean
          begin
            if Index > High(Items) then
              Exit(Next(Place));
            Result := Try_(
              Items[Index],
              Line,
              Place,
              function(After: Integer): Boolean
              begin
                Result := Step(Index + 1, After);
              end
            );
          end;
      Result := Step(0, At);
      Step := nil;
    end;
    TNodeKind.Choice:
    begin
      for var Item in Node.Items do
        if Try_(Item, Line, At, Next) then
          Exit(True);
      Result := False;
    end;
    TNodeKind.Loop:
    begin
      var Step: TFunc<Integer, Integer, Boolean> := nil;
      Step :=
          function(Count, Place: Integer): Boolean
          begin
            if Node.Lazy and (Count >= Node.Lowest) and Next(Place) then
              Exit(True);
            if (Node.Highest < 0) or (Count < Node.Highest) then
              if Try_(
                Node.Items[0],
                Line,
                Place,
                function(After: Integer): Boolean
                begin
                  Result := ((After > Place) or (Count < Node.Lowest)) and Step(Count + 1, After);
                end
              ) then
                Exit(True);
            Result := not Node.Lazy and (Count >= Node.Lowest) and Next(Place);
          end;
      Result := Step(0, At);
      Step := nil;
    end;
    TNodeKind.Group:
    begin
      var Number := Node.Number;
      while Length(FGroups) <= Number do
      begin
        FGroups := FGroups + [0];
        FGroupEnds := FGroupEnds + [0];
      end;
      var OldStart := FGroups[Number];
      var OldEnd := FGroupEnds[Number];
      Result := Try_(
        Node.Items[0],
        Line,
        At,
        function(After: Integer): Boolean
        begin
          var LastStart := FGroups[Number];
          var LastEnd := FGroupEnds[Number];
          FGroups[Number] := At;
          FGroupEnds[Number] := After;
          Result := Next(After);
          if not Result then
          begin
            FGroups[Number] := LastStart;
            FGroupEnds[Number] := LastEnd;
          end;
        end
      );
      if not Result then
      begin
        FGroups[Number] := OldStart;
        FGroupEnds[Number] := OldEnd;
      end;
    end;
    TNodeKind.Reference:
    begin
      if (Node.Number > High(FGroups)) or (FGroups[Node.Number] = 0) then
        Exit(False);
      var Text := Copy(Line, FGroups[Node.Number], FGroupEnds[Node.Number] - FGroups[Node.Number]);
      Result := IsSame(Copy(Line, At, Length(Text)), Text) and Next(At + Length(Text));
    end;
    TNodeKind.Ahead, TNodeKind.NotAhead:
    begin
      var Found := Try_(
        Node.Items[0],
        Line,
        At,
        function(After: Integer): Boolean
        begin
          Result := True;
        end
      );
      Result := (Found = (Node.Kind = TNodeKind.Ahead)) and Next(At);
    end;
    TNodeKind.Behind, TNodeKind.NotBehind:
    begin
      var Found := False;
      for var Start := At downto 1 do
        if Try_(
          Node.Items[0],
          Line,
          Start,
          function(After: Integer): Boolean
          begin
            Result := After = At;
          end
        ) then
        begin
          Found := True;
          Break;
        end;
      Result := (Found = (Node.Kind = TNodeKind.Behind)) and Next(At);
    end;
  else
    Result := IsEdge(Node, Line, At) and Next(At);
  end;
end;

// All ends of matches from the given places on
function TPattern.EndsOf(
  const Node: TPatternNode;
  const Line: string;
  const Starts: TArray<Integer>
): TArray<Integer>;
begin
  Result := [];
  case Node.Kind of
    TNodeKind.Empty: Result := Starts;
    TNodeKind.Text, TNodeKind.AnyChar, TNodeKind.CharSet:
      for var At in Starts do
        if At <= Length(Line) then
        begin
          var IsMatch := True;
          if Node.Kind = TNodeKind.Text then
            IsMatch := IsSame(Line[At], Node.Value)
          else if Node.Kind = TNodeKind.CharSet then
            IsMatch := Node.Expression.IsMatch(Line[At]);
          if IsMatch then
            Result := Result + [At + 1];
        end;
    TNodeKind.Sequence:
    begin
      Result := Starts;
      for var Item in Node.Items do
        Result := EndsOf(Item, Line, Result);
    end;
    TNodeKind.Group: Result := EndsOf(Node.Items[0], Line, Starts);
    TNodeKind.Choice:
      for var Item in Node.Items do
        for var Stop in EndsOf(Item, Line, Starts) do
          if not TArray.Contains<Integer>(Result, Stop) then
            Result := Result + [Stop];
    TNodeKind.Loop:
    begin
      var Current := Starts;
      if Node.Lowest = 0 then
        Result := Starts;
      var Count := 0;
      while (Length(Current) > 0) and ((Node.Highest < 0) or (Count < Node.Highest)) do
      begin
        Inc(Count);
        var Fresh: TArray<Integer> := [];
        for var Stop in EndsOf(Node.Items[0], Line, Current) do
          if (Count < Node.Lowest) or not TArray.Contains<Integer>(Result, Stop) then
            Fresh := Fresh + [Stop];
        if Count >= Node.Lowest then
          Result := Result + Fresh;
        Current := Fresh;
      end;
    end;
  else
    for var At in Starts do
      if IsEdge(Node, Line, At) then
        Result := Result + [At];
  end;
end;

function TPattern.MatchSlow(const Line: string; Start: Integer; out Size: Integer): Boolean;
begin
  FGroups := [];
  FGroupEnds := [];
  var Stop := 0;
  Result := Try_(
    FTree,
    Line,
    Start,
    function(After: Integer): Boolean
    begin
      Stop := After;
      Result := True;
    end
  );
  Size := Stop - Start;
end;

function TPattern.Matches(const Line: string): Boolean;
begin
  if FIsFixed and not FIgnoreCase then
    Exit(Line.Contains(FFixed));
  if not FIsSlow then
    Exit(FExpression.IsMatch(Line));
  var At: Integer;
  var Size: Integer;
  Result := Find(Line, 1, At, Size);
end;

function TPattern.Find(const Line: string; Start: Integer; out At, Size: Integer): Boolean;
begin
  At := 0;
  Size := 0;
  if FIsFixed and not FIgnoreCase then
  begin
    At := Line.IndexOf(FFixed, Start - 1) + 1;
    Size := Length(FFixed);
    Exit(At > 0);
  end;
  if FIsSlow then
  begin
    for var I := Start to Length(Line) + 1 do
      if MatchSlow(Line, I, Size) then
      begin
        At := I;
        Exit(True);
      end;
    Exit(False);
  end;
  // The library does not start after the last character
  if Start > Length(Line) then
  begin
    At := Start;
    Exit(FExpression.IsMatch('') and (FTree = nil));
  end;
  var Match := FExpression.Match(Line, Start);
  if not Match.Success then
    Exit(False);
  At := Match.Index;
  Size := Match.Length;
  if FNeedsLongest then
    for var Stop in EndsOf(FTree, Line, [At]) do
      if Stop - At > Size then
        Size := Stop - At;
  Result := True;
end;

end.
