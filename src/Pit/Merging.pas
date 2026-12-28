unit Pit.Merging;

// The commands that join histories: merge, cherry-pick, revert and rebase.

interface

uses
  Pit.Command,
  Pit.Oid,
  Pit.Repo;

procedure RegisterMerging;

// The rebase of a pull
function RebaseForPull(const Context: TContext; const Onto: TOid; const Action: string): Integer;

// The merge of a pull. Action is how the log calls the command
function MergeForPull(
  const Repo: TRepo;
  const Id: TOid;
  const Action, Message: string;
  NoFastForward, Quiet: Boolean
): Integer;

implementation

uses
  Pit.Attributes,
  Pit.Base,
  Pit.Changes,
  Pit.Checkout,
  Pit.Committing,
  Pit.Diff,
  Pit.Files,
  Pit.Format,
  Pit.History,
  Pit.Hooks,
  Pit.Index,
  Pit.Merge,
  Pit.Objects,
  Pit.Output,
  Pit.Pack,
  Pit.Patch,
  Pit.Refs,
  Pit.Revisions,
  Pit.Signing,
  Pit.Status,
  Pit.Trailers,
  Pit.WorkTree,
  System.Generics.Collections,
  System.Hash,
  System.SysUtils;

var
  // How the log calls a rebase
  RebaseAction: string;

{ Applying a merged tree }

// Brings the index and the files to the result of a merge. Returns whether there are conflicts.
function ApplyMerge(const Repo: TRepo; const Merged: TTreeMerge): Boolean;
begin
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
  var Checkout := TCheckout.Create(Repo, Index);
  Checkout.Move(Repo.HeadTree, Merged.Tree, TCheckoutReason.ByMerge);
  for var Path in Merged.Conflicted do
    Index.Remove(Path);
  for var Entry in Merged.Stages do
    Index.Put(Entry);
  Index.Save;
  for var Text in Merged.Messages do
    Emit(Text);
  Result := not Merged.IsClean;
end;

function HasStagedChanges(const Repo: TRepo): Boolean;
begin
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
  Result := Index.HasConflicts or
      (Length(DiffTreeIndex(Repo.Objects, Repo.HeadTree, Index)) > 0);
end;

function HasUnstagedChanges(const Repo: TRepo): Boolean;
begin
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
  Result := Index.HasConflicts or
      (Length(TWorkTree.Create(Repo).Changes(Index, nil, True)) > 0);
end;

// As `git reset --merge`: takes back what a merge has done and keeps other local changes
procedure ResetMerge(const Repo: TRepo; const Target: TOid);
begin
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
  var Tree := TWorkTree.Create(Repo);
  var Wanted := TDictionary<string, TFileEntry>.Create;
  try
    for var Item in FlattenTree(Repo.Objects, Repo.Objects.ReadCommit(Target).Tree) do
      Wanted.Add(Item.Path, Item);
    var Removed := TVec<string>.Create;
    for var Entry in Index.Entries do
      if not Wanted.ContainsKey(Entry.Path) and
          ((Removed.Count = 0) or (Removed.Last <> Entry.Path)) then
        Removed.Add(Entry.Path);
    for var Path in Removed.ToArray do
    begin
      Tree.Remove(Path);
      Index.Remove(Path);
    end;
    CheckoutAttributes(Repo).UseTree(Repo.Objects.ReadCommit(Target).Tree);
    for var Item in Wanted.Values do
    begin
      var Entry: TIndexEntry;
      if Index.TryGet(Item.Path, Entry) and (Entry.Id = Item.Id) and (Entry.Mode = Item.Mode) then
        Continue;
      Tree.ClearWay(Item.Path);
      Index.Put(Tree.WriteEntry(Item.Path, Item.Mode, Item.Id));
    end;
  finally
    Wanted.Free;
  end;
  Index.Save;
end;

function StyleOf(const Repo: TRepo): TConflictStyle;
begin
  case Repo.Config.Get('merge.conflictstyle', 'merge') of
    'merge': Result := TConflictStyle.Merge;
    'diff3': Result := TConflictStyle.Diff3;
  else
    raise EPit.CreateFmt(
      'unsupported merge.conflictstyle: %s',
      [Repo.Config.Get('merge.conflictstyle')]
    );
  end;
end;

function FavorOf(const Args: TArgs): TFavor;
begin
  Result := TFavor.None;
  for var Text in Args.GetAll('strategy-option') do
    case Text of
      'ours': Result := TFavor.Ours;
      'theirs': Result := TFavor.Theirs;
    else
      raise EPit.CreateFmt('unknown strategy option: -X%s', [Text]);
    end;
end;

// The list of the conflicts that is added to a message
function ConflictList(const Paths: TArray<string>): string;
begin
  Result := NewLine + '# Conflicts:' + NewLine;
  var Last := '';
  for var Path in Paths do
  begin
    if Path <> Last then
      Result := Result + '#'#9 + Path + NewLine;
    Last := Path;
  end;
end;

procedure SetOrigHead(const Repo: TRepo);
begin
  Repo.Refs.SetDirect('ORIG_HEAD', Repo.HeadCommit);
end;

{ merge }

type
  TMergeSettings = record
    // How the conflicts call the other side
    Name: string;
    // How the log calls the command
    Action: string;
    Message: string;
    NoFastForward: Boolean;
    OnlyFastForward: Boolean;
    Squash: Boolean;
    NoCommit: Boolean;
    Quiet: Boolean;
    NoStat: Boolean;
    AllowUnrelated: Boolean;
    Favor: TFavor;
    NoVerify: Boolean;
    Signing: TSigning;
    SignKey: string;
    // Open an editor for the message
    Edit: Boolean;
  end;

const
  MessageFile = 'MERGE_MSG';

// Lets the hooks and the user see the message of a merge. The merge stays unfinished when one of
// them does not want it
function PrepareMergeMessage(const Repo: TRepo; const Settings: TMergeSettings): string;
begin
  var Raise_: TProc :=
      procedure
      begin
        Note('Not committing merge; use ''git commit'' to complete the merge.');
        raise EPit.CreateSilent(1);
      end;
  var Path := Repo.GitPath(MessageFile);
  var Text := Settings.Message;
  if not Settings.NoVerify and not RunCommitHook(Repo, 'pre-merge-commit', [], Settings.Edit) then
    Raise_();
  var Comment := CommentChar(Repo.Config, Text);
  if Settings.Edit then
    Text := Text +
        CommentLines(
          NewLine + 'Please enter a commit message to explain why this merge is necessary,'#10 +
              'especially if it merges an updated upstream into a topic branch.'#10#10 +
              'Lines starting with ''' + Comment +
              ''' will be ignored, and an empty message aborts'#10 +
              'the commit.'#10,
          Comment
        );
  // As git gives it to the hook
  if not Settings.Edit then
    Text := Chomp(Text);
  WriteText(Path, Text);
  var Shown := Path;
  if Path.StartsWith(Repo.WorkTree + '/') then
    Shown := Path.Substring(Length(Repo.WorkTree) + 1);
  if not RunCommitHook(Repo, 'prepare-commit-msg', [Shown, 'merge'], Settings.Edit) then
    Raise_();
  if Settings.Edit then
    EditText(Repo, Path, ReadText(Path));
  if not Settings.NoVerify and not RunCommitHook(Repo, 'commit-msg', [Shown], Settings.Edit) then
    Raise_();
  Result := CleanUp(
    ReadText(Path),
    ParseCleanup(Repo.Config.Get('commit.cleanup'), Settings.Edit),
    Comment
  );
  if Result = '' then
  begin
    Note('error: Empty commit message.');
    Raise_();
  end;
end;

procedure ShowMerged(const Repo: TRepo; const OldTree, NewTree: TOid);
begin
  var Options := TShowOptions.Default;
  Options.Stat := True;
  Options.Summary := True;
  ShowChanges(
    Repo,
    DetectRenames(Repo.Objects, DiffTrees(Repo.Objects, OldTree, NewTree)),
    Options
  );
end;

function SquashMessage(const Repo: TRepo; const Head, Id: TOid): string;
begin
  Result := 'Squashed commit of the following:' + NewLine;
  var Format := TCommitFormat.Create(Repo, 'medium', False, False, False);
  for var Commit in WalkCommits(Repo.Objects, [Id], [Head], Default(TWalkOptions)) do
    Result := Result + NewLine + Format.Show(Commit);
end;

function DoMerge(const Repo: TRepo; const Id: TOid; const Settings: TMergeSettings): Integer;
begin
  var Head := Repo.HeadCommit;
  if Head.IsZero then
  begin
    // Before the first commit the other one is taken as it is
    var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
    TCheckout.Create(Repo, Index).Move(
      EmptyTree,
      Repo.Objects.ReadCommit(Id).Tree,
      TCheckoutReason.ByMerge
    );
    Index.Save;
    Repo.Refs.UpdateFrom('HEAD', Head, Id, Settings.Action + ': initial pull');
    Exit(0);
  end;
  var Bases := MergeBases(Repo.Objects, Head, Id);
  if (Length(Bases) = 0) and not Settings.AllowUnrelated then
    raise EPit.Create('refusing to merge unrelated histories');
  if (Length(Bases) = 1) and (Bases[0] = Id) then
  begin
    if not Settings.Quiet then
      EmitLine('Already up to date.');
    Exit(0);
  end;
  var OldTree := Repo.HeadTree;
  var CanForward := (Length(Bases) = 1) and (Bases[0] = Head);
  if CanForward and not Settings.NoFastForward then
  begin
    if not Settings.Quiet then
      EmitLine(
        'Updating ' + Repo.Objects.Abbreviate(Head) + '..' + Repo.Objects.Abbreviate(Id)
      );
    var NewTree := Repo.Objects.ReadCommit(Id).Tree;
    var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
    TCheckout.Create(Repo, Index).Move(OldTree, NewTree, TCheckoutReason.ByMerge);
    Index.Save;
    if Settings.Squash then
    begin
      WriteText(Repo.GitPath('SQUASH_MSG'), SquashMessage(Repo, Head, Id));
      EmitLine('Fast-forward');
      EmitLine('Squash commit -- not updating HEAD');
    end
    else
    begin
      SetOrigHead(Repo);
      if not Settings.Quiet then
        EmitLine('Fast-forward');
      Repo.Refs.UpdateFrom('HEAD', Head, Id, Settings.Action + ': Fast-forward');
    end;
    if not Settings.Quiet and not Settings.NoStat then
      ShowMerged(Repo, OldTree, NewTree);
    RunPostMerge(Repo, Settings.Squash);
    Exit(0);
  end;
  if Settings.OnlyFastForward then
    raise EPit.Create('Not possible to fast-forward, aborting.');

  if HasStagedChanges(Repo) then
  begin
    var Names := '';
    for var Change in DiffTreeIndex(
      Repo.Objects,
      OldTree,
      TIndex.Create(Repo.IndexPath, Repo.WorkTree)
    ) do
      Names := Names + ' ' + Change.Path;
    // git puts the changes aside and brings them back, which leaves these traces
    Repo.Refs.UpdateFrom('HEAD', Head, Head, Settings.Action + ': updating HEAD');
    for var Change in DiffTreeIndex(
      Repo.Objects,
      OldTree,
      TIndex.Create(Repo.IndexPath, Repo.WorkTree)
    ) do
      if (Change.Status = 'D') and not StateOf(Repo.FullPath(Change.Path)).Exists then
        RemoveEmptyDirectories(ParentOf(Repo.FullPath(Change.Path)), Repo.WorkTree);
    raise EPit.CreateError(
      'Your local changes to the following files would be overwritten by merge:'#10' ' + Names +
          #10'Merge with strategy ort failed.',
      2
    );
  end;
  var Options := Default(TMergeOptions);
  Options.Labels.Ours := 'HEAD';
  Options.Labels.Theirs := Settings.Name;
  Options.Labels.Base := 'merged common ancestors';
  if Length(Bases) = 1 then
    Options.Labels.Base := Repo.Objects.Abbreviate(Bases[0])
  else if Length(Bases) = 0 then
    Options.Labels.Base := 'empty tree';
  Options.Style := StyleOf(Repo);
  Options.Favor := Settings.Favor;
  SetOrigHead(Repo);
  var Merged := MergeCommits(Repo.Objects, Head, Id, Options);
  var HasConflicts := ApplyMerge(Repo, Merged);
  var Message := Settings.Message;
  if Settings.Squash then
  begin
    WriteText(Repo.GitPath('SQUASH_MSG'), SquashMessage(Repo, Head, Id));
    EmitLine('Squash commit -- not updating HEAD');
  end
  else if HasConflicts or Settings.NoCommit then
  begin
    WriteText(Repo.GitPath('MERGE_HEAD'), Id.ToHex + NewLine);
    var Mode := '';
    if Settings.NoFastForward then
      Mode := 'no-ff';
    WriteText(Repo.GitPath('MERGE_MODE'), Mode);
  end;
  if HasConflicts then
  begin
    if Settings.Squash then
      Message := '';
    WriteText(Repo.GitPath('MERGE_MSG'), Message + ConflictList(Merged.Conflicted));
    EmitLine('Automatic merge failed; fix conflicts and then commit the result.');
    Exit(1);
  end;
  if Settings.Squash or Settings.NoCommit then
  begin
    if not Settings.Squash then
      WriteText(Repo.GitPath('MERGE_MSG'), Message);
    if not Settings.Quiet then
      Note('Automatic merge went well; stopped before committing as requested');
    if Settings.Squash then
      RunPostMerge(Repo, True);
    Exit(0);
  end;
  // What `commit` needs when something keeps this from being finished
  WriteText(Repo.GitPath('MERGE_HEAD'), Id.ToHex + NewLine);
  if Settings.NoFastForward then
    WriteText(Repo.GitPath('MERGE_MODE'), 'no-ff')
  else
    WriteText(Repo.GitPath('MERGE_MODE'), '');
  var Details := Default(TCommitDetails);
  Details.Parents := [Head, Id];
  Details.Author := Repo.AuthorIdent;
  Details.Signing := Settings.Signing;
  Details.SignKey := Settings.SignKey;
  Details.Message := PrepareMergeMessage(Repo, Settings);
  // The first hook may have changed the index
  Details.Tree := WriteTreeOf(TIndex.Create(Repo.IndexPath, Repo.WorkTree), Repo.Objects);
  var NewId := StoreCommit(Repo, Details);
  Repo.Refs.UpdateFrom(
    'HEAD',
    Head,
    NewId,
    Settings.Action + ': Merge made by the ''ort'' strategy.'
  );
  ClearOperation(Repo);
  if not Settings.Quiet then
  begin
    EmitLine('Merge made by the ''ort'' strategy.');
    if not Settings.NoStat then
      ShowMerged(Repo, OldTree, Details.Tree);
  end;
  RunPostMerge(Repo, False);
  Result := 0;
end;

// The first line of the message of a merge
function MergeTitle(const Repo: TRepo; const Name: string): string;
begin
  var Full := FullRefName(Repo, Name);
  if Full.StartsWith('refs/heads/') then
    Result := 'Merge branch ''' + Name + ''''
  else if Full.StartsWith('refs/tags/') then
    Result := 'Merge tag ''' + Name + ''''
  else if Full.StartsWith('refs/remotes/') then
    Result := 'Merge remote-tracking branch ''' + ShortRefName(Full) + ''''
  else
    Result := 'Merge commit ''' + Name + '''';
end;

function IntoText(const Repo: TRepo): string;
begin
  var Branch := Repo.Refs.HeadBranch;
  if Branch = '' then
    Result := ' into HEAD'
  else if (Branch = 'refs/heads/main') or (Branch = 'refs/heads/master') then
    Result := ''
  else
    Result := ' into ' + ShortRefName(Branch);
end;

procedure RequireNoOperation(const Repo: TRepo; const Doing: string);
begin
  if IsFile(Repo.GitPath('MERGE_HEAD')) then
    raise EPit.CreateFmt(
      'You have not concluded your merge (MERGE_HEAD exists).'#10 +
          'Please, commit your changes before you %s.',
      [Doing]
    );
  if IsFile(Repo.GitPath('CHERRY_PICK_HEAD')) then
    raise EPit.CreateFmt(
      'You have not concluded your cherry-pick (CHERRY_PICK_HEAD exists).'#10 +
          'Please, commit your changes before you %s.',
      [Doing]
    );
  if TIndex.Create(Repo.IndexPath, Repo.WorkTree).HasConflicts then
    raise EPit.Create('Exiting because of an unresolved conflict.');
end;

function MergeForPull(
  const Repo: TRepo;
  const Id: TOid;
  const Action, Message: string;
  NoFastForward, Quiet: Boolean
): Integer;
begin
  RequireNoOperation(Repo, 'merge');
  var Settings := Default(TMergeSettings);
  Settings.Name := Id.ToHex;
  Settings.Action := Action;
  Settings.Message := Message;
  Settings.NoFastForward := NoFastForward;
  Settings.Quiet := Quiet;
  Result := DoMerge(Repo, Id, Settings);
end;

function RunMerge(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'm|message= F|file= no-ff ff-only ff squash commit no-commit abort continue quit q|quiet ' +
        'no-edit X|strategy-option= s|strategy= allow-unrelated-histories stat n no-stat ' +
        'e|edit S|gpg-sign=? no-gpg-sign no-verify verify-signatures no-verify-signatures ' +
        'signoff cleanup='
  );
  var Repo := Context.Repo;
  Repo.NeedWorkTree;
  if Args.Has('abort') then
  begin
    if not IsFile(Repo.GitPath('MERGE_HEAD')) then
      raise EPit.Create('There is no merge to abort (MERGE_HEAD missing).');
    var Head := Repo.HeadCommit;
    ResetMerge(Repo, Head);
    Repo.Refs.SetDirect('ORIG_HEAD', Head);
    Repo.Refs.UpdateFrom('HEAD', Head, Head, 'reset: moving to HEAD');
    ClearOperation(Repo);
    Exit(0);
  end;
  if Args.Has('continue') then
  begin
    if not IsFile(Repo.GitPath('MERGE_HEAD')) then
      raise EPit.Create('There is no merge in progress (MERGE_HEAD missing).');
    var Proc: TCommandProc;
    FindCommand('commit', Proc);
    Context.Arguments := [];
    Exit(Proc(Context));
  end;
  if Args.Has('quit') then
  begin
    ClearOperation(Repo);
    Exit(0);
  end;
  RequireNoOperation(Repo, 'merge');
  var Names := Args.All;
  if Length(Names) = 0 then
  begin
    var Upstream := UpstreamOf(Repo, ShortRefName(Repo.Refs.HeadBranch));
    if Upstream = '' then
      raise EPit.Create('No remote for the current branch.');
    Names := [ShortRefName(Upstream)];
  end;
  if Length(Names) > 1 then
    raise EPit.Create('merging more than one commit at a time is not supported');
  if Args.Has('strategy') and (Args.Get('strategy') <> 'ort') and
      (Args.Get('strategy') <> 'recursive') then
    raise EPit.CreateFmt('merge strategy ''%s'' is not supported', [Args.Get('strategy')]);
  var Id: TOid;
  if not TryResolveCommit(Repo, Names[0], Id) then
    raise EPit.CreateError('merge: ' + Names[0] + ' - not something we can merge');
  var Settings := Default(TMergeSettings);
  Settings.Name := Names[0];
  Settings.Action := 'merge ' + Names[0];
  Settings.NoFastForward := Args.Has('no-ff');
  Settings.OnlyFastForward := Args.Has('ff-only');
  Settings.Squash := Args.Has('squash');
  Settings.NoCommit := Args.Has('no-commit');
  Settings.Quiet := Args.Has('quiet');
  Settings.NoStat := Args.Has('no-stat') or Args.Has('n');
  Settings.AllowUnrelated := Args.Has('allow-unrelated-histories');
  Settings.Favor := FavorOf(Args);
  if Args.Has('message') then
  begin
    for var Text in Args.GetAll('message') do
    begin
      if Settings.Message <> '' then
        Settings.Message := Settings.Message + NewLine;
      Settings.Message := Settings.Message + Chomp(Text) + NewLine;
    end;
  end
  else if Args.Has('file') then
    Settings.Message := ReadText(Context.FullPath(Args.Get('file')))
  else
    Settings.Message := MergeTitle(Repo, Names[0]) + IntoText(Repo) + NewLine;
  if Args.Has('signoff') then
    Settings.Message := AddSignoff(
      Settings.Message,
      Repo.CommitterIdent.Substring(0, Repo.CommitterIdent.LastIndexOf('>') + 1),
      '#',
      Repo.Config
    );
  Settings.NoVerify := Args.Has('no-verify');
  Settings.Signing := SigningOf(Args);
  Settings.SignKey := Args.Get('gpg-sign');
  Settings.Edit := Args.Has('edit');
  if Args.Has('cleanup') then
    Repo.Config.Override('commit.cleanup', Args.Get('cleanup'));
  if Args.Has('verify-signatures') or
      not Args.Has('no-verify-signatures') and
      Repo.Config.GetBool('merge.verifysignatures', False) then
    // Not when there is nothing to merge
    if Repo.HeadCommit.IsZero or not IsAncestor(Repo.Objects, Id, Repo.HeadCommit) then
      RequireSignature(Repo, Id, Args.Has('quiet'));
  Result := DoMerge(Repo, Id, Settings);
end;

{ cherry-pick and revert }

type
  TPickAction = (Pick, Undo, Rebase);

  TPickResult = (Done, Conflict, Empty);

  TPickOptions = record
    Action: TPickAction;
    // Of a merge: the parent the changes are taken against, from 1; 0 for no merge
    Mainline: Integer;
    NoCommit: Boolean;
    AddOrigin: Boolean;
    AllowEmpty: Boolean;
    KeepRedundant: Boolean;
    Favor: TFavor;
    Quiet: Boolean;
    Signing: TSigning;
    SignKey: string;
    SignOff: Boolean;
    Edit: Boolean;
  end;

function DescribeCommit(const Repo: TRepo; const Commit: TCommit): string;
begin
  Result := Repo.Objects.Abbreviate(Commit.Id) + ' (' + Commit.Subject + ')';
end;

var
  // The last commit that PickCommit has made
  Made: TOid;

// Applies the changes of a commit, or takes them back, on top of HEAD
function PickCommit(const Repo: TRepo; const Id: TOid; const Options: TPickOptions): TPickResult;
begin
  var Commit := Repo.Objects.ReadCommit(Id);
  var ParentTree := EmptyTree;
  var ParentId := TOid.Zero;
  if Length(Commit.Parents) > 1 then
  begin
    if Options.Mainline = 0 then
      raise EPit.CreateError(
        'commit ' + Id.ToHex + ' is a merge but no -m option was given.'#10 +
            'fatal: cherry-pick failed',
        128
      );
    if Options.Mainline > Length(Commit.Parents) then
      raise EPit.CreateError(
        'commit ' + Id.ToHex + ' does not have parent ' + Options.Mainline.ToString,
        128
      );
    ParentId := Commit.Parents[Options.Mainline - 1];
  end
  else if Options.Mainline > 0 then
    raise EPit.CreateError(
      'mainline was specified but commit ' + Id.ToHex + ' is not a merge.',
      128
    )
  else
    ParentId := Commit.FirstParent;
  if not ParentId.IsZero then
    ParentTree := Repo.Objects.ReadCommit(ParentId).Tree;

  var MergeSettings := Default(TMergeOptions);
  MergeSettings.Style := StyleOf(Repo);
  MergeSettings.Favor := Options.Favor;
  MergeSettings.Labels.Ours := 'HEAD';
  var ParentLabel := 'parent of ' + DescribeCommit(Repo, Commit);
  if Length(Commit.Parents) = 0 then
    ParentLabel := '(empty tree)';
  var Message := Commit.Message;
  var Base := ParentTree;
  var Theirs := Commit.Tree;
  if Options.Action = TPickAction.Undo then
  begin
    Base := Commit.Tree;
    Theirs := ParentTree;
    MergeSettings.Labels.Base := DescribeCommit(Repo, Commit);
    MergeSettings.Labels.Theirs := ParentLabel;
    var Title := 'Revert "' + Commit.Subject + '"';
    // Taking back a revert
    if Commit.Subject.StartsWith('Revert "') and
        not Commit.Subject.StartsWith('Revert "Revert "') then
      Title := 'Reapply ' + Commit.Subject.Substring(7);
    Message := Title + NewLine + NewLine + 'This reverts commit ' +
        Id.ToHex;
    if Options.Mainline > 0 then
      Message := Message + ', reversing'#10'changes made to ' + ParentId.ToHex;
    Message := Message + '.' + NewLine;
  end
  else
  begin
    MergeSettings.Labels.Base := ParentLabel;
    MergeSettings.Labels.Theirs := DescribeCommit(Repo, Commit);
    if Options.AddOrigin then
      Message := Chomp(Message) + NewLine + NewLine + '(cherry picked from commit ' + Id.ToHex +
          ')' + NewLine;
  end;

  if Options.SignOff then
    Message := AddSignoff(
      Message,
      Repo.CommitterIdent.Substring(0, Repo.CommitterIdent.LastIndexOf('>') + 1),
      '#',
      Repo.Config
    );

  var Head := Repo.HeadCommit;
  var OldTree := Repo.HeadTree;
  var Index: TIndex := nil;
  if Options.NoCommit then
  begin
    // On top of what is staged
    Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
    OldTree := WriteTreeOf(Index, Repo.Objects);
  end;
  var Merged := MergeTrees(Repo.Objects, Base, OldTree, Theirs, MergeSettings);
  if Options.NoCommit then
  begin
    TCheckout.Create(Repo, Index).Move(OldTree, Merged.Tree, TCheckoutReason.ByMerge);
    for var Path in Merged.Conflicted do
      Index.Remove(Path);
    for var Entry in Merged.Stages do
      Index.Put(Entry);
    Index.Save;
    for var Text in Merged.Messages do
      Emit(Text);
  end
  else
    ApplyMerge(Repo, Merged);

  var HeadName := 'CHERRY_PICK_HEAD';
  if Options.Action = TPickAction.Undo then
    HeadName := 'REVERT_HEAD';
  if not Merged.IsClean then
  begin
    WriteText(Repo.GitPath('MERGE_MSG'), Message + ConflictList(Merged.Conflicted));
    if (Options.Action <> TPickAction.Rebase) and not Options.NoCommit then
      WriteText(Repo.GitPath(HeadName), Id.ToHex + NewLine);
    Exit(TPickResult.Conflict);
  end;
  if Options.NoCommit then
  begin
    WriteText(Repo.GitPath('MERGE_MSG'), Message);
    Exit(TPickResult.Done);
  end;
  if Merged.Tree = Repo.HeadTree then
  begin
    var WasEmpty := Commit.Tree = ParentTree;
    if Options.Action = TPickAction.Rebase then
    begin
      // Commits that were empty from the start are kept
      if not WasEmpty then
        Exit(TPickResult.Empty);
    end
    else if not (Options.KeepRedundant or (Options.AllowEmpty and WasEmpty)) then
    begin
      if Options.Action = TPickAction.Pick then
      begin
        WriteText(Repo.GitPath('MERGE_MSG'), Message);
        WriteText(Repo.GitPath(HeadName), Id.ToHex + NewLine);
      end;
      Exit(TPickResult.Empty);
    end;
  end;
  var Details := Default(TCommitDetails);
  Details.Tree := Merged.Tree;
  Details.Head := Head;
  Details.Parents := [];
  if not Head.IsZero then
    Details.Parents := [Head];
  Details.Author := Commit.Author;
  if Options.Action = TPickAction.Undo then
    Details.Author := Repo.AuthorIdent;
  Details.Signing := Options.Signing;
  Details.SignKey := Options.SignKey;
  if Options.Edit then
  begin
    WriteText(Repo.GitPath(MessageFile), Message);
    if Options.Action = TPickAction.Pick then
      WriteText(Repo.GitPath(HeadName), Id.ToHex + NewLine);
    // `commit` asks the user, and runs all the hooks
    var Proc: TCommandProc;
    FindCommand('commit', Proc);
    var Context := TContext.Create;
    Context.Directory := Repo.WorkTree;
    Context.Overrides := [];
    Context.Arguments := ['-e'];
    case Options.Signing of
      TSigning.Always: Context.Arguments := Context.Arguments + ['-S' + Options.SignKey];
      TSigning.Never: Context.Arguments := Context.Arguments + ['--no-gpg-sign'];
    end;
    if Proc(Context) <> 0 then
      raise EPit.CreateSilent(1);
    Exit(TPickResult.Done);
  end;
  Details.Message := PrepareMessage(Repo, Message, 'message');
  case Options.Action of
    TPickAction.Pick: Details.Action := 'cherry-pick';
    TPickAction.Undo: Details.Action := 'revert';
  else
    Details.Action := RebaseAction + ' (pick)';
  end;
  Details.Verbose := not Options.Quiet;
  Details.ShowDate := True;
  Made := MakeCommit(Repo, Details);
  RunPostCommit(Repo);
  Result := TPickResult.Done;
end;

const
  Sequencer = 'sequencer';

function WordOf(Action: TPickAction): string;
begin
  if Action = TPickAction.Undo then
    Result := 'revert'
  else
    Result := 'cherry-pick';
end;

procedure SaveTodo(const Repo: TRepo; const Ids: TArray<TOid>; Action: TPickAction);
begin
  var Verb := 'pick';
  if Action = TPickAction.Undo then
    Verb := 'revert';
  var Text := '';
  for var Id in Ids do
    Text := Text + Verb + ' ' + Repo.Objects.Abbreviate(Id) + ' ' +
        Repo.Objects.ReadCommit(Id).Subject + NewLine;
  MakeDirectories(Repo.GitPath(Sequencer));
  WriteText(Repo.GitPath(Sequencer + '/todo'), Text);
end;

procedure SaveSafety(const Repo: TRepo);
begin
  WriteText(Repo.GitPath(Sequencer + '/abort-safety'), Repo.HeadCommit.ToHex + NewLine);
end;

function LoadTodo(const Repo: TRepo): TArray<TOid>;
begin
  Result := [];
  var Path := Repo.GitPath(Sequencer + '/todo');
  if IsFile(Path) then
    for var Line in Chomp(ReadText(Path)).Split([NewLine]) do
      if Line <> '' then
        Result := Result + [ResolveCommit(Repo, Line.Split([' '])[1])];
end;

// Picks the commits in order. Stops at the first one that needs help.
function PickAll(const Repo: TRepo; const Ids: TArray<TOid>; const Options: TPickOptions): Integer;
begin
  for var I := 0 to High(Ids) do
  begin
    var IsSequence := IsDirectory(Repo.GitPath(Sequencer));
    if IsSequence then
      SaveTodo(Repo, Copy(Ids, I, Length(Ids)), Options.Action);
    var Outcome := PickCommit(Repo, Ids[I], Options);
    if (Outcome <> TPickResult.Done) and IsSequence then
      SaveSafety(Repo);
    var Commit := Repo.Objects.ReadCommit(Ids[I]);
    if Outcome = TPickResult.Conflict then
    begin
      var Verb := 'apply';
      if Options.Action = TPickAction.Undo then
        Verb := 'revert';
      Note(
        'error: could not ' + Verb + ' ' + Repo.Objects.Abbreviate(Ids[I]) + '... ' +
            Commit.Subject
      );
      Note(
        'hint: After resolving the conflicts, mark them with'#10 +
            'hint: "git add/rm <pathspec>", then run'#10'hint: "git ' + WordOf(Options.Action) +
            ' --continue".'
      );
      Exit(1);
    end;
    if Outcome = TPickResult.Empty then
    begin
      var Status := TStatus.Create(
        Repo,
        nil,
        True,
        TUntrackedMode.Normal,
        False
      );
      Status.ShowLong(False);
      Note(
        'The previous cherry-pick is now empty, possibly due to conflict resolution.'#10 +
            'If you wish to commit it anyway, use:'#10#10'    git commit --allow-empty'#10#10 +
            'Otherwise, please use ''git cherry-pick --skip'''
      );
      Exit(1);
    end;
    if IsSequence then
      SaveSafety(Repo);
  end;
  RemoveTree(Repo.GitPath(Sequencer));
  Result := 0;
end;

function RunPick(const Context: TContext; Action: TPickAction): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'n|no-commit x m|mainline= abort continue skip quit allow-empty keep-redundant-commits ' +
        'X|strategy-option= no-edit ff strategy= e|edit S|gpg-sign=? no-gpg-sign s|signoff'
  );
  var Repo := Context.Repo;
  Repo.NeedWorkTree;
  var HeadPath := Repo.GitPath('CHERRY_PICK_HEAD');
  if Action = TPickAction.Undo then
    HeadPath := Repo.GitPath('REVERT_HEAD');
  var InProgress := IsFile(HeadPath) or IsDirectory(Repo.GitPath(Sequencer));
  var Options := Default(TPickOptions);
  Options.Action := Action;
  Options.Mainline := Args.GetInt('mainline', 0);
  Options.NoCommit := Args.Has('no-commit');
  Options.AddOrigin := Args.Has('x');
  Options.AllowEmpty := Args.Has('allow-empty');
  Options.KeepRedundant := Args.Has('keep-redundant-commits');
  Options.Favor := FavorOf(Args);
  Options.Signing := SigningOf(Args);
  Options.SignKey := Args.Get('gpg-sign');
  Options.SignOff := Args.Has('signoff');
  Options.Edit := Args.Has('edit');
  if (Args.Has('abort') or Args.Has('continue') or Args.Has('skip')) and
      not InProgress then
    raise EPit.CreateError(
      'no cherry-pick or revert in progress'#10'fatal: ' + WordOf(Action) + ' failed',
      128
    );
  if Args.Has('quit') then
  begin
    ClearOperation(Repo);
    RemoveTree(Repo.GitPath(Sequencer));
    Exit(0);
  end;
  if Args.Has('abort') then
  begin
    var Target := Repo.HeadCommit;
    if IsFile(Repo.GitPath(Sequencer + '/head')) then
      Target := TOid.Parse(ReadText(Repo.GitPath(Sequencer + '/head')).Trim);
    ResetMerge(Repo, Target);
    SetOrigHead(Repo);
    Repo.Refs.Update('HEAD', Target, 'reset: moving to ' + Target.ToHex);
    ClearOperation(Repo);
    RemoveTree(Repo.GitPath(Sequencer));
    Exit(0);
  end;
  if Args.Has('continue') or Args.Has('skip') then
  begin
    if Args.Has('skip') then
    begin
      var Head := Repo.HeadCommit;
      ResetMerge(Repo, Head);
      SetOrigHead(Repo);
      Repo.Refs.UpdateFrom('HEAD', Head, Head, 'reset: moving to ' + Head.ToHex);
      ClearOperation(Repo);
    end
    else if IsFile(HeadPath) then
    begin
      var Proc: TCommandProc;
      FindCommand('commit', Proc);
      Context.Arguments := [];
      Result := Proc(Context);
      if Result <> 0 then
        Exit;
    end;
    var Rest := LoadTodo(Repo);
    Exit(PickAll(Repo, Copy(Rest, 1, Length(Rest)), Options));
  end;

  if Length(Args.All) = 0 then
    raise EPit.CreateError('usage: pit ' + WordOf(Action) + ' [<options>] <commit>...', 129);
  if TIndex.Create(Repo.IndexPath, Repo.WorkTree).HasConflicts then
    raise EPit.CreateError(
      WordOf(Action) + ' is not possible because you have unmerged files.'#10 +
          'hint: Fix them up in the work tree, and then use ''git add/rm <file>'''#10 +
          'hint: as appropriate to mark resolution and make a commit.'#10 +
          'fatal: ' + WordOf(Action) + ' failed',
      128
    );
  if not Options.NoCommit and HasStagedChanges(Repo) then
    raise EPit.CreateError(
      'your local changes would be overwritten by ' + WordOf(Action) + '.'#10 +
          'hint: commit your changes or stash them to proceed.'#10 +
          'fatal: ' + WordOf(Action) + ' failed',
      128
    );
  // Ranges give their commits from the oldest one on, single commits are taken as they come
  var Ids: TArray<TOid> := [];
  var Revisions := Default(TRevisionSet);
  var IsRange := False;
  for var Name in Args.All do
  begin
    IsRange := IsRange or Name.Contains('..') or Name.StartsWith('^');
    if not TryAddRevision(Repo, Name, Revisions) then
      raise EPit.CreateFmt('bad revision ''%s''', [Name]);
  end;
  if IsRange then
  begin
    var Walk := Default(TWalkOptions);
    Walk.Order := TWalkOrder.Topological;
    Walk.Reversed := Action <> TPickAction.Undo;
    for var Commit in WalkCommits(Repo.Objects, Revisions.Shown, Revisions.Hidden, Walk) do
      Ids := Ids + [Commit.Id];
    if Length(Ids) = 0 then
      raise EPit.CreateError(
        'empty commit set passed'#10'fatal: ' + WordOf(Action) + ' failed',
        128
      );
  end
  else
    Ids := Revisions.Shown;
  if InProgress and (Length(Ids) > 1) then
    raise EPit.CreateError(
      WordOf(Action) + ' is already in progress'#10'fatal: ' + WordOf(Action) + ' failed',
      128
    );
  if Args.Has('ff') and (Length(Ids) = 1) and
      (Repo.Objects.ReadCommit(Ids[0]).FirstParent = Repo.HeadCommit) then
  begin
    var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
    TCheckout.Create(Repo, Index).Move(Repo.HeadTree, Repo.Objects.ReadCommit(Ids[0]).Tree);
    Index.Save;
    Repo.Refs.UpdateFrom(
      'HEAD',
      Repo.Objects.ReadCommit(Ids[0]).FirstParent,
      Ids[0],
      'cherry-pick: fast-forward'
    );
    Exit(0);
  end;
  if (Length(Ids) > 1) and not Options.NoCommit then
  begin
    MakeDirectories(Repo.GitPath(Sequencer));
    WriteText(Repo.GitPath(Sequencer + '/head'), Repo.HeadCommit.ToHex + NewLine);
    SaveSafety(Repo);
  end;
  Result := PickAll(Repo, Ids, Options);
end;

function RunCherryPick(const Context: TContext): Integer;
begin
  Result := RunPick(Context, TPickAction.Pick);
end;

function RunRevert(const Context: TContext): Integer;
begin
  Result := RunPick(Context, TPickAction.Undo);
end;

{ rebase }

const
  StateFolder = 'rebase-merge';

function StatePath(const Repo: TRepo; const Name: string): string;
begin
  Result := Repo.GitPath(StateFolder + '/' + Name);
end;

procedure SaveState(const Repo: TRepo; const Name, Text: string);
begin
  WriteText(StatePath(Repo, Name), Text);
end;

function LoadState(const Repo: TRepo; const Name: string): string;
begin
  Result := '';
  if IsFile(StatePath(Repo, Name)) then
    Result := ReadText(StatePath(Repo, Name));
end;

// A name for the changes of a commit that does not depend on where they are in the files
function PatchId(const Repo: TRepo; const Commit: TCommit): string;
begin
  var Hash := THashSHA1.Create;
  var OldTree := TOid.Zero;
  if Length(Commit.Parents) > 0 then
    OldTree := Repo.Objects.ReadCommit(Commit.Parents[0]).Tree;
  for var Change in DiffTrees(Repo.Objects, OldTree, Commit.Tree) do
  begin
    // The mode only counts for files that are new or gone
    var Modes := '';
    if (Change.OldMode = 0) or (Change.NewMode = 0) then
      Modes := Change.OldMode.ToString + ' ' + Change.NewMode.ToString;
    Hash.Update(BytesOf(Change.Path + #0 + Modes + #0));
    if (Change.OldMode = ModeSubmodule) or (Change.NewMode = ModeSubmodule) then
    begin
      Hash.Update(BytesOf(Change.OldId.ToHex + Change.NewId.ToHex));
      Continue;
    end;
    var Old: TBytes := [];
    if Change.OldMode <> 0 then
      Old := Repo.Objects.ReadBlob(Change.OldId);
    var New: TBytes := [];
    if Change.NewMode <> 0 then
      New := Repo.Objects.ReadBlob(Change.NewId);
    if IsBinary(Old) or IsBinary(New) then
    begin
      Hash.Update(BytesOf(Change.OldId.ToHex + Change.NewId.ToHex));
      Continue;
    end;
    var Target := TByteBuilder.Create;
    WriteUnified(Target, CompareTexts(Old, New), 3);
    for var Line in ToLossless(Target.ToBytes, False).Split([NewLine]) do
      if not Line.StartsWith('@@') then
        Hash.Update(BytesOf(Line.Replace(' ', '').Replace(#9, '') + NewLine));
  end;
  Result := Hash.HashAsString;
end;

// The commits to apply, the oldest first
function CommitsToRebase(const Repo: TRepo; const Upstream, Head: TOid): TArray<TOid>;
begin
  var Walk := Default(TWalkOptions);
  Walk.Order := TWalkOrder.Topological;
  Walk.Reversed := True;
  var Mine := WalkCommits(Repo.Objects, [Head], [Upstream], Walk);
  var Known := THashSet<string>.Create;
  try
    for var Commit in WalkCommits(Repo.Objects, [Upstream], [Head], Walk) do
      if Length(Commit.Parents) < 2 then
        Known.Add(PatchId(Repo, Commit));
    Result := [];
    for var Commit in Mine do
    begin
      if Length(Commit.Parents) > 1 then
        Continue;
      if (Known.Count > 0) and Known.Contains(PatchId(Repo, Commit)) then
      begin
        Note('warning: skipped previously applied commit ' + Repo.Objects.Abbreviate(Commit.Id));
        Continue;
      end;
      Result := Result + [Commit.Id];
    end;
  finally
    Known.Free;
  end;
end;

function TodoLine(const Repo: TRepo; const Id: TOid): string;
begin
  Result := 'pick ' + Id.ToHex + ' ' + Repo.Objects.ReadCommit(Id).Subject + NewLine;
end;

function LoadRebaseTodo(const Repo: TRepo): TArray<TOid>;
begin
  Result := [];
  for var Line in LoadState(Repo, 'git-rebase-todo').Split([NewLine]) do
  begin
    if (Line.Trim = '') or Line.StartsWith('#') then
      Continue;
    var Words := Line.Split([' ']);
    if (Words[0] <> 'pick') and (Words[0] <> 'p') then
      raise EPit.CreateFmt('the command ''%s'' in a rebase is not supported', [Words[0]]);
    Result := Result + [ResolveCommit(Repo, Words[1])];
  end;
end;

procedure FinishRebase(const Repo: TRepo);
begin
  var Branch := LoadState(Repo, 'head-name').Trim;
  var Onto := LoadState(Repo, 'onto').Trim;
  var Head := Repo.HeadCommit;
  if Branch.StartsWith('refs/') then
  begin
    var OldId := TOid.Parse(LoadState(Repo, 'orig-head').Trim);
    if OldId <> Head then
      Repo.Refs.UpdateDirectFrom(
        Branch,
        OldId,
        Head,
        RebaseAction + ' (finish): ' + Branch + ' onto ' + Onto
      );
    Repo.Refs.SetSymbolic('HEAD', Branch);
    Repo.Refs.LogOnly('HEAD', Head, Head, RebaseAction + ' (finish): returning to ' + Branch);
  end;
  var OldIds: TArray<TOid> := [];
  var NewIds: TArray<TOid> := [];
  for var Line in LoadState(Repo, 'rewritten-list').Split([NewLine]) do
    if Line <> '' then
    begin
      OldIds := OldIds + [TOid.Parse(Line.Substring(0, HexSize))];
      NewIds := NewIds + [TOid.Parse(Line.Substring(HexSize + 1))];
    end;
  RemoveTree(Repo.GitPath(StateFolder));
  RemoveFile(Repo.GitPath('REBASE_HEAD'));
  RunPostRewrite(Repo, 'rebase', OldIds, NewIds);
  if Branch.StartsWith('refs/') then
    Note('Successfully rebased and updated ' + Branch + '.')
  else
    Note('Successfully rebased and updated detached HEAD.');
end;

// For post-rewrite
procedure NoteRewritten(const Repo: TRepo; const OldId, NewId: TOid);
begin
  SaveState(
    Repo,
    'rewritten-list',
    LoadState(Repo, 'rewritten-list') + OldId.ToHex + ' ' + NewId.ToHex + NewLine
  );
end;

// `-S` as it was given at the start
procedure LoadSigning(const Repo: TRepo; out Signing: TSigning; out Key: string);
begin
  Signing := TSigning.ByConfig;
  Key := '';
  var Text := LoadState(Repo, 'gpg_sign_opt').Trim;
  if Text.StartsWith('-S') then
  begin
    Signing := TSigning.Always;
    Key := Text.Substring(2);
  end
  else if Text = '--no-gpg-sign' then
    Signing := TSigning.Never;
end;

function ContinueRebase(const Repo: TRepo): Integer;
begin
  var Todo := LoadRebaseTodo(Repo);
  for var I := 0 to High(Todo) do
  begin
    var Id := Todo[I];
    var Commit := Repo.Objects.ReadCommit(Id);
    var Rest := '';
    for var Other in Copy(Todo, I + 1, Length(Todo)) do
      Rest := Rest + TodoLine(Repo, Other);
    SaveState(Repo, 'git-rebase-todo', Rest);
    SaveState(Repo, 'done', LoadState(Repo, 'done') + TodoLine(Repo, Id));
    SaveState(
      Repo,
      'msgnum',
      (StrToIntDef(LoadState(Repo, 'msgnum').Trim, 0) + 1).ToString + NewLine
    );
    var Name: string;
    var Email: string;
    var Time: Int64;
    var Zone: string;
    SplitIdent(Commit.Author, Name, Email, Time, Zone);
    SaveState(
      Repo,
      'author-script',
      'GIT_AUTHOR_NAME=''' + Name.Replace('''', '''\''''') + '''' + NewLine +
          'GIT_AUTHOR_EMAIL=''' + Email.Replace('''', '''\''''') + '''' + NewLine +
          'GIT_AUTHOR_DATE=''@' + Time.ToString + ' ' + Zone + '''' + NewLine
    );
    SaveState(Repo, 'message', Commit.Message);
    if Commit.FirstParent = Repo.HeadCommit then
    begin
      // Already where it should be
      var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
      TCheckout.Create(Repo, Index).Move(Repo.HeadTree, Commit.Tree);
      Index.Save;
      Repo.Refs.UpdateDirect('HEAD', Id, RebaseAction + ': fast-forward');
      Continue;
    end;
    var Options := Default(TPickOptions);
    Options.Action := TPickAction.Rebase;
    Options.Quiet := True;
    LoadSigning(Repo, Options.Signing, Options.SignKey);
    case PickCommit(Repo, Id, Options) of
      TPickResult.Done: NoteRewritten(Repo, Id, Made);
      TPickResult.Empty:
        Note(
          'dropping ' + Id.ToHex + ' ' + Commit.Subject + ' -- patch contents already upstream'
        );
      TPickResult.Conflict:
      begin
        SaveState(Repo, 'stopped-sha', Id.ToHex + NewLine);
        Repo.Refs.SetDirect('REBASE_HEAD', Id);
        var Short := Repo.Objects.Abbreviate(Id);
        Note(
          'error: could not apply ' + Short + '... ' + Commit.Subject + NewLine +
              'hint: Resolve all conflicts manually, mark them as resolved with'#10 +
              'hint: "git add/rm <conflicted_files>", then run "git rebase --continue".'#10 +
              'hint: You can instead skip this commit: run "git rebase --skip".'#10 +
              'hint: To abort and get back to the state before "git rebase", run ' +
              '"git rebase --abort".'#10'Could not apply ' + Short + '... ' + Commit.Subject
        );
        Exit(1);
      end;
    end;
  end;
  FinishRebase(Repo);
  Result := 0;
end;

function UnquoteShell(const Text: string): string;
begin
  Result := Text.Trim;
  if Result.StartsWith('''') and Result.EndsWith('''') then
    Result := Result.Substring(1, Length(Result) - 2).Replace('''\''''', '''');
end;

// Commits what was staged after a conflict
function CommitStopped(const Repo: TRepo): Boolean;
begin
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
  if Index.HasConflicts then
  begin
    for var Path in Index.UnmergedPaths do
      EmitLine(Path + ': needs merge');
    EmitLine('You must edit all merge conflicts and then');
    EmitLine('mark them as resolved using git add');
    Exit(False);
  end;
  if HasUnstagedChanges(Repo) then
    raise EPit.CreateError('cannot rebase: You have unstaged changes.');
  Result := True;
  if not IsFile(StatePath(Repo, 'stopped-sha')) or not HasStagedChanges(Repo) then
    Exit;
  if not RunCommitHook(Repo, 'pre-commit', [], True) then
    raise EPit.CreateError('could not commit staged changes.');
  Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
  var Name := '';
  var Email := '';
  var Date := '';
  for var Line in LoadState(Repo, 'author-script').Split([NewLine]) do
    if Line.StartsWith('GIT_AUTHOR_NAME=') then
      Name := UnquoteShell(Line.Substring(16))
    else if Line.StartsWith('GIT_AUTHOR_EMAIL=') then
      Email := UnquoteShell(Line.Substring(17))
    else if Line.StartsWith('GIT_AUTHOR_DATE=') then
      Date := UnquoteShell(Line.Substring(16));
  if Date.StartsWith('@') then
    Date := Date.Substring(1);
  var Message := LoadState(Repo, 'message');
  if IsFile(Repo.GitPath('MERGE_MSG')) then
    Message := ReadText(Repo.GitPath('MERGE_MSG'));
  var Details := Default(TCommitDetails);
  Details.Tree := WriteTreeOf(Index, Repo.Objects);
  Details.Head := Repo.HeadCommit;
  Details.Parents := [Details.Head];
  Details.Author := Name + ' <' + Email + '> ' + Date;
  Details.Message := CleanMessage(EditText(Repo, Repo.GitPath('COMMIT_EDITMSG'), Message), True);
  Details.Action := RebaseAction + ' (continue)';
  Details.Verbose := True;
  if Details.Message = '' then
    raise EPit.CreateError('Aborting commit due to empty commit message.');
  LoadSigning(Repo, Details.Signing, Details.SignKey);
  Details.Message := CheckMessage(Repo, Details.Message);
  var NewId := MakeCommit(Repo, Details);
  RunPostCommit(Repo);
  NoteRewritten(Repo, TOid.Parse(LoadState(Repo, 'stopped-sha').Trim), NewId);
end;

procedure ClearStopped(const Repo: TRepo);
begin
  RemoveFile(StatePath(Repo, 'stopped-sha'));
  RemoveFile(Repo.GitPath('MERGE_MSG'));
  RemoveFile(Repo.GitPath('REBASE_HEAD'));
end;

function RunRebase(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'onto= abort continue skip quit q|quiet f|force-rebase|no-ff merge m apply no-verify ' +
        'S|gpg-sign=? no-gpg-sign'
  );
  var Repo := Context.Repo;
  Repo.NeedWorkTree;
  var InProgress := IsDirectory(Repo.GitPath(StateFolder));
  if Args.Has('abort') or Args.Has('continue') or Args.Has('skip') or Args.Has('quit') then
  begin
    if not InProgress then
      raise EPit.Create('No rebase in progress?');
    if Args.Has('quit') then
    begin
      RemoveTree(Repo.GitPath(StateFolder));
      Exit(0);
    end;
    if Args.Has('abort') then
    begin
      var Branch := LoadState(Repo, 'head-name').Trim;
      var OldId := TOid.Parse(LoadState(Repo, 'orig-head').Trim);
      var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
      TCheckout.Create(Repo, Index).Force(Repo.Objects.ReadCommit(OldId).Tree);
      Index.Save;
      var Head := Repo.HeadCommit;
      if Branch.StartsWith('refs/') then
      begin
        Repo.Refs.SetSymbolic('HEAD', Branch);
        Repo.Refs.LogOnly('HEAD', Head, OldId, RebaseAction + ' (abort): returning to ' + Branch);
      end
      else if (Repo.Refs.HeadBranch <> '') or (Head <> OldId) then
        Repo.Refs.UpdateDirect(
          'HEAD',
          OldId,
          RebaseAction + ' (abort): returning to ' + OldId.ToHex
        );
      ClearOperation(Repo);
      RemoveFile(Repo.GitPath('REBASE_HEAD'));
      RemoveTree(Repo.GitPath(StateFolder));
      Exit(0);
    end;
    if Args.Has('skip') then
    begin
      var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
      TCheckout.Create(Repo, Index).Force(Repo.HeadTree);
      Index.Save;
    end
    else if not CommitStopped(Repo) then
      Exit(1);
    ClearStopped(Repo);
    Exit(ContinueRebase(Repo));
  end;
  if InProgress then
    raise EPit.Create(
      'It seems that there is already a rebase-merge directory, and'#10 +
          'I wonder if you are in the middle of another rebase.'
    );
  var Names := Args.All;
  var UpstreamName := '';
  if Length(Names) > 0 then
    UpstreamName := Names[0]
  else
  begin
    UpstreamName := ShortRefName(UpstreamOf(Repo, ShortRefName(Repo.Refs.HeadBranch)));
    if UpstreamName = '' then
      raise EPit.CreateError('There is no tracking information for the current branch.');
  end;
  if HasUnstagedChanges(Repo) then
    raise EPit.CreateError(
      'cannot rebase: You have unstaged changes.'#10'error: Please commit or stash them.'
    );
  if HasStagedChanges(Repo) then
    raise EPit.CreateError(
      'cannot rebase: Your index contains uncommitted changes.'#10'error: Please commit or stash them.'
    );
  var Upstream: TOid;
  if not TryResolveCommit(Repo, UpstreamName, Upstream) then
    raise EPit.CreateFmt('invalid upstream ''%s''', [UpstreamName]);
  // Another branch is only checked out when there is nothing to rebase
  var Head := Repo.HeadCommit;
  var Branch := Repo.Refs.HeadBranch;
  if Length(Names) > 1 then
  begin
    Head := ResolveCommit(Repo, Names[1]);
    Branch := 'refs/heads/' + Names[1];
    if not Repo.Refs.Exists(Branch) then
      Branch := '';
  end;
  var OntoName := Args.Get('onto', UpstreamName);
  var Onto: TOid;
  if not TryResolveCommit(Repo, OntoName, Onto) then
    raise EPit.CreateFmt('Does not point to a valid commit ''%s''', [OntoName]);

  if not Args.Has('no-verify') then
  begin
    var Given := '';
    if Length(Names) > 1 then
      Given := Names[1];
    if not RunPreRebase(Repo, UpstreamName, Given) then
      raise EPit.Create('The pre-rebase hook refused to rebase.');
  end;

  if not Args.Has('no-ff') then
  begin
    // Nothing to do when the commits are already in a line on top of the new base
    var Bases := MergeBases(Repo.Objects, Upstream, Head);
    var Line := Head;
    while (Line <> Onto) and not Line.IsZero and
        (Length(Repo.Objects.ReadCommit(Line).Parents) < 2) do
      Line := Repo.Objects.ReadCommit(Line).FirstParent;
    if (Line = Onto) and (Length(Bases) = 1) and (Bases[0] = Onto) then
    begin
      if Length(Names) > 1 then
      begin
        var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
        TCheckout.Create(Repo, Index).Move(Repo.HeadTree, Repo.Objects.ReadCommit(Head).Tree);
        Index.Save;
        var OldId := Repo.HeadCommit;
        var Text := RebaseAction + ': checkout ' + Names[1];
        if Branch = '' then
        begin
          if (Repo.Refs.HeadBranch <> '') or (OldId <> Head) then
            Repo.Refs.UpdateDirect('HEAD', Head, Text);
        end
        else
        begin
          // git says it twice when the branch is the current one
          if Repo.Refs.HeadBranch = Branch then
            Repo.Refs.LogOnly('HEAD', OldId, Head, Text);
          Repo.Refs.SetSymbolic('HEAD', Branch);
          Repo.Refs.LogOnly('HEAD', OldId, Head, Text);
        end;
      end;
      if not Args.Has('quiet') then
        if Branch <> '' then
          EmitLine('Current branch ' + ShortRefName(Branch) + ' is up to date.')
        else
          EmitLine('HEAD is up to date.');
      Exit(0);
    end;
  end;

  var Todo := CommitsToRebase(Repo, Upstream, Head);
  var Lines := '';
  for var Id in Todo do
    Lines := Lines + TodoLine(Repo, Id);
  // Commits that would stay as they are do not have to be made again
  var Start := Onto;
  var Skipped := 0;
  var Done := '';
  while Skipped < Length(Todo) do
  begin
    var Parents := Repo.Objects.ReadCommit(Todo[Skipped]).Parents;
    if (Length(Parents) <> 1) or (Parents[0] <> Start) then
      Break;
    Start := Todo[Skipped];
    Done := Done + TodoLine(Repo, Start);
    Inc(Skipped);
  end;
  // The files first: nothing has changed when they cannot be written
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
  TCheckout.Create(Repo, Index).Move(Repo.HeadTree, Repo.Objects.ReadCommit(Start).Tree);
  Index.Save;
  MakeDirectories(Repo.GitPath(StateFolder));
  if Branch = '' then
    SaveState(Repo, 'head-name', 'detached HEAD' + NewLine)
  else
    SaveState(Repo, 'head-name', Branch + NewLine);
  SaveState(Repo, 'onto', Onto.ToHex + NewLine);
  SaveState(Repo, 'orig-head', Head.ToHex + NewLine);
  SaveState(Repo, 'interactive', '');
  if Args.Has('gpg-sign') then
    SaveState(Repo, 'gpg_sign_opt', '-S' + Args.Get('gpg-sign') + NewLine)
  else if Args.Has('no-gpg-sign') then
    SaveState(Repo, 'gpg_sign_opt', '--no-gpg-sign' + NewLine);
  var OldHead := Repo.HeadCommit;
  SaveState(Repo, 'drop_redundant_commits', '');
  SaveState(Repo, 'no-reschedule-failed-exec', '');
  SaveState(Repo, 'end', Length(Todo).ToString + NewLine);
  if Skipped > 0 then
    SaveState(Repo, 'msgnum', Skipped.ToString + NewLine);
  SaveState(Repo, 'done', Done);
  SaveState(Repo, 'git-rebase-todo', Lines.Substring(Length(Done)));
  SaveState(Repo, 'git-rebase-todo.backup', Lines);
  Repo.Refs.SetDirect('ORIG_HEAD', Head);
  // A detached HEAD that is there already gets no entry in its log
  if (Repo.Refs.HeadBranch <> '') or (Repo.HeadCommit <> Start) then
    Repo.Refs.UpdateDirect('HEAD', Start, RebaseAction + ' (start): checkout ' + OntoName);
  RunPostCheckout(Repo, OldHead, Start, True);
  Result := ContinueRebase(Repo);
end;

function RebaseForPull(const Context: TContext; const Onto: TOid; const Action: string): Integer;
begin
  RebaseAction := Action;
  Context.Arguments := [Onto.ToHex];
  Result := RunRebase(Context);
end;

{ merge-file }

function RunMergeFile(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'p|stdout L= diff3 ours theirs q|quiet');
  if Length(Args.All) <> 3 then
    raise EPit.CreateError('usage: pit merge-file [-p] <current> <base> <other>', 129);
  var Options := Default(TMergeOptions);
  var Names := Args.All;
  var Labels := Args.GetAll('L');
  Options.Labels.Ours := Names[0];
  Options.Labels.Base := Names[1];
  Options.Labels.Theirs := Names[2];
  if Length(Labels) > 0 then
    Options.Labels.Ours := Labels[0];
  if Length(Labels) > 1 then
    Options.Labels.Base := Labels[1];
  if Length(Labels) > 2 then
    Options.Labels.Theirs := Labels[2];
  if Args.Has('diff3') then
    Options.Style := TConflictStyle.Diff3;
  if Args.Has('ours') then
    Options.Favor := TFavor.Ours
  else if Args.Has('theirs') then
    Options.Favor := TFavor.Theirs;
  var Merged := MergeTexts(
    ReadFile(Context.FullPath(Names[1])),
    ReadFile(Context.FullPath(Names[0])),
    ReadFile(Context.FullPath(Names[2])),
    Options
  );
  if Args.Has('stdout') then
    EmitBytes(Merged.Contents)
  else
    WriteFile(Context.FullPath(Names[0]), Merged.Contents);
  Result := Merged.Conflicts;
  if Result > 127 then
    Result := 127;
end;

procedure RegisterMerging;
begin
  RegisterCommand('merge', 'Join another history to the current one', RunMerge);
  RegisterCommand('cherry-pick', 'Apply the changes of commits', RunCherryPick);
  RegisterCommand('revert', 'Take back the changes of commits', RunRevert);
  RegisterCommand('rebase', 'Apply the commits of a branch on top of another one', RunRebase);
  RegisterCommand('merge-file', 'Merge the changes of two files', RunMergeFile);
end;

initialization
  RebaseAction := 'rebase';
end.
