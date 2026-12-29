unit Pit.Output;

// Standard output as bytes, collected and written in large pieces, and the arguments of commands.

interface

uses
  Pit.Base,
  Puy.Process,
  System.Classes,
  System.Generics.Collections,
  System.SysUtils;

procedure Emit(const Text: string);
procedure EmitLine(const Text: string);
procedure EmitBytes(const Bytes: TBytes);
procedure FlushOutput;
// What Proc writes, which does not reach the output
function Capture(const Proc: TProc): TBytes;
// Keeps what is written from now on for EndCapture, which returns it. They can be nested.
procedure BeginCapture;
function EndCapture: TBytes;
// Runs a program whose output belongs to the one of pit, also when that is captured or goes to the
// pager. Returns its exit code
function RunShown(const Command: TCommand): Integer;
// Everything goes to the stream from now on, such as the input of a pager; nil for the output again
procedure RedirectOutput(const Target: TStream; WithErrors: Boolean);
// To the error output, after what was written to the standard output
procedure Note(const Text: string);
// What another program has written for the error output
procedure ErrorBytes(const Bytes: TBytes);

type
  // An option with its value, or an argument without a name
  TArgItem = record
    Name: string;
    Value: string;
    // After an odd number of `--not`
    IsNegated: Boolean;
  end;

  // The arguments of a command in the style of git. Options lists them separated by spaces:
  // `a|all` takes no value, `m|message=` takes one, `abbrev=?` takes one only after `=`, and
  // `contains=*` takes the next argument unless it is the last one.
  // `not` turns the meaning of the revisions after it around: `x` becomes `^x`, and `--all`
  // becomes the option `not:all`.
  // `#` allows a number as an option (`-3`), given as the option `#`.
  TArgs = class(TRefObject)
  public
    // The command that runs, for `-h` alone, which shows its options
    class var
      Command: string;
    class var
      Summary: string;
  private
    FValues: TDictionary<string, TArray<string>>;
    FFree: TArray<string>;
    FAfterDashes: TArray<string>;
    FHasDashes: Boolean;
    FItems: TArray<TArgItem>;
    // After an odd number of `--not`
    FNegated: Boolean;
  public
    constructor Create(const Arguments: TArray<string>; const Options: string);
    destructor Destroy; override;
    function Has(const Name: string): Boolean;
    function Get(const Name: string; const DefaultValue: string = ''): string;
    function GetAll(const Name: string): TArray<string>;
    // The values that were given after the last one of the option Reset
    function GetSince(const Name, Reset: string): TArray<string>;
    // Which of the options, separated by spaces, came last, or an empty string
    function LastOf(const Names: string): string;
    function GetInt(const Name: string; DefaultValue: Integer): Integer;
    // The arguments that are no options, without the ones after `--`
    property Free: TArray<string> read FFree;
    property AfterDashes: TArray<string> read FAfterDashes;
    property HasDashes: Boolean read FHasDashes;
    // Everything before `--` as it was given, in order
    property Items: TArray<TArgItem> read FItems;
    // Both together
    function All: TArray<string>;
  end;

implementation

uses
  Puy.Console;

const
  FlushSize = 65536;

var
  Pending: TByteBuilder;
  Redirected: TStream;
  RedirectsErrors: Boolean;
  // What was pending when each capture started
  Outer: TArray<TByteBuilder>;

procedure BeginCapture;
begin
  Outer := Outer + [Pending];
  Pending := TByteBuilder.Create;
end;

function EndCapture: TBytes;
begin
  Result := Pending.ToBytes;
  Pending := Outer[High(Outer)];
  SetLength(Outer, Length(Outer) - 1);
end;

procedure FlushOutput;
begin
  if Length(Outer) > 0 then
    Exit;
  if (Pending <> nil) and (Pending.Size > 0) then
  begin
    var Bytes := Pending.ToBytes;
    Pending.Clear;
    if Redirected = nil then
      TConsole.Output.WriteBuffer(Bytes, 0, Length(Bytes))
    else
      try
        Redirected.WriteBuffer(Bytes, 0, Length(Bytes))
      except
        // The user has left the pager
        on Exception do
        begin
          Redirected := nil;
          raise EPit.CreateSilent(0);
        end;
      end;
  end;
  // Another program may write to it next
  Flush(Output);
end;

function Capture(const Proc: TProc): TBytes;
begin
  BeginCapture;
  try
    Proc();
  finally
    Result := EndCapture;
  end;
end;

function RunShown(const Command: TCommand): Integer;
begin
  FlushOutput;
  Command.Stdin(TStdio.Inherit).Stderr(TStdio.Inherit);
  if (Redirected = nil) and (Length(Outer) = 0) then
    Exit(Integer(Command.Stdout(TStdio.Inherit).Status.Code));
  var Output := Command.Output(False);
  EmitBytes(Output.Stdout);
  Result := Integer(Output.Status.Code);
end;

procedure RedirectOutput(const Target: TStream; WithErrors: Boolean);
begin
  FlushOutput;
  Redirected := Target;
  RedirectsErrors := WithErrors;
end;

function Buffer: TByteBuilder;
begin
  if Pending = nil then
    Pending := TByteBuilder.Create;
  if Pending.Size > FlushSize then
    FlushOutput;
  Result := Pending;
end;

procedure Emit(const Text: string);
begin
  Buffer.AddText(Text);
end;

procedure EmitLine(const Text: string);
begin
  Buffer.AddLine(Text);
end;

procedure EmitBytes(const Bytes: TBytes);
begin
  Buffer.Add(Bytes);
end;

procedure Note(const Text: string);
begin
  FlushOutput;
  if (Redirected <> nil) and RedirectsErrors then
  begin
    var Bytes := BytesOf(Text + NewLine);
    Redirected.WriteBuffer(Bytes, 0, Length(Bytes));
  end
  else
    WriteLn(ErrOutput, Text);
end;

procedure ErrorBytes(const Bytes: TBytes);
begin
  FlushOutput;
  if (Redirected <> nil) and RedirectsErrors then
  begin
    Redirected.WriteBuffer(Bytes, 0, Length(Bytes));
    Exit;
  end;
  TConsole.Error.WriteBuffer(Bytes, 0, Length(Bytes));
  Flush(ErrOutput);
end;

{ TArgs }

type
  TOptionKind = (Flag, Value, OptionalValue, ValueUnlessLast);

// A command with its options, one to a line
function UsageOf(const Options: string): string;
begin
  Result := 'usage: git ' + TArgs.Command + ' [<options>] [<args>]' + NewLine + NewLine;
  if TArgs.Summary <> '' then
    Result := Result + '    ' + TArgs.Summary + NewLine + NewLine;
  for var Item in Options.Split([' ']) do
  begin
    if (Item = '') or (Item = 'not') then
      Continue;
    var Value := '';
    var Text := Item;
    if Text.EndsWith('=?') then
      Value := '[=<value>]'
    else if Text.EndsWith('=*') then
      Value := ' [<value>]'
    else if Text.EndsWith('=') then
      Value := ' <value>';
    Text := Text.TrimRight(['=', '?', '*']);
    var Names: TArray<string> := [];
    for var Name in Text.Split(['|']) do
      if Name = '#' then
        Names := Names + ['-<number>']
      else if Length(Name) = 1 then
        Names := Names + ['-' + Name]
      else
        Names := Names + ['--' + Name];
    Result := Result + '    ' + string.Join(', ', Names) + Value + NewLine;
  end;
  Result := Result + NewLine;
end;

constructor TArgs.Create(const Arguments: TArray<string>; const Options: string);
begin
  inherited Create;
  if (Length(Arguments) = 1) and (Arguments[0] = '-h') and (Command <> '') then
  begin
    Emit(UsageOf(Options));
    raise EPit.CreateSilent(129);
  end;
  FValues := TDictionary<string, TArray<string>>.Create;
  var Kinds := TDictionary<string, TOptionKind>.Create;
  // The name under which an option is kept: the last of its names
  var Names := TDictionary<string, string>.Create;
  try
    for var Item in Options.Split([' ']) do
    begin
      if Item = '' then
        Continue;
      var Text := Item;
      var Kind := TOptionKind.Flag;
      if Text.EndsWith('=?') then
      begin
        Kind := TOptionKind.OptionalValue;
        Text := Text.Substring(0, Length(Text) - 2);
      end
      else if Text.EndsWith('=*') then
      begin
        Kind := TOptionKind.ValueUnlessLast;
        Text := Text.Substring(0, Length(Text) - 2);
      end
      else if Text.EndsWith('=') then
      begin
        Kind := TOptionKind.Value;
        Text := Text.Substring(0, Length(Text) - 1);
      end;
      var Parts := Text.Split(['|']);
      for var Part in Parts do
      begin
        Kinds.AddOrSetValue(Part, Kind);
        Names.AddOrSetValue(Part, Parts[High(Parts)]);
      end;
    end;

    var Remember: TProc<string, string> :=
        procedure(Name, Text: string)
        begin
          var Item := Default(TArgItem);
          Item.Name := Name;
          Item.Value := Text;
          Item.IsNegated := FNegated;
          FItems := FItems + [Item];
        end;
    var Store: TProc<string, string> :=
        procedure(Name, Text: string)
        begin
          var Key := Names[Name];
          Remember(Key, Text);
          if FNegated and
              ((Key = 'all') or (Key = 'branches') or (Key = 'tags') or (Key = 'remotes') or
              (Key = 'glob')) then
            Key := 'not:' + Key;
          var Old: TArray<string>;
          if not FValues.TryGetValue(Key, Old) then
            Old := [];
          FValues.AddOrSetValue(Key, Old + [Text]);
        end;

    var I := 0;
    while I < Length(Arguments) do
    begin
      var Text := Arguments[I];
      Inc(I);
      if Text = '--' then
      begin
        FHasDashes := True;
        FAfterDashes := Copy(Arguments, I, Length(Arguments));
        Break;
      end;
      if (Text = '-') or not Text.StartsWith('-') then
      begin
        Remember('', Text);
        if not FNegated then
          FFree := FFree + [Text]
        else if Text.StartsWith('^') then
          FFree := FFree + [Text.Substring(1)]
        else if Text.Contains('..') and not Text.Contains('...') then
        begin
          var Ends := Text.Split(['..']);
          FFree := FFree + [Ends[0], '^' + Ends[1]];
        end
        else
          FFree := FFree + ['^' + Text];
        Continue;
      end;
      if IsDigits(Text.Substring(1)) and Kinds.ContainsKey('#') then
      begin
        Store('#', Text.Substring(1));
        Continue;
      end;
      if (Text = '--not') and Kinds.ContainsKey('not') then
      begin
        FNegated := not FNegated;
        Continue;
      end;
      if Text.StartsWith('--') then
      begin
        var Name := Text.Substring(2);
        var Given := '';
        var Equal := Name.IndexOf('=');
        if Equal >= 0 then
        begin
          Given := Name.Substring(Equal + 1);
          Name := Name.Substring(0, Equal);
        end;
        if not Kinds.ContainsKey(Name) or (Length(Name) = 1) then
        begin
          if Name.StartsWith('no-') and Kinds.ContainsKey(Name.Substring(3)) and (Equal < 0) then
          begin
            if FValues.ContainsKey(Names[Name.Substring(3)]) then
              FValues.Remove(Names[Name.Substring(3)]);
            Continue;
          end;
          raise EPit.CreateError('unknown option `' + Name + '''', 129);
        end;
        case Kinds[Name] of
          TOptionKind.Flag:
            if Equal >= 0 then
              raise EPit.CreateError('option `' + Name + ''' takes no value', 129);
          TOptionKind.Value:
            if Equal < 0 then
            begin
              if I >= Length(Arguments) then
                raise EPit.CreateError('option `' + Name + ''' requires a value', 129);
              Given := Arguments[I];
              Inc(I);
            end;
          TOptionKind.ValueUnlessLast:
            if (Equal < 0) and (I < Length(Arguments)) then
            begin
              Given := Arguments[I];
              Inc(I);
            end;
        end;
        Store(Name, Given);
        Continue;
      end;
      // Short options, which can be joined
      var At := 2;
      while At <= Length(Text) do
      begin
        var Name := Text[At].ToString;
        Inc(At);
        if not Kinds.ContainsKey(Name) then
          raise EPit.CreateError('unknown switch `' + Name + '''', 129);
        if Kinds[Name] = TOptionKind.Flag then
        begin
          Store(Name, '');
          Continue;
        end;
        var Rest := Copy(Text, At, Length(Text));
        if (Rest = '') and (Kinds[Name] = TOptionKind.Value) then
        begin
          if I >= Length(Arguments) then
            raise EPit.CreateError('switch `' + Name + ''' requires a value', 129);
          Rest := Arguments[I];
          Inc(I);
        end;
        Store(Name, Rest);
        Break;
      end;
    end;
  finally
    Kinds.Free;
    Names.Free;
  end;
end;

destructor TArgs.Destroy;
begin
  FValues.Free;
  inherited Destroy;
end;

function TArgs.Has(const Name: string): Boolean;
begin
  Result := FValues.ContainsKey(Name);
end;

function TArgs.GetAll(const Name: string): TArray<string>;
begin
  if not FValues.TryGetValue(Name, Result) then
    Result := [];
end;

function TArgs.Get(const Name, DefaultValue: string): string;
begin
  var Values := GetAll(Name);
  if Length(Values) = 0 then
    Exit(DefaultValue);
  Result := Values[High(Values)];
end;

function TArgs.GetSince(const Name, Reset: string): TArray<string>;
begin
  var Values := GetAll(Name);
  var Count := 0;
  for var I := High(FItems) downto 0 do
  begin
    if FItems[I].Name = Reset then
      Break;
    if FItems[I].Name = Name then
      Inc(Count);
  end;
  Result := Copy(Values, Length(Values) - Count, Count);
end;

function TArgs.LastOf(const Names: string): string;
begin
  Result := '';
  if FValues.Count = 0 then
    Exit;
  var Known := Names.Split([' ']);
  for var I := High(FItems) downto 0 do
    if TArray.Contains<string>(Known, FItems[I].Name) and FValues.ContainsKey(FItems[I].Name) then
      Exit(FItems[I].Name);
end;

function TArgs.GetInt(const Name: string; DefaultValue: Integer): Integer;
begin
  if not Has(Name) then
    Exit(DefaultValue);
  if not TryStrToInt(Get(Name), Result) then
    raise EPit.CreateError('option `' + Name + ''' expects a numerical value', 129);
end;

function TArgs.All: TArray<string>;
begin
  Result := FFree + FAfterDashes;
end;

end.
