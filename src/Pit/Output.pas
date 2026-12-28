unit Pit.Output;

// Standard output as bytes, collected and written in large pieces, and the arguments of commands.

interface

uses
  Pit.Base,
  System.Generics.Collections,
  System.SysUtils;

procedure Emit(const Text: string);
procedure EmitLine(const Text: string);
procedure EmitBytes(const Bytes: TBytes);
procedure FlushOutput;
// Keeps what is written from now on for EndCapture, which returns it. They can be nested.
procedure BeginCapture;
function EndCapture: TBytes;
// To the error output, after what was written to the standard output
procedure Note(const Text: string);

type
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
    // After an odd number of `--not`
    FNegated: Boolean;
  public
    constructor Create(const Arguments: TArray<string>; const Options: string);
    destructor Destroy; override;
    function Has(const Name: string): Boolean;
    function Get(const Name: string; const DefaultValue: string = ''): string;
    function GetAll(const Name: string): TArray<string>;
    function GetInt(const Name: string; DefaultValue: Integer): Integer;
    // The arguments that are no options, without the ones after `--`
    property Free: TArray<string> read FFree;
    property AfterDashes: TArray<string> read FAfterDashes;
    property HasDashes: Boolean read FHasDashes;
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
  if (Pending = nil) or (Pending.Size = 0) or (Length(Outer) > 0) then
    Exit;
  var Bytes := Pending.ToBytes;
  Pending.Clear;
  TConsole.Output.WriteBuffer(Bytes, 0, Length(Bytes));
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
  WriteLn(ErrOutput, Text);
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

    var Store: TProc<string, string> :=
        procedure(Name, Text: string)
        begin
          var Key := Names[Name];
          if FNegated and ((Key = 'all') or (Key = 'branches') or (Key = 'tags')) then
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
