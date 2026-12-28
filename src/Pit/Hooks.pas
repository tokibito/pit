unit Pit.Hooks;

// Runs the programs in the directory of hooks (githooks).

interface

uses
  Pit.Base,
  Pit.Oid,
  Pit.Repo,
  Puy.Process,
  System.SysUtils;

type
  THookOptions = record
    // GIT_INDEX_FILE, or empty
    IndexPath: string;
    // No editor is opened: GIT_EDITOR is `:`
    WithoutEditor: Boolean;
    // More variables as `NAME=VALUE`
    Variables: TArray<string>;
    // The standard input
    Input: TBytes;
    // Gets what the hook writes, as it does when it runs for a push. nil to let it through
    OnOutput: TProc<TBytes>;
    // The standard output of the hook is the one of the command, and not the error output
    KeepsOutput: Boolean;
    // Run it in the repository and not in the work tree, as for a push
    InRepository: Boolean;
  end;

  // What a push changes in one reference
  THookUpdate = record
    Name: string;
    OldId, NewId: TOid;
    class function Create(const Name: string; const OldId, NewId: TOid): THookUpdate; static;
  end;

// The path of a hook, or an empty string when there is none that can run
function HookPath(const Repo: TRepo; const Name: string): string;
// Runs a hook and returns its exit code, or 0 when there is none
function RunHook(const Repo: TRepo; const Name: string; const Args: TArray<string>): Integer;
    overload;
function RunHook(
  const Repo: TRepo;
  const Name: string;
  const Args: TArray<string>;
  const Options: THookOptions
): Integer; overload;

{ For the commands that make commits }

// pre-commit, pre-merge-commit, commit-msg, post-commit. IndexPath is the index that is committed,
// or empty for the one of the repository. Returns whether the command may go on.
function RunCommitHook(
  const Repo: TRepo;
  const Name: string;
  const Args: TArray<string>;
  UsesEditor: Boolean;
  const IndexPath: string = ''
): Boolean;
// A commit that needs no user: prepare-commit-msg may change the message. Raises when it fails
function PrepareMessage(
  const Repo: TRepo;
  const Message, Kind: string;
  const FileName: string = 'COMMIT_EDITMSG'
): string;
// Lets commit-msg look at the message, and maybe change it. Raises when it fails
function CheckMessage(
  const Repo: TRepo;
  const Message: string;
  const FileName: string = 'COMMIT_EDITMSG'
): string;
procedure RunPostCommit(const Repo: TRepo; UsesEditor: Boolean = False);
// Command is `amend` or `rebase`. The updates only need the names of the commits
procedure RunPostRewrite(
  const Repo: TRepo;
  const Command: string;
  const OldIds, NewIds: TArray<TOid>
);
procedure RunPostMerge(const Repo: TRepo; IsSquash: Boolean);
// Returns the exit code for the command
function RunPostCheckout(const Repo: TRepo; const OldId, NewId: TOid; IsBranch: Boolean): Integer;
// Whether a rebase may start. Branch is empty for the current one
function RunPreRebase(const Repo: TRepo; const Upstream, Branch: string): Boolean;
function RunPreAutoGc(const Repo: TRepo): Boolean;

{ For push. The lines are `LOCAL-REF LOCAL-ID REMOTE-REF REMOTE-ID` }

function RunPrePush(
  const Repo: TRepo;
  const Remote, Url: string;
  const Lines: TArray<string>
): Boolean;

{ For the side that receives a push. Repo is the one that is changed, and Options.OnOutput gets
  what is sent to the user }

function RunPreReceive(
  const Repo: TRepo;
  const Updates: TArray<THookUpdate>;
  const Options: THookOptions
): Boolean;
function RunUpdateHook(
  const Repo: TRepo;
  const Update: THookUpdate;
  const Options: THookOptions
): Boolean;
procedure RunPostReceive(
  const Repo: TRepo;
  const Updates: TArray<THookUpdate>;
  const Options: THookOptions
);
procedure RunPostUpdate(
  const Repo: TRepo;
  const Updates: TArray<THookUpdate>;
  const Options: THookOptions
);
// For receive.denyCurrentBranch=updateInstead. IsThere is False when there is no such hook
function RunPushToCheckout(
  const Repo: TRepo;
  const NewId: TOid;
  const Options: THookOptions;
  out IsThere: Boolean
): Boolean;

{ For `am` }

function RunApplyPatchMessage(const Repo: TRepo; const MessagePath: string): Boolean;
function RunPreApplyPatch(const Repo: TRepo): Boolean;
procedure RunPostApplyPatch(const Repo: TRepo);

// Runs post-index-change for the index of the repository
procedure AttachIndexHook(const Repo: TRepo);
// Lets the references of a repository tell reference-transaction about changes
procedure AttachReferenceHook(const Repo: TRepo; InRepository: Boolean = False);

procedure RegisterHooks;

implementation

uses
  Pit.Command,
  Pit.Files,
  Pit.Index,
  Pit.Output,
  Pit.Platform,
  System.Generics.Collections;

var
  // Hooks that were told to be not executable
  Told: TArray<string>;

class function THookUpdate.Create(const Name: string; const OldId, NewId: TOid): THookUpdate;
begin
  Result := Default(THookUpdate);
  Result.Name := Name;
  Result.OldId := OldId;
  Result.NewId := NewId;
end;

// Where hooks run: the top of the work tree, or the repository without one
function HookDirectory(const Repo: TRepo): string;
begin
  Result := Repo.WorkTree;
  if Repo.Bare or (Result = '') then
    Result := Repo.GitDir;
end;

// A path as seen from the directory of the hook
function SeenFrom(const Directory, Path: string): string;
begin
  if Path = Directory then
    Result := '.'
  else if Path.StartsWith(Directory + '/') then
    Result := Path.Substring(Length(Directory) + 1)
  else
    Result := Path;
end;

function HookPath(const Repo: TRepo; const Name: string): string;
begin
  var Folder := ExpandHome(Repo.Config.Get('core.hookspath'));
  if Folder = '' then
    Folder := Repo.GitPath('hooks')
  else
    Folder := JoinPath(HookDirectory(Repo), SlashPath(Folder));
  Result := Folder + '/' + Name;
  if not FileExists(Result) then
  begin
    if IsWindows and FileExists(Result + '.exe') then
      Exit(Result + '.exe');
    Exit('');
  end;
  // Windows has no bit for it
  if IsWindows or StateOf(Result).Executable or
      (StateOf(Result).Kind = TFileKind.fkSymLink) and (FindProgram(Result) <> '') then
    Exit;
  if Repo.Config.GetBool('advice.ignoredhook', True) and
      not TArray.Contains<string>(Told, Result) then
  begin
    Told := Told + [Result];
    Note(
      'hint: The ''' + SeenFrom(HookDirectory(Repo), Result) +
          ''' hook was ignored because it''s not set as executable.'#10 +
          'hint: You can disable this warning with `git config advice.ignoredHook false`.'
    );
  end;
  Result := '';
end;

// The command that runs a script. Windows knows no `#!`, and no system runs a file without it
function ScriptCommand(const Path, Shown: string): TCommand;
begin
  var Data := ReadFile(Path);
  var Start := TextOf(Data, 0, IndexOfByte(Data, 10, 0) + 1).Trim;
  var IsScript := Start.StartsWith('#!');
  // MZ, ELF and the numbers of macOS
  var IsProgram := (Length(Data) > 4) and
      ((Data[0] = $4D) and (Data[1] = $5A) or (Data[0] = $7F) and (Data[1] = $45) or
      (Data[0] >= $CA) and not IsUtf8(Copy(Data, 0, 4)));
  if IsProgram or IsScript and not IsWindows then
    Exit(TCommand.Create(Shown));
  var Interpreter := ShellProgram;
  var More: TArray<string> := [];
  if IsScript then
  begin
    var Words := SplitCommandLine(SlashPath(Start.Substring(2)));
    if (Length(Words) > 1) and (NameOf(Words[0]) = 'env') then
      Words := Copy(Words, 1, Length(Words));
    if (Length(Words) > 0) and (NameOf(Words[0]) <> 'sh') then
    begin
      var Found := FindProgram(NameOf(Words[0]));
      if Found <> '' then
        Interpreter := Found;
    end;
    More := Copy(Words, 1, Length(Words));
  end;
  if Interpreter = '' then
    raise EPit.CreateFmt('cannot run %s: there is no shell', [Shown]);
  Result := TCommand.Create(Interpreter).Args(More + [Shown]);
end;

// Whether the program is there that `#!` names, and the file is not one the shell has to guess
function HasInterpreter(const Path: string): Boolean;
begin
  var Data := ReadFile(Path);
  var Start := TextOf(Data, 0, IndexOfByte(Data, 10, 0) + 1).Trim;
  if not Start.StartsWith('#!') then
    Exit(False);
  var Words := Start.Substring(2).Trim.Split([' ']);
  Result := FileExists(Words[0]);
end;

function RunHook(const Repo: TRepo; const Name: string; const Args: TArray<string>): Integer;
begin
  Result := RunHook(Repo, Name, Args, Default(THookOptions));
end;

function RunHook(
  const Repo: TRepo;
  const Name: string;
  const Args: TArray<string>;
  const Options: THookOptions
): Integer;
begin
  var Path := HookPath(Repo, Name);
  if Path = '' then
    Exit(0);
  FlushOutput;
  var Folder := HookDirectory(Repo);
  if Options.InRepository then
    Folder := Repo.GitDir;
  var Shown := SeenFrom(Folder, Path);
  var Command: TCommand := nil;
  // A path without a directory would be looked for in PATH
  if not Shown.Contains('/') then
    Shown := './' + Shown;
  // Everything goes to the error output: the standard output belongs to the command. The shell can
  // join the two so that the order of the lines stays
  var IsJoined := not IsWindows and (ShellProgram <> '') and not Assigned(Options.OnOutput) and
      not Options.KeepsOutput and HasInterpreter(Path);
  if IsJoined then
  begin
    var Line: TArray<string> := ['-c', 'exec "$0" "$@" >&2', Shown];
    Command := TCommand.Create(ShellProgram).Args(Line + Args);
  end
  else
    Command := ScriptCommand(Path, Shown).Args(Args);
  Command.Dir(Folder);
  if Folder = Repo.GitDir then
    Command.Env('GIT_DIR', '.')
  else if (EnvVar('GIT_DIR') <> '') or (Repo.GitDir <> Repo.WorkTree + '/.git') then
    // The hook runs in another directory
    Command.Env('GIT_DIR', AbsolutePath(Repo.GitDir));
  if EnvVar('GIT_WORK_TREE') <> '' then
    Command.Env('GIT_WORK_TREE', AbsolutePath(Repo.WorkTree));
  if Folder <> Repo.GitDir then
    Command.Env('GIT_PREFIX', Repo.Prefix);
  if Options.IndexPath <> '' then
    Command.Env('GIT_INDEX_FILE', Options.IndexPath)
  else if EnvVar('GIT_INDEX_FILE') <> '' then
    Command.Env('GIT_INDEX_FILE', AbsolutePath(EnvVar('GIT_INDEX_FILE')));
  if Options.WithoutEditor then
    Command.Env('GIT_EDITOR', ':');
  for var Item in Options.Variables do
  begin
    var Equal := Item.IndexOf('=');
    Command.Env(Item.Substring(0, Equal), Item.Substring(Equal + 1));
  end;
  // `Spawn` does not write the input itself
  var HasInput := Length(Options.Input) > 0;
  if HasInput then
    Command.Stdin(TStdio.Pipe)
  else
    Command.Stdin(TStdio.Null);
  var Status: TExitStatus;
  try
    Command.Stdout(TStdio.Pipe);
    if Assigned(Options.OnOutput) then
      Command.Stderr(TStdio.ToStdout)
    else
      Command.Stderr(TStdio.Inherit);
    var Child := Command.Spawn;
    if HasInput then
    begin
      try
        Child.Stdin.WriteBuffer(Options.Input, 0, Length(Options.Input));
      except
        // A hook does not have to read it
        on Exception do
          HasInput := False;
      end;
      Child.Stdin.Close;
    end;
    var Buffer: TBytes;
    SetLength(Buffer, 8192);
    while True do
    begin
      var Count := Child.Stdout.Read(Buffer, 0, Length(Buffer));
      if Count <= 0 then
        Break;
      if Assigned(Options.OnOutput) then
        Options.OnOutput(Copy(Buffer, 0, Count))
      else if Options.KeepsOutput then
      begin
        EmitBytes(Copy(Buffer, 0, Count));
        FlushOutput;
      end
      else
        ErrorBytes(Copy(Buffer, 0, Count));
    end;
    Status := Child.Wait;
  except
    on E: EPit do
      raise;
    on E: Exception do
    begin
      Note('fatal: cannot exec ''' + Shown + ''': No such file or directory');
      Exit(-1);
    end;
  end;
  if Status.Kind = TExitKind.Signaled then
    Result := 128 + Status.SignalNumber
  else
    Result := Integer(Status.Code);
end;

{ Commits }

function IndexPathOf(const Repo: TRepo; const IndexPath: string): string;
begin
  Result := IndexPath;
  // A file only for this command is given with its whole path, as git does
  if Result = '' then
    Result := SeenFrom(HookDirectory(Repo), AbsolutePath(Repo.IndexPath));
end;

function RunCommitHook(
  const Repo: TRepo;
  const Name: string;
  const Args: TArray<string>;
  UsesEditor: Boolean;
  const IndexPath: string
): Boolean;
begin
  var Options := Default(THookOptions);
  Options.IndexPath := IndexPathOf(Repo, IndexPath);
  Options.WithoutEditor := not UsesEditor;
  Result := RunHook(Repo, Name, Args, Options) = 0;
end;

function MessagePath(const Repo: TRepo; const FileName: string): string;
begin
  Result := SeenFrom(HookDirectory(Repo), Repo.GitPath(FileName));
end;

function PrepareMessage(const Repo: TRepo; const Message, Kind, FileName: string): string;
begin
  Result := Message;
  if HookPath(Repo, 'prepare-commit-msg') = '' then
    Exit;
  WriteText(Repo.GitPath(FileName), Message);
  if not RunCommitHook(
    Repo,
    'prepare-commit-msg',
    [MessagePath(Repo, FileName), Kind],
    False
  ) then
    raise EPit.CreateSilent(1);
  Result := ReadText(Repo.GitPath(FileName));
end;

function CheckMessage(const Repo: TRepo; const Message, FileName: string): string;
begin
  Result := Message;
  if HookPath(Repo, 'commit-msg') = '' then
    Exit;
  WriteText(Repo.GitPath(FileName), Message);
  if not RunCommitHook(Repo, 'commit-msg', [MessagePath(Repo, FileName)], False) then
    raise EPit.CreateSilent(1);
  Result := ReadText(Repo.GitPath(FileName));
end;

procedure RunPostCommit(const Repo: TRepo; UsesEditor: Boolean);
begin
  RunCommitHook(Repo, 'post-commit', [], UsesEditor);
end;

procedure RunPostRewrite(
  const Repo: TRepo;
  const Command: string;
  const OldIds, NewIds: TArray<TOid>
);
begin
  if (Length(OldIds) = 0) or (HookPath(Repo, 'post-rewrite') = '') then
    Exit;
  var Lines := '';
  for var I := 0 to High(OldIds) do
    Lines := Lines + OldIds[I].ToHex + ' ' + NewIds[I].ToHex + NewLine;
  var Options := Default(THookOptions);
  Options.Input := BytesOf(Lines);
  RunHook(Repo, 'post-rewrite', [Command], Options);
end;

procedure RunPostMerge(const Repo: TRepo; IsSquash: Boolean);
begin
  RunHook(Repo, 'post-merge', [Ord(IsSquash).ToString]);
end;

function RunPostCheckout(const Repo: TRepo; const OldId, NewId: TOid; IsBranch: Boolean): Integer;
begin
  Result := RunHook(
    Repo,
    'post-checkout',
    [OldId.ToHex, NewId.ToHex, Ord(IsBranch).ToString]
  );
  // The branch has been switched all the same
  if IsBranch and (Result <> 0) then
    Result := 1;
end;

function RunPreRebase(const Repo: TRepo; const Upstream, Branch: string): Boolean;
begin
  var Args: TArray<string> := [Upstream];
  if Branch <> '' then
    Args := Args + [Branch];
  Result := RunHook(Repo, 'pre-rebase', Args) = 0;
end;

function RunPreAutoGc(const Repo: TRepo): Boolean;
begin
  Result := RunHook(Repo, 'pre-auto-gc', []) = 0;
end;

{ push }

function RunPrePush(
  const Repo: TRepo;
  const Remote, Url: string;
  const Lines: TArray<string>
): Boolean;
begin
  var Options := Default(THookOptions);
  if Length(Lines) > 0 then
    Options.Input := BytesOf(string.Join(NewLine, Lines) + NewLine);
  Options.KeepsOutput := True;
  Result := RunHook(Repo, 'pre-push', [Remote, Url], Options) = 0;
end;

function WithUpdates(
  const Options: THookOptions;
  const Updates: TArray<THookUpdate>
): THookOptions;
begin
  var Lines := '';
  for var Item in Updates do
    Lines := Lines + Item.OldId.ToHex + ' ' + Item.NewId.ToHex + ' ' + Item.Name + NewLine;
  Result := Options;
  Result.Input := BytesOf(Lines);
  Result.Variables := Result.Variables + ['GIT_PUSH_OPTION_COUNT=0'];
  // What the caller knows about the options of the push counts
  for var Item in Options.Variables do
    if Item.StartsWith('GIT_PUSH_OPTION_COUNT=') then
      Result.Variables := Options.Variables;
end;

function RunPreReceive(
  const Repo: TRepo;
  const Updates: TArray<THookUpdate>;
  const Options: THookOptions
): Boolean;
begin
  Result := (Length(Updates) = 0) or
      (RunHook(Repo, 'pre-receive', [], WithUpdates(Options, Updates)) = 0);
end;

function RunUpdateHook(
  const Repo: TRepo;
  const Update: THookUpdate;
  const Options: THookOptions
): Boolean;
begin
  Result := RunHook(
    Repo,
    'update',
    [Update.Name, Update.OldId.ToHex, Update.NewId.ToHex],
    Options
  ) = 0;
end;

procedure RunPostReceive(
  const Repo: TRepo;
  const Updates: TArray<THookUpdate>;
  const Options: THookOptions
);
begin
  if Length(Updates) > 0 then
    RunHook(Repo, 'post-receive', [], WithUpdates(Options, Updates));
end;

procedure RunPostUpdate(
  const Repo: TRepo;
  const Updates: TArray<THookUpdate>;
  const Options: THookOptions
);
begin
  var Names: TArray<string> := [];
  for var Item in Updates do
    Names := Names + [Item.Name];
  if Length(Names) > 0 then
    RunHook(Repo, 'post-update', Names, Options);
end;

function RunPushToCheckout(
  const Repo: TRepo;
  const NewId: TOid;
  const Options: THookOptions;
  out IsThere: Boolean
): Boolean;
begin
  IsThere := HookPath(Repo, 'push-to-checkout') <> '';
  var More := Options;
  More.Variables := More.Variables + ['GIT_DIR=' + AbsolutePath(Repo.GitDir)];
  if Repo.WorkTree <> '' then
    More.Variables := More.Variables + ['GIT_WORK_TREE=' + AbsolutePath(Repo.WorkTree)];
  Result := IsThere and (RunHook(Repo, 'push-to-checkout', [NewId.ToHex], More) = 0);
end;

{ am }

function RunApplyPatchMessage(const Repo: TRepo; const MessagePath: string): Boolean;
begin
  Result := RunHook(
    Repo,
    'applypatch-msg',
    [SeenFrom(HookDirectory(Repo), MessagePath)]
  ) = 0;
end;

function RunPreApplyPatch(const Repo: TRepo): Boolean;
begin
  Result := RunHook(Repo, 'pre-applypatch', []) = 0;
end;

procedure RunPostApplyPatch(const Repo: TRepo);
begin
  RunHook(Repo, 'post-applypatch', []);
end;

{ References }

procedure AttachReferenceHook(const Repo: TRepo; InRepository: Boolean);
begin
  if HookPath(Repo, 'reference-transaction') = '' then
    Exit;
  // This keeps the repository and its references alive until the end, which does not matter
  var Owner := Repo;
  Repo.Refs.OnTransaction :=
      function(const State, Lines: string): Boolean
      begin
        var Options := Default(THookOptions);
        Options.Input := BytesOf(Lines);
        Options.InRepository := InRepository;
        Result := RunHook(Owner, 'reference-transaction', [State], Options) = 0;
      end;
end;

procedure AttachIndexHook(const Repo: TRepo);
begin
  if HookPath(Repo, 'post-index-change') = '' then
    Exit;
  IndexSaved :=
      procedure(const Path: string; MovedFiles, OtherEntries: Boolean)
      begin
        if Path = Repo.IndexPath then
          RunHook(
            Repo,
            'post-index-change',
            [Ord(MovedFiles).ToString, Ord(OtherEntries).ToString]
          );
      end;
end;

{ hook run }

function RunHookCommand(const Context: TContext): Integer;
const
  Usage =
      'usage: pit hook run [--ignore-missing] [--to-stdin=<path>] <hook-name> [-- <hook-args>]';
begin
  if (Length(Context.Arguments) = 0) or (Context.Arguments[0] <> 'run') then
    raise EPit.CreateError('need a subcommand'#10 + Usage, 129);
  var Args := TArgs.Create(
    Copy(Context.Arguments, 1, Length(Context.Arguments)),
    'ignore-missing to-stdin='
  );
  if Length(Args.Free) <> 1 then
    raise EPit.CreateError(Usage, 129);
  var Repo := Context.Repo;
  var Name := Args.Free[0];
  if HookPath(Repo, Name) = '' then
  begin
    if Args.Has('ignore-missing') then
      Exit(0);
    raise EPit.CreateError('cannot find a hook named ' + Name);
  end;
  var Options := Default(THookOptions);
  if Args.Has('to-stdin') then
    Options.Input := ReadFile(Context.FullPath(Args.Get('to-stdin')));
  Result := RunHook(Repo, Name, Args.AfterDashes, Options);
end;

procedure RegisterHooks;
begin
  RegisterCommand('hook', 'Run a hook', RunHookCommand);
end;

end.
