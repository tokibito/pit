unit Pit.Twin;

// Two directories in which git and pit do the same, for work with several repositories and work
// trees. Unlike TPair it reads what is left behind itself, and compares every file but the ones
// whose contents may differ.

interface

uses
  Pit.Harness,
  System.SysUtils;

type
  TTwin = class(TRefObject)
  private
    FSandbox: TSandbox;
    FDirectory: string;
    FHistory: TArray<string>;
    procedure Fail(const Message: string);
    function Contents(const Side: string): string;
  public
    constructor Create;
    // Lines as in TPair.Script, in the directory that `cd` has gone to:
    //   git ARGUMENTS     both programs, with the same exit code, output and files
    //   git? ARGUMENTS    without comparing the output
    //   cd PATH           from the top, which `cd` alone goes to
    //   write PATH TEXT, append PATH TEXT, rm PATH, mkdir PATH, mv PATH PATH
    // `@` stands for the directory of the side.
    procedure Script(const Text: string);
    property Sandbox: TSandbox read FSandbox;
  end;

implementation

uses
  System.Generics.Collections,
  System.IOUtils;

const
  Sides: array[0..1] of string = ('g', 'p');

constructor TTwin.Create;
begin
  inherited Create;
  FSandbox := TSandbox.Create;
  for var Side in Sides do
    TDirectory.CreateDirectory(FSandbox.PathOf(Side));
  FSandbox.WriteFile(
    'home/.gitconfig',
    FSandbox.ReadFile('home/.gitconfig') + '[protocol "file"]'#10#9'allow = always'#10
  );
end;

procedure TTwin.Fail(const Message: string);
begin
  var Text := Message + #10'--- history'#10 + string.Join(#10, FHistory);
  raise EMismatch.Create(Text);
end;

// The first lines that differ
function Difference(const Left, Right: string): string;
begin
  var A := Left.Split([#10]);
  var B := Right.Split([#10]);
  var At := 0;
  while (At < Length(A)) and (At < Length(B)) and (A[At] = B[At]) do
    Inc(At);
  Result := ' from line ' + (At + 1).ToString + #10'--- git'#10 +
      string.Join(#10, Copy(A, At, 8)) + #10'--- pit'#10 + string.Join(#10, Copy(B, At, 8));
end;

function TTwin.Contents(const Side: string): string;
begin
  Result := '';
  var Root := FSandbox.PathOf(Side);
  var Paths := TDirectory.GetFiles(Root, TSearchOption.soAllDirectories);
  for var I := 0 to High(Paths) do
    Paths[I] := Paths[I].Replace('\', '/').Substring(Length(Root) + 1);
  TArray.Sort<string>(Paths);
  for var Path in Paths do
  begin
    var Name := '/' + Path;
    var Skip := False;
    // Two of them are made by fetch and merge, which are not what this is about
    var Others: TArray<string> := [
      '/objects/',
      '/hooks/',
      '/info/',
      '/COMMIT_EDITMSG',
      '/description',
      '/FETCH_HEAD',
      '/AUTO_MERGE',
      '/reftable/'
    ];
    for var Part in Others do
      Skip := Skip or Name.Contains(Part);
    if Skip then
      Continue;
    Result := Result + Path + #10;
    if Name.EndsWith('/index') then
      Continue;
    var Text := TFile.ReadAllText(Root + '/' + Path);
    // git leaves one without references in more places
    if Name.EndsWith('/packed-refs') and (Length(Text.Trim.Split([#10])) < 2) then
    begin
      Result := Result.Substring(0, Length(Result) - Length(Path) - 1);
      Continue;
    end;
    Result := Result + Text.Replace(Root, '@') + #10;
  end;
end;

function SplitWords(const Line: string): TArray<string>;
begin
  Result := [];
  var Word := '';
  var Started := False;
  var Quoted := False;
  for var C in Line + ' ' do
    if C = '''' then
    begin
      Quoted := not Quoted;
      Started := True;
    end
    else if (C = ' ') and not Quoted then
    begin
      if Started then
        Result := Result + [Word.Replace('\n', #10).Replace('\t', #9)];
      Word := '';
      Started := False;
    end
    else
    begin
      Word := Word + C;
      Started := True;
    end;
end;

procedure TTwin.Script(const Text: string);
begin
  for var Item in Text.Split([#10]) do
  begin
    var Line := Item.Trim;
    if (Line = '') or Line.StartsWith('#') then
      Continue;
    FHistory := FHistory + [Line];
    var Words := SplitWords(Line);
    if Words[0] = 'cd' then
    begin
      FDirectory := '';
      if Length(Words) > 1 then
        FDirectory := '/' + Words[1];
      Continue;
    end;
    var Results: TArray<TRunResult> := [];
    FSandbox.Tick;
    for var Side in Sides do
    begin
      var Here := Side + FDirectory;
      var Args := Copy(Words, 1, Length(Words));
      for var I := 0 to High(Args) do
        Args[I] := Args[I].Replace('@', FSandbox.PathOf(Side));
      case Words[0] of
        'git', 'git?':
          if Side = 'g' then
            Results := Results + [FSandbox.Git(Here, Args)]
          else
            Results := Results + [FSandbox.Pit(Here, Args)];
        'write': FSandbox.WriteFile(Here + '/' + Args[0], Args[1]);
        'append':
          FSandbox.WriteFile(
            Here + '/' + Args[0],
            FSandbox.ReadFile(Here + '/' + Args[0]) + Args[1]
          );
        'rm':
          if DirectoryExists(FSandbox.PathOf(Here + '/' + Args[0])) then
            TDirectory.Delete(FSandbox.PathOf(Here + '/' + Args[0]), True)
          else
            TFile.Delete(FSandbox.PathOf(Here + '/' + Args[0]));
        'mkdir': TDirectory.CreateDirectory(FSandbox.PathOf(Here + '/' + Args[0]));
        'mv':
          TFileSystem.Host.Rename(
            FSandbox.PathOf(Here + '/' + Args[0]),
            FSandbox.PathOf(Here + '/' + Args[1])
          );
      else
        raise Exception.Create('unknown line in a script: ' + Line);
      end;
    end;
    if Length(Results) = 0 then
      Continue;
    if Results[0].Code <> Results[1].Code then
      Fail(
        Format(
          'exit code of `%s`: git %d, pit %d'#10'--- git'#10'%s%s'#10'--- pit'#10'%s%s',
          [
            Line,
            Results[0].Code,
            Results[1].Code,
            Results[0].Output,
            Results[0].Error,
            Results[1].Output,
            Results[1].Error
          ]
        )
      );
    var Left := Results[0].Output.Replace(FSandbox.PathOf('g'), '@');
    var Right := Results[1].Output.Replace(FSandbox.PathOf('p'), '@');
    if (Words[0] = 'git') and (Left <> Right) then
      Fail('output of `' + Line + '` differs' + Difference(Left, Right) + #10 + Results[1].Error);
    Left := Contents('g');
    Right := Contents('p');
    if Left <> Right then
      Fail('files after `' + Line + '` differ' + Difference(Left, Right));
  end;
end;

end.
