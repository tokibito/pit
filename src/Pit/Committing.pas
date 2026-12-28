unit Pit.Committing;

// Makes commits: the message, the parents, the log entry and the line that tells about it.

interface

uses
  Pit.Base,
  Pit.Config,
  Pit.Oid,
  Pit.Repo;

type
  TCommitDetails = record
    Tree: TOid;
    Parents: TArray<TOid>;
    // What HEAD was when the commit was prepared, or zero. A HEAD that has moved since is an error:
    // the new commit would push out the ones of another process.
    Head: TOid;
    Author: string;
    Message: string;
    // The start of the log entry, such as `commit (amend)`
    Action: string;
    // Say what was committed
    Verbose: Boolean;
    ShowDate: Boolean;
  end;

// Stores the commit and moves HEAD to it
function MakeCommit(const Repo: TRepo; const Details: TCommitDetails): TOid;
// `[main 1234567] subject` and the changed files
procedure ShowCommitted(const Repo: TRepo; const Id: TOid; ShowDate, IsInitial: Boolean);
// Opens the editor of the settings for a file, whose name it gets as it is
procedure RunEditor(const Config: TConfig; const Path: string);
// Lets the user edit a text in an editor
function EditText(const Repo: TRepo; const Path, Text: string): string;
// Removes what an unfinished merge, cherry-pick or revert has left
procedure ClearOperation(const Repo: TRepo);

implementation

uses
  Pit.Changes,
  Pit.Dates,
  Pit.Files,
  Pit.Objects,
  Pit.Output,
  Pit.Pack,
  Pit.Patch,
  Pit.Platform,
  Pit.Refs,
  Puy.Process,
  System.SysUtils;

procedure ClearOperation(const Repo: TRepo);
const
  Names: array[0..5] of string = (
    'MERGE_HEAD',
    'MERGE_MSG',
    'MERGE_MODE',
    'CHERRY_PICK_HEAD',
    'REVERT_HEAD',
    'SQUASH_MSG'
  );
begin
  for var Name in Names do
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

function MakeCommit(const Repo: TRepo; const Details: TCommitDetails): TOid;
begin
  var Data := BuildCommit(
    Details.Tree,
    Details.Parents,
    Details.Author,
    Repo.CommitterIdent,
    Details.Message
  );
  Result := Repo.Objects.Write(TObjectKind.Commit, Data);
  var IsInitial := Details.Head.IsZero;
  var Subject := ParseCommit(Result, Data).Subject;
  // Only the first line goes to the log
  Repo.Refs.UpdateFrom('HEAD', Details.Head, Result, Details.Action + ': ' + FirstLine(Subject));
  if Details.Verbose then
    ShowCommitted(Repo, Result, Details.ShowDate, IsInitial);
end;

procedure RunEditor(const Config: TConfig; const Path: string);
begin
  var Editor := EnvVar('GIT_EDITOR');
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

function EditText(const Repo: TRepo; const Path, Text: string): string;
begin
  WriteText(Path, Text);
  RunEditor(Repo.Config, Path);
  Result := ReadText(Path);
end;

end.
