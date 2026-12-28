unit Pit.Output;

// Standard output as bytes, collected and written in large pieces, and the arguments of commands.

interface

uses
  Pit.Base,
  System.Classes,
  System.Generics.Collections,
  System.SysUtils;

procedure Emit(const Text: string);
procedure EmitLine(const Text: string);
procedure EmitBytes(const Bytes: TBytes);
procedure FlushOutput;
// What Proc writes, which does not reach the output
function Capture(const Proc: TProc): TBytes;
// Everything goes to the stream from now on, such as the input of a pager; nil for the output again
procedure RedirectOutput(const Target: TStream; WithErrors: Boolean);
// To the error output, after what was written to the standard output
procedure Note(const Text: string);

// The standard input as bytes, and split at line breaks or zeros
function ReadInput: TBytes;
// Lines may be in quotes
function InputItems(WithZeros: Boolean): TArray<string>;
function SplitItems(const Text: string; WithZeros: Boolean): TArray<string>;

type
  // The arguments of a command in the style of git. Options lists them separated by spaces:
  // `a|all` takes no value, `m|message=` takes one, `abbrev=?` takes one only after `=`, and
  // `contains=*` takes the next argument unless it is the last one.
  // `not` turns the meaning of the revisions after it around: `x` becomes `^x`, and `--all`
  // becomes the option `not:all`.
  // `#` allows a number as an option (`-3`), given as the option `#`.
  TArgs = class(TRefObject)
  private
    FValues: TDictionary<string, TArray<string>>;
    FFree: TArray<string>;
    FAfterDashes: TArray<string>;
    FHasDashes: Boolean;
    // The names of the options in the order in which they came
    FOrder: TArray<string>;
    // After an odd number of `--not`
    FNegated: Boolean;
  public
    constructor Create(const Arguments: TArray<string>; const Options: string);
    destructor Destroy; override;
    function Has(const Name: string): Boolean;
    function Get(const Name: string; const DefaultValue: string = ''): string;
    function GetAll(const Name: string): TArray<string>;
    // Which of the options, separated by spaces, came last, or an empty string
    function LastOf(const Names: string): string;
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
  // How many calls of Capture are running
  Captures: Integer;
  Redirected: TStream;
  RedirectsErrors: Boolean;

procedure FlushOutput;
begin
  if (Pending = nil) or (Pending.Size = 0) or (Captures > 0) then
    Exit;
  var Bytes := Pending.ToBytes;
  Pending.Clear;
  if Redirected <> nil then
    try
      Redirected.WriteBuffer(Bytes, 0, Length(Bytes))
    except
      // The user has left the pager
      on Exception do
      begin
        Redirected := nil;
        raise EPit.CreateSilent(0);
      end;
    end
  else
    TConsole.Output.WriteBuffer(Bytes, 0, Length(Bytes));
end;

function Capture(const Proc: TProc): TBytes;
begin
  var Outer := Pending;
  Pending := TByteBuilder.Create;
  Inc(Captures);
  try
    Proc();
    Result := Pending.ToBytes;
  finally
    Dec(Captures);
    Pending := Outer;
  end;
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

function ReadInput: TBytes;
begin
  FlushOutput;
  var Target := TByteBuilder.Create;
  var Buffer: TBytes;
  SetLength(Buffer, FlushSize);
  while True do
  begin
    var Count := TConsole.Input.Read(Buffer, 0, Length(Buffer));
    if Count <= 0 then
      Break;
    Target.Add(Buffer, 0, Count);
  end;
  Result := Target.ToBytes;
end;

function SplitItems(const Text: string; WithZeros: Boolean): TArray<string>;
begin
  var Mark := NewLine;
  if WithZeros then
    Mark := #0;
  Result := Text.Split([Mark]);
  if (Length(Result) > 0) and (Result[High(Result)] = '') then
    SetLength(Result, High(Result));
  if WithZeros then
    Exit;
  for var I := 0 to High(Result) do
  begin
    if Result[I].EndsWith(#13) then
      Result[I] := Copy(Result[I], 1, Length(Result[I]) - 1);
    var Value: string;
    var Rest := Result[I];
    if TakeQuoted(Rest, Value) and (Rest = '') then
      Result[I] := Value;
  end;
end;

function InputItems(WithZeros: Boolean): TArray<string>;
begin
  Result := SplitItems(TextOf(ReadInput), WithZeros);
end;

{ TArgs }

type
  TOptionKind = (Flag, Value, OptionalValue, ValueUnlessLast);

constructor TArgs.Create(const Arguments: TArray<string>; const Options: string);
begin
  inherited Create;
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
          if FNegated and
              ((Key = 'all') or (Key = 'branches') or (Key = 'tags') or (Key = 'remotes') or
              (Key = 'glob')) then
            Key := 'not:' + Key;
          var Old: TArray<string>;
          if not FValues.TryGetValue(Key, Old) then
            Old := [];
          FValues.AddOrSetValue(Key, Old + [Text]);
          FOrder := FOrder + [Key];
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

function TArgs.LastOf(const Names: string): string;
begin
  var Known := Names.Split([' ']);
  for var I := High(FOrder) downto 0 do
    if TArray.Contains<string>(Known, FOrder[I]) and FValues.ContainsKey(FOrder[I]) then
      Exit(FOrder[I]);
  Result := '';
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
