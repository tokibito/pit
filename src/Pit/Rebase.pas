unit Pit.Rebase;

// The command rebase. Its state is in .git/rebase-merge in the form git has, so that either
// program can go on with what the other one has started.

interface

uses
  Pit.Command,
  Pit.Oid;

procedure RegisterRebase;

// The rebase of a pull
function RebaseForPull(
  const Context: TContext;
  const Onto: TOid;
  const Action: string;
  const Options: TArray<string>
): Integer;

implementation

uses
  Pit.Base,
  Pit.Changes,
  Pit.Checkout,
  Pit.Color,
  Pit.CommitMessage,
  Pit.Committing,
  Pit.Dates,
  Pit.Files,
  Pit.Format,
  Pit.History,
  Pit.Hooks,
  Pit.Index,
  Pit.Merge,
  Pit.Merging,
  Pit.NotesRewrite,
  Pit.Objects,
  Pit.Output,
  Pit.Pack,
  Pit.Patch,
  Pit.Platform,
  Pit.Refs,
  Pit.Repo,
  Pit.Rerere,
  Pit.Revisions,
  Pit.Signing,
  Pit.Stash,
  Pit.Status,
  Pit.Todo,
  Pit.Trailers,
  Pit.WorkTree,
  Pit.Worktrees,
  Puy.Process,
  System.Generics.Collections,
  System.SysUtils;

const
  StateFolder = 'rebase-merge';
  TodoFile = 'git-rebase-todo';
  RewrittenRefs = 'refs/rewritten/';

type
  // What happens to a commit whose changes are there already
  TEmptyAction = (Stop, Drop, Keep);

  // What happens to a message on its way into a commit
  TMessageWay = (
    // Only the hook may change it
    AsIs,
    // Without comments
    Cleaned,
    // The user gets it in an editor
    Edited
  );

  TRebase = class(TRefObject)
  private
    FRepo: TRepo;
    // How the log calls the command
    FAction: string;
    FLastAction: string;
    FEmpty: TEmptyAction;
    // The values of `-X`
    FChoices: TArray<string>;
    FSigning: TSigning;
    FSignKey: string;
    // --committer-date-is-author-date and --ignore-date
    FKeepsDate, FIgnoresDate: Boolean;
    FVerbose: Boolean;
    // Something is in the line of the progress
    FHasProgress: Boolean;
    FSignOff: Boolean;
    FReschedule: Boolean;
    FQuiet: Boolean;
    FAutoUpdate: Boolean;
    // Makes every commit again
    FForce: Boolean;
    FTodo: TArray<TTodoItem>;
    FAt: Integer;
    function PathOf(const Name: string): string;
    procedure Save(const Name, Text: string);
    function Load(const Name: string): string;
    function Has(const Name: string): Boolean;
    procedure Delete(const Name: string);

    procedure LoadTodo;
    procedure SaveTodo;
    // The next command, or an item that is none at the end
    function Following: TTodoItem;
    procedure Take;
    procedure PutBack;

    // Removes what the last stop has left
    procedure ClearStop;
    procedure ClearChain;
    procedure SaveAuthor(const Commit: TCommit);
    // The files that tell where the rebase has stopped
    procedure SaveStop(const Commit: TCommit; const Message: string);
    procedure NoteRewritten(const Id: TOid);
    procedure FlushRewritten;

    function MergeOptions(const Commit: TCommit): TMergeOptions;
    procedure FastForward(const Commit: TCommit);
    // Makes a commit of a tree on top of HEAD, or in place of it
    procedure MakePicked(
      const Tree: TOid;
      const Author, Message, Word: string;
      InPlace, Show: Boolean;
      const Others: TArray<TOid>;
      How: TMessageWay = TMessageWay.AsIs
    );
    procedure Complete(var Details: TCommitDetails);
    function Reword(AllowEmpty: Boolean = True): Boolean;
    procedure ShowProgress;
    procedure ClearProgress;
    procedure AddToChain(const Item: TTodoItem; const Commit: TCommit);
    function PutOff(const Item: TTodoItem; const Commit: TCommit; const E: EPit): Integer;
    // These return -1 to go on, or else the exit code
    function Pick(const Item: TTodoItem): Integer;
    // IsFailed when the editor did not work
    function StopForEdit(
      const Item: TTodoItem;
      const Commit: TCommit;
      IsFailed: Boolean = False
    ): Integer;
    function RunExec(const Item: TTodoItem): Integer;
    function RunMerge(const Item: TTodoItem): Integer;
    procedure RunReset(const Item: TTodoItem);
    procedure SetLabel(const Name: string);
    function FindLabel(const Name: string): TOid;
    procedure MarkRef(const Name: string);

    procedure RunHookOfRewritten;
    procedure Finish;
    procedure DropRewritten;
    procedure UpdateRefs;
    // Brings the changes of --autostash back, or only keeps them
    procedure EndAutoStash(Apply: Boolean);
    function CommitStaged: Boolean;
  public
    constructor Create(const ARepo: TRepo; const AAction: string);
    procedure LoadOptions;
    function Go: Integer;
    function Continue_: Integer;
    function Skip: Integer;
    procedure Abort;
    procedure Quit;
    function EditTodo: Integer;
    function ShowPatch(const Context: TContext): Integer;
  end;

  TStart = record
    Interactive: Boolean;
    Quiet, Verbose, Stat: Boolean;
    Force: Boolean;
    AutoStash: Boolean;
    Reschedule: Boolean;
    SignOff: Boolean;
    // The option for rerere as it was given, or empty
    AutoUpdate: string;
    // `-S` or `--no-gpg-sign` as it was given, or empty
    Sign: string;
    KeepsDate, IgnoresDate: Boolean;
    NoVerify: Boolean;
    UpstreamName: string;
    Root: Boolean;
    Empty: TEmptyAction;
    Strategy: string;
    StrategyOptions: TArray<string>;
    Todo: TTodoOptions;
    Upstream, Onto, Head: TOid;
    OntoName: string;
    // A full name, or empty
    Branch: string;
    // Another branch was given, by this name
    Given: string;
  end;

// Where a branch has left a reference that may have been rewritten since: the commit of its log
// that the branch still has. Zero when there is none, or more than one (git-merge-base, "fork-point")
function ForkPoint(const Repo: TRepo; const Name: string; const Head: TOid): TOid;
begin
  var Full := FullRefName(Repo, Name);
  var Known: TArray<TOid> := [];
  var Tip: TOid;
  if TryResolveCommit(Repo, Name, Tip) then
    Known := [Tip];
  if Full <> '' then
    for var Entry in Repo.Refs.ReadLog(Repo.Refs.FinalName(Full)) do
    begin
      if not Entry.OldId.IsZero then
        Known := Known + [Entry.OldId];
      if not Entry.NewId.IsZero then
        Known := Known + [Entry.NewId];
    end;
  var Best: TArray<TOid> := [];
  for var Id in Known do
  begin
    if TArray.Contains<TOid>(Best, Id) or not Repo.Objects.Exists(Id) or
        not IsAncestor(Repo.Objects, Id, Head) then
      Continue;
    Best := Best + [Id];
  end;
  Result := TOid.Zero;
  for var Id in Best do
  begin
    var IsBest := True;
    for var Other in Best do
      IsBest := IsBest and ((Other = Id) or not IsAncestor(Repo.Objects, Id, Other));
    if IsBest and not Result.IsZero then
      Exit(TOid.Zero);
    if IsBest then
      Result := Id;
  end;
end;

// A commit with nothing in it, which the first commit of a history takes the place of
function EmptyCommit(const Repo: TRepo): TOid;
begin
  Repo.Objects.Write(TObjectKind.Tree, []);
  Result := Repo.Objects.Write(
    TObjectKind.Commit,
    BuildCommit(EmptyTree, [], Repo.CommitterIdent, Repo.CommitterIdent, '')
  );
end;

function PatchOf(const Repo: TRepo; const OldTree, NewTree: TOid): TBytes;
begin
  var Options := TShowOptions.Default;
  Options.Patch := True;
  Result := Capture(
    procedure
    begin
      ShowChanges(
        Repo,
        DetectRenames(Repo.Objects, DiffTrees(Repo.Objects, OldTree, NewTree)),
        Options
      );
    end
  );
end;

procedure ShowStat(const Repo: TRepo; const OldTree, NewTree: TOid; Summary: Boolean);
begin
  var Options := TShowOptions.Default;
  Options.Stat := True;
  Options.Summary := Summary;
  ShowChanges(
    Repo,
    DetectRenames(Repo.Objects, DiffTrees(Repo.Objects, OldTree, NewTree)),
    Options
  );
end;

// Something has to be there that a commit can be melted into
function CheckFirst(const Items: TArray<TTodoItem>): Boolean;
begin
  Result := True;
  for var Item in Items do
  begin
    if not Item.IsCommand or (Item.Verb = TTodoVerb.Drop) then
      Continue;
    if not Item.IsMelt then
      Break;
    var Word := 'squash';
    if Item.Verb = TTodoVerb.Fixup then
      Word := 'fixup';
    Note('error: cannot ''' + Word + ''' without a previous commit');
    Result := False;
  end;
end;

{ TRebase }

constructor TRebase.Create(const ARepo: TRepo; const AAction: string);
begin
  inherited Create;
  FRepo := ARepo;
  FAction := AAction;
  FLastAction := AAction;
end;

function TRebase.PathOf(const Name: string): string;
begin
  Result := FRepo.GitPath(StateFolder + '/' + Name);
end;

procedure TRebase.Save(const Name, Text: string);
begin
  WriteText(PathOf(Name), Text);
end;

function TRebase.Has(const Name: string): Boolean;
begin
  Result := IsFile(PathOf(Name));
end;

function TRebase.Load(const Name: string): string;
begin
  Result := '';
  if Has(Name) then
    Result := ReadText(PathOf(Name));
end;

procedure TRebase.Delete(const Name: string);
begin
  RemoveFile(PathOf(Name));
end;

procedure TRebase.LoadOptions;
begin
  FEmpty := TEmptyAction.Stop;
  if Has('drop_redundant_commits') then
    FEmpty := TEmptyAction.Drop
  else if Has('keep_redundant_commits') then
    FEmpty := TEmptyAction.Keep;
  FSignOff := Has('signoff');
  FReschedule := Has('reschedule-failed-exec');
  FQuiet := Has('quiet');
  FAutoUpdate := WantsAutoUpdate(FRepo);
  if Has('allow_rerere_autoupdate') then
    FAutoUpdate := Load('allow_rerere_autoupdate').Trim = '--rerere-autoupdate';
  FChoices := [];
  for var Word in SplitCommandLine(Load('strategy_opts').Trim) do
    FChoices := FChoices + [Word.TrimLeft(['-'])];
  if Load('strategy').Trim = 'subtree' then
    FChoices := FChoices + ['subtree'];
  FVerbose := Has('verbose');
  FKeepsDate := Has('cdate_is_adate');
  FIgnoresDate := Has('ignore_date');
  var Sign := Load('gpg_sign_opt').Trim;
  FSigning := TSigning.ByConfig;
  if Sign.StartsWith('-S') then
  begin
    FSigning := TSigning.Always;
    FSignKey := Sign.Substring(2);
  end
  else if Sign = '--no-gpg-sign' then
    FSigning := TSigning.Never;
end;

{ The list }

procedure TRebase.LoadTodo;
begin
  var Errors: TArray<string>;
  FTodo := ParseTodo(FRepo, Load(TodoFile), Errors);
  FAt := 0;
  if (Length(FTodo) = 1) and (FTodo[0].Verb = TTodoVerb.Comment) then
    FTodo := [];
  for var Error in Errors do
    Note('error: ' + Error);
  if Length(Errors) > 0 then
    raise EPit.CreateError('please fix this using ''git rebase --edit-todo''.');
end;

procedure TRebase.SaveTodo;
begin
  Save(TodoFile, FormatTodo(FRepo, Copy(FTodo, FAt, Length(FTodo))));
end;

function TRebase.Following: TTodoItem;
begin
  for var I := FAt + 1 to High(FTodo) do
    if FTodo[I].IsCommand then
      Exit(FTodo[I]);
  Result := TTodoItem.Create(TTodoVerb.Comment);
end;

// Moves the current command to the ones that are done
procedure TRebase.Take;
begin
  var Item := FTodo[FAt];
  Inc(FAt);
  SaveTodo;
  Dec(FAt);
  AppendText(PathOf('done'), FormatTodo(FRepo, [Item]));
  if Item.IsCommand then
  begin
    Save('msgnum', (StrToIntDef(Load('msgnum').Trim, 0) + 1).ToString + NewLine);
    if Item.Verb <> TTodoVerb.Noop then
      ShowProgress;
  end;
end;

// Leaves the current command to be done again
procedure TRebase.PutBack;
begin
  SaveTodo;
end;

{ The state of a stop }

procedure TRebase.ClearStop;
begin
  var Names: TArray<string> := ['message', 'author-script', 'stopped-sha', 'amend', 'patch'];
  for var Name in Names do
    Delete(Name);
  FRepo.Refs.RemoveRoot('REBASE_HEAD');
end;

procedure TRebase.ClearChain;
begin
  Delete('current-fixups');
  Delete('message-squash');
  Delete('message-fixup');
end;

function QuoteScript(const Text: string): string;
begin
  Result := '''' + Text.Replace('''', '''\''''') + '''';
end;

function UnquoteScript(const Text: string): string;
begin
  Result := Text.Trim;
  if Result.StartsWith('''') and Result.EndsWith('''') then
    Result := Result.Substring(1, Length(Result) - 2).Replace('''\''''', '''');
end;

procedure TRebase.SaveAuthor(const Commit: TCommit);
begin
  var Name: string;
  var Email: string;
  var Time: Int64;
  var Zone: string;
  SplitIdent(Commit.Author, Name, Email, Time, Zone);
  Save(
    'author-script',
    'GIT_AUTHOR_NAME=' + QuoteScript(Name) + NewLine + 'GIT_AUTHOR_EMAIL=' + QuoteScript(Email) +
        NewLine + 'GIT_AUTHOR_DATE=' + QuoteScript('@' + Time.ToString + ' ' + Zone) + NewLine
  );
end;

procedure TRebase.SaveStop(const Commit: TCommit; const Message: string);
begin
  SaveAuthor(Commit);
  Save('message', Message);
  Save('stopped-sha', Commit.Id.ToHex + NewLine);
  FRepo.Refs.SetDirect('REBASE_HEAD', Commit.Id);
  var OldTree := EmptyTree;
  if Length(Commit.Parents) > 0 then
    OldTree := FRepo.Objects.ReadCommit(Commit.Parents[0]).Tree;
  var Target := TByteBuilder.Create;
  if Length(Commit.Parents) < 2 then
    Target.Add(PatchOf(FRepo, OldTree, Commit.Tree));
  WriteFile(PathOf('patch'), Target.ToBytes);
end;

// Which commits have become which others, for those who want to know after the rebase
procedure TRebase.NoteRewritten(const Id: TOid);
begin
  AppendText(PathOf('rewritten-pending'), Id.ToHex + NewLine);
  if not Following.IsMelt then
    FlushRewritten;
end;

procedure TRebase.FlushRewritten;
begin
  var Text := Load('rewritten-pending');
  if Text = '' then
    Exit;
  var Head := FRepo.HeadCommit.ToHex;
  for var Line in Chomp(Text).Split([NewLine]) do
    AppendText(PathOf('rewritten-list'), Line + ' ' + Head + NewLine);
  Delete('rewritten-pending');
end;

{ Commits }

function TRebase.MergeOptions(const Commit: TCommit): TMergeOptions;
begin
  Result := Default(TMergeOptions);
  Result.Style := StyleOf(FRepo);
  ApplyChoices(FRepo, FChoices, Result);
  Result.Labels.Ours := 'HEAD';
  Result.Labels.Theirs := DescribeCommit(FRepo, Commit);
  Result.Labels.Base := 'parent of ' + Result.Labels.Theirs;
  if Length(Commit.Parents) = 0 then
    Result.Labels.Base := '(empty tree)';
end;

procedure TRebase.FastForward(const Commit: TCommit);
begin
  var Index := TIndex.Create(FRepo.IndexPath, FRepo.WorkTree, True);
  TCheckout.Create(FRepo, Index).Move(
    FRepo.HeadTree,
    Commit.Tree,
    TCheckoutReason.ByMerge
  );
  Index.Save;
  FRepo.Refs.UpdateDirect('HEAD', Commit.Id, FAction + ': fast-forward');
end;

// What the options change about a commit
procedure TRebase.Complete(var Details: TCommitDetails);
begin
  Details.Signing := FSigning;
  Details.SignKey := FSignKey;
  var AuthorDate := Details.Author.Substring(Details.Author.LastIndexOf('>') + 2);
  if FIgnoresDate then
  begin
    // Really the time of now, whatever the environment says
    Details.Author := WhoOf(Details.Author) + ' ' + CurrentTime;
  end;
  if FKeepsDate then
    if FIgnoresDate then
      Details.Committer := ''
    else
      Details.Committer := WhoOf(FRepo.CommitterIdent) + ' ' + AuthorDate;
end;

procedure TRebase.MakePicked(
  const Tree: TOid;
  const Author, Message, Word: string;
  InPlace, Show: Boolean;
  const Others: TArray<TOid>;
  How: TMessageWay
);
begin
  var Details := Default(TCommitDetails);
  Details.Tree := Tree;
  Details.Head := FRepo.HeadCommit;
  if InPlace then
    Details.Parents := FRepo.Objects.ReadCommit(Details.Head).Parents
  else if Details.Head.ToHex = Load('squash-onto').Trim then
    // The first commit of all
    Details.Parents := []
  else
    Details.Parents := [Details.Head];
  Details.Parents := Details.Parents + Others;
  Details.Author := Author;
  Details.Message := Message;
  // What is in place or was in a conflict has it already
  if FSignOff and not InPlace and (How = TMessageWay.AsIs) then
    Details.Message := AddSignoff(Message, WhoOf(FRepo.CommitterIdent), '#', FRepo.Config);
  Complete(Details);
  if How <> TMessageWay.AsIs then
  begin
    var Request := Default(TMessageRequest);
    Request.Message := Details.Message;
    Request.Kind := ['message'];
    Request.UsesEditor := How = TMessageWay.Edited;
    Request.Mode := ParseCleanup(FRepo.Config.Get('commit.cleanup'), Request.UsesEditor);
    // The comments of a squash go in any case
    if How = TMessageWay.Cleaned then
      Request.Mode := TCleanup.Strip;
    Request.Author := Details.Author;
    Request.HasDate := InPlace;
    Request.IsAmend := InPlace;
    Request.MayBeEmpty := not Request.UsesEditor;
    Request.OldTree := EmptyTree;
    if Length(Details.Parents) > 0 then
      Request.OldTree := FRepo.Objects.ReadCommit(Details.Parents[0]).Tree;
    Request.Tree := Tree;
    // It tells the status that this is no stop for an edit
    if (Word <> '') and ((Word <> 'continue') or Has('message-squash')) then
      WriteText(FRepo.GitPath('MERGE_MSG'), Details.Message);
    if not FinishMessage(FRepo, Request, Details.Message) then
      raise EPit.CreateSilent(1);
    RemoveFile(FRepo.GitPath('MERGE_MSG'));
  end
  else
    Details.Message := PrepareMessage(FRepo, Details.Message, 'message');
  // git calls a merge as what it did before
  if Word <> '' then
    FLastAction := FAction + ' (' + Word + ')';
  Details.Action := FLastAction;
  Details.Verbose := False;
  var Old := Details.Head;
  var NewId := MakeCommit(FRepo, Details);
  RunPostCommit(FRepo, How = TMessageWay.Edited);
  if InPlace then
  begin
    // With an editor it is `git commit` that does it, which has set the author
    var Writer := '';
    if How = TMessageWay.Edited then
      Writer := Details.Author;
    RewriteNotes(
      FRepo,
      'amend',
      'Notes added by ''git commit --amend''',
      [Old],
      [NewId],
      Writer
    );
    RunPostRewrite(FRepo, 'amend', [Old], [NewId]);
  end;
  if Show then
    ShowCommitted(FRepo, NewId, InPlace or (Word = 'reword'), Old.IsZero);
end;

// Lets `commit` change the message of the last commit. Returns whether it has done it
function TRebase.Reword(AllowEmpty: Boolean): Boolean;
begin
  var Args: TArray<string> := ['--amend', '--edit'];
  if AllowEmpty then
    Args := Args + ['--allow-empty'];
  if FSigning = TSigning.Always then
    Args := Args + ['-S' + FSignKey]
  else if FSigning = TSigning.Never then
    Args := Args + ['--no-gpg-sign'];
  FLastAction := FAction + ' (reword)';
  LogAction := FLastAction;
  try
    Result := RunOther('commit', Args) = 0;
  finally
    LogAction := '';
  end;
end;

// `Rebasing (1/3)`, which the next one replaces
procedure TRebase.ShowProgress;
begin
  if FQuiet then
    Exit;
  var Text := 'Rebasing (' + Load('msgnum').Trim + '/' + Load('end').Trim + ')';
  if FVerbose then
    ErrorBytes(BytesOf(Text + NewLine))
  else
    ErrorBytes(BytesOf(Text + #13));
end;

procedure TRebase.ClearProgress;
begin
  if not FQuiet and not FVerbose then
    if (HasEnvVar('TERM') or IsWindows) and (EnvVar('TERM') <> 'dumb') then
      ErrorBytes(BytesOf(#13#27'[K'))
    else
      ErrorBytes(BytesOf(#13 + StringOfChar(' ', 80) + #13));
end;

// Every line as a comment
function AsComment(const Text: string): string;
begin
  Result := '';
  for var Line in Chomp(Text).Split([NewLine]) do
    if Line = '' then
      Result := Result + '#'#10
    else
      Result := Result + '# ' + Line + NewLine;
end;

const
  FirstMessage = '# This is the 1st commit message:';
  FirstSkipped = '# The 1st commit message will be skipped:';

// Makes comments of the messages up to here, which are not used after all
function SkipMessages(const Text: string): string;
begin
  Result := '';
  for var Line in Chomp(Text).Split([NewLine]) do
  begin
    var Changed := Line;
    if Line = FirstMessage then
      Changed := FirstSkipped
    else if Line.StartsWith('# This is the commit message #') then
      Changed := '# The commit message #' + Line.Substring(30, Length(Line) - 31) +
          ' will be skipped:'
    else if (Line <> '') and not Line.StartsWith('#') then
      Changed := '# ' + Line;
    Result := Result + Changed + NewLine;
  end;
end;

// Collects the messages of a commit and the ones that are melted into it
procedure TRebase.AddToChain(const Item: TTodoItem; const Commit: TCommit);
begin
  var Message := Commit.Message;
  var IsFixup := Item.Verb = TTodoVerb.Fixup;
  var Number := 2;
  var Text := '';
  var OnlyFixups := True;
  if Has('message-squash') and Has('current-fixups') then
  begin
    Text := Load('message-squash');
    Number := Length(Chomp(Load('current-fixups')).Split([NewLine])) + 2;
    Text := Text.Substring(Text.IndexOf(NewLine) + 1);
    OnlyFixups := Has('message-fixup');
  end
  else
  begin
    ClearChain;
    var First := FRepo.Objects.ReadCommit(FRepo.HeadCommit).Message;
    Text := FirstMessage + NewLine + NewLine + First;
    if IsFixup then
      Save('message-fixup', First);
  end;
  var Replaces := IsFixup and (Item.Flag <> '');
  if Replaces and OnlyFixups then
  begin
    // Skipped messages have no empty lines that are not comments
    if Number = 2 then
      Text := FirstSkipped + NewLine + NewLine +
          AsComment(FRepo.Objects.ReadCommit(FRepo.HeadCommit).Message)
    else
      Text := SkipMessages(Text);
  end;
  Text := '# This is a combination of ' + Number.ToString + ' commits.'#10 + Text + NewLine;
  if IsFixup and not Replaces then
    Text := Text + '# The commit message #' + Number.ToString + ' will be skipped:'#10#10 +
        AsComment(Message)
  else
  begin
    // The subject only says where the commit goes
    var Subject := FirstLine(Message);
    var Body := Message;
    if Subject.StartsWith('amend! ') or
        not (Replaces and OnlyFixups) and
        (Subject.StartsWith('squash! ') or Subject.StartsWith('fixup! ')) then
    begin
      Text := Text + '# This is the commit message #' + Number.ToString + ':'#10#10'# ' + Message;
      Body := Message.Substring(Length(Subject)).TrimLeft([#10]);
    end
    else
      Text := Text + '# This is the commit message #' + Number.ToString + ':'#10#10 + Message;
    if not IsFixup then
      Delete('message-fixup')
    else if OnlyFixups then
      Save('message-fixup', Body);
  end;
  Save('message-squash', Text);
  var Verb := 'squash ';
  if IsFixup then
    Verb := 'fixup ';
  var Chain := Load('current-fixups');
  if Chain <> '' then
    Chain := Chomp(Chain) + NewLine;
  Save('current-fixups', Chain + Verb + Commit.Id.ToHex);
end;

function RescheduledHint(const Line: string): string;
begin
  Result := 'hint: Could not execute the todo command'#10'hint: '#10'hint:     ' + Line +
      #10'hint: '#10 +
      'hint: It has been rescheduled; To edit the command before continuing, please'#10 +
      'hint: edit the todo list first:'#10'hint: '#10 +
      'hint:     git rebase --edit-todo'#10'hint:     git rebase --continue';
end;

function WordOf(Verb: TTodoVerb): string;
begin
  case Verb of
    TTodoVerb.Reword: Result := 'reword';
    TTodoVerb.Edit: Result := 'edit';
    TTodoVerb.Squash: Result := 'squash';
    TTodoVerb.Fixup: Result := 'fixup';
  else
    Result := 'pick';
  end;
end;

function TRebase.StopForEdit(
  const Item: TTodoItem;
  const Commit: TCommit;
  IsFailed: Boolean
): Integer;
begin
  SaveStop(Commit, Commit.Message + NewLine);
  Save('amend', FRepo.HeadCommit.ToHex + NewLine);
  if not IsFailed then
  begin
    ClearProgress;
    Note('Stopped at ' + FRepo.Objects.Abbreviate(Commit.Id) + '...  ' + Item.Text);
  end;
  Note(
    'You can amend the commit now, with'#10#10'  git commit --amend '#10#10 +
        'Once you are satisfied with your changes, run'#10#10'  git rebase --continue'
  );
  Result := 0;
end;

procedure NoteStopped(
  const Repo: TRepo;
  const Commit: TCommit;
  const Subject: string;
  AutoUpdate: Boolean
);
begin
  var Short := Repo.Objects.Abbreviate(Commit.Id);
  Note(
    'error: could not apply ' + Short + '... ' + Commit.Subject + NewLine +
        'hint: Resolve all conflicts manually, mark them as resolved with'#10 +
        'hint: "git add/rm <conflicted_files>", then run "git rebase --continue".'#10 +
        'hint: You can instead skip this commit: run "git rebase --skip".'#10 +
        'hint: To abort and get back to the state before "git rebase", run ' +
        '"git rebase --abort".'
  );
  RememberConflicts(Repo, AutoUpdate);
  Note('Could not apply ' + Short + '... ' + Subject);
end;

// When files are in the way: the command is done again after the user has made room
function TRebase.PutOff(const Item: TTodoItem; const Commit: TCommit; const E: EPit): Integer;
begin
  Note(E.Prefix + E.Message);
  PutBack;
  Note(RescheduledHint(FormatTodo(FRepo, [Item]).Trim));
  SaveAuthor(Commit);
  Result := 1;
end;

function TRebase.Pick(const Item: TTodoItem): Integer;
begin
  Result := -1;
  var Commit := FRepo.Objects.ReadCommit(Item.Id);
  if Length(Commit.Parents) > 1 then
    raise EPit.CreateError(
      'commit ' + Item.Id.ToHex + ' is a merge but no -m option was given.'
    );
  var Head := FRepo.HeadCommit;
  var Word := WordOf(Item.Verb);
  var IsMelt := Item.IsMelt;
  var IsNext := (Commit.FirstParent = Head) or
      Commit.FirstParent.IsZero and (Head.ToHex = Load('squash-onto').Trim);
  if IsNext and not IsMelt and not FForce and not FSignOff then
  begin
    // Already where it should be
    try
      FastForward(Commit);
    except
      on E: EPit do
        Exit(PutOff(Item, Commit, E));
    end;
    if Item.Verb = TTodoVerb.Reword then
      // git does not take an empty commit here
      if not Reword(False) then
      begin
        StopForEdit(Item, Commit, True);
        Exit(1);
      end;
    if Item.Verb = TTodoVerb.Edit then
      Exit(StopForEdit(Item, Commit));
    NoteRewritten(Commit.Id);
    Exit;
  end;

  var ParentTree := EmptyTree;
  if not Commit.FirstParent.IsZero then
    ParentTree := FRepo.Objects.ReadCommit(Commit.FirstParent).Tree;
  var HeadTree := FRepo.HeadTree;
  var Merged := MergeByStrategy(
    FRepo,
    Load('strategy').Trim,
    ParentTree,
    HeadTree,
    Commit.Tree,
    MergeOptions(Commit)
  );
  if IsMelt then
    AddToChain(Item, Commit);
  try
    ApplyMerge(FRepo, Merged, True);
  except
    on E: EPit do
      Exit(PutOff(Item, Commit, E));
  end;
  if not Merged.IsClean then
  begin
    if IsMelt then
    begin
      WriteText(FRepo.GitPath('MERGE_MSG'), Load('message-squash'));
      if not Following.IsMelt and not Has('message-fixup') then
        WriteText(FRepo.GitPath('SQUASH_MSG'), Load('message-squash'));
      SaveStop(Commit, Load('message-squash'));
      Save('amend', Head.ToHex + NewLine);
    end
    else
    begin
      var Message := Commit.Message;
      if FSignOff then
        Message := AddSignoff(Message, WhoOf(FRepo.CommitterIdent), '#', FRepo.Config);
      WriteText(FRepo.GitPath('MERGE_MSG'), Message + ConflictList(Merged.Conflicted));
      SaveStop(Commit, Commit.Message + NewLine);
    end;
    NoteStopped(FRepo, Commit, Item.Text, FAutoUpdate);
    Exit(1);
  end;

  if IsMelt then
  begin
    var Old := FRepo.Objects.ReadCommit(Head);
    if (Merged.Tree <> HeadTree) and not Old.FirstParent.IsZero and
        (Merged.Tree = FRepo.Objects.ReadCommit(Old.FirstParent).Tree) then
    begin
      // The user has to say whether the commit goes or stays
      WriteText(FRepo.GitPath('MERGE_MSG'), Load('message-squash'));
      SaveStop(Commit, Load('message-squash'));
      Save('amend', Head.ToHex + NewLine);
      Note(
        'You asked to amend the most recent commit, but doing so would make'#10 +
            'it empty. You can repeat your command with --allow-empty, or you can'#10 +
            'remove the commit entirely with "git reset HEAD^".'
      );
      var Status := TStatus.Create(FRepo, nil, True, TUntrackedMode.Normal, False);
      // Compared with what would be left of the commit
      Status.Staged := [];
      Status.ShowLong(False);
      EmitLine('No changes');
      Note(
        'Could not apply ' + FRepo.Objects.Abbreviate(Commit.Id) + '... ' + Item.Text
      );
      Exit(1);
    end;
    if Following.IsMelt then
      // More to come: the message is only kept for them
      MakePicked(Merged.Tree, Old.Author, Load('message-squash'), Word, True, False, [])
    else
    begin
      var IsEdited := not Has('message-fixup') or (Item.Flag = '-c');
      var Message := Load('message-squash');
      if Has('message-fixup') and (Item.Flag <> '-c') then
        Message := Load('message-fixup');
      var How := TMessageWay.Cleaned;
      if IsEdited then
        How := TMessageWay.Edited;
      try
        MakePicked(Merged.Tree, Old.Author, Message, Word, True, IsEdited, [], How);
      except
        on E: EPit do
        begin
          if E.Message <> '' then
            Note(E.Prefix + E.Message);
          WriteText(FRepo.GitPath('MERGE_MSG'), Message);
          SaveStop(Commit, Message);
          Save('amend', Head.ToHex + NewLine);
          Note(
            'Could not apply ' + FRepo.Objects.Abbreviate(Commit.Id) + '... ' + Item.Text
          );
          Exit(1);
        end;
      end;
      ClearChain;
    end;
    NoteRewritten(Commit.Id);
    Exit;
  end;

  if (Merged.Tree = HeadTree) and (Commit.Tree <> ParentTree) then
    case FEmpty of
      TEmptyAction.Drop:
      begin
        Note(
          'dropping ' + Commit.Id.ToHex + ' ' + Commit.Subject +
              ' -- patch contents already upstream'
        );
        Exit;
      end;
      TEmptyAction.Stop:
      begin
        SaveStop(Commit, Commit.Message + NewLine);
        WriteText(FRepo.GitPath('MERGE_MSG'), Commit.Message);
        FRepo.Refs.SetDirect('CHERRY_PICK_HEAD', Commit.Id);
        Note(
          'The previous cherry-pick is now empty, possibly due to conflict resolution.'#10 +
              'If you wish to commit it anyway, use:'#10#10'    git commit --allow-empty'#10#10 +
              'Otherwise, please use ''git rebase --skip'''
        );
        var Text := Capture(
          procedure
          begin
            TStatus.Create(
              FRepo,
              nil,
              True,
              TUntrackedMode.Normal,
              False
            ).ShowLong(False);
          end
        );
        Note(Chomp(TextOf(Text)));
        Note(
          'Could not apply ' + FRepo.Objects.Abbreviate(Commit.Id) + '... ' + Item.Text
        );
        Exit(1);
      end;
    end;
  MakePicked(Merged.Tree, Commit.Author, Commit.Message, Word, False, False, []);
  if Item.Verb = TTodoVerb.Reword then
    // The commit is there with its old message when the editor fails
    if not Reword then
    begin
      SaveStop(Commit, Commit.Message + NewLine);
      Note('Could not apply ' + FRepo.Objects.Abbreviate(Commit.Id) + '... ' + Item.Text);
      Exit(1);
    end;
  if Item.Verb = TTodoVerb.Edit then
    Exit(StopForEdit(Item, Commit));
  NoteRewritten(Commit.Id);
end;

{ The other commands }

function TRebase.RunExec(const Item: TTodoItem): Integer;
begin
  Result := -1;
  ClearProgress;
  Note('Executing: ' + Item.Text);
  var Status := ShellCommand(Item.Text, [])
      .Dir(FRepo.WorkTree)
      .Stdin(TStdio.Inherit)
      .Stdout(TStdio.Inherit)
      .Stderr(TStdio.Inherit)
      .Status;
  var IsDirty := HasStagedChanges(FRepo) or HasUnstagedChanges(FRepo);
  if IsDirty then
    if HasUnstagedChanges(FRepo) then
      Note('error: cannot rebase: You have unstaged changes.')
    else
      Note('error: cannot rebase: Your index contains uncommitted changes.');
  var Advice := '';
  if not Status.Success then
  begin
    Advice := 'warning: execution failed: ' + Item.Text + NewLine;
    if IsDirty then
      Advice := Advice + 'and made changes to the index and/or the working tree.'#10;
    Advice := Advice + 'You can fix the problem, and then run'#10#10'  git rebase --continue'#10#10;
    Result := 1;
  end
  else if IsDirty then
  begin
    Advice := 'warning: execution succeeded: ' + Item.Text + NewLine +
        'but left changes to the index and/or the working tree.'#10 +
        'Commit or stash your changes, and then run'#10#10'  git rebase --continue'#10#10;
    Result := 1;
  end;
  if Advice <> '' then
    Note(Advice);
  // The command may have changed the list or the references
  if (Result = 1) and FReschedule then
  begin
    PutBack;
    Note(RescheduledHint('exec ' + Item.Text));
  end;
end;

procedure TRebase.MarkRef(const Name: string);
begin
  var Known := Load('refs-to-delete');
  if not (NewLine + Known).Contains(NewLine + Name + NewLine) then
    Save('refs-to-delete', Known + Name + NewLine);
end;

procedure TRebase.SetLabel(const Name: string);
begin
  if Name.StartsWith('#') or not IsValidRefName(RewrittenRefs + Name) then
    raise EPit.CreateError('illegal label name: ''' + Name + '''');
  var Full := RewrittenRefs + Name;
  MarkRef(Full);
  FRepo.Refs.Update(Full, FRepo.HeadCommit, FAction + ' (label): ''' + Name + '''');
end;

function TRebase.FindLabel(const Name: string): TOid;
begin
  if FRepo.Refs.TryRead(RewrittenRefs + Name, Result) then
    Exit;
  if not TryResolveCommit(FRepo, Name, Result) then
    raise EPit.CreateError('could not resolve ''' + Name + '''');
end;

// A label is one word: what follows is a comment
function FirstWord(const Text: string): string;
begin
  Result := Text;
  if Text.IndexOf(' ') > 0 then
    Result := Text.Substring(0, Text.IndexOf(' '));
end;

procedure TRebase.RunReset(const Item: TTodoItem);
begin
  var Target: TOid;
  var Name := FirstWord(Item.Text);
  if Item.Text.StartsWith('[new root]') then
  begin
    Name := '[new root]';
    // An empty commit, which the first one takes the place of
    if Load('squash-onto') = '' then
      Save('squash-onto', EmptyCommit(FRepo).ToHex + NewLine);
    Target := TOid.Parse(Load('squash-onto').Trim);
  end
  else
    Target := FindLabel(Name);
  var Index := TIndex.Create(FRepo.IndexPath, FRepo.WorkTree, True);
  TCheckout.Create(FRepo, Index).Move(
    FRepo.HeadTree,
    FRepo.Objects.ReadCommit(Target).Tree,
    TCheckoutReason.ByMerge
  );
  Index.Save;
  FLastAction := FAction + ' (reset): ''' + Name + '''';
  if Target <> FRepo.HeadCommit then
    FRepo.Refs.UpdateDirect('HEAD', Target, FLastAction);
end;

function TRebase.RunMerge(const Item: TTodoItem): Integer;
begin
  Result := -1;
  var Names: TArray<string> := [];
  var Title := '';
  var Rest := Item.Text;
  if Rest.StartsWith('# ') or Rest.Contains(' # ') then
  begin
    var Mark := (' ' + Rest).IndexOf(' # ');
    Title := (' ' + Rest).Substring(Mark + 3);
    Rest := (' ' + Rest).Substring(0, Mark);
  end;
  for var Name in Rest.Split([' ']) do
    if Name <> '' then
      Names := Names + [Name];
  if Length(Names) = 0 then
    raise EPit.CreateError('nothing to merge: ''' + Item.Text + '''');
  var Heads: TArray<TOid> := [];
  for var Name in Names do
    Heads := Heads + [FindLabel(Name)];
  var Head := FRepo.HeadCommit;
  var Commit: TCommit := nil;
  if not Item.Id.IsZero then
    Commit := FRepo.Objects.ReadCommit(Item.Id);
  if (Commit <> nil) and not FForce and not FSignOff and
      (Length(Commit.Parents) = Length(Heads) + 1) then
  begin
    // Nothing below it has changed
    var IsSame := Commit.Parents[0] = Head;
    for var I := 0 to High(Heads) do
      IsSame := IsSame and (Commit.Parents[I + 1] = Heads[I]);
    if IsSame then
    begin
      FastForward(Commit);
      if Item.Flag = '-c' then
        Reword;
      NoteRewritten(Commit.Id);
      Exit;
    end;
  end;
  var Message := '';
  var Author := '';
  if Commit <> nil then
  begin
    Message := Commit.Message;
    Author := Commit.Author;
    SaveAuthor(Commit);
  end
  else
  begin
    Author := FRepo.AuthorIdent;
    if Title <> '' then
      Message := Title
    else if Length(Names) > 1 then
      Message := 'Merge branches ''' + string.Join(' ', Names) + ''''
    else
      Message := 'Merge branch ''' + Names[0] + '''';
  end;
  var Tree: TOid;
  if Length(Heads) = 1 then
  begin
    // A branch that is there already has nothing to merge
    if IsAncestor(FRepo.Objects, Heads[0], Head) then
      Exit;
    var Options := Default(TMergeOptions);
    Options.Style := StyleOf(FRepo);
    ApplyChoices(FRepo, FChoices, Options);
    Options.Labels.Ours := 'HEAD';
    Options.Labels.Theirs := Names[0];
    if FRepo.Refs.Exists(RewrittenRefs + Names[0]) then
      Options.Labels.Theirs := RewrittenRefs + Names[0];
    Options.Labels.Base := 'merged common ancestors';
    var Bases := MergeBases(FRepo.Objects, Head, Heads[0]);
    if Length(Bases) = 1 then
      Options.Labels.Base := FRepo.Objects.Abbreviate(Bases[0])
    else if Length(Bases) = 0 then
      Options.Labels.Base := 'empty tree';
    var Merged := MergeCommits(FRepo.Objects, Head, Heads[0], Options);
    if ApplyMerge(FRepo, Merged, True) then
    begin
      WriteText(FRepo.GitPath('MERGE_HEAD'), Heads[0].ToHex + NewLine);
      WriteText(FRepo.GitPath('MERGE_MODE'), 'no-ff');
      WriteText(FRepo.GitPath('MERGE_MSG'), Message);
      RememberConflicts(FRepo, FAutoUpdate);
      if Commit <> nil then
      begin
        SaveStop(Commit, Message + NewLine);
        NoteRewritten(Commit.Id);
        Note(
          'Could not apply ' + FRepo.Objects.Abbreviate(Commit.Id) + '... ' + Item.Text
        );
      end
      else
        Note('Could not merge ' + Item.Text);
      Exit(1);
    end;
    Tree := Merged.Tree;
  end
  else
  begin
    var Hexes: TArray<string> := [];
    for var Id in Heads do
      Hexes := Hexes + [Id.ToHex];
    var Octopus := MergeOctopus(FRepo, Head, Heads, Hexes);
    if not Octopus.IsDone then
    begin
      Note('Merge with strategy octopus failed.');
      PutBack;
      Exit(1);
    end;
    Tree := Octopus.Tree;
  end;
  MakePicked(Tree, Author, Message, '', False, False, Heads);
  if (Commit = nil) or (Item.Flag = '-c') then
    MakePicked(Tree, Author, Message, '', True, True, [], TMessageWay.Edited);
  if Commit <> nil then
    NoteRewritten(Commit.Id);
end;

{ The whole }

function TRebase.Go: Integer;
begin
  LoadTodo;
  Save(
    'end',
    (StrToIntDef(Load('msgnum').Trim, 0) + CountCommands(FTodo)).ToString + NewLine
  );
  while FAt < Length(FTodo) do
  begin
    var Item := FTodo[FAt];
    Take;
    if Item.IsCommand then
      ClearStop;
    var Code := -1;
    case Item.Verb of
      TTodoVerb.Pick, TTodoVerb.Reword, TTodoVerb.Edit, TTodoVerb.Squash, TTodoVerb.Fixup:
        Code := Pick(Item);
      TTodoVerb.Exec:
      begin
        Code := RunExec(Item);
        if Code < 0 then
        begin
          LoadTodo;
          Continue;
        end;
      end;
      TTodoVerb.Break:
      begin
        var Head := FRepo.Objects.ReadCommit(FRepo.HeadCommit);
        ClearProgress;
        Note(
          'Stopped at ' + FRepo.Objects.Abbreviate(Head.Id) + ' (' + Head.Subject + ')'
        );
        Code := 0;
      end;
      TTodoVerb.SetLabel, TTodoVerb.Reset, TTodoVerb.Merge:
        try
          case Item.Verb of
            TTodoVerb.SetLabel: SetLabel(FirstWord(Item.Text));
            TTodoVerb.Reset: RunReset(Item);
          else
            Code := RunMerge(Item);
          end;
        except
          on E: EPit do
          begin
            // The commits after it would be at the wrong place without it
            ClearProgress;
            if E.Message <> '' then
              Note(E.Prefix + E.Message);
            PutBack;
            Note(RescheduledHint(FormatTodo(FRepo, [Item]).Trim));
            Code := 1;
          end;
        end;
      TTodoVerb.UpdateRef:
      begin
        // The new place of the reference is noted until the end
        var Name := Item.Text;
        var Lines := Load('update-refs').Split([NewLine]);
        var I := 0;
        while I + 2 < Length(Lines) do
        begin
          if Lines[I] = Name then
            Lines[I + 2] := FRepo.HeadCommit.ToHex;
          Inc(I, 3);
        end;
        Save('update-refs', string.Join(NewLine, Lines));
      end;
    end;
    if Code >= 0 then
      Exit(Code);
    Inc(FAt);
  end;
  Finish;
  Result := 0;
end;

procedure TRebase.DropRewritten;
begin
  for var Name in Load('refs-to-delete').Split([NewLine]) do
    if (Name <> '') and FRepo.Refs.Exists(Name) then
      FRepo.Refs.Delete(Name);
  if Has('refs-to-delete') then
    RemoveTree(FRepo.GitPath('refs/rewritten'));
end;

procedure TRebase.UpdateRefs;
begin
  var Lines := Load('update-refs').Split([NewLine]);
  var Updated := '';
  var Failed := '';
  var I := 0;
  while I + 2 < Length(Lines) do
  begin
    var OldId := TOid.Parse(Lines[I + 1]);
    var NewId := TOid.Parse(Lines[I + 2]);
    // One that its command was not reached for stays
    if not NewId.IsZero then
      try
        FRepo.Refs.UpdateFrom(Lines[I], OldId, NewId, 'rewritten during rebase');
        Updated := Updated + #9 + Lines[I] + NewLine;
      except
        on E: EPit do
          Failed := Failed + #9 + Lines[I] + NewLine;
      end;
    Inc(I, 3);
  end;
  if FQuiet then
    Exit;
  if Updated <> '' then
    Note('Updated the following refs with --update-refs:'#10 + Chomp(Updated));
  if Failed <> '' then
    Note('Failed to update the following refs with --update-refs:'#10 + Chomp(Failed));
end;

procedure TRebase.EndAutoStash(Apply: Boolean);
begin
  if not Has('autostash') then
    Exit;
  var Id := TOid.Parse(Load('autostash').Trim);
  if Apply then
    ApplyAutoStash(FRepo, Id)
  else
    SaveAutoStash(FRepo, Id);
end;

procedure TRebase.RunHookOfRewritten;
begin
  var OldIds: TArray<TOid> := [];
  var NewIds: TArray<TOid> := [];
  for var Line in Load('rewritten-list').Split([NewLine]) do
    if Line <> '' then
    begin
      OldIds := OldIds + [TOid.Parse(Line.Substring(0, HexSize))];
      NewIds := NewIds + [TOid.Parse(Line.Substring(HexSize + 1))];
    end;
  if Length(OldIds) > 0 then
    RewriteNotes(FRepo, 'rebase', 'Notes added by ''git notes copy''', OldIds, NewIds);
  RunPostRewrite(FRepo, 'rebase', OldIds, NewIds);
end;

procedure TRebase.Finish;
begin
  ClearStop;
  FlushRewritten;
  var Branch := Load('head-name').Trim;
  var Onto := Load('onto').Trim;
  var Head := FRepo.HeadCommit;
  if Branch.StartsWith('refs/') then
  begin
    var OldId := TOid.Parse(Load('orig-head').Trim);
    if OldId <> Head then
      FRepo.Refs.UpdateDirectFrom(
        Branch,
        OldId,
        Head,
        FAction + ' (finish): ' + Branch + ' onto ' + Onto
      );
    FRepo.Refs.SetSymbolic('HEAD', Branch);
    FRepo.Refs.LogOnly('HEAD', Head, Head, FAction + ' (finish): returning to ' + Branch);
  end;
  if Has('verbose') then
    ShowStat(
      FRepo,
      FRepo.Objects.ReadCommit(TOid.Parse(Load('orig-head').Trim)).Tree,
      FRepo.HeadTree,
      False
    );
  EndAutoStash(True);
  // After the hook the references are the new ones
  RunHookOfRewritten;
  ClearProgress;
  if not FQuiet then
    if Branch.StartsWith('refs/') then
      Note('Successfully rebased and updated ' + Branch + '.')
    else
      Note('Successfully rebased and updated detached HEAD.');
  UpdateRefs;
  DropRewritten;
  RemoveTree(FRepo.GitPath(StateFolder));
end;

procedure TRebase.Abort;
begin
  if not Has('orig-head') then
  begin
    // It was interrupted before it had begun
    EndAutoStash(True);
    RemoveTree(FRepo.GitPath(StateFolder));
    Exit;
  end;
  var Branch := Load('head-name').Trim;
  var OldId := TOid.Parse(Load('orig-head').Trim);
  var Index := TIndex.Create(FRepo.IndexPath, FRepo.WorkTree, True);
  try
    TCheckout.Create(FRepo, Index).GoBack(FRepo.Objects.ReadCommit(OldId).Tree);
  except
    on E: EPit do
    begin
      Note(E.Prefix + E.Message);
      raise EPit.Create('could not move back to ' + OldId.ToHex);
    end;
  end;
  Index.Save;
  var Head := FRepo.HeadCommit;
  if Branch.StartsWith('refs/') then
  begin
    FRepo.Refs.SetSymbolic('HEAD', Branch);
    FRepo.Refs.LogOnly('HEAD', Head, OldId, FAction + ' (abort): returning to ' + Branch);
  end
  else if (FRepo.Refs.HeadBranch <> '') or (Head <> OldId) then
    FRepo.Refs.UpdateDirect('HEAD', OldId, FAction + ' (abort): returning to ' + OldId.ToHex);
  ClearOperation(FRepo);
  ForgetConflicts(FRepo);
  FRepo.Refs.RemoveRoot('REBASE_HEAD');
  EndAutoStash(True);
  DropRewritten;
  RemoveTree(FRepo.GitPath(StateFolder));
end;

procedure TRebase.Quit;
begin
  EndAutoStash(False);
  DropRewritten;
  FRepo.Refs.RemoveRoot('REBASE_HEAD');
  RemoveTree(FRepo.GitPath(StateFolder));
end;

// Commits what was staged after a stop. Returns False when the user has to do more
function TRebase.CommitStaged: Boolean;
begin
  var Index := TIndex.Create(FRepo.IndexPath, FRepo.WorkTree);
  if Index.HasConflicts then
  begin
    for var Path in Index.UnmergedPaths do
      EmitLine(Path + ': needs merge');
    EmitLine('You must edit all merge conflicts and then');
    EmitLine('mark them as resolved using git add');
    Exit(False);
  end;
  if HasUnstagedChanges(FRepo) then
  begin
    EmitLine('You must edit all merge conflicts and then');
    EmitLine('mark them as resolved using git add');
    Exit(False);
  end;
  Result := True;
  var IsMerge := IsFile(FRepo.GitPath('MERGE_HEAD'));
  if not IsMerge and not HasStagedChanges(FRepo) then
  begin
    if Has('current-fixups') and not Following.IsMelt then
      ClearChain;
    Exit;
  end;
  // A commit that could not be started has left no message
  if not Has('author-script') or
      not IsMerge and not Has('message') and not Has('amend') then
  begin
    Note(
      'error: you have staged changes in your working tree'#10 +
          'If these changes are meant to be squashed into the previous commit, run:'#10#10 +
          '  git commit --amend '#10#10'If they are meant to go into a new commit, run:'#10#10 +
          '  git commit '#10#10'In both cases, once you''re done, continue with:'#10#10 +
          '  git rebase --continue'#10
    );
    Exit(False);
  end;
  var Head := FRepo.HeadCommit;
  var InPlace := Has('amend');
  if InPlace and (Load('amend').Trim <> Head.ToHex) then
  begin
    Note(
      'error: '#10'You have uncommitted changes in your working tree. Please, commit them'#10 +
          'first and then run ''git rebase --continue'' again.'
    );
    Exit(False);
  end;
  var Author := '';
  var Message := '';
  if InPlace then
  begin
    var Old := FRepo.Objects.ReadCommit(Head);
    Author := Old.Author;
    Message := Old.Message;
  end
  else
  begin
    var Name := '';
    var Email := '';
    var Date := '';
    for var Line in Load('author-script').Split([NewLine]) do
      if Line.StartsWith('GIT_AUTHOR_NAME=') then
        Name := UnquoteScript(Line.Substring(16))
      else if Line.StartsWith('GIT_AUTHOR_EMAIL=') then
        Email := UnquoteScript(Line.Substring(17))
      else if Line.StartsWith('GIT_AUTHOR_DATE=') then
        Date := UnquoteScript(Line.Substring(16));
    if Date.StartsWith('@') then
      Date := Date.Substring(1);
    Author := Name + ' <' + Email + '> ' + Date;
    Message := Load('message');
  end;
  if IsFile(FRepo.GitPath('MERGE_MSG')) then
    Message := ReadText(FRepo.GitPath('MERGE_MSG'))
  else if Has('message-squash') then
    Message := Load('message-squash');
  // Notes about conflicts are not for the user any more
  if not Message.StartsWith('# This is a combination') then
    Message := StripSpace(Message, '#');
  RememberConflicts(FRepo, False);
  var Others: TArray<TOid> := [];
  if IsMerge then
    for var Line in Chomp(ReadText(FRepo.GitPath('MERGE_HEAD'))).Split([NewLine]) do
      Others := Others + [TOid.Parse(Line.Trim)];
  MakePicked(
    WriteTreeOf(Index, FRepo.Objects),
    Author,
    Message,
    'continue',
    InPlace,
    True,
    Others,
    TMessageWay.Edited
  );
  ClearChain;
end;

function TRebase.Continue_: Integer;
begin
  LoadTodo;
  if (Load('done').Trim = '') and not CheckFirst(FTodo) then
    raise EPit.CreateError('please fix this using ''git rebase --edit-todo''.');
  // Before the first command, for `Following`
  FAt := -1;
  if not CommitStaged then
    Exit(1);
  var Stopped := Load('stopped-sha').Trim;
  if Stopped <> '' then
  begin
    // A merge that has stopped was noted already
    var Id: TOid;
    if TOid.TryParse(Stopped, Id) and
        (Length(FRepo.Objects.ReadCommit(Id).Parents) < 2) then
      NoteRewritten(Id);
  end;
  ClearOperation(FRepo);
  Result := Go;
end;

function TRebase.Skip: Integer;
begin
  LoadTodo;
  FAt := -1;
  var Index := TIndex.Create(FRepo.IndexPath, FRepo.WorkTree, True);
  TCheckout.Create(FRepo, Index).GoBack(FRepo.HeadTree);
  Index.Save;
  ClearOperation(FRepo);
  ForgetConflicts(FRepo);
  if (Load('done').Trim = '') and not CheckFirst(FTodo) then
    raise EPit.CreateError('please fix this using ''git rebase --edit-todo''.');
  var Chain := Chomp(Load('current-fixups')).Split([NewLine]);
  if (Load('current-fixups') <> '') and (Load('amend').Trim = FRepo.HeadCommit.ToHex) then
  begin
    var Skipped := Load('stopped-sha').Trim + NewLine;
    if not Following.IsMelt then
    begin
      // The one that is skipped was to be the last one of several
      if Length(Chain) > 1 then
      begin
        var Head := FRepo.Objects.ReadCommit(FRepo.HeadCommit);
        var OnlyFixups := True;
        for var Line in Copy(Chain, 0, High(Chain)) do
          OnlyFixups := OnlyFixups and Line.StartsWith('fixup');
        var Message := Head.Message;
        var How := TMessageWay.Cleaned;
        if not OnlyFixups then
          How := TMessageWay.Edited;
        try
          MakePicked(Head.Tree, Head.Author, Message, 'continue', True, not OnlyFixups, [], How);
        except
          // The editor has failed: the commit is there, and the message can still be changed
          RemoveFile(FRepo.GitPath('MERGE_MSG'));
          Save('current-fixups', string.Join(NewLine, Copy(Chain, 0, High(Chain))));
          raise;
        end;
      end;
      AppendText(PathOf('rewritten-pending'), Skipped);
      ClearChain;
      FlushRewritten;
    end
    else
    begin
      AppendText(PathOf('rewritten-pending'), Skipped);
      // The others go on without its message
      if Length(Chain) > 1 then
      begin
        Save('current-fixups', string.Join(NewLine, Copy(Chain, 0, High(Chain))));
        Save('message-squash', FRepo.Objects.ReadCommit(FRepo.HeadCommit).Message);
      end
      else
        ClearChain;
    end;
  end;
  ClearStop;
  Result := Go;
end;

{ The list in the editor }

function EditSequence(const Repo: TRepo; const Path, Text: string): string;
begin
  var Editor := EnvVar('GIT_SEQUENCE_EDITOR');
  if Editor = '' then
    Editor := Repo.Config.Get('sequence.editor');
  Result := EditText(Repo, Path, Text, Editor);
end;

// Without the comments, and with one empty line where there were several
function CleanTodo(const Text: string): string;
begin
  Result := CleanMessage(Text, True);
end;

// Commits that are no longer in the list
function MissingCommits(const Before, After: TArray<TTodoItem>): TArray<TTodoItem>;
begin
  Result := [];
  var Kept := THashSet<TOid>.Create;
  try
    for var Item in After do
      if not Item.Id.IsZero then
        Kept.Add(Item.Id);
    for var I := High(Before) downto 0 do
      if not Before[I].Id.IsZero and not Kept.Contains(Before[I].Id) then
        Result := Result + [Before[I]];
  finally
    Kept.Free;
  end;
end;

const
  FixAdvice = 'You can fix this with ''git rebase --edit-todo'' and then run ' +
      '''git rebase --continue''.'#10'Or you can abort the rebase with ''git rebase --abort''.';

// Tells about mistakes in a list. Returns False when the rebase cannot go on with it
function CheckTodo(
  const Repo: TRepo;
  const Before, After: TArray<TTodoItem>;
  const Errors: TArray<string>;
  IsStart, WithAdvice: Boolean
): Boolean;
begin
  Result := Length(Errors) = 0;
  for var Error in Errors do
    Note('error: ' + Error);
  if Result and IsStart then
    Result := CheckFirst(After);
  if not Result then
  begin
    if WithAdvice then
      Note(FixAdvice);
    Exit;
  end;
  var Level := Repo.Config.Get('rebase.missingcommitscheck', 'ignore').ToLower;
  if (Level <> 'warn') and (Level <> 'error') then
    Exit;
  var Missing := MissingCommits(Before, After);
  if Length(Missing) = 0 then
    Exit;
  var Text := 'Warning: some commits may have been dropped accidentally.'#10 +
      'Dropped commits (newer to older):'#10;
  for var Item in Missing do
    Text := Text + ' - ' + Repo.Objects.Abbreviate(Item.Id) + ' ' +
        Repo.Objects.ReadCommit(Item.Id).Subject + NewLine;
  Note(
    Text + 'To avoid this message, use "drop" to explicitly remove a commit.'#10#10 +
        'Use ''git config rebase.missingCommitsCheck'' to change the level of warnings.'#10 +
        'The possible behaviours are: ignore, warn, error.'#10#10 + FixAdvice
  );
  Result := Level <> 'error';
end;

function IsStrict(const Repo: TRepo): Boolean;
begin
  Result := Repo.Config.Get('rebase.missingcommitscheck').ToLower = 'error';
end;

function TRebase.EditTodo: Integer;
begin
  var Errors: TArray<string>;
  var Before := ParseTodo(FRepo, CleanTodo(Load(TodoFile)), Errors);
  for var Error in Errors do
    Note('error: ' + Error);
  var HadErrors := Length(Errors) > 0;
  var Letters := FRepo.Config.GetBool('rebase.abbreviatecommands', False);
  var Text := CleanTodo(
    EditSequence(
      FRepo,
      PathOf(TodoFile),
      FormatTodo(FRepo, Before, True, Letters) + TodoHelp('', IsStrict(FRepo)).TrimLeft
    )
  );
  var After := ParseTodo(FRepo, Text, Errors);
  if not CheckTodo(FRepo, Before, After, Errors, Load('done') = '', True) then
  begin
    Save(TodoFile, Text);
    if HadErrors or (Length(Errors) = 0) then
      Save('dropped', '');
    Exit(1);
  end;
  Delete('dropped');
  if (Length(After) = 1) and not After[0].IsCommand then
    After := [];
  Save(TodoFile, FormatTodo(FRepo, After));
  Result := 0;
end;

function TRebase.ShowPatch(const Context: TContext): Integer;
begin
  var Proc: TCommandProc;
  FindCommand('show', Proc);
  Context.Arguments := ['REBASE_HEAD'];
  Result := Proc(Context);
end;

{ Starting }

procedure NeedNoRebase(const Repo: TRepo);
begin
  var Folder := Repo.GitPath(StateFolder);
  if not IsDirectory(Folder) then
    Exit;
  if Folder.StartsWith(Repo.WorkTree + '/') then
    Folder := Folder.Substring(Length(Repo.WorkTree) + 1);
  raise EPit.Create(
    'It seems that there is already a rebase-merge directory, and'#10 +
        'I wonder if you are in the middle of another rebase.  If that is the'#10 +
        'case, please try'#10#9'git rebase (--continue | --abort | --skip)'#10 +
        'If that is not the case, please'#10#9'rm -fr "' + Folder + '"'#10 +
        'and run me again.  I am stopping in case you still have something'#10 +
        'valuable there.'#10
  );
end;

// Whether the commits are in a line on top of Onto already
function IsUpToDate(const Repo: TRepo; const Start: TStart): Boolean;
begin
  if Start.Root then
    Exit(False);
  var Bases := MergeBases(Repo.Objects, Start.Upstream, Start.Head);
  var OntoBases := Bases;
  if Start.Onto <> Start.Upstream then
    OntoBases := MergeBases(Repo.Objects, Start.Onto, Start.Head);
  if (Length(Bases) <> 1) or (Length(OntoBases) <> 1) or (OntoBases[0] <> Start.Onto) or
      (Bases[0] <> Start.Onto) then
    Exit(False);
  var Line := Start.Head;
  while (Line <> Start.Onto) and not Line.IsZero do
  begin
    var Commit := Repo.Objects.ReadCommit(Line);
    if Length(Commit.Parents) > 1 then
      Exit(False);
    Line := Commit.FirstParent;
  end;
  Result := Line = Start.Onto;
end;

// Checks the other branch out that was given
procedure SwitchToGiven(const Repo: TRepo; const Start: TStart; const Action: string);
begin
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
  TCheckout.Create(Repo, Index).Move(Repo.HeadTree, Repo.Objects.ReadCommit(Start.Head).Tree);
  Index.Save;
  var OldId := Repo.HeadCommit;
  var Text := Action + ': checkout ' + Start.Given;
  if Start.Branch = '' then
  begin
    if (Repo.Refs.HeadBranch <> '') or (OldId <> Start.Head) then
      Repo.Refs.UpdateDirect('HEAD', Start.Head, Text);
    Exit;
  end;
  // git says it twice when the branch is the current one
  if Repo.Refs.HeadBranch = Start.Branch then
    Repo.Refs.LogOnly('HEAD', OldId, Start.Head, Text);
  Repo.Refs.SetSymbolic('HEAD', Start.Branch);
  Repo.Refs.LogOnly('HEAD', OldId, Start.Head, Text);
end;

// Goes to the commit where the rebase starts. The index is not locked any more after it
procedure MoveFiles(const Repo: TRepo; const Target: TOid);
begin
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
  TCheckout.Create(Repo, Index).Move(Repo.HeadTree, Repo.Objects.ReadCommit(Target).Tree);
  Index.Save;
end;

// The rebase itself. Stashed are the changes that were put aside, or zero
function DoStart(
  const Repo: TRepo;
  const Start: TStart;
  const Action: string;
  const Stashed: TOid
): Integer;
begin
  if HasUnstagedChanges(Repo) then
    raise EPit.CreateError(
      'cannot rebase: You have unstaged changes.'#10'error: Please commit or stash them.'
    );
  if HasStagedChanges(Repo) then
    raise EPit.CreateError(
      'cannot rebase: Your index contains uncommitted changes.'#10'error: Please commit or stash them.'
    );
  if not Start.Interactive and (Length(Start.Todo.Execs) = 0) and
      not Start.Todo.AutoSquash and IsUpToDate(Repo, Start) then
  begin
    var Name := 'HEAD';
    if Start.Branch <> '' then
      Name := 'Current branch ' + ShortRefName(Start.Branch)
    else if Start.Given <> '' then
      Name := 'Current branch ' + Start.Given;
    if not Start.Force then
    begin
      if Start.Given <> '' then
        SwitchToGiven(Repo, Start, Action);
      if not Start.Quiet then
        EmitLine(Name + ' is up to date.');
      if not Stashed.IsZero then
        ApplyAutoStash(Repo, Stashed);
      Exit(0);
    end;
    if not Start.Quiet then
      EmitLine(Name + ' is up to date, rebase forced.');
  end;

  if not Start.NoVerify and not RunPreRebase(Repo, Start.UpstreamName, Start.Given) then
    raise EPit.Create('The pre-rebase hook refused to rebase.');

  if Start.Stat and not Start.Root then
  begin
    // What the branch gets from the other side
    var Bases := MergeBases(Repo.Objects, Start.Onto, Start.Head);
    var BaseTree := EmptyTree;
    if Length(Bases) > 0 then
    begin
      BaseTree := Repo.Objects.ReadCommit(Bases[0]).Tree;
      if Start.Verbose then
        EmitLine('Changes from ' + Bases[0].ToHex + ' to ' + Start.Onto.ToHex + ':');
    end;
    ShowStat(Repo, BaseTree, Repo.Objects.ReadCommit(Start.Onto).Tree, True);
  end;
  var Options := Start.Todo;
  // As in git 2.43 it needs the list to be shown
  Options.AutoSquash := Options.AutoSquash and Start.Interactive;
  var Todo := MakeTodo(Repo, Start.Upstream, Start.Head, Options);
  var Rebase := TRebase.Create(Repo, Action);
  Rebase.FReschedule := Start.Reschedule;
  var Range := Repo.Objects.Abbreviate(Start.Onto) + ' (';
  if not Start.Upstream.IsZero then
    Range := Repo.Objects.Abbreviate(Start.Upstream) + '..' +
        Repo.Objects.Abbreviate(Start.Head) + ' onto ' + Range
  else
    Range := Repo.Objects.Abbreviate(Start.Head) + ' onto ' + Range;
  if Length(Todo) = 0 then
    Todo := [TTodoItem.Create(TTodoVerb.Noop)];
  Range := Range + CountCommands(Todo).ToString + ' command';
  if CountCommands(Todo) <> 1 then
    Range := Range + 's';
  Range := Range + ')';

  MakeDirectories(Repo.GitPath(StateFolder));
  // First of all, so that `--quit` finds it when the editor never comes back
  if not Stashed.IsZero then
    Rebase.Save('autostash', Stashed.ToHex + NewLine);
  var Backup := FormatTodo(Repo, Todo);
  if Start.Interactive then
    Backup := Backup + TodoHelp(Range, IsStrict(Repo));
  var IsBroken := False;
  if Start.Interactive then
  begin
    var Text := '';
    try
      Text := CleanTodo(
        EditSequence(
          Repo,
          Rebase.PathOf(TodoFile),
          FormatTodo(Repo, Todo, True, Repo.Config.GetBool('rebase.abbreviatecommands', False)) +
              TodoHelp(Range, IsStrict(Repo))
        )
      );
      if Text.Trim = '' then
        raise EPit.CreateError('nothing to do');
    except
      on E: EPit do
      begin
        RemoveTree(Repo.GitPath(StateFolder));
        raise;
      end;
    end;
    var Errors: TArray<string>;
    var Edited := ParseTodo(Repo, Text, Errors);
    if not CheckTodo(Repo, Todo, Edited, Errors, True, True) then
    begin
      IsBroken := True;
      Rebase.Save('dropped', '');
    end;
    Todo := Edited;
  end
  else
  begin
    var Errors: TArray<string>;
    Todo := ParseTodo(Repo, CleanTodo(FormatTodo(Repo, Todo)), Errors);
  end;

  // Commits that would stay as they are do not have to be made again
  var Target := Start.Onto;
  var Skipped := 0;
  if not Start.Force and not IsBroken and not Start.Upstream.IsZero then
    while Skipped < Length(Todo) do
    begin
      if Todo[Skipped].Verb in [TTodoVerb.Drop, TTodoVerb.Noop, TTodoVerb.Comment] then
      begin
        Inc(Skipped);
        Continue;
      end;
      if Todo[Skipped].Verb <> TTodoVerb.Pick then
        Break;
      var Parents := Repo.Objects.ReadCommit(Todo[Skipped].Id).Parents;
      if (Length(Parents) <> 1) or (Parents[0] <> Target) then
        Break;
      Target := Todo[Skipped].Id;
      Inc(Skipped);
    end;
  // The files first: nothing has changed when they cannot be written
  try
    MoveFiles(Repo, Target);
  except
    on E: EPit do
    begin
      RemoveTree(Repo.GitPath(StateFolder));
      raise;
    end;
  end;
  if Start.Branch = '' then
    Rebase.Save('head-name', 'detached HEAD' + NewLine)
  else
    Rebase.Save('head-name', Start.Branch + NewLine);
  Rebase.Save('onto', Start.Onto.ToHex + NewLine);
  Rebase.Save('orig-head', Start.Head.ToHex + NewLine);
  Rebase.Save('interactive', '');
  case Start.Empty of
    TEmptyAction.Drop: Rebase.Save('drop_redundant_commits', '');
    TEmptyAction.Keep: Rebase.Save('keep_redundant_commits', '');
  end;
  if Rebase.FReschedule then
    Rebase.Save('reschedule-failed-exec', '')
  else
    Rebase.Save('no-reschedule-failed-exec', '');
  if Start.SignOff then
    Rebase.Save('signoff', '--signoff');
  if Start.Sign <> '' then
    Rebase.Save('gpg_sign_opt', Start.Sign + NewLine);
  if Start.KeepsDate then
    Rebase.Save('cdate_is_adate', '');
  if Start.IgnoresDate then
    Rebase.Save('ignore_date', '');
  if Start.AutoUpdate <> '' then
    Rebase.Save('allow_rerere_autoupdate', Start.AutoUpdate + NewLine);
  if Start.Quiet then
    Rebase.Save('quiet', '');
  if Start.Verbose then
    Rebase.Save('verbose', '');
  if Start.Strategy <> '' then
    Rebase.Save('strategy', Start.Strategy + NewLine);
  if Length(Start.StrategyOptions) > 0 then
  begin
    var Words := '';
    for var Text in Start.StrategyOptions do
      Words := Words + ' "' + Text + '"';
    Rebase.Save('strategy_opts', Words.TrimLeft + NewLine);
  end;
  if Start.Root and Start.Upstream.IsZero then
    Rebase.Save('squash-onto', Start.Onto.ToHex + NewLine);
  Rebase.Save('end', CountCommands(Todo).ToString + NewLine);
  if Skipped > 0 then
    Rebase.Save('msgnum', Skipped.ToString + NewLine);
  if Skipped > 0 then
    Rebase.Save('done', FormatTodo(Repo, Copy(Todo, 0, Skipped)));
  Rebase.Save(TodoFile, FormatTodo(Repo, Copy(Todo, Skipped, Length(Todo))));
  Rebase.Save(TodoFile + '.backup', Backup);
  if (Skipped > 0) and (Skipped < Length(Todo)) and Todo[Skipped].IsMelt then
    Rebase.Save('rewritten-pending', Target.ToHex + NewLine);
  var Names: TArray<string> := [];
  for var Item in Todo do
    if Item.Verb = TTodoVerb.UpdateRef then
      Names := Names + [Item.Text];
  TArray.Sort<string>(Names);
  var Refs := '';
  for var Name in Names do
  begin
    var OldId: TOid;
    if Repo.Refs.TryRead(Name, OldId) then
      Refs := Refs + Name + NewLine + OldId.ToHex + NewLine + TOid.Zero.ToHex + NewLine;
  end;
  if Refs <> '' then
    Rebase.Save('update-refs', Refs);
  Repo.Refs.SetDirect('ORIG_HEAD', Start.Head);
  var OldHead := Repo.HeadCommit;
  // A detached HEAD that is there already gets no entry in its log
  if (Repo.Refs.HeadBranch <> '') or (Repo.HeadCommit <> Target) then
    Repo.Refs.UpdateDirect('HEAD', Target, Action + ' (start): checkout ' + Start.OntoName);
  RunPostCheckout(Repo, OldHead, Target, True);
  if IsBroken then
    Exit(1);
  Rebase.LoadOptions;
  Rebase.FForce := Start.Force;
  Result := Rebase.Go;
end;

function StartRebase(const Repo: TRepo; const Start: TStart; const Action: string): Integer;
begin
  var Stashed := TOid.Zero;
  if Start.AutoStash then
    Stashed := CreateAutoStash(Repo);
  try
    Result := DoStart(Repo, Start, Action, Stashed);
  except
    on E: EPit do
    begin
      // The rebase has the changes once it is under way
      if Stashed.IsZero or IsFile(Repo.GitPath(StateFolder + '/autostash')) then
        raise;
      Note(E.Prefix + E.Message);
      ApplyAutoStash(Repo, Stashed);
      Result := E.ExitCode;
    end;
  end;
end;

const
  RebaseFlags = 'onto= abort continue skip quit edit-todo show-current-patch q|quiet v|verbose ' +
      'f|force-rebase|no-ff m|merge i|interactive x|exec= autosquash no-autosquash autostash ' +
      'no-autostash root keep-base r|rebase-merges=? no-rebase-merges update-refs ' +
      'no-update-refs reschedule-failed-exec no-reschedule-failed-exec empty= keep-empty ' +
      'k no-keep-empty reapply-cherry-picks no-reapply-cherry-picks X|strategy-option= ' +
      's|strategy= signoff stat n|no-stat no-verify fork-point no-fork-point ' +
      'S|gpg-sign=? no-gpg-sign committer-date-is-author-date ignore-date|reset-author-date ' +
      'rerere-autoupdate no-rerere-autoupdate apply';

function DoRebase(const Context: TContext; const Action: string): Integer;
begin
  var Arguments := Context.Arguments;
  // `-r` takes no value of the argument after it
  var Args := TArgs.Create(Arguments, RebaseFlags);
  var Repo := Context.Repo;
  Repo.NeedWorkTree;
  var InProgress := IsDirectory(Repo.GitPath(StateFolder));
  var Verbs: TArray<string> := [
    'continue',
    'skip',
    'abort',
    'quit',
    'edit-todo',
    'show-current-patch'
  ];
  for var Verb in Verbs do
    if Args.Has(Verb) then
    begin
      if not InProgress then
        raise EPit.Create('No rebase in progress?');
      if Length(Arguments) > 1 then
        raise EPit.CreateError('--' + Verb + ' goes with no other arguments', 129);
      var Rebase := TRebase.Create(Repo, Action);
      Rebase.LoadOptions;
      Result := 0;
      case Verb of
        'continue': Result := Rebase.Continue_;
        'skip': Result := Rebase.Skip;
        'abort': Rebase.Abort;
        'quit': Rebase.Quit;
        'edit-todo': Result := Rebase.EditTodo;
      else
        Result := Rebase.ShowPatch(Context);
      end;
      Exit;
    end;
  NeedNoRebase(Repo);

  var Config := Repo.Config;
  var Start := Default(TStart);
  Start.Interactive := Args.Has('interactive');
  Start.Quiet := Args.Has('quiet');
  Start.Verbose := Args.Has('verbose') and not Start.Quiet;
  if Args.Has('rerere-autoupdate') then
    Start.AutoUpdate := '--rerere-autoupdate'
  else if Args.Has('no-rerere-autoupdate') then
    Start.AutoUpdate := '--no-rerere-autoupdate';
  Start.SignOff := Args.Has('signoff');
  Start.KeepsDate := Args.Has('committer-date-is-author-date');
  Start.IgnoresDate := Args.Has('reset-author-date');
  if Args.Has('gpg-sign') then
    Start.Sign := '-S' + Args.Get('gpg-sign')
  else if Args.Has('no-gpg-sign') then
    Start.Sign := '--no-gpg-sign'
  else if Config.GetBool('commit.gpgsign', False) then
    Start.Sign := '-S';
  Start.NoVerify := Args.Has('no-verify');
  Start.Force := Args.Has('no-ff') or Start.SignOff or Start.KeepsDate or Start.IgnoresDate;
  Start.Stat := not Start.Quiet and not Args.Has('no-stat') and
      (Args.Has('stat') or Start.Verbose or Config.GetBool('rebase.stat', False));
  Start.Reschedule := (Args.Has('reschedule-failed-exec') or
      Config.GetBool('rebase.reschedulefailedexec', False)) and
      not Args.Has('no-reschedule-failed-exec');
  Start.Root := Args.Has('root');
  Start.AutoStash := (Args.Has('autostash') or Config.GetBool('rebase.autostash', False)) and
      not Args.Has('no-autostash');
  if Args.Has('keep-base') then
  begin
    if Args.Has('onto') then
      raise EPit.Create('options ''--keep-base'' and ''--onto'' cannot be used together');
    if Start.Root then
      raise EPit.Create('options ''--keep-base'' and ''--root'' cannot be used together');
  end;
  Start.Todo.AutoSquash := (Args.Has('autosquash') or
      Config.GetBool('rebase.autosquash', False)) and
      not Args.Has('no-autosquash');
  var MergesMode := Config.Get('rebase.rebasemerges', 'false').ToLower;
  if Args.Has('rebase-merges') then
  begin
    if (Args.Get('rebase-merges') <> '') or (MergesMode = 'false') then
      MergesMode := Args.Get('rebase-merges', 'true');
    if MergesMode = '' then
      MergesMode := 'no-rebase-cousins';
  end;
  if Args.Has('no-rebase-merges') then
    MergesMode := 'false';
  case MergesMode of
    'false', 'no', 'off', '0': ;
    'true', 'yes', 'on', '1', 'no-rebase-cousins', '': Start.Todo.Merges := True;
    'rebase-cousins':
    begin
      Start.Todo.Merges := True;
      Start.Todo.Cousins := True;
    end;
  else
    raise EPit.CreateFmt('Unknown rebase-merges mode: %s', [MergesMode]);
  end;
  Start.Todo.UpdateRefs := (Args.Has('update-refs') or
      Config.GetBool('rebase.updaterefs', False)) and not Args.Has('no-update-refs');
  Start.Todo.KeepEmpty := not Args.Has('no-keep-empty');
  Start.Todo.DropKnown := not Args.Has('reapply-cherry-picks') and
      (not Args.Has('keep-base') or Args.Has('no-reapply-cherry-picks'));
  for var Command in Args.GetAll('exec') do
  begin
    if Command.Trim = '' then
      raise EPit.CreateError('empty exec command');
    if Command.Contains(NewLine) then
      raise EPit.CreateError('exec commands cannot contain newlines');
    Start.Todo.Execs := Start.Todo.Execs + [Command];
  end;
  if Start.Interactive then
    Start.Empty := TEmptyAction.Stop
  else if Length(Start.Todo.Execs) > 0 then
    Start.Empty := TEmptyAction.Keep
  else
    Start.Empty := TEmptyAction.Drop;
  if Args.Has('empty') then
    case Args.Get('empty').ToLower of
      'drop': Start.Empty := TEmptyAction.Drop;
      'keep': Start.Empty := TEmptyAction.Keep;
      'ask', 'stop': Start.Empty := TEmptyAction.Stop;
    else
      raise EPit.Create(
        'unrecognized empty type ''' + Args.Get('empty') +
            '''; valid values are "drop", "keep", and "ask".'
      );
    end;
  CheckStrategy(Args.Get('strategy'));
  // Checks the options
  var Probe := Default(TMergeOptions);
  ApplyChoices(Repo, Args.GetAll('strategy-option'), Probe);
  Start.StrategyOptions := Args.GetAll('strategy-option');
  if Args.Has('strategy') or (Length(Start.StrategyOptions) > 0) then
    Start.Strategy := Args.Get('strategy', 'ort');

  var Names := Args.All;
  var UpstreamName := '';
  if not Start.Root then
  begin
    if Length(Names) > 0 then
    begin
      UpstreamName := Names[0];
      Names := Copy(Names, 1, Length(Names));
      if UpstreamName = '-' then
        UpstreamName := '@{-1}';
    end
    else
    begin
      UpstreamName := UpstreamOf(Repo, ShortRefName(Repo.Refs.HeadBranch));
      if UpstreamName = '' then
        raise EPit.CreateError('There is no tracking information for the current branch.');
    end;
    if not TryResolveCommit(Repo, UpstreamName, Start.Upstream) then
      raise EPit.CreateFmt('invalid upstream ''%s''', [UpstreamName]);
  end;
  if Length(Names) > 1 then
    raise EPit.CreateError('too many arguments', 129);
  // Another branch is only checked out when there is nothing to rebase
  Start.Head := Repo.HeadCommit;
  Start.Branch := Repo.Refs.HeadBranch;
  if Length(Names) > 0 then
  begin
    Start.Given := Names[0];
    if not TryResolveCommit(Repo, Names[0], Start.Head) then
      raise EPit.CreateFmt('no such branch/commit ''%s''', [Names[0]]);
    Start.Branch := 'refs/heads/' + Names[0];
    if not Repo.Refs.Exists(Start.Branch) then
      Start.Branch := ''
    else
      CheckUnused(Repo, Start.Branch);
  end;
  if Start.Head.IsZero then
    raise EPit.Create('Could not resolve HEAD to a commit');
  Start.UpstreamName := UpstreamName;
  if Start.Root then
    Start.UpstreamName := '--root';
  // Without a name the upstream may have been rewritten since the branch was made
  if not Start.Root and
      (Args.Has('fork-point') or
      (Length(Args.All) = 0) and not Args.Has('no-fork-point') and
      not Args.Has('keep-base') and Config.GetBool('rebase.forkpoint', True)) then
    Start.Todo.Restrict := ForkPoint(Repo, UpstreamName, Start.Head);
  Start.Todo.CurrentBranch := Start.Branch;

  Start.OntoName := Args.Get('onto', UpstreamName);
  if Args.Has('keep-base') then
  begin
    var Bases := MergeBases(Repo.Objects, Start.Upstream, Start.Head);
    if Length(Bases) <> 1 then
      raise EPit.CreateFmt('''%s'': need exactly one merge base with branch', [UpstreamName]);
    Start.Onto := Bases[0];
    Start.OntoName := UpstreamName + '...';
    if Start.Given <> '' then
      Start.OntoName := Start.OntoName + Start.Given
    else if Start.Branch <> '' then
      Start.OntoName := Start.OntoName + ShortRefName(Start.Branch)
    else
      Start.OntoName := Start.OntoName + 'HEAD';
  end
  else if Start.Root and not Args.Has('onto') then
  begin
    Start.Onto := EmptyCommit(Repo);
    Start.OntoName := Start.Onto.ToHex;
  end
  else if Start.OntoName.Contains('...') then
  begin
    var Dots := Start.OntoName.IndexOf('...');
    var Left := Start.OntoName.Substring(0, Dots);
    var Right := Start.OntoName.Substring(Dots + 3);
    if Left = '' then
      Left := 'HEAD';
    if Right = '' then
      Right := 'HEAD';
    var Bases := MergeBases(
      Repo.Objects,
      ResolveCommit(Repo, Left),
      ResolveCommit(Repo, Right)
    );
    if Length(Bases) <> 1 then
      raise EPit.CreateFmt('''%s'': need exactly one merge base', [Start.OntoName]);
    Start.Onto := Bases[0];
  end
  else if not TryResolveCommit(Repo, Start.OntoName, Start.Onto) then
    raise EPit.CreateFmt('Does not point to a valid commit ''%s''', [Start.OntoName]);
  if Start.Root and Args.Has('onto') then
    Start.Upstream := Start.Onto;
  Result := StartRebase(Repo, Start, Action);
end;

function RunRebase(const Context: TContext): Integer;
begin
  Result := DoRebase(Context, 'rebase');
end;

function RebaseForPull(
  const Context: TContext;
  const Onto: TOid;
  const Action: string;
  const Options: TArray<string>
): Integer;
begin
  Context.Arguments := Options + [Onto.ToHex];
  Result := DoRebase(Context, Action);
end;

procedure RegisterRebase;
begin
  RegisterCommand('rebase', 'Apply the commits of a branch on top of another one', RunRebase);
end;

end.
