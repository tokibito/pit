program MakeHistory;

// Writes a history for `git fast-import`: puy run bench/make_history.pas -- COMMITS FILES > stream

uses
  Puy.CommandLine,
  Puy.Console,
  Puy.Random,
  System.SysUtils;

function PathOf(Number: Integer): string;
begin
  Result := Format('src/part%d/unit%d/file%d.txt', [Number mod 10, Number div 10 mod 10, Number]);
end;

begin
  var Args := TCommandLine.Arguments;
  var Commits := StrToInt(Args[0]);
  var Files := StrToInt(Args[1]);
  var Random := TRandom.Create(1);
  var Lines: TArray<TArray<string>>;
  SetLength(Lines, Files);
  var Emit: TProc<string> :=
      procedure(Text: string)
      begin
        var Bytes := TEncoding.UTF8.GetBytes(Text);
        TConsole.Output.WriteBuffer(Bytes, 0, Length(Bytes));
      end;
  for var Number := 1 to Commits do
  begin
    var Message := Format('Change %d', [Number]);
    var Text := 'commit refs/heads/main'#10'committer Bench <bench@example.com> ' +
        (1600000000 + Number * 60).ToString + ' +0000'#10'data ' + Length(Message).ToString + #10 +
        Message + #10;
    // The first commit has all files, the others change one to three
    var Count := Random.Next(1, 4);
    if Number = 1 then
      Count := Files;
    for var I := 0 to Count - 1 do
    begin
      var At := I;
      if Number > 1 then
        At := Random.Next(Files);
      if Lines[At] = nil then
      begin
        SetLength(Lines[At], Random.Next(20, 120));
        for var L := 0 to High(Lines[At]) do
          Lines[At][L] := 'line ' + Random.Next(1000000).ToString + ' of some text';
      end
      else
        Lines[At][Random.Next(Length(Lines[At]))] := 'changed in ' + Number.ToString;
      var Contents := string.Join(#10, Lines[At]) + #10;
      Text := Text + 'M 100644 inline ' + PathOf(At) + #10'data ' + Length(Contents).ToString +
          #10 +
          Contents + #10;
    end;
    Emit(Text + #10);
  end;
end.
