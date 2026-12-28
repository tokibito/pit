unit Pit.CommitMessage;

// The way of a message into a commit: the comments for the user, the hooks, the editor and the
// cleaning. For all commands that make commits.

interface

uses
  Pit.Base,
  Pit.Changes,
  Pit.Color,
  Pit.Index,
  Pit.Oid,
  Pit.Repo,
  Pit.Trailers;

type
  TMessageRequest = record
    Message: string;
    // What prepare-commit-msg is told besides the file, such as `message` or `commit`, `HEAD`
    Kind: TArray<string>;
    Mode: TCleanup;
    // Empty for the usual one
    Comment: string;
    UsesEditor: Boolean;
    // How often `-v` is given
    Verbose: Integer;
    MayBeEmpty: Boolean;
    // Leave the comments for the user out
    NoHints: Boolean;
    // MERGE_HEAD or CHERRY_PICK_HEAD, or empty
    Operation: string;
    // The text the user has to change
    Template: string;
    Author: string;
    // The date of the author is not the one of now
    HasDate: Boolean;
    IsAmend: Boolean;
    // What the commit changes
    OldTree, Tree: TOid;
    // The index that is committed. nil for the one of the repository
    Index: TIndex;
    // Its file for the hooks. Empty for the one of the repository
    IndexPath: string;
    WithCommitMessageHook: Boolean;
  end;

// Returns False when the commit is not to be made. The user knows why then.
function FinishMessage(
  const Repo: TRepo;
  const Request: TMessageRequest;
  out Message: string
): Boolean;
// `Name <email>` of an identity with a time
function WhoOf(const Ident: string): string;
function ScissorsText(const Comment: string): string;
// The patches of `-v`, whose Level is how often it was given. Comment is empty for `status`
function VerboseText(
  const Repo: TRepo;
  const Staged, Unstaged: TArray<TChange>;
  Level: Integer;
  const Comment: string;
  // nil for the text of an editor
  const Colors: TColors = nil
): string;

implementation

uses
  Pit.Committing,
  Pit.Dates,
  Pit.Files,
  Pit.Hooks,
  Pit.Objects,
  Pit.Output,
  Pit.Patch,
  Pit.PathSpec,
  Pit.Status,
  Pit.WorkTree,
  System.SysUtils;

const
  MessageFile = 'COMMIT_EDITMSG';

function WhoOf(const Ident: string): string;
begin
  Result := Ident.Substring(0, Ident.LastIndexOf('>') + 1);
end;

// What the status says about the commit, for the comments in the editor
function StatusText(const Status: TStatus): string;
begin
  Result := '';
  var Shown := TextOf(
    Capture(
      procedure
      begin
        Status.ShowLong(True);
      end
    )
  );
  for var Line in Chomp(Shown).Split([NewLine]) do
    if (not Line.StartsWith('  (') or Line.Contains('git pull') or Line.Contains('git push')) and
        not Line.StartsWith('nothing to commit') and
        not Line.StartsWith('nothing added to commit') and
        not Line.StartsWith('no changes added to commit') then
      Result := Result + Line + NewLine;
end;

function ScissorsText(const Comment: string): string;
begin
  Result := ScissorsLine(Comment).Substring(2) +
      #10'Do not modify or remove the line above.'#10'Everything below it will be ignored.'#10;
end;

// Whether nothing is left but lines that were added by --signoff
function IsEmptyMessage(const Text: string): Boolean;
begin
  for var Line in Text.Split([NewLine]) do
    if (Line.Trim <> '') and not Line.StartsWith('Signed-off-by: ') then
      Exit(False);
  Result := True;
end;

function DateLine(const Request: TMessageRequest): string;
begin
  var Name: string;
  var Email: string;
  var Time: Int64;
  var Zone: string;
  SplitIdent(Request.Author, Name, Email, Time, Zone);
  Result := 'Date:      ' + FormatDefaultDate(Time, Zone) + NewLine;
end;

function PatchText(
  const Repo: TRepo;
  const Changes: TArray<TChange>;
  const OldPrefix, NewPrefix: string;
  const Colors: TColors;
  const Tree: TWorkTree = nil
): string;
begin
  var Options := TShowOptions.Default;
  Options.Patch := True;
  Options.Colors := Colors;
  Options.Submodule := Repo.Config.Get('diff.submodule', 'short');
  Options.OldPrefix := OldPrefix;
  Options.NewPrefix := NewPrefix;
  var Reader: TContentReader := nil;
  if Tree <> nil then
    Reader :=
        function(const Change: TChange): TBytes
        begin
          Result := Tree.ReadContents(Change.Path, StateOf(Repo.FullPath(Change.Path)));
        end;
  Result := TextOf(
    Capture(
      procedure
      begin
        ShowChanges(Repo, Changes, Options, Reader);
      end
    )
  );
end;

function VerboseText(
  const Repo: TRepo;
  const Staged, Unstaged: TArray<TChange>;
  Level: Integer;
  const Comment: string;
  const Colors: TColors
): string;
begin
  Result := '';
  if Level = 1 then
    Result := PatchText(Repo, Staged, 'a/', 'b/', Colors);
  if Level < 2 then
    Exit;
  var Lead: TFunc<string, string> :=
      function(Text: string): string
      begin
        Result := Text;
        if Comment <> '' then
          Result := CommentLines(Text, Comment);
      end;
  if Length(Staged) > 0 then
  begin
    var Title: string := 'Changes to be committed:'#10;
    if Comment <> '' then
      Title := NewLine + Title;
    Result := Lead(Title) + PatchText(Repo, Staged, 'c/', 'i/', Colors);
  end;
  if Length(Unstaged) > 0 then
    Result := Result + Lead(StringOfChar('-', 50) + #10'Changes not staged for commit:'#10) +
        PatchText(Repo, Unstaged, 'i/', 'w/', Colors, TWorkTree.Create(Repo));
end;

// What the user sees below the message
function HintText(const Repo: TRepo; const Request: TMessageRequest; const C: string): string;
begin
  if Request.Operation = '' then
    Result := NewLine
  else
  begin
    var Name := 'merge';
    if Request.Operation <> 'MERGE_HEAD' then
      Name := 'cherry-pick';
    Result := CommentLines(
      NewLine + 'It looks like you may be committing a ' + Name + '.'#10 +
          'If this is not correct, please run'#10#9'git update-ref -d ' + Request.Operation +
          #10'and try again.'#10,
      C
    ) + NewLine + NewLine;
  end;
  var Lines := '';
  case Request.Mode of
    TCleanup.Strip:
    begin
      Lines := 'Please enter the commit message for your changes. Lines starting'#10'with ''' + C +
          ''' will be ignored';
      if not Request.MayBeEmpty then
        Lines := Lines + ', and an empty message aborts the commit';
      Lines := Lines + '.' + NewLine;
    end;
    TCleanup.Scissors:
      if Request.Operation = '' then
        Lines := ScissorsText(C);
  else
    Lines := 'Please enter the commit message for your changes. Lines starting'#10'with ''' + C +
        ''' will be kept; you may remove them yourself if you want to.'#10;
    if not Request.MayBeEmpty then
      Lines := Lines + 'An empty message aborts the commit.'#10;
  end;
  Result := Result + CommentLines(Lines, C);
  var Text: string := NewLine;
  if WhoOf(Request.Author) <> WhoOf(Repo.CommitterIdent) then
    Text := Text + 'Author:    ' + WhoOf(Request.Author) + NewLine;
  if Request.HasDate then
    Text := Text + DateLine(Request);
  if Text <> NewLine then
    Text := Text + NewLine;
  var Changes := DetectRenames(
    Repo.Objects,
    DiffTrees(Repo.Objects, Request.OldTree, Request.Tree)
  );
  var Status := TStatus.Create(
    Repo,
    TPathSpec.Create(Repo, []),
    True,
    TUntrackedMode.Normal,
    False,
    Request.Index
  );
  if Request.IsAmend then
  begin
    Status.Staged := Changes;
    Status.IsFirst := Length(Repo.Objects.ReadCommit(Repo.HeadCommit).Parents) = 0;
  end;
  Result := Result + CommentLines(Text + StatusText(Status), C);
  if Request.Verbose > 0 then
    Result := Result + CommentLines(ScissorsText(C), C) +
        VerboseText(Repo, Changes, Status.Unstaged, Request.Verbose, C);
end;

function FinishMessage(
  const Repo: TRepo;
  const Request: TMessageRequest;
  out Message: string
): Boolean;
begin
  Message := Request.Message;
  var Comment := Request.Comment;
  if Comment = '' then
    Comment := CommentChar(Repo.Config, Message);
  if Request.UsesEditor and not Request.NoHints then
  begin
    if (Message <> '') and not Message.EndsWith(NewLine) then
      Message := Message + NewLine;
    Message := Message + HintText(Repo, Request, Comment);
  end;
  // The hooks and the editor work on a file
  var Path := Repo.GitPath(MessageFile);
  var Shown := Path;
  if Path.StartsWith(Repo.WorkTree + '/') then
    Shown := Path.Substring(Length(Repo.WorkTree) + 1);
  WriteText(Path, Message);
  if not RunCommitHook(
    Repo,
    'prepare-commit-msg',
    [Shown] + Request.Kind,
    Request.UsesEditor,
    Request.IndexPath
  ) then
    Exit(False);
  if Request.UsesEditor then
    try
      EditText(Repo, Path, ReadText(Path));
    except
      on E: EPit do
      begin
        Note(E.Prefix + E.Message);
        Note('Please supply the message using either -m or -F option.');
        Exit(False);
      end;
    end;
  if Request.WithCommitMessageHook and
      not RunCommitHook(Repo, 'commit-msg', [Shown], Request.UsesEditor, Request.IndexPath) then
    Exit(False);
  // Only when someone could change it: another commit at the same time uses the same file
  if Request.UsesEditor or (HookPath(Repo, 'prepare-commit-msg') <> '') or
      Request.WithCommitMessageHook and (HookPath(Repo, 'commit-msg') <> '') then
    Message := ReadText(Path);
  if (Request.Verbose > 0) and Request.UsesEditor then
    Message := CutAtScissors(Message, Comment);
  Message := CleanUp(Message, Request.Mode, Comment);
  Result := True;
  if Request.MayBeEmpty then
    Exit;
  if (Request.Template <> '') and
      (CleanUp(Request.Template, Request.Mode, Comment).Trim <> '') and
      (Message = CleanUp(Request.Template, Request.Mode, Comment)) then
  begin
    Note('Aborting commit; you did not edit the message.');
    Exit(False);
  end;
  if IsEmptyMessage(Message) then
  begin
    Note('Aborting commit due to empty commit message.');
    Exit(False);
  end;
end;

end.
