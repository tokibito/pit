unit Pit.Drivers;

// How the attributes `diff`, `merge`, `whitespace` and `conflict-marker-size` treat files.

interface

uses
  Pit.Base,
  Pit.Diff,
  Pit.Oid,
  Pit.Repo,
  System.SysUtils;

type
  TContentKind = (
    // As the contents look
    Guess,
    Text,
    Binary
  );

  TDiffDriver = record
    // The name in the configuration, or empty
    Name: string;
    Kind: TContentKind;
    // Shows the differences instead of git
    Command: string;
    // Makes readable text of the contents
    TextConv: string;
    CacheTextConv: Boolean;
    // For --word-diff
    WordRegex: string;
    Algorithm: string;
    // Finds the heading of a hunk; nil for the usual one
    Heading: THeadingFinder;
    function IsBinary(const Data: TBytes): Boolean;
  end;

function DiffDriverOf(const Repo: TRepo; const Path: string): TDiffDriver;
// The contents as they are shown: what the program of the driver makes of them, or the contents
// themselves when it has none. Id is the name of the blob or zero.
function ConvertToText(
  const Repo: TRepo;
  const Driver: TDiffDriver;
  const Data: TBytes;
  const Id: TOid
): TBytes;
// Runs the command of a driver, or the one of GIT_EXTERNAL_DIFF. An Id of zero is a file of the
// work tree
procedure RunExternalDiff(
  const Repo: TRepo;
  const Command, Path: string;
  const OldData, NewData: TBytes;
  const OldId, NewId: TOid;
  OldMode, NewMode, Total: Integer
);

// The rules of core.whitespace and the attribute, as in the configuration
function WhitespaceRulesOf(const Repo: TRepo; const Path: string): string;

// Lets the merges of this process follow the attributes of the repository
procedure AttachMergeDrivers(const Repo: TRepo);

implementation

uses
  Pit.Attributes,
  Pit.Config,
  Pit.Convert,
  Pit.Files,
  Pit.Merge,
  Pit.Objects,
  Pit.Output,
  Pit.Pack,
  Pit.Platform,
  Puy.OS,
  Puy.Process,
  System.Generics.Collections,
  System.RegularExpressions;

{ Headings }

// A basic regular expression as an extended one
function ExtendRegex(const Text: string): string;
begin
  Result := '';
  var I := 1;
  while I <= Length(Text) do
  begin
    var C := Text[I];
    if (C = '\') and (I < Length(Text)) then
    begin
      Inc(I);
      if CharInSet(Text[I], ['(', ')', '{', '}', '|', '+', '?']) then
        Result := Result + Text[I]
      else
        Result := Result + '\' + Text[I];
    end
    else if CharInSet(C, ['(', ')', '{', '}', '|', '+', '?']) then
      Result := Result + '\' + C
    else
      Result := Result + C;
    Inc(I);
  end;
end;

type
  THeadingRule = record
    Regex: TRegEx;
    // Lines that match are no headings
    Negated: Boolean;
  end;

// One expression in each line, of which the first that matches decides
function MakeFinder(const Patterns: string; IgnoreCase: Boolean = False): THeadingFinder;
begin
  var Rules: TArray<THeadingRule> := [];
  var Options: TRegExOptions := [];
  if IgnoreCase then
    Options := [TRegExOption.roIgnoreCase];
  for var Line in Patterns.Split([NewLine]) do
  begin
    if Line = '' then
      Continue;
    var Rule := Default(THeadingRule);
    var Text := Line;
    if Text.StartsWith('!') then
    begin
      Rule.Negated := True;
      Text := Text.Substring(1);
    end;
    try
      Rule.Regex := TRegEx.Create(Text, Options);
    except
      on Exception do
        raise EPit.CreateFmt('Invalid regexp to look for hunk headers: %s', [Text]);
    end;
    Rules := Rules + [Rule];
  end;
  Result :=
      function(const Line: string; out Text: string): Boolean
      begin
        Text := '';
        for var Rule in Rules do
        begin
          var Found := Rule.Regex.Match(Line);
          if not Found.Success then
            Continue;
          if Rule.Negated then
            Exit(False);
          Text := Found.Value;
          if (Found.Groups.Count > 1) and Found.Groups[1].Success then
            Text := Found.Groups[1].Value;
          Exit(True);
        end;
        Result := False;
      end;
end;

// The drivers that need no configuration. git does not document the expressions: these follow the
// grammar of the languages, checked against what git shows for the declarations in
// tests/Pit/Drivers_test.pas.
function BuiltInHeading(const Name: string; out IgnoreCase: Boolean): string;
const
  Control = '!^\s*(?:if|else|for|foreach|while|do|switch|return|throw|catch|new|using)\b'#10;
begin
  IgnoreCase := (Name = 'ada') or (Name = 'css') or (Name = 'fortran') or (Name = 'fountain') or
      (Name = 'html');
  Result := '';
  case Name of
    'ada':
      Result := '!\bis\s+new\b'#10 +
          '!\brenames\b'#10 +
          '^\s*((?:procedure|function|package|protected|task)\b.*)$';
    'bash':
      Result := '^\s*(\w+\s*\(\s*\))'#10 +
          '^\s*(function\s+\w+\s*(?:\(\s*\)\s*)?[{(\[].*)$';
    'bibtex':
      Result := '^\s*(@\w+\s*\{?\s*[^\s,{}]*)';
    'cpp':
      Result := '!^\s*\w+:\s*(?:$|//|/\*)'#10 +
          '^((?:::\s*)?[A-Za-z_].*)$';
    'csharp':
      Result := Control +
          '^\s*((?:\w+\s+)*(?:class|interface|struct|enum|record)\s.*)$'#10 +
          '^\s*(namespace\s.*)$'#10 +
          '^\s*((?:[\w.<>\[\]]+\s+)+[\w.<>]+\s*\(.*\))\s*$'#10 +
          '^\s*((?:(?:public|private|protected|internal|static|virtual|override|sealed|ab' +
          'stract)\s+)+[\w.<>\[\]]+\s+\w+)\s*$';
    'css':
      Result := '![:;]\s*$'#10 +
          '^([.#@:\[]?\w.*)$';
    'dts':
      Result := '![;=]'#10 +
          '^\s*((?:/\s*\{|&?[A-Za-z_]).*)$';
    'elixir':
      Result := '^\s*((?:def|defp|defmodule|defmacro|defimpl|defprotocol|test)\s.*)$';
    'fortran':
      Result := '!^[c*]'#10 +
          '!^\s*!'#10 +
          '!^\s*module\s+procedure\b'#10 +
          '^\s*((?:[\w()*]+\s+)*(?:program|module|subroutine|function|block\s+data)\s+\w.' +
          '*)$';
    'fountain':
      Result := '^((?:\.[^.]|(?:int|ext|est|i/e)[./ ]).*)$';
    'golang':
      Result := '^\s*(func.*)$'#10 +
          '^\s*(type\s.*(?:struct|interface)\s*\{?)';
    'html':
      Result := '^\s*(<h[1-6](?:\s.*)?>.*)$';
    'java':
      Result := '!^\s*(?:if|for|while|do|switch|return|throw|catch|new)\b'#10 +
          '^\s*((?:[\w-]+\s+)*(?:class|interface|enum|record)\s.*)$'#10 +
          '^\s*((?:[\w.<>\[\],?&]+\s+)+\w+\s*\([^;]*)$';
    'kotlin':
      Result := '^\s*((?:\w+\s+)*(?:fun|class|interface)\s.*)$';
    'markdown':
      Result := '^( {0,3}#{1,6}\s.*)$';
    'matlab':
      Result := '^\s*((?:function|classdef)\s.*)$'#10 +
          '^((?:%%%?|##)\s.*)$';
    'objc':
      Result := Control +
          '^\s*([-+]\s*\([^)]*\)\s*\w.*)$'#10 +
          '^(@(?:interface|implementation|protocol)\s.*)$'#10 +
          '^\s*((?:\w+\s+)+\w+\s*\([^;]*)$';
    'pascal':
      Result := '^((?:(?:class\s+)?(?:procedure|function)|constructor|destructor|interface|impl' +
          'ementation|initialization|finalization).*)$'#10 +
          '^(.*=\s*(?:class|record)\b.*)$';
    'perl':
      Result := '^package\s.*'#10 +
          '^sub\s+[\w:'']+\s*(\([^)]*\))?\s*(?::[^;#{]*)?\{?\s*(?:#.*)?$'#10 +
          '^(BEGIN|END|INIT|CHECK|UNITCHECK|AUTOLOAD|DESTROY)\s*\{?\s*(?:#.*)?$'#10 +
          '^=head\d\s.*';
    'php':
      Result := '^\s*((?:(?:public|protected|private|static|abstract|final)\s+)*function.*)$'#10 +
          '^\s*((?:(?:final|abstract)\s+)?(?:class|interface|trait|enum).*)$';
    'python':
      Result := '^\s*((?:class|def|async\s+def)\s.*)$';
    'ruby':
      Result := '^\s*((?:class|module|def)\s.*)$';
    'rust':
      Result := '^\s*((?:pub(?:\([^)]*\))?\s+)?(?:(?:async|const|unsafe|extern\s+"[^"]*")\s+)?(' +
          '?:struct|enum|union|mod|trait|fn|impl|macro_rules!)[<\s][^;]*)$';
    'scheme':
      Result := '^\s*(\((?:define|def(?:struct|method|record)?|(?:library|module|struct|class)\' +
          '*?)[\s-].*)$';
    'tex':
      Result := '^(\\(?:part|chapter|(?:sub)*section)\*?\{.*)$';
  end;
end;

{ Drivers for differences }

var
  // Those that were looked up, by the repository and the name
  Known: TDictionary<string, TDiffDriver>;

function TDiffDriver.IsBinary(const Data: TBytes): Boolean;
begin
  case Kind of
    TContentKind.Text: Result := False;
    TContentKind.Binary: Result := True;
  else
    Result := Pit.Diff.IsBinary(Data);
  end;
end;

function DiffDriverOf(const Repo: TRepo; const Path: string): TDiffDriver;
begin
  Result := Default(TDiffDriver);
  var Item := AttributesOf(Repo).Get(Path, 'diff');
  case Item.State of
    TAttributeState.IsSet:
    begin
      Result.Kind := TContentKind.Text;
      Exit;
    end;
    TAttributeState.IsUnset:
    begin
      Result.Kind := TContentKind.Binary;
      Exit;
    end;
    // The driver `default` is for all other files
    TAttributeState.Unspecified: Result.Name := 'default';
  else
    Result.Name := Item.Value;
  end;
  var Key := Repo.GitDir + #0 + Result.Name;
  var Old: TDiffDriver;
  if Known.TryGetValue(Key, Old) then
    Exit(Old);
  var Prefix := 'diff.' + Result.Name + '.';
  var Config := Repo.Config;
  Result.Command := Config.Get(Prefix + 'command');
  Result.TextConv := Config.Get(Prefix + 'textconv');
  Result.CacheTextConv := Config.GetBool(Prefix + 'cachetextconv', False);
  Result.WordRegex := Config.Get(Prefix + 'wordregex');
  Result.Algorithm := Config.Get(Prefix + 'algorithm');
  var Flag: Boolean;
  if ParseConfigBool(Config.Get(Prefix + 'binary', 'auto'), Flag) then
    if Flag then
      Result.Kind := TContentKind.Binary
    else
      Result.Kind := TContentKind.Text;
  // The later one of the two counts
  var Pattern := '';
  for var Entry in Config.Entries do
    if Entry.Key = Prefix + 'xfuncname' then
      Pattern := Entry.Value
    else if Entry.Key = Prefix + 'funcname' then
      Pattern := ExtendRegex(Entry.Value);
  var IgnoreCase := False;
  if Pattern = '' then
    Pattern := BuiltInHeading(Result.Name, IgnoreCase);
  if Pattern <> '' then
    Result.Heading := MakeFinder(Pattern, IgnoreCase);
  Known.Add(Key, Result);
end;

var
  TempCount: Integer;
  ExternalCount: Integer;

// A file with the contents that has the name of the path at its end
function TempFileFor(const Path: string; const Data: TBytes): string;
begin
  Inc(TempCount);
  var Folder := TempDirectory + '/pit-blob-' + GetProcessId.ToString + '-' + TempCount.ToString;
  MakeDirectories(Folder);
  Result := Folder + '/' + NameOf(Path);
  WriteNewFile(Result, Data);
end;

procedure RemoveTempFile(const Path: string);
begin
  RemoveTree(ParentOf(Path));
end;

function RunTextConv(const Repo: TRepo; const Line: string; const Data: TBytes): TBytes;
begin
  var Temp := TempFileFor('blob', Data);
  try
    FlushOutput;
    var Command := ShellCommand(Line, [Temp]);
    if Repo.WorkTree <> '' then
      Command.Dir(Repo.WorkTree);
    var Output := Command.Stdin(TStdio.Null).Stderr(TStdio.Inherit).Output(False);
    if not Output.Status.Success then
      raise EPit.Create('unable to read files to diff');
    Result := Output.Stdout;
  finally
    RemoveTempFile(Temp);
  end;
end;

// Notes for textconv caches: the text of a blob is the note of the blob
function CacheName(const Driver: TDiffDriver): string;
begin
  Result := 'refs/notes/textconv/' + Driver.Name;
end;

function FindCached(
  const Repo: TRepo;
  const Driver: TDiffDriver;
  const Id: TOid;
  out Text: TBytes
): Boolean;
begin
  Text := [];
  Result := False;
  var Commit: TOid;
  if not Repo.Refs.TryRead(CacheName(Driver), Commit) then
    Exit;
  var Notes := Repo.Objects.ReadCommit(Commit);
  // A cache of another command does not count
  if Chomp(Notes.Message) <> Driver.TextConv then
    Exit;
  var Rest := Id.ToHex;
  var Tree := Notes.Tree;
  while True do
  begin
    var Below := TOid.Zero;
    for var Entry in Repo.Objects.ReadTree(Tree) do
      if Entry.Name = Rest then
      begin
        Text := Repo.Objects.ReadBlob(Entry.Id);
        Exit(True);
      end
      else if Entry.IsTree and Rest.StartsWith(Entry.Name) then
      begin
        Below := Entry.Id;
        Rest := Rest.Substring(Length(Entry.Name));
        Break;
      end;
    if Below.IsZero then
      Exit(False);
    Tree := Below;
  end;
end;

function ConvertToText(
  const Repo: TRepo;
  const Driver: TDiffDriver;
  const Data: TBytes;
  const Id: TOid
): TBytes;
begin
  if Driver.TextConv = '' then
    Exit(Data);
  // Caches are read, but only git writes them
  if Driver.CacheTextConv and not Id.IsZero and FindCached(Repo, Driver, Id, Result) then
    Exit;
  Result := RunTextConv(Repo, Driver.TextConv, Data);
end;

procedure RunExternalDiff(
  const Repo: TRepo;
  const Command, Path: string;
  const OldData, NewData: TBytes;
  const OldId, NewId: TOid;
  OldMode, NewMode, Total: Integer
);
begin
  Inc(ExternalCount);
  var Temps: TArray<string> := [];
  var Side: TFunc<Integer, TBytes, TOid, TArray<string>> :=
      function(Mode: Integer; Data: TBytes; Id: TOid): TArray<string>
      begin
        if Mode = 0 then
          Exit(['/dev/null', '.', '.']);
        // The file itself when it is as the contents that are compared
        if Id.IsZero and FileExists(Repo.FullPath(Path)) then
          Exit([Path, Id.ToHex, IntToOctal(Mode)]);
        var Temp := TempFileFor(Path, Data);
        Temps := Temps + [Temp];
        Result := [Temp, Id.ToHex, IntToOctal(Mode)];
      end;
  try
    var Args: TArray<string> := [Path] + Side(OldMode, OldData, OldId) +
        Side(NewMode, NewData, NewId);
    FlushOutput;
    var Process := ShellCommand(Command, Args);
    if Repo.WorkTree <> '' then
      Process.Dir(Repo.WorkTree);
    var Status := Process.Env('GIT_DIFF_PATH_COUNTER', ExternalCount.ToString)
        .Env(
          'GIT_DIFF_PATH_TOTAL',
          Total.ToString
        )
        .Env('GIT_PREFIX', Repo.Prefix)
        .Stdin(TStdio.Inherit)
        .Stdout(TStdio.Inherit)
        .Stderr(
          TStdio.Inherit
        )
        .Status;
    if not Status.Success then
      raise EPit.CreateFmt('external diff died, stopping at %s', [Path]);
  finally
    for var Temp in Temps do
      RemoveTempFile(Temp);
  end;
end;

{ whitespace }

function WhitespaceRulesOf(const Repo: TRepo; const Path: string): string;
begin
  Result := Repo.Config.Get('core.whitespace');
  var Item := AttributesOf(Repo).Get(Path, 'whitespace');
  case Item.State of
    TAttributeState.IsSet:
      Result := 'trailing-space,space-before-tab,indent-with-non-tab,tab-in-indent';
    TAttributeState.IsUnset: Result := '-trailing-space,-space-before-tab';
    TAttributeState.HasValue: Result := Item.Value;
  end;
end;

{ merge }

function RunMergeDriver(
  const Repo: TRepo;
  const Name, Line, Path: string;
  const Base, Ours, Theirs: TBytes;
  const Options: TMergeOptions;
  MarkSize: Integer
): TTextMerge;
begin
  Result := Default(TTextMerge);
  var Folder := JoinPath(Repo.WorkTree, '');
  // The files are in the work tree, as for git
  Inc(TempCount);
  var Stem := '.merge_file_' + GetProcessId.ToString + '_' + TempCount.ToString;
  var Files: TArray<string> := [Stem + 'O', Stem + 'A', Stem + 'B'];
  try
    WriteNewFile(JoinPath(Folder, Files[0]), Base);
    WriteNewFile(JoinPath(Folder, Files[1]), Ours);
    WriteNewFile(JoinPath(Folder, Files[2]), Theirs);
    var Text := Line.Replace('%%', #1)
        .Replace('%O', Files[0])
        .Replace('%A', Files[1])
        .Replace(
          '%B',
          Files[2]
        )
        .Replace('%L', MarkSize.ToString)
        .Replace('%P', QuoteForShell(Path))
        .Replace(#1, '%');
    FlushOutput;
    var Command := ShellCommand(Text, []);
    if Folder <> '' then
      Command.Dir(Folder);
    var Status := Command.Stdin(TStdio.Inherit)
        .Stdout(TStdio.Inherit)
        .Stderr(
          TStdio.Inherit
        )
        .Status;
    if not Status.Success then
    begin
      Result.Conflicts := 1;
      if (Status.Kind = TExitKind.Signaled) or (Status.Code > 128) then
        raise EPit.CreateError(
          'failed to execute internal merge'#10'Merge with strategy ort failed.',
          2
        );
    end;
    Result.Contents := ReadFile(JoinPath(Folder, Files[1]));
  finally
    for var File_ in Files do
      RemoveFile(JoinPath(Folder, File_));
  end;
end;

procedure AttachMergeDrivers(const Repo: TRepo);
begin
  StoreAgain :=
      function(const Path: string; const Data: TBytes): TBytes
      begin
        var Converter := ConverterOf(Repo);
        var WasOn := Converter.Renormalize;
        Converter.Renormalize := True;
        try
          Result := Converter.ToStored(Path, Converter.ToWork(Path, Data, TOid.Zero));
        finally
          Converter.Renormalize := WasOn;
        end;
      end;
  MergeDriver :=
      function(
        const Path: string;
        const Base, Ours, Theirs: TBytes;
        const Given: TMergeOptions;
        out IsBinaryFile: Boolean
      ): TTextMerge
      begin
        var Items := AttributesOf(Repo).Find(Path, ['merge', 'conflict-marker-size']);
        var Options := Given;
        var Size := 0;
        if (Items[1].State = TAttributeState.HasValue) and
            TryStrToInt(Items[1].Value, Size) and (Size > 0) then
          Options.MoreMarks := Options.MoreMarks + Size - 7
        else
          Size := 7;
        var Name := 'text';
        case Items[0].State of
          TAttributeState.Unspecified: Name := Repo.Config.Get('merge.default', 'text');
          TAttributeState.IsUnset: Name := 'binary';
          TAttributeState.HasValue: Name := Items[0].Value;
        end;
        var Line := Repo.Config.Get('merge.' + Name + '.driver');
        // For the merge of merge bases there can be another one
        if Options.Depth > 0 then
        begin
          var Inner := Repo.Config.Get('merge.' + Name + '.recursive');
          if Inner <> '' then
          begin
            Name := Inner;
            Line := Repo.Config.Get('merge.' + Name + '.driver');
          end;
        end;
        IsBinaryFile := False;
        if Line <> '' then
          Exit(RunMergeDriver(Repo, Name, Line, Path, Base, Ours, Theirs, Options, Size));
        Result := Default(TTextMerge);
        if (Name = 'binary') or IsBinary(Base) or IsBinary(Ours) or IsBinary(Theirs) then
        begin
          IsBinaryFile := True;
          Exit;
        end;
        if Name = 'union' then
          Options.Favor := TFavor.Union;
        Result := MergeTexts(Base, Ours, Theirs, Options);
      end;
end;

initialization
  Known := TDictionary<string, TDiffDriver>.Create;
finalization
  Known.Free;
end.
