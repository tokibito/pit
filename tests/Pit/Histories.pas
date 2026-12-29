unit Pit.Histories;

// Random histories and files, and comparisons of commands that only show something: git and pit
// run in the same repository.

interface

uses
  Pit.Harness,
  Puy.Random;

type
  TReader = class(TRefObject)
  private
    FSandbox: TSandbox;
    FRandom: TRandom;
    FFolder: string;
    function Pick(const Items: TArray<string>): string;
    function Chance(Percent: Integer): Boolean;
    function SomeLine: string;
    function SomeText: string;
    function Changed(const Text: string): string;
  public
    constructor Create(Seed: Int64; Sha256: Boolean = False);
    // Makes a repository with branches b0, b1, ... and tags, merges of two and more parents, and
    // clocks that are wrong at times
    procedure MakeHistory(Commits: Integer);
    // Two commits, and changes in the index and in the work tree: white space, modes, names
    procedure MakeChanges;
    procedure Git(const Args: TArray<string>);
    procedure Write(const Name, Contents: string);
    // Runs the command with both and compares the output and the exit code. Arguments are
    // separated by spaces and can be in single quotes; each line is a command
    procedure Check(const Lines: string);
    // The same in a directory of the repository
    property Folder: string read FFolder write FFolder;
    property Sandbox: TSandbox read FSandbox;
  end;

implementation

uses
  Pit.Platform,
  System.Generics.Collections,
  System.SysUtils;

function Words: TArray<string>;
begin
  Result := [
    'alpha',
    'beta',
    'gamma',
    'delta',
    'eps()',
    '{x}',
    'if(a>b)',
    '日本',
    'été',
    'zeta'
  ];
end;

constructor TReader.Create(Seed: Int64; Sha256: Boolean);
begin
  inherited Create;
  FSandbox := TSandbox.Create;
  if Sha256 then
    FSandbox.UseSha256;
  FRandom := TRandom.Create(Seed);
  FFolder := 'r';
  FSandbox.WriteFile('r/.keep', '');
  FSandbox.Git('r', ['init', '-q', '.']);
end;

function TReader.Pick(const Items: TArray<string>): string;
begin
  Result := Items[FRandom.Next(Length(Items))];
end;

function TReader.Chance(Percent: Integer): Boolean;
begin
  Result := FRandom.Next(100) < Percent;
end;

procedure TReader.Git(const Args: TArray<string>);
begin
  var Output := FSandbox.Git('r', Args);
  if Output.Code <> 0 then
    raise EMismatch.Create('git ' + string.Join(' ', Args) + ': ' + Output.Error);
end;

procedure TReader.Write(const Name, Contents: string);
begin
  FSandbox.WriteFile('r/' + Name, Contents);
end;

procedure TReader.MakeHistory(Commits: Integer);
begin
  var Files: TArray<TDictionary<string, string>> := [];
  var Tips: TArray<Integer> := [];
  var Names: TArray<string> := ['a', 'b', 'd/a', 'd/b', 'e/f/g', 'with space'];
  var Stream := TStringBuilder.Create;
  var Time := 1700000000;
  var Data: TProc<string> :=
      procedure(Text: string)
      begin
        Stream.Append('data ' + Length(TEncoding.UTF8.GetBytes(Text)).ToString + #10 + Text + #10);
      end;
  var MergeChance := 10 + 20 * FRandom.Next(3);
  var BranchChance := 10 + 20 * FRandom.Next(3);
  try
    for var Mark := 1 to Commits do
    begin
      Inc(Time, StrToInt(Pick(['0', '1', '1', '5', '100', '-3'])));
      var Parents: TArray<Integer> := [];
      var Count := 1;
      if (Length(Tips) > 1) and Chance(MergeChance) then
        Count := 2 + Ord(Chance(30)) * FRandom.Next(4);
      if (Length(Tips) > 0) and not Chance(2) then
      begin
        var Rest := Copy(Tips);
        while (Length(Parents) < Count) and (Length(Rest) > 0) do
        begin
          var At := FRandom.Next(Length(Rest));
          Parents := Parents + [Rest[At]];
          Rest := Copy(Rest, 0, At) + Copy(Rest, At + 1, Length(Rest));
        end;
        var Old := 1 + FRandom.Next(Mark - 1);
        if Chance(10) and not TArray.Contains<Integer>(Parents, Old) then
          Parents[0] := Old;
      end;
      var Tree := TDictionary<string, string>.Create;
      for var Parent in Parents do
        for var Item in Files[Parent - 1] do
          if not Tree.ContainsKey(Item.Key) or Chance(50) then
            Tree.AddOrSetValue(Item.Key, Item.Value);
      if (Length(Parents) < 2) or Chance(20) then
        for var I := 1 to FRandom.Next(3) + Ord(Length(Parents) = 0) do
        begin
          var Name := Pick(Names);
          var Text := '';
          if Tree.TryGetValue(Name, Text) and Chance(15) then
            Tree.Remove(Name)
          else if Text = '' then
            Tree.AddOrSetValue(Name, SomeText)
          else
            Tree.AddOrSetValue(Name, Changed(Text));
        end;
      Files := Files + [Tree];
      if Length(Parents) = 0 then
        Stream.Append('reset refs/heads/x'#10#10);
      Stream.Append('commit refs/heads/x'#10'mark :' + Mark.ToString + #10);
      Stream.Append(
        'author ' + Pick(['Ann <a@x>', 'Bob <b@x>', '太郎 <t@x>']) + ' ' +
            (Time + FRandom.Next(3) * 50 - 50).ToString + ' +0900'#10
      );
      Stream.Append('committer C <c@x> ' + Time.ToString + ' +0000'#10);
      var Text := 'c' + Mark.ToString + ' ' + Pick(Words);
      if Chance(40) then
        Text := Text + #10#10'body line'#10'second ' + Pick(Words) + #10;
      if Chance(10) then
        Text := Text + #10'Signed-off-by: Ann <a@x>'#10;
      Data(Text);
      for var I := 0 to High(Parents) do
        if I = 0 then
          Stream.Append('from :' + Parents[I].ToString + #10)
        else
          Stream.Append('merge :' + Parents[I].ToString + #10);
      Stream.Append('deleteall'#10);
      for var Item in Tree do
      begin
        Stream.Append('M 100644 inline ' + Item.Key.Replace('with space', '"with space"') + #10);
        Data(Item.Value);
      end;
      Stream.Append(#10);
      var Kept: TArray<Integer> := [];
      for var Tip in Tips do
        if not TArray.Contains<Integer>(Parents, Tip) or Chance(BranchChance) then
          Kept := Kept + [Tip];
      Tips := Kept + [Mark];
    end;
    Stream.Append('reset refs/heads/main'#10'from :' + Tips[High(Tips)].ToString + #10#10);
    for var I := 0 to 2 do
      Stream.Append(
        'reset refs/heads/b' + I.ToString + #10'from :' +
            Tips[FRandom.Next(Length(Tips))].ToString + #10#10
      );
    for var I := 0 to High(Tips) do
      Stream.Append(
        'reset refs/remotes/o/t' + I.ToString + #10'from :' + Tips[I].ToString + #10#10
      );
    for var I := 0 to 1 do
      Stream.Append(
        'reset refs/tags/v' + I.ToString + #10'from :' +
            (1 + FRandom.Next(Commits)).ToString + #10#10
      );
    var Output := FSandbox.Git('r', ['fast-import', '--quiet', '--force'], Stream.ToString);
    if Output.Code <> 0 then
      raise EMismatch.Create(Output.Error);
    Git(['update-ref', '-d', 'refs/heads/x']);
    Git(['reset', '-q', '--hard']);
  finally
    Stream.Free;
    for var Tree in Files do
      Tree.Free;
  end;
end;

function TReader.SomeLine: string;
begin
  case FRandom.Next(10) of
    0, 1: Exit('');
    2: Exit('def ' + Pick(Words));
    3: Exit('}');
  end;
  Result := Pick(['', '  ', #9, '    ', '        ', ' '#9]);
  for var I := 0 to FRandom.Next(4) do
    Result := Result + Pick(Words) + Pick([' ', '  ', #9, '']);
  if Chance(12) then
    Result := Result + #13;
end;

function TReader.SomeText: string;
begin
  Result := '';
  for var I := 0 to 2 + FRandom.Next(25) do
    Result := Result + SomeLine + #10;
end;

function TReader.Changed(const Text: string): string;
begin
  var Lines := Text.Split([#10]);
  if Text.EndsWith(#10) then
    SetLength(Lines, High(Lines));
  for var Step := 0 to FRandom.Next(4) do
  begin
    var At := FRandom.Next(Length(Lines) + 1);
    case FRandom.Next(8) of
      0, 1: Lines := Copy(Lines, 0, At) + [''] + Copy(Lines, At, Length(Lines));
      2, 3: Lines := Copy(Lines, 0, At) + [SomeLine] + Copy(Lines, At, Length(Lines));
      4: Lines := Copy(Lines, 0, At) + Copy(Lines, At + 1, Length(Lines));
    else
      if At < Length(Lines) then
        case FRandom.Next(4) of
          0: Lines[At] := Lines[At] + Pick([' ', #13, #9]);
          1: Lines[At] := Lines[At].Replace(' ', '  ');
          2: Lines[At] := Lines[At].Trim;
        else
          Lines[At] := Lines[At] + ' ' + Pick(Words);
        end;
    end;
  end;
  Result := string.Join(#10, Lines);
  if (Result <> '') and Chance(85) then
    Result := Result + #10;
end;

procedure TReader.MakeChanges;
begin
  var Names: TArray<string> := [
    'f1',
    'f2.c',
    'sub/f3',
    'sub/deep/f4',
    'name with space',
    '日本語.txt',
    'f7',
    'f8'
  ];
  var Texts := TDictionary<string, string>.Create;
  try
    for var Name in Names do
    begin
      Texts.Add(Name, SomeText);
      Write(Name, Texts[Name]);
    end;
    FSandbox.WriteBytes('r/bin', [0, 1, 2, 3, 200, 201, 0, 7]);
    var Change: TProc<Integer> :=
        procedure(Percent: Integer)
        begin
          for var Name in Names do
            if Chance(Percent) then
            begin
              Texts[Name] := Changed(Texts[Name]);
              Write(Name, Texts[Name]);
            end;
        end;
    Git(['add', '.']);
    FSandbox.Tick(10);
    Git(['commit', '-q', '-m', 'one']);
    Change(60);
    FSandbox.WriteBytes('r/bin', [0, 1, 2, 3, 200, 9, 9, 0, 7]);
    Git(['add', '.']);
    FSandbox.Tick(10);
    Git(['commit', '-q', '-m', 'two']);
    Change(40);
    if Chance(50) then
      Git(['mv', 'f7', 'f7new']);
    if Chance(50) then
      Write('sub/f8copy', Texts['f8']);
    if Chance(30) then
      Git(['update-index', '--chmod=+x', 'f1']);
    Git(['add', '.']);
    for var Name in Names do
      if (Name <> 'f7') and Chance(40) then
      begin
        Texts[Name] := Changed(Texts[Name]);
        Write(Name, Texts[Name]);
      end;
    if Chance(30) then
      FSandbox.WriteBytes('r/bin', [0, 255, 254]);
  finally
    Texts.Free;
  end;
end;

// The outputs from shortly before the first line that is not the same
function Difference(const Expected, Actual: TRunResult): string;
begin
  var Old := Expected.Output.Split([#10]);
  var New := Actual.Output.Split([#10]);
  var At := 0;
  while (At < Length(Old)) and (At < Length(New)) and (Old[At] = New[At]) do
    Inc(At);
  if At > 3 then
    Dec(At, 3)
  else
    At := 0;
  Result := Format(
    '--- git (%d) %s'#10'%s'#10'--- pit (%d) %s'#10'%s'#10'---',
    [
      Expected.Code,
      Expected.Error.Trim,
      string.Join(#10, Copy(Old, At, 10)),
      Actual.Code,
      Actual.Error.Trim,
      string.Join(#10, Copy(New, At, 10))
    ]
  );
end;

function WithoutColors(const Text: string): string;
begin
  var Parts := Text.Split([#27'[']);
  Result := Parts[0];
  for var I := 1 to High(Parts) do
    Result := Result + Parts[I].Substring(Parts[I].IndexOf('m') + 1);
end;

procedure TReader.Check(const Lines: string);
begin
  for var Source in Lines.Split([#10]) do
  begin
    var Line := Source.Trim;
    // Which of two names of equal age git takes depends on `qsort`, and only that of macOS
    // changes the order of equal items
    if IsMacOS then
      Line := Line.Replace('name-rev main~1', 'name-rev --refs=refs/heads/main main~1');
    if (Line = '') or Line.StartsWith('#') then
      Continue;
    var Args: TArray<string> := [];
    var Parts := Line.Split(['''']);
    for var I := 0 to High(Parts) do
      if Odd(I) then
        Args[High(Args)] := Args[High(Args)] + Parts[I]
      else
      begin
        var Pieces := Parts[I].Split([' ']);
        for var J := 0 to High(Pieces) do
          if (J = 0) and (Length(Args) > 0) then
            Args[High(Args)] := Args[High(Args)] + Pieces[J]
          else
            Args := Args + [Pieces[J]];
      end;
    var Used: TArray<string> := [];
    for var Arg in Args do
      if Arg <> '' then
        Used := Used + [Arg];
    // git can color the line of an octopus merge although it was not asked for colors
    var Expected := FSandbox.Git(FFolder, Used);
    if Line.Contains('--graph') and not Line.Contains('color') then
      Expected.Output := WithoutColors(Expected.Output);
    var Actual := FSandbox.Pit(FFolder, Used);
    if (Expected.Output <> Actual.Output) or (Expected.Code <> Actual.Code) then
      raise EMismatch.Create(Line + #10 + Difference(Expected, Actual));
  end;
end;

end.
