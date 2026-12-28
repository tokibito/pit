unit Pit.Trailers;

// The texts of messages: cleaning them up (git-stripspace), and the lines at their end such as
// `Signed-off-by: NAME <EMAIL>` (git-interpret-trailers).

interface

uses
  Pit.Base,
  Pit.Config,
  Pit.Repo;

type
  TCleanup = (Verbatim, Whitespace, Strip, Scissors);

// The value of --cleanup or commit.cleanup
function ParseCleanup(const Name: string; UsesEditor: Boolean): TCleanup;
// The character that starts a comment, for a message that will be edited
function CommentChar(const Config: TConfig; const Message: string = ''): string;
// Without spaces at the end of lines and extra empty lines. Lines that start with the comment
// are left out unless it is empty.
function StripSpace(const Text, Comment: string): string;
// Puts the comment before each line
function CommentLines(const Text, Comment: string): string;
function CleanUp(const Text: string; Mode: TCleanup; const Comment: string): string;
// The line above what is not part of the message
function ScissorsLine(const Comment: string): string;
function CutAtScissors(const Text, Comment: string): string;

type
  TTrailerOptions = record
    // `KEY: VALUE` or `KEY=VALUE`, with the rules for each
    Added: TArray<string>;
    Where, IfExists, IfMissing: TArray<string>;
    TrimEmpty: Boolean;
    OnlyTrailers: Boolean;
    OnlyInput: Boolean;
    Unfold: Boolean;
    NoDivider: Boolean;
    // To run the commands of the configuration in
    Directory: string;
    Comment: string;
  end;

  TTrailer = record
    // Empty for another line, which is in Value
    Key: string;
    Value: string;
  end;

// Changes the trailers of a message
function ApplyTrailers(
  const Text: string;
  const Config: TConfig;
  const Options: TTrailerOptions
): string;
// The trailers of a message, with the lines in between
function TrailersOf(const Text: string; const Config: TConfig): TArray<TTrailer>;
// Adds `Signed-off-by` unless it is the last trailer
function AddSignoff(const Text, Who, Comment: string; const Config: TConfig): string;

procedure RegisterTrailers;

implementation

uses
  Pit.Command,
  Pit.Files,
  Pit.Input,
  Pit.Output,
  Pit.Platform,
  Puy.Process,
  System.SysUtils;

{ Cleaning up }

function ParseCleanup(const Name: string; UsesEditor: Boolean): TCleanup;
begin
  case Name of
    '', 'default':
      if UsesEditor then
        Result := TCleanup.Strip
      else
        Result := TCleanup.Whitespace;
    'verbatim': Result := TCleanup.Verbatim;
    'whitespace': Result := TCleanup.Whitespace;
    'strip': Result := TCleanup.Strip;
    'scissors':
      if UsesEditor then
        Result := TCleanup.Scissors
      else
        Result := TCleanup.Whitespace;
  else
    raise EPit.CreateFmt('Invalid cleanup mode %s', [Name]);
  end;
end;

function CommentChar(const Config: TConfig; const Message: string): string;
const
  Candidates = '#;@!$%^&|:';
begin
  Result := Config.Get('core.commentchar', '#');
  if Result.ToLower <> 'auto' then
  begin
    if Length(Result) <> 1 then
      raise EPit.CreateError('core.commentChar should only be one ASCII character');
    Exit;
  end;
  // One that no line starts with
  for var C in Candidates do
    if not Message.StartsWith(C) and not Message.Contains(NewLine + C) then
      Exit(C);
  raise EPit.Create(
    'unable to select a comment character that is not used'#10'in the current commit message'
  );
end;

function StripSpace(const Text, Comment: string): string;
begin
  var Lines := TVec<string>.Create;
  var Blank := False;
  for var Item in Text.Split([NewLine]) do
  begin
    if (Comment <> '') and Item.StartsWith(Comment) then
      Continue;
    var Line := Item.TrimRight([' ', #9, #13, #11, #12]);
    if Line = '' then
    begin
      Blank := Lines.Count > 0;
      Continue;
    end;
    if Blank then
      Lines.Add('');
    Blank := False;
    Lines.Add(Line);
  end;
  if Lines.Count = 0 then
    Exit('');
  Result := string.Join(NewLine, Lines.ToArray) + NewLine;
end;

function CommentLines(const Text, Comment: string): string;
begin
  Result := '';
  if Text = '' then
    Exit;
  for var Line in Chomp(Text).Split([NewLine]) do
    if (Line = '') or Line.StartsWith(#9) then
      Result := Result + Comment + Line + NewLine
    else
      Result := Result + Comment + ' ' + Line + NewLine;
end;

function ScissorsLine(const Comment: string): string;
begin
  Result := Comment + ' ------------------------ >8 ------------------------';
end;

function CutAtScissors(const Text, Comment: string): string;
begin
  var Line := ScissorsLine(Comment) + NewLine;
  if Text.StartsWith(Line) then
    Exit('');
  var At := Text.IndexOf(NewLine + Line);
  if At < 0 then
    Exit(Text);
  Result := Text.Substring(0, At + 1);
end;

function CleanUp(const Text: string; Mode: TCleanup; const Comment: string): string;
begin
  case Mode of
    TCleanup.Verbatim: Result := Text;
    TCleanup.Whitespace: Result := StripSpace(Text, '');
    TCleanup.Scissors: Result := StripSpace(CutAtScissors(Text, Comment), '');
  else
    Result := StripSpace(Text, Comment);
  end;
end;

{ Trailers }

type
  TTrailerRule = record
    Name: string;
    Key: string;
    Command, Cmd: string;
    Where, IfExists, IfMissing: string;
  end;

  // A message in three parts
  TMessageParts = record
    Before: string;
    Items: TArray<TTrailer>;
    After: string;
  end;

function SeparatorsOf(const Config: TConfig): string;
begin
  Result := Config.Get('trailer.separators', ':');
end;

function RulesOf(const Config: TConfig): TArray<TTrailerRule>;
begin
  Result := [];
  for var Name in Config.Subsections('trailer') do
  begin
    var Prefix := 'trailer.' + Name + '.';
    var Rule := Default(TTrailerRule);
    Rule.Name := Name;
    Rule.Key := Config.Get(Prefix + 'key', Name);
    Rule.Command := Config.Get(Prefix + 'command');
    Rule.Cmd := Config.Get(Prefix + 'cmd');
    Rule.Where := Config.Get(Prefix + 'where');
    Rule.IfExists := Config.Get(Prefix + 'ifexists');
    Rule.IfMissing := Config.Get(Prefix + 'ifmissing');
    Result := Result + [Rule];
  end;
end;

// A key without its separator
function BareKey(const Key, Separators: string): string;
begin
  Result := Key.TrimRight;
  while (Result <> '') and Separators.Contains(Result[Length(Result)]) do
    Result := Copy(Result, 1, Length(Result) - 1).TrimRight;
end;

// The rule for a key, which can be short for its name or its key. -1 for none
function FindRule(const Rules: TArray<TTrailerRule>; const Key, Separators: string): Integer;
begin
  var Wanted := BareKey(Key, Separators).ToLower;
  if Wanted <> '' then
    for var I := 0 to High(Rules) do
      if Rules[I].Name.ToLower.StartsWith(Wanted) or Rules[I].Key.ToLower.StartsWith(Wanted) then
        Exit(I);
  Result := -1;
end;

// Where the separator of a trailer is, from 1; 0 when the line is none
function SeparatorIn(const Line, Separators: string): Integer;
begin
  var Spaces := False;
  for var I := 1 to Length(Line) do
  begin
    var C := Line[I];
    if Separators.Contains(C) then
    begin
      if I = 1 then
        Exit(0);
      Exit(I);
    end;
    if (I > 1) and ((C = ' ') or (C = #9)) then
      Spaces := True
    else if Spaces or not CharInSet(C, ['A'..'Z', 'a'..'z', '0'..'9', '-']) then
      Exit(0);
  end;
  Result := 0;
end;

function IsGenerated(const Line: string): Boolean;
begin
  Result := Line.StartsWith('Signed-off-by: ') or
      Line.StartsWith('(cherry picked from commit ');
end;

function IsComment(const Line, Comment: string): Boolean;
begin
  Result := (Comment <> '') and Line.StartsWith(Comment);
end;

function IsBlank(const Line: string): Boolean;
begin
  Result := Line.Trim = '';
end;

function SplitMessage(
  const Text: string;
  const Config: TConfig;
  const Options: TTrailerOptions
): TMessageParts;
begin
  Result := Default(TMessageParts);
  var Separators := SeparatorsOf(Config);
  var Rules := RulesOf(Config);
  var Lines := Text.Split([NewLine]);
  // A text without a line break at its end gets one
  if (Length(Lines) > 0) and (Lines[High(Lines)] = '') then
    SetLength(Lines, High(Lines));
  // The message ends before a patch, and before comments and empty lines
  var Stop := Length(Lines);
  if not Options.NoDivider then
    for var I := 0 to High(Lines) do
      if (Lines[I] = '---') or Lines[I].StartsWith('--- ') or Lines[I].StartsWith('---'#9) then
      begin
        Stop := I;
        Break;
      end;
  while (Stop > 0) and
      (IsBlank(Lines[Stop - 1]) or IsComment(Lines[Stop - 1], Options.Comment)) do
    Dec(Stop);

  // The last paragraph, but not the subject
  var FirstBody := 0;
  while (FirstBody < Stop) and
      (IsBlank(Lines[FirstBody]) or IsComment(Lines[FirstBody], Options.Comment)) do
    Inc(FirstBody);
  while (FirstBody < Stop) and not IsBlank(Lines[FirstBody]) do
    Inc(FirstBody);
  var Start := Stop;
  var Good := 0;
  var Bad := 0;
  var HasKnown := False;
  while (Start > FirstBody) and not IsBlank(Lines[Start - 1]) do
  begin
    Dec(Start);
    var Line := Lines[Start];
    if IsComment(Line, Options.Comment) then
      Continue;
    if IsGenerated(Line) then
    begin
      HasKnown := True;
      Inc(Good);
      Continue;
    end;
    var At := SeparatorIn(Line, Separators);
    if At > 0 then
    begin
      Inc(Good);
      HasKnown := HasKnown or (FindRule(Rules, Copy(Line, 1, At - 1), Separators) >= 0);
    end
    else if not ((Line[1] = ' ') or (Line[1] = #9)) or (Start = FirstBody) or
        IsBlank(Lines[Start - 1]) then
      Inc(Bad);
  end;
  // Either only trailers, or at least a quarter when git has made one of them
  if (Start = FirstBody) or (Good = 0) or (Bad > 0) and (not HasKnown or (Good * 3 < Bad)) then
    Start := Stop;

  if Stop > 0 then
  begin
    var Head := Copy(Lines, 0, Start);
    if Length(Head) > 0 then
      Result.Before := string.Join(NewLine, Head) + NewLine;
  end;
  var Tail := Copy(Lines, Stop, Length(Lines));
  if (Stop = 0) and (Text.Trim = '') then
    Tail := [];
  if Length(Tail) > 0 then
    Result.After := string.Join(NewLine, Tail) + NewLine;
  for var Line in Copy(Lines, Start, Stop - Start) do
  begin
    if IsComment(Line, Options.Comment) then
      Continue;
    var Item := Default(TTrailer);
    var At := SeparatorIn(Line, Separators);
    if ((Line[1] = ' ') or (Line[1] = #9)) and (Length(Result.Items) > 0) then
    begin
      Result.Items[High(Result.Items)].Value :=
          Result.Items[High(Result.Items)].Value + NewLine + Line;
      Continue;
    end;
    if At > 0 then
    begin
      Item.Key := Copy(Line, 1, At - 1).Trim;
      Item.Value := Copy(Line, At + 1, Length(Line)).Trim;
      var Rule := FindRule(Rules, Item.Key, Separators);
      if (Rule >= 0) and not Options.OnlyInput then
        Item.Key := BareKey(Rules[Rule].Key, Separators);
    end
    else
      Item.Value := Line;
    Result.Items := Result.Items + [Item];
  end;
end;

function RunTrailerCommand(const Rule: TTrailerRule; const Value, Directory: string): string;
begin
  var Command: TCommand := nil;
  if Rule.Cmd <> '' then
    Command := ShellCommand(Rule.Cmd, [Value])
  else
    Command := ShellCommand(Rule.Command.Replace('$ARG', Value), []);
  if Directory <> '' then
    Command.Dir(Directory);
  var Output := Command.Stdin(TStdio.Null).Stderr(TStdio.Inherit).Output(False);
  if not Output.Status.Success then
  begin
    Note(
      'error: running trailer command ''' + Rule.Cmd + Rule.Command + ''' failed'
    );
    Exit('');
  end;
  Result := Output.StdoutText.Trim;
end;

procedure PutTrailer(
  var Items: TArray<TTrailer>;
  const Item: TTrailer;
  const Where, IfExists, IfMissing: string
);
begin
  // A parameter that is changed can not be captured
  var Before := Items;
  var Wanted := Item;
  var IsSame: TFunc<Integer, Boolean, Boolean> :=
      function(I: Integer; WithValue: Boolean): Boolean
      begin
        Result := (I >= 0) and (I < Length(Before)) and (Before[I].Key <> '') and
            (Before[I].Key.ToLower = Wanted.Key.ToLower) and
            (not WithValue or (Before[I].Value = Wanted.Value));
      end;
  var First := -1;
  var Last := -1;
  var IsKnown := False;
  for var I := 0 to High(Items) do
    if IsSame(I, False) then
    begin
      if First < 0 then
        First := I;
      Last := I;
      IsKnown := IsKnown or IsSame(I, True);
    end;
  var At := Length(Items);
  case Where.ToLower of
    'start': At := 0;
    'after':
      if Last >= 0 then
        At := Last + 1;
    'before':
    begin
      At := 0;
      if First >= 0 then
        At := First;
    end;
  end;
  if First < 0 then
  begin
    if IfMissing.ToLower = 'donothing' then
      Exit;
  end
  else
    case IfExists.ToLower of
      'donothing': Exit;
      'addifdifferent':
        if IsKnown then
          Exit;
      'add': ;
      'replace':
      begin
        var Old := Last;
        if (Where.ToLower = 'before') or (Where.ToLower = 'start') then
          Old := First;
        Items := Copy(Items, 0, Old) + Copy(Items, Old + 1, Length(Items));
        if At > Old then
          Dec(At);
      end;
    else
      if IsSame(At - 1, True) or IsSame(At, True) then
        Exit;
    end;
  Items := Copy(Items, 0, At) + [Item] + Copy(Items, At, Length(Items));
end;

function TrailerText(const Item: TTrailer; const Separators: string): string;
begin
  if Item.Key = '' then
    Exit(Item.Value + NewLine);
  Result := Item.Key + Separators[1] + ' ' + Item.Value + NewLine;
end;

function UnfoldText(const Text: string): string;
begin
  Result := '';
  for var Line in Text.Split([NewLine]) do
    if Result = '' then
      Result := Line.Trim
    else
      Result := Result + ' ' + Line.Trim;
end;

function ApplyTrailers(
  const Text: string;
  const Config: TConfig;
  const Options: TTrailerOptions
): string;
begin
  var Separators := SeparatorsOf(Config);
  var Rules := RulesOf(Config);
  var Parts := SplitMessage(Text, Config, Options);
  var HadItems := Length(Parts.Items) > 0;
  var DefaultWhere := Config.Get('trailer.where', 'end');
  var DefaultExists := Config.Get('trailer.ifexists', 'addIfDifferentNeighbor');
  var DefaultMissing := Config.Get('trailer.ifmissing', 'add');
  var Choose: TFunc<string, string, string, string> :=
      function(Given, FromRule, Otherwise: string): string
      begin
        Result := Given;
        if Result = '' then
          Result := FromRule;
        if Result = '' then
          Result := Otherwise;
      end;
  if not Options.OnlyInput then
  begin
    // A command also runs once without an argument
    for var Rule in Rules do
      if (Rule.Command <> '') and (Rule.Cmd = '') then
      begin
        var Item := Default(TTrailer);
        Item.Key := BareKey(Rule.Key, Separators);
        Item.Value := RunTrailerCommand(Rule, '', Options.Directory);
        PutTrailer(
          Parts.Items,
          Item,
          Choose('', Rule.Where, DefaultWhere),
          Choose('', Rule.IfExists, DefaultExists),
          Choose('', Rule.IfMissing, DefaultMissing)
        );
      end;
    for var I := 0 to High(Options.Added) do
    begin
      var Given := Options.Added[I];
      var At := SeparatorIn(Given, '=' + Separators);
      var Item := Default(TTrailer);
      if At > 0 then
      begin
        Item.Key := Copy(Given, 1, At - 1).Trim;
        Item.Value := Copy(Given, At + 1, Length(Given)).Trim;
      end
      else
        Item.Key := Given.Trim;
      if (Item.Key = '') or (At = 0) and (Given.IndexOfAny(['=', ':']) = 0) then
      begin
        Note('error: empty trailer token in trailer ''' + Given + '''');
        Continue;
      end;
      var Rule := Default(TTrailerRule);
      var Position := FindRule(Rules, Item.Key, Separators);
      if Position >= 0 then
      begin
        Rule := Rules[Position];
        Item.Key := BareKey(Rule.Key, Separators);
        if (Rule.Command <> '') or (Rule.Cmd <> '') then
          Item.Value := RunTrailerCommand(Rule, Item.Value, Options.Directory);
      end;
      PutTrailer(
        Parts.Items,
        Item,
        Choose(Options.Where[I], Rule.Where, DefaultWhere),
        Choose(Options.IfExists[I], Rule.IfExists, DefaultExists),
        Choose(Options.IfMissing[I], Rule.IfMissing, DefaultMissing)
      );
    end;
  end;
  var Block := '';
  for var Item in Parts.Items do
  begin
    if Options.TrimEmpty and (Item.Key <> '') and (Item.Value.Trim = '') or
        Options.OnlyTrailers and (Item.Key = '') then
      Continue;
    var Shown := Item;
    if Options.Unfold and (Item.Key <> '') then
      Shown.Value := UnfoldText(Item.Value);
    Block := Block + TrailerText(Shown, Separators);
  end;
  if Options.OnlyTrailers then
    Exit(Block);
  Result := Parts.Before;
  // git leaves the empty line out when the text has no line break at its end
  if not HadItems and not Result.EndsWith(NewLine + NewLine) and (Result <> NewLine) and
      ((Text = '') or Text.EndsWith(NewLine)) then
    Result := Result + NewLine;
  Result := Result + Block + Parts.After;
end;

function TrailersOf(const Text: string; const Config: TConfig): TArray<TTrailer>;
begin
  var Options := Default(TTrailerOptions);
  Options.NoDivider := True;
  Options.Comment := '#';
  Result := SplitMessage(Text, Config, Options).Items;
end;

function AddSignoff(const Text, Who, Comment: string; const Config: TConfig): string;
begin
  var Line := 'Signed-off-by: ' + Who;
  var Options := Default(TTrailerOptions);
  Options.NoDivider := True;
  Options.Comment := Comment;
  var Parts := SplitMessage(Text, Config, Options);
  if Length(Parts.Items) > 0 then
  begin
    var Last := Parts.Items[High(Parts.Items)];
    if (Last.Key.ToLower = 'signed-off-by') and (Last.Value = Who) then
      Exit(Text);
    var Block := Text.Substring(0, Length(Text) - Length(Parts.After));
    if not Block.EndsWith(NewLine) then
      Block := Block + NewLine;
    Exit(Block + Line + NewLine + Parts.After);
  end;
  // Room for a subject
  if Parts.Before.Trim = '' then
    Exit(NewLine + NewLine + Line + NewLine + Parts.After);
  Result := Parts.Before;
  if not Result.EndsWith(NewLine + NewLine) then
    Result := Result + NewLine;
  Result := Result + Line + NewLine + Parts.After;
end;

{ Commands }

function RunInterpretTrailers(const Context: TContext): Integer;
const
  Usage = 'usage: pit interpret-trailers [--in-place] [--trim-empty]'#10 +
      '                              [(--trailer (<key>|<keyAlias>)[(=|:)<value>])...]'#10 +
      '                              [--parse] [<file>...]';
begin
  var Options := Default(TTrailerOptions);
  var InPlace := False;
  var Where := '';
  var IfExists := '';
  var IfMissing := '';
  var Files: TArray<string> := [];
  // The rules count for the trailers after them, so the order matters
  var I := 0;
  while I < Length(Context.Arguments) do
  begin
    var Text := Context.Arguments[I];
    Inc(I);
    if Text = '--' then
    begin
      Files := Files + Copy(Context.Arguments, I, Length(Context.Arguments));
      Break;
    end;
    if not Text.StartsWith('--') then
    begin
      if Text.StartsWith('-') and (Text <> '-') then
        raise EPit.CreateError('unknown switch `' + Text[2] + ''''#10 + Usage, 129);
      Files := Files + [Text];
      Continue;
    end;
    var Name := Text.Substring(2);
    var Value := '';
    var Equal := Name.IndexOf('=');
    if Equal >= 0 then
    begin
      Value := Name.Substring(Equal + 1);
      Name := Name.Substring(0, Equal);
    end
    else if (Name = 'where') or (Name = 'if-exists') or (Name = 'if-missing') or
        (Name = 'trailer') then
    begin
      if I >= Length(Context.Arguments) then
        raise EPit.CreateError('option `' + Name + ''' requires a value'#10 + Usage, 129);
      Value := Context.Arguments[I];
      Inc(I);
    end;
    case Name of
      'in-place': InPlace := True;
      'no-in-place': InPlace := False;
      'trim-empty': Options.TrimEmpty := True;
      'no-trim-empty': Options.TrimEmpty := False;
      'only-trailers': Options.OnlyTrailers := True;
      'only-input': Options.OnlyInput := True;
      'unfold': Options.Unfold := True;
      'parse':
      begin
        Options.OnlyTrailers := True;
        Options.OnlyInput := True;
        Options.Unfold := True;
      end;
      'no-divider': Options.NoDivider := True;
      'divider': Options.NoDivider := False;
      'where': Where := Value;
      'no-where': Where := '';
      'if-exists': IfExists := Value;
      'no-if-exists': IfExists := '';
      'if-missing': IfMissing := Value;
      'no-if-missing': IfMissing := '';
      'trailer':
      begin
        Options.Added := Options.Added + [Value];
        Options.Where := Options.Where + [Where];
        Options.IfExists := Options.IfExists + [IfExists];
        Options.IfMissing := Options.IfMissing + [IfMissing];
      end;
      'no-trailer':
      begin
        Options.Added := [];
        Options.Where := [];
        Options.IfExists := [];
        Options.IfMissing := [];
      end;
    else
      raise EPit.CreateError('unknown option `' + Name + ''''#10 + Usage, 129);
    end;
  end;
  if Options.OnlyInput and (Length(Options.Added) > 0) then
    raise EPit.Create('--trailer with --only-input does not make sense'#10 + Usage);
  var Config: TConfig := nil;
  try
    Config := Context.Repo.Config;
    Options.Directory := Context.Repo.WorkTree;
  except
    on EPit do
    begin
      Config := TConfig.Create;
      Config.LoadAll('');
    end;
  end;
  Options.Comment := CommentChar(Config);
  Result := 0;
  if Length(Files) = 0 then
  begin
    if InPlace then
      raise EPit.Create('no input file given for in-place editing');
    Emit(ApplyTrailers(TextOf(ReadInput), Config, Options));
    Exit;
  end;
  for var Name in Files do
  begin
    var Path := Context.FullPath(Name);
    if not IsFile(Path) then
      raise EPit.CreateFmt('could not read input file ''%s'': No such file or directory', [Name]);
    var Changed := ApplyTrailers(ReadText(Path), Config, Options);
    if InPlace then
      WriteText(Path, Changed)
    else
      Emit(Changed);
  end;
end;

function RunStripSpace(const Context: TContext): Integer;
const
  Usage = 'usage: pit stripspace [-s | --strip-comments]'#10 +
      '   or: pit stripspace [-c | --comment-lines]';
begin
  var Args := TArgs.Create(Context.Arguments, 's|strip-comments c|comment-lines');
  if Length(Args.All) > 0 then
    raise EPit.CreateError(Usage, 129);
  if Args.Has('strip-comments') and Args.Has('comment-lines') then
    raise EPit.CreateError(
      'options ''--comment-lines'' and ''--strip-comments'' cannot be used together',
      129
    );
  var Comment := '';
  if Args.Has('strip-comments') or Args.Has('comment-lines') then
  begin
    var Config: TConfig := nil;
    try
      Config := Context.Repo.Config;
    except
      on EPit do
      begin
        Config := TConfig.Create;
        Config.LoadAll('');
        for var Item in Context.Overrides do
          if Item.IndexOf('=') > 0 then
            Config.Override(
              Item.Substring(0, Item.IndexOf('=')),
              Item.Substring(Item.IndexOf('=') + 1)
            );
      end;
    end;
    Comment := CommentChar(Config);
  end;
  var Text := TextOf(ReadInput);
  if Args.Has('comment-lines') then
    Emit(CommentLines(Text, Comment))
  else
    Emit(StripSpace(Text, Comment));
  Result := 0;
end;

procedure RegisterTrailers;
begin
  RegisterCommand(
    'interpret-trailers',
    'Read or add the trailers of messages',
    RunInterpretTrailers
  );
  RegisterCommand('stripspace', 'Remove unneeded spaces and lines', RunStripSpace);
end;

end.
