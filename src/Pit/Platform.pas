unit Pit.Platform;

// What differs between Linux, macOS and Windows. Everywhere else paths have `/` as separator,
// which Windows accepts too.

interface

uses
  Puy.Process,
  System.SysUtils;

function IsWindows: Boolean;
function IsMacOS: Boolean;

// A path that came from the user or the system, with `/` as separator
function SlashPath(const Path: string): string;
// Whether a path with `/` does not start at a directory: `/x`, on Windows also `C:/x`
function IsRooted(const Path: string): Boolean;
// The absolute path without `.` and `..`, with `/`
function AbsolutePath(const Path: string): string;
function CurrentDirectory: string;

// HOME, or the home directory of the user when it is not set
function HomeDirectory: string;
// `~/x` with the home directory in place of `~`
function ExpandHome(const Path: string): string;
function TempDirectory: string;

// The program that runs shell scripts: `sh`, on Windows the one of Git for Windows when there is
// none in PATH. An empty string when there is none.
function ShellProgram: string;
// A command line of a configuration or environment variable, which git gives to the shell. The
// arguments are added as they are. Without a shell it is split at its spaces, with quotes.
function ShellCommand(const Text: string; const Args: TArray<string>): TCommand;
// Looks for a program in PATH. Returns its path, or an empty string
function FindProgram(const Name: string): string;

// Characters that the shell would change are put into quotes
function QuoteForShell(const Text: string): string;
// The words of a text with quotes and `\` as the shell splits them
function SplitQuoted(const Text: string): TArray<string>;
// The same for a command from the user, where `\` is part of a path on Windows
function SplitCommandLine(const Text: string): TArray<string>;

implementation

uses
  Pit.Base,
  System.IOUtils;

var
  Shell: string;
  ShellKnown: Boolean;

function IsWindows: Boolean;
begin
  Result := TOSVersion.Platform = TOSVersion.TPlatform.pfWindows;
end;

function IsMacOS: Boolean;
begin
  Result := TOSVersion.Platform = TOSVersion.TPlatform.pfMacOS;
end;

function SlashPath(const Path: string): string;
begin
  Result := Path;
  if not IsWindows then
    Exit;
  Result := Path.Replace('\', '/');
  // The form of long paths
  if Result.StartsWith('//?/UNC/') then
    Result := '//' + Result.Substring(8)
  else if Result.StartsWith('//?/') then
    Result := Result.Substring(4);
end;

function IsRooted(const Path: string): Boolean;
begin
  Result := Path.StartsWith('/') or
      IsWindows and (Length(Path) >= 2) and (Path[2] = ':') and
      CharInSet(Path[1], ['A'..'Z', 'a'..'z']);
end;

function AbsolutePath(const Path: string): string;
begin
  Result := SlashPath(TPath.GetFullPath(Path));
end;

function CurrentDirectory: string;
begin
  Result := SlashPath(TDirectory.GetCurrentDirectory);
end;

function HomeDirectory: string;
begin
  Result := SlashPath(EnvVar('HOME'));
  if (Result = '') and IsWindows then
    Result := SlashPath(TPath.GetHomePath);
end;

function ExpandHome(const Path: string): string;
begin
  Result := Path;
  if (Path = '~') or Path.StartsWith('~/') then
    Result := HomeDirectory + Path.Substring(1);
end;

function TempDirectory: string;
begin
  Result := SlashPath(TPath.GetTempPath);
  while (Length(Result) > 1) and Result.EndsWith('/') do
    Result := Copy(Result, 1, Length(Result) - 1);
end;

function FindProgram(const Name: string): string;
begin
  if Name = '' then
    Exit('');
  var Endings: TArray<string> := [''];
  if IsWindows then
    Endings := ['', '.exe', '.cmd', '.bat', '.com'];
  var Folders: TArray<string> := [];
  if SlashPath(Name).Contains('/') then
    Folders := ['']
  else
    Folders := EnvVar('PATH').Split([TPath.PathSeparator]);
  for var Folder in Folders do
    for var Ending in Endings do
    begin
      // Without its ending a file of Windows is no program
      if IsWindows and (Ending = '') and not TPath.HasExtension(Name) then
        Continue;
      var Path := Name + Ending;
      if Folder <> '' then
        Path := SlashPath(Folder) + '/' + Path;
      if not FileExists(Path) then
        Continue;
      if not IsWindows and
          not (TFilePermission.fpOwnerExecute in TFile.GetPermissions(Path)) then
        Continue;
      Exit(SlashPath(Path));
    end;
  Result := '';
end;

function ShellProgram: string;
begin
  if ShellKnown then
    Exit(Shell);
  ShellKnown := True;
  Shell := FindProgram('sh');
  if (Shell = '') and IsWindows then
  begin
    var Folders: TArray<string> := ['ProgramFiles', 'ProgramW6432', 'ProgramFiles(x86)'];
    for var Name in Folders do
      if (Shell = '') and (EnvVar(Name) <> '') and
          FileExists(EnvVar(Name) + '/Git/bin/sh.exe') then
        Shell := SlashPath(EnvVar(Name)) + '/Git/bin/sh.exe';
    if (Shell = '') and FileExists(EnvVar('LOCALAPPDATA') + '/Programs/Git/bin/sh.exe') then
      Shell := SlashPath(EnvVar('LOCALAPPDATA')) + '/Programs/Git/bin/sh.exe';
  end;
  Result := Shell;
end;

function ShellCommand(const Text: string; const Args: TArray<string>): TCommand;
begin
  if ShellProgram <> '' then
  begin
    var Line := Text;
    if Length(Args) > 0 then
      Line := Line + ' "$@"';
    var Start: TArray<string> := ['-c', Line, Text];
    Exit(TCommand.Create(ShellProgram).Args(Start + Args));
  end;
  var Words := SplitCommandLine(Text);
  if Length(Words) = 0 then
    raise EPit.Create('empty command');
  Result := TCommand.Create(Words[0]).Args(Copy(Words, 1, Length(Words)) + Args);
end;

function QuoteForShell(const Text: string): string;
begin
  Result := '''' + Text.Replace('''', '''\''''').Replace('!', '''\!''') + '''';
end;

function SplitWords(const Text: string; HasEscapes: Boolean): TArray<string>;
begin
  Result := [];
  var Word := '';
  var InWord := False;
  var Quote := #0;
  var I := 1;
  while I <= Length(Text) do
  begin
    var C := Text[I];
    if Quote <> #0 then
    begin
      if C = Quote then
        Quote := #0
      else if (C = '\') and (Quote = '"') and (I < Length(Text)) and
          CharInSet(Text[I + 1], ['"', '\', '$', '`']) then
      begin
        Inc(I);
        Word := Word + Text[I];
      end
      else
        Word := Word + C;
    end
    else if (C = '''') or (C = '"') then
    begin
      Quote := C;
      InWord := True;
    end
    else if (C = '\') and HasEscapes and (I < Length(Text)) then
    begin
      Inc(I);
      Word := Word + Text[I];
      InWord := True;
    end
    else if (C = ' ') or (C = #9) or (C = #10) then
    begin
      if InWord then
        Result := Result + [Word];
      Word := '';
      InWord := False;
    end
    else
    begin
      Word := Word + C;
      InWord := True;
    end;
    Inc(I);
  end;
  if InWord then
    Result := Result + [Word];
end;

function SplitQuoted(const Text: string): TArray<string>;
begin
  Result := SplitWords(Text, True);
end;

function SplitCommandLine(const Text: string): TArray<string>;
begin
  Result := SplitWords(Text, not IsWindows);
end;

end.
