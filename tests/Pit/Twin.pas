unit Pit.Twin;

// Runs a script twice, with git in one directory and with pit in another, and compares what both
// print and what they leave. For the commands that work with several repositories.

interface

uses
  Pit.Harness;

type
  TTwin = class(TRefObject)
  private
    FBox: TSandbox;
    // The directory in which commands run, from the root of a side
    FFolder: string;
    FHistory: TArray<string>;
    FVariables: TArray<string>;
    procedure Fail(const Message: string);
    function Expand(const Text, Side: string): string;
    // Without what is different for a reason: the directory of the side
    function Plain(const Text, Side: string): string;
    procedure Compare(const What, Left, Right: string);
    procedure RunBoth(const Words: TArray<string>; IsExact: Boolean);
    procedure OnlyGit(const Words: TArray<string>);
    procedure Commit(const Folder, Text: string);
    procedure CheckState(const Folder: string);
    procedure ChangeFile(const Verb, Folder: string; const Args: TArray<string>);
    procedure RunAndLook(const Words: TArray<string>; IsExact: Boolean);
    // All files of a side whose contents have to be the same
    function Contents(const Side: string): string;
  public
    constructor Create;
    // `$NAME` in a script, the same for both sides or with `$ROOT`
    procedure Define(const Name, Value: string);
    // Each line is one of
    //   x ARGUMENTS         git and pit, which must agree on the output and the exit code
    //   x? ARGUMENTS        only on the exit code being 0 or not
    //   pit ARGUMENTS       git and pit, which must agree on the exit code, the output without the
    //                       messages, and all files that they leave
    //   pit? ARGUMENTS      as pit, without the output
    //   git ARGUMENTS       git on both sides, to prepare something
    //   cd FOLDER           from the root of the side
    //   commit FOLDER TEXT  a commit that changes files
    //   write PATH TEXT     with \n and \t for line breaks and tabs
    //   append PATH TEXT
    //   rm PATH             a file or a directory
    //   mkdir PATH
    //   mv PATH PATH
    //   state FOLDER        compares references, configuration, index, logs and objects
    //   env NAME=VALUE
    // `$ROOT` is the directory of the side. Arguments can be in single quotes.
    procedure Run(const Script: string);
    property Box: TSandbox read FBox;
  end;

implementation

uses
  Puy.Process,
  System.Generics.Collections,
  System.IOUtils,
  System.SysUtils;

const
  Sides: array[0..1] of string = ('g', 'p');

constructor TTwin.Create;
begin
  inherited Create;
  FBox := TSandbox.Create;
  for var Side in Sides do
    TDirectory.CreateDirectory(FBox.PathOf(Side));
  // Submodules may come from a directory
  FBox.WriteFile(
    'home/.gitconfig',
    FBox.ReadFile('home/.gitconfig') + '[protocol "file"]'#10#9'allow = always'#10
  );
end;

procedure TTwin.Fail(const Message: string);
begin
  raise EMismatch.Create(Message + #10'--- history'#10 + string.Join(#10, FHistory));
end;

procedure TTwin.Define(const Name, Value: string);
begin
  FVariables := FVariables + ['$' + Name, Value];
end;

function TTwin.Expand(const Text, Side: string): string;
begin
  Result := Text;
  for var I := 0 to Length(FVariables) div 2 - 1 do
    Result := Result.Replace(FVariables[2 * I], FVariables[2 * I + 1]);
  Result := Result.Replace('$ROOT', FBox.PathOf(Side));
end;

function TTwin.Plain(const Text, Side: string): string;
begin
  Result := '';
  for var Line in Text.Replace(FBox.PathOf(Side), 'ROOT').Split([#10]) do
  begin
    // The text of git about its own arguments is longer
    if Line.StartsWith('usage: ') or Line.StartsWith('error: usage: ') then
      Break;
    // git tells about the end of its helper processes
    if Line.StartsWith('fatal: the remote end hung up unexpectedly') then
      Continue;
    if Line <> '' then
      Result := Result + Line + #10;
  end;
  Result := WithoutAdvice(Result);
end;

procedure TTwin.Compare(const What, Left, Right: string);
begin
  if Left = Right then
    Exit;
  var A := Left.Split([#10]);
  var B := Right.Split([#10]);
  var At := 0;
  while (At < Length(A)) and (At < Length(B)) and (A[At] = B[At]) do
    Inc(At);
  Fail(
    What + ' differs from line ' + (At + 1).ToString + #10'--- git'#10 +
        string.Join(#10, Copy(A, At, 12)) + #10'--- pit'#10 + string.Join(#10, Copy(B, At, 12))
  );
end;

function SplitWords(const Line: string): TArray<string>;
begin
  Result := [];
  var Word := '';
  var HasWord := False;
  var IsQuoted := False;
  for var C in Line do
    if C = '''' then
    begin
      IsQuoted := not IsQuoted;
      HasWord := True;
    end
    else if (C = ' ') and not IsQuoted then
    begin
      if HasWord then
        Result := Result + [Word];
      Word := '';
      HasWord := False;
    end
    else
    begin
      Word := Word + C;
      HasWord := True;
    end;
  if HasWord then
    Result := Result + [Word];
end;

function Unescape(const Text: string): string;
begin
  Result := Text.Replace('\n', #10).Replace('\t', #9);
end;

procedure TTwin.RunBoth(const Words: TArray<string>; IsExact: Boolean);
begin
  FBox.Tick(10);
  var Texts: TArray<string> := ['', ''];
  var Codes: TArray<Integer> := [0, 0];
  for var I := 0 to 1 do
  begin
    var Side := Sides[I];
    var Args: TArray<string> := [];
    for var Word in Words do
      Args := Args + [Expand(Word, Side)];
    var Outcome: TRunResult;
    if I = 0 then
      Outcome := FBox.Git(Side + FFolder, Args)
    else
      Outcome := FBox.Pit(Side + FFolder, Args);
    Codes[I] := Outcome.Code;
    Texts[I] := Plain(Outcome.Error, Side) + '---'#10 + Plain(Outcome.Output, Side);
  end;
  var Line := string.Join(' ', Words);
  if IsExact then
  begin
    if Codes[0] <> Codes[1] then
      Fail(
        Format(
          'exit code of `%s`: git %d, pit %d'#10'--- git'#10'%s--- pit'#10'%s',
          [Line, Codes[0], Codes[1], Texts[0], Texts[1]]
        )
      );
    Compare('output of `' + Line + '`', Texts[0], Texts[1]);
  end
  else if (Codes[0] = 0) <> (Codes[1] = 0) then
    Fail(
      Format(
        'success of `%s`: git %d, pit %d'#10'--- git'#10'%s--- pit'#10'%s',
        [Line, Codes[0], Codes[1], Texts[0], Texts[1]]
      )
    );
end;

procedure TTwin.OnlyGit(const Words: TArray<string>);
begin
  FBox.Tick(10);
  for var Side in Sides do
  begin
    var Args: TArray<string> := [];
    for var Word in Words do
      Args := Args + [Expand(Word, Side)];
    FBox.Git(Side + FFolder, Args);
  end;
end;

procedure TTwin.Commit(const Folder, Text: string);
begin
  FBox.Tick(10);
  for var Side in Sides do
  begin
    var Base := Side + FFolder + '/' + Folder;
    var Old := '';
    if FileExists(FBox.PathOf(Base + '/file')) then
      Old := FBox.ReadFile(Base + '/file');
    FBox.WriteFile(Base + '/file', Old + Text + #10);
    FBox.WriteFile(Base + '/dir/' + Text, Text + #10);
    FBox.Git(Base, ['add', '.']);
    FBox.Git(Base, ['commit', '-q', '-m', Text]);
  end;
end;

procedure TTwin.CheckState(const Folder: string);
const
  Questions: array[0..7] of string = (
    'for-each-ref',
    'config --local --list',
    'symbolic-ref HEAD',
    'ls-files -s',
    'status --porcelain -b',
    'fsck',
    'cat-file --batch-all-objects --batch-check --unordered',
    'rev-parse --absolute-git-dir'
  );
  Names: array[0..2] of string = ('shallow', 'FETCH_HEAD', 'objects/info/alternates');
begin
  var Texts: TArray<string> := ['', ''];
  for var I := 0 to 1 do
  begin
    var Side := Sides[I];
    var Base := Side + FFolder + '/' + Folder;
    var GitDir := '';
    for var Question in Questions do
    begin
      var Outcome := FBox.Git(Base, Question.Split([' ']));
      var Lines := Outcome.Output.Split([#10]);
      if Question.StartsWith('cat-file') then
        TArray.Sort<string>(Lines);
      GitDir := Outcome.Output.Trim;
      Texts[I] := Texts[I] + '== ' + Question + #10 + string.Join(#10, Lines);
      if Question = 'fsck' then
        for var Line in Outcome.Error.Split([#10]) do
          if not Line.StartsWith('notice') then
            Texts[I] := Texts[I] + Line + #10;
    end;
    for var Name in Names do
      if FileExists(GitDir + '/' + Name) then
        Texts[I] := Texts[I] + '== ' + Name + #10 + TFile.ReadAllText(GitDir + '/' + Name);
    if DirectoryExists(GitDir + '/logs') then
    begin
      var Paths := TDirectory.GetFiles(GitDir + '/logs', TSearchOption.soAllDirectories);
      TArray.Sort<string>(Paths);
      for var Path in Paths do
        Texts[I] := Texts[I] + '== ' + Path + #10 + TFile.ReadAllText(Path);
    end;
    Texts[I] := Texts[I].Replace(FBox.PathOf(Side), 'ROOT');
  end;
  Compare('state of ' + Folder, Texts[0], Texts[1]);
end;

procedure TTwin.ChangeFile(const Verb, Folder: string; const Args: TArray<string>);
begin
  var Path := FBox.PathOf(Folder + Args[0]);
  case Verb of
    'write': FBox.WriteFile(Folder + Args[0], Unescape(Args[1]));
    'append':
      FBox.WriteFile(Folder + Args[0], FBox.ReadFile(Folder + Args[0]) + Unescape(Args[1]));
    'rm':
      if DirectoryExists(Path) then
        TDirectory.Delete(Path, True)
      else
        TFile.Delete(Path);
    'mkdir': TDirectory.CreateDirectory(Path);
    'mv': TFileSystem.Host.Rename(Path, FBox.PathOf(Folder + Args[1]));
  end;
end;

procedure TTwin.RunAndLook(const Words: TArray<string>; IsExact: Boolean);
begin
  FBox.Tick;
  var Results: TArray<TRunResult> := [];
  for var Side in Sides do
  begin
    var Args: TArray<string> := [];
    for var Word in Words do
      Args := Args + [Unescape(Expand(Word, Side))];
    if Side = 'g' then
      Results := Results + [FBox.Git(Side + FFolder, Args)]
    else
      Results := Results + [FBox.Pit(Side + FFolder, Args)];
  end;
  var Line := string.Join(' ', Words);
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
  if IsExact then
    Compare(
      'output of `' + Line + '`',
      WithoutAdvice(Results[0].Output.Replace(FBox.PathOf('g'), 'ROOT')),
      WithoutAdvice(Results[1].Output.Replace(FBox.PathOf('p'), 'ROOT'))
    );
  Compare('files after `' + Line + '`', Contents('g'), Contents('p'));
end;

function TTwin.Contents(const Side: string): string;
begin
  Result := '';
  var Root := FBox.PathOf(Side);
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
    Result := Result + Text.Replace(Root, '$ROOT') + #10;
  end;
end;

procedure TTwin.Run(const Script: string);
begin
  for var Item in Script.Split([#10]) do
  begin
    var Line := Item.Trim;
    if (Line = '') or Line.StartsWith('#') then
      Continue;
    FHistory := FHistory + [Line];
    var Words := SplitWords(Line);
    var Rest := Copy(Words, 1, Length(Words));
    case Words[0] of
      'x': RunBoth(Rest, True);
      'x?': RunBoth(Rest, False);
      'git': OnlyGit(Rest);
      'cd': FFolder := IfThen(Rest[0] = '.', '', '/' + Rest[0]);
      'commit': Commit(Rest[0], Rest[1]);
      'pit': RunAndLook(Rest, True);
      'pit?': RunAndLook(Rest, False);
      'write', 'append', 'rm', 'mkdir', 'mv':
        for var Side in Sides do
          ChangeFile(Words[0], Side + FFolder + '/', Rest);
      'state': CheckState(Rest[0]);
      'env':
      begin
        var Equal := Rest[0].IndexOf('=');
        FBox.SetVariable(Rest[0].Substring(0, Equal), Expand(Rest[0].Substring(Equal + 1), 'g'));
      end;
    else
      Fail('unknown line: ' + Line);
    end;
  end;
end;

end.
