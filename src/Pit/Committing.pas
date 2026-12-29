unit Pit.Committing;

// Makes commits: the message, the parents, the log entry and the line that tells about it.

interface

uses
  Pit.Base,
  Pit.Config,
  Pit.Oid,
  Pit.Output,
  Pit.Repo;

type
  TSigning = (
    // As commit.gpgSign says
    ByConfig,
    Always,
    Never
  );

  TCommitDetails = record
    Tree: TOid;
    Parents: TArray<TOid>;
    // What HEAD was when the commit was prepared, or zero. A HEAD that has moved since is an error:
    // the new commit would push out the ones of another process.
    Head: TOid;
    Author: string;
    // Empty for the usual one
    Committer: string;
    Message: string;
    // The start of the log entry, such as `commit (amend)`
    Action: string;
    Signing: TSigning;
    // Empty for the configured key
    SignKey: string;
    // Say what was committed
    Verbose: Boolean;
    ShowDate: Boolean;
  end;

var
  // The start of the log entry in place of the one of the command, while another command uses it
  LogAction: string;

// How the options `S|gpg-sign=? no-gpg-sign` of a command want commits to be signed
function SigningOf(const Args: TArgs): TSigning;
// Stores the commit, signed when it is wanted, and returns its name
function StoreCommit(const Repo: TRepo; const Details: TCommitDetails): TOid;
// Stores the commit and moves HEAD to it
function MakeCommit(const Repo: TRepo; const Details: TCommitDetails): TOid;
// `[main 1234567] subject` and the changed files
procedure ShowCommitted(const Repo: TRepo; const Id: TOid; ShowDate, IsInitial: Boolean);
// Opens the editor of the settings for a file, whose name it gets as it is
procedure RunEditor(const Config: TConfig; const Path: string; const Given: string = '');
// Lets the user edit a text in an editor, which is the one of the configuration without a given one
function EditText(const Repo: TRepo; const Path, Text: string; const Given: string = ''): string;
// Removes what an unfinished merge, cherry-pick or revert has left
procedure ClearOperation(const Repo: TRepo);

implementation

uses
  Pit.Changes,
  Pit.Dates,
  Pit.Files,
  Pit.Objects,
  Pit.Pack,
  Pit.Patch,
  Pit.Platform,
  Pit.Refs,
  Pit.Signing,
  Puy.Process,
  System.SysUtils;

procedure ClearOperation(const Repo: TRepo);
const
  Names: array[0..6] of string = (
    'MERGE_HEAD',
    'MERGE_MSG',
    'MERGE_MODE',
    'CHERRY_PICK_HEAD',
    'REVERT_HEAD',
    'SQUASH_MSG',
    'AUTO_MERGE'
  );
begin
  // Without a commit that waits, a sequence with nothing after it is done too
  var Todo := Repo.GitPath('sequencer/todo');
  if (Repo.Refs.Exists('CHERRY_PICK_HEAD') or Repo.Refs.Exists('REVERT_HEAD')) and IsFile(Todo) and
      (Length(Chomp(ReadText(Todo)).Split([NewLine])) <= 1) then
    RemoveTree(Repo.GitPath('sequencer'));
  for var Name in Names do
    if Name.EndsWith('_HEAD') and (Name <> 'MERGE_HEAD') then
      Repo.Refs.RemoveRoot(Name)
    else
      RemoveFile(Repo.GitPath(Name));
end;

procedure ShowCommitted(const Repo: TRepo; const Id: TOid; ShowDate, IsInitial: Boolean);
begin
  var Commit := Repo.Objects.ReadCommit(Id);
  var Branch := Repo.Refs.HeadBranch;
  if Branch = '' then
    Branch := 'detached HEAD'
  else
    Branch := ShortRefName(Branch);
  if IsInitial then
    Branch := Branch + ' (root-commit)';
  EmitLine('[' + Branch + ' ' + Repo.Objects.Abbreviate(Id) + '] ' + Commit.Subject);
  var Name: string;
  var Email: string;
  var Time: Int64;
  var Zone: string;
  SplitIdent(Commit.Committer, Name, Email, Time, Zone);
  var Committer := Name + ' <' + Email + '>';
  SplitIdent(Commit.Author, Name, Email, Time, Zone);
  if Committer <> Name + ' <' + Email + '>' then
    EmitLine(' Author: ' + Name + ' <' + Email + '>');
  if ShowDate then
    EmitLine(' Date: ' + FormatDefaultDate(Time, Zone));
  if Length(Commit.Parents) > 1 then
    Exit;
  var OldTree := TOid.Zero;
  if Length(Commit.Parents) = 1 then
    OldTree := Repo.Objects.ReadCommit(Commit.Parents[0]).Tree;
  var Options := TShowOptions.Default;
  Options.ShortStat := True;
  Options.Summary := True;
  ShowChanges(
    Repo,
    DetectRenames(Repo.Objects, DiffTrees(Repo.Objects, OldTree, Commit.Tree)),
    Options
  );
end;

function SigningOf(const Args: TArgs): TSigning;
begin
  Result := TSigning.ByConfig;
  if Args.Has('gpg-sign') then
    Result := TSigning.Always
  else if Args.Has('no-gpg-sign') then
    Result := TSigning.Never;
end;

function StoreCommit(const Repo: TRepo; const Details: TCommitDetails): TOid;
begin
  var Committer := Details.Committer;
  if Committer = '' then
    Committer := Repo.CommitterIdent;
  var Data := BuildCommit(
    Details.Tree,
    Details.Parents,
    Details.Author,
    Committer,
    Details.Message
  );
  if WantsSignature(
    Repo,
    Details.Signing = TSigning.Always,
    Details.Signing = TSigning.Never
  ) then
    Data := SignCommit(Repo, Data, Details.SignKey);
  Result := Repo.Objects.Write(TObjectKind.Commit, Data);
end;

function MakeCommit(const Repo: TRepo; const Details: TCommitDetails): TOid;
begin
  Result := StoreCommit(Repo, Details);
  var IsInitial := Details.Head.IsZero;
  // Only the first line goes to the log, also when the subject has more of them
  var Subject := FirstLine(Details.Message.TrimLeft([#10]));
  Repo.Refs.UpdateFrom('HEAD', Details.Head, Result, Details.Action + ': ' + Subject);
  if Details.Verbose then
    ShowCommitted(Repo, Result, Details.ShowDate, IsInitial);
end;

procedure RunEditor(const Config: TConfig; const Path, Given: string);
begin
  var Editor := Given;
  if Editor = '' then
    Editor := EnvVar('GIT_EDITOR');
  if Editor = '' then
    Editor := Config.Get('core.editor', EnvVar('VISUAL'));
  if Editor = '' then
    Editor := EnvVar('EDITOR');
  if Editor = '' then
    if IsWindows and (ShellProgram = '') then
      Editor := 'notepad'
    else
      Editor := 'vi';
  FlushOutput;
  var Command := ShellCommand(Editor, [Path]);
  var Status := Command.Stdin(TStdio.Inherit).Stdout(TStdio.Inherit).Stderr(TStdio.Inherit).Status;
  if not Status.Success then
    raise EPit.CreateError('There was a problem with the editor ''' + Editor + '''.');
end;

function EditText(const Repo: TRepo; const Path, Text, Given: string): string;
begin
  WriteText(Path, Text);
  RunEditor(Repo.Config, Path, Given);
  Result := ReadText(Path);
end;

end.
