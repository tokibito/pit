unit Pit.Merging;

// The commands that join histories: merge, cherry-pick, revert and rebase.

interface

uses
  Pit.Base,
  Pit.Command,
  Pit.Index,
  Pit.Merge,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Repo;

procedure RegisterMerging;

// The merge of a pull. Action is how the log calls the command
function MergeForPull(
  const Repo: TRepo;
  const Id: TOid;
  const Action, Message: string;
  NoFastForward, Quiet, AutoStash: Boolean
): Integer;

// What the commands that join histories have in common

// Brings the index and the files to the result of a merge. Returns whether there are conflicts.
// With Quiet only a merge with conflicts tells what it does.
function ApplyMerge(
  const Repo: TRepo;
  const Merged: TTreeMerge;
  Quiet: Boolean = False
): Boolean;
function HasStagedChanges(const Repo: TRepo): Boolean;
function HasUnstagedChanges(const Repo: TRepo): Boolean;
function StyleOf(const Repo: TRepo): TConflictStyle;
// Merges trees as a strategy does it that a command for single commits can have. The strategy
// resolve tells about it here already
function MergeByStrategy(
  const Repo: TRepo;
  const Strategy: string;
  const Base, Ours, Theirs: TOid;
  const Options: TMergeOptions
): TTreeMerge;
// Raises EPit for a strategy that MergeByStrategy does not know
procedure CheckStrategy(const Name: string);
// Sets what the options `-X` and the configuration say about a merge. Raises EPit for unknown ones
procedure ApplyChoices(
  const Repo: TRepo;
  const Items: TArray<string>;
  var Options: TMergeOptions
);
// The list of the conflicts that is added to a message
function ConflictList(const Paths: TArray<string>): string;
// `1234567 (subject)`
function DescribeCommit(const Repo: TRepo; const Commit: TCommit): string;

type
  TOctopus = record
    // False when the merge was given up and nothing has changed
    IsDone: Boolean;
    Tree: TOid;
    // The paths that the last of the heads has conflicts in. They are in the index
    Conflicted: TArray<string>;
    // HEAD, or a commit that has all of it and takes its place
    First: TOid;
    // No path was changed on both sides
    IsTrivial: Boolean;
  end;

// Merges several commits one after the other into the index and the files, as the strategy
// octopus of git. It can only leave conflicts to the user in the last one.
function MergeOctopus(
  const Repo: TRepo;
  const Head: TOid;
  const Heads: TArray<TOid>;
  const Names: TArray<string>
): TOctopus;

implementation

uses
  Pit.Attributes,
  Pit.Changes,
  Pit.Checkout,
  Pit.Color,
  Pit.CommitMessage,
  Pit.Committing,
  Pit.Config,
  Pit.Files,
  Pit.Format,
  Pit.History,
  Pit.Hooks,
  Pit.Pack,
  Pit.Patch,
  Pit.Refs,
  Pit.Rerere,
  Pit.Revisions,
  Pit.Signing,
  Pit.Sparse,
  Pit.Stash,
  Pit.Status,
  Pit.Trailers,
  Pit.WorkTree,
  Pit.Worktrees,
  Puy.Console,
  System.Generics.Collections,
  System.SysUtils;

{ Applying a merged tree }

// Writes files as they are in the index, without the changes that attributes ask for. git does so
// where a script merges
procedure WriteAsStored(const Repo: TRepo; const Index: TIndex; const Paths: TArray<string>);
begin
  var Files := TWorkTree.Create(Repo);
  for var Path in Paths do
  begin
    var Entry: TIndexEntry;
    if Index.TryGet(Path, Entry) and (Entry.Mode <> ModeLink) and not Entry.SkipWorktree then
    begin
      var Data := Repo.Objects.ReadBlob(Entry.Id);
      if not SameBytes(Data, ReadFile(Repo.FullPath(Path))) then
        Files.WriteContents(Path, Entry.Mode, Data);
    end;
  end;
end;

function ApplyMerge(const Repo: TRepo; const Merged: TTreeMerge; Quiet: Boolean): Boolean;
begin
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
  var Checkout := TCheckout.Create(Repo, Index);
  Checkout.Conflicts := Merged.Conflicted;
  Checkout.Move(Repo.HeadTree, Merged.Tree, TCheckoutReason.ByMerge);
  WriteAsStored(Repo, Index, Merged.AsStored);
  for var Path in Merged.Conflicted do
    Index.Remove(Path);
  for var Entry in Merged.Stages do
    Index.Put(Entry);
  Index.Save;
  Result := not Merged.IsClean;
  if Result or not Quiet then
    for var Text in Merged.Messages do
      Emit(Text);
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
  var Tree := TWorkTree.Create(Repo);
  // Submodules do not count, like for git
  Tree.IgnoreInSubmodules := 'all';
  Result := Index.HasConflicts or (Length(Tree.Changes(Index, nil, True)) > 0);
end;

// Undoes what is staged and conflicts, and keeps other changes
procedure ResetMerge(const Repo: TRepo; const Target: TOid; const Name: string);
begin
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
  TCheckout.Create(Repo, Index).Unstage(
    Repo.Objects.ReadCommit(Target).Tree,
    'Could not reset index file to revision ''' + Name + '''.'
  );
  Index.Save;
end;

function StyleOf(const Repo: TRepo): TConflictStyle;
begin
  case Repo.Config.Get('merge.conflictstyle', 'merge') of
    'merge': Result := TConflictStyle.Merge;
    'diff3': Result := TConflictStyle.Diff3;
    'zdiff3': Result := TConflictStyle.ZDiff3;
  else
    raise EPit.CreateFmt(
      'unsupported merge.conflictstyle: %s',
      [Repo.Config.Get('merge.conflictstyle')]
    );
  end;
end;

procedure ApplyChoices(
  const Repo: TRepo;
  const Items: TArray<string>;
  var Options: TMergeOptions
);
begin
  var Choices := Default(TStrategyChoices);
  Choices.Renormalize := Repo.Config.GetBool('merge.renormalize', False);
  for var Text in Items do
  begin
    var Name := Text;
    var Value := '';
    if Text.Contains('=') then
    begin
      Name := Text.Substring(0, Text.IndexOf('='));
      Value := Text.Substring(Text.IndexOf('=') + 1);
    end;
    var IsKnown := (Value = '') and not Text.Contains('=');
    case Name of
      'ours': Options.Favor := TFavor.Ours;
      'theirs': Options.Favor := TFavor.Theirs;
      'ignore-space-change': Choices.Space := TSpaceMode.Change;
      'ignore-all-space': Choices.Space := TSpaceMode.All;
      'ignore-space-at-eol': Choices.Space := TSpaceMode.AtEol;
      'ignore-cr-at-eol': Choices.Space := TSpaceMode.CrAtEol;
      'renormalize': Choices.Renormalize := True;
      'no-renormalize': Choices.Renormalize := False;
      // git looks for renames all the same
      'no-renames': ;
      'patience', 'histogram': Choices.UsesMyers := False;
      'subtree':
      begin
        Choices.Subtree := True;
        Choices.SubtreePath := Value;
        IsKnown := True;
      end;
      'find-renames', 'rename-threshold':
      begin
        Choices.RenameScore := 0;
        if Text.Contains('=') then
          IsKnown := TryParseScore(Value, Choices.RenameScore)
        else
          IsKnown := Name = 'find-renames';
      end;
      'diff-algorithm':
      begin
        IsKnown := (Value = 'patience') or (Value = 'histogram') or (Value = 'minimal') or
            (Value = 'myers') or (Value = 'default');
        Choices.UsesMyers := (Value = 'minimal') or (Value = 'myers') or (Value = 'default');
      end;
    else
      IsKnown := False;
    end;
    if not IsKnown then
      raise EPit.CreateFmt('unknown strategy option: -X%s', [Text]);
  end;
  Options.Choices := Choices;
end;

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

{ octopus }

type
  // One path of a merge without any search for renames
  TPathSides = record
    Path: string;
    Base, Ours, Theirs: TFileEntry;
  end;

  TPlainMerge = class(TRefObject)
  public
    Tree: TOid;
    Stages: TArray<TIndexEntry>;
    Conflicted: TArray<string>;
    Messages: TArray<string>;
    // Files whose texts were merged
    Texts: TArray<string>;
    IsTrivial: Boolean;
  end;

function SidesOf(const Repo: TRepo; const Trees: array of TOid): TArray<TPathSides>;
begin
  var Map := TDictionary<string, TPathSides>.Create;
  try
    for var Side := 0 to High(Trees) do
      for var Item in FlattenTree(Repo.Objects, Trees[Side]) do
      begin
        var Sides: TPathSides;
        if not Map.TryGetValue(Item.Path, Sides) then
        begin
          Sides := Default(TPathSides);
          Sides.Path := Item.Path;
        end;
        case Side of
          0: Sides.Base := Item;
          1: Sides.Ours := Item;
        else
          Sides.Theirs := Item;
        end;
        Map.AddOrSetValue(Item.Path, Sides);
      end;
    var Paths := Map.Keys.ToArray;
    TArray.Sort<string>(Paths);
    Result := [];
    var Found := TVec<TPathSides>.Create;
    for var Path in Paths do
      Found.Add(Map[Path]);
    Result := Found.ToArray;
  finally
    Map.Free;
  end;
end;

function SameEntry(const A, B: TFileEntry): Boolean;
begin
  Result := (A.Mode = B.Mode) and (A.Id = B.Id);
end;

// Merges path by path
function MergePlainly(
  const Repo: TRepo;
  const Base, Ours, Theirs: TOid;
  const Labels: TMergeLabels
): TPlainMerge;
begin
  Result := TPlainMerge.Create;
  Result.IsTrivial := True;
  var Index := TIndex.Create('', '');
  var Add: TProc<string, TFileEntry> :=
      procedure(Path: string; Entry: TFileEntry)
      begin
        if Entry.Mode <> 0 then
          Index.Put(MakeEntry(Path, Entry.Mode, Entry.Id));
      end;
  for var Sides in SidesOf(Repo, [Base, Ours, Theirs]) do
  begin
    if SameEntry(Sides.Ours, Sides.Theirs) or SameEntry(Sides.Base, Sides.Theirs) then
    begin
      Add(Sides.Path, Sides.Ours);
      Continue;
    end;
    if SameEntry(Sides.Base, Sides.Ours) then
    begin
      Add(Sides.Path, Sides.Theirs);
      Continue;
    end;
    Result.IsTrivial := False;
    var AreFiles := (Sides.Ours.Mode and Sides.Theirs.Mode and $8000) <> 0;
    if AreFiles and (Sides.Base.Mode = 0) then
      Result.Messages := Result.Messages + ['Added ' + Sides.Path + ' in both, but differently.']
    else if AreFiles then
      Result.Messages := Result.Messages + ['Auto-merging ' + Sides.Path];
    if AreFiles then
    begin
      var Options := Default(TMergeOptions);
      Options.Labels := Labels;
      Options.Style := StyleOf(Repo);
      var Old: TBytes := [];
      if Sides.Base.Mode <> 0 then
        Old := Repo.Objects.ReadBlob(Sides.Base.Id);
      var Merged := MergeTexts(
        Old,
        Repo.Objects.ReadBlob(Sides.Ours.Id),
        Repo.Objects.ReadBlob(Sides.Theirs.Id),
        Options
      );
      var Entry := Sides.Ours;
      if Entry.Mode = Sides.Base.Mode then
        Entry.Mode := Sides.Theirs.Mode;
      Entry.Id := Repo.Objects.Write(TObjectKind.Blob, Merged.Contents);
      Add(Sides.Path, Entry);
      Result.Texts := Result.Texts + [Sides.Path];
      if Merged.Conflicts = 0 then
        Continue;
      Result.Messages := Result.Messages + ['ERROR: content conflict in ' + Sides.Path];
    end
    else
    begin
      var Text := 'ERROR: ' + Sides.Path + ': Not handling case ';
      var Items: TArray<TFileEntry> := [Sides.Base, Sides.Ours, Sides.Theirs];
      for var I := 0 to 2 do
      begin
        if I > 0 then
          Text := Text + ' -> ';
        if Items[I].Mode <> 0 then
          Text := Text + Items[I].Id.ToHex;
      end;
      Result.Messages := Result.Messages + [Text];
      Add(Sides.Path, Sides.Ours);
    end;
    Result.Conflicted := Result.Conflicted + [Sides.Path];
    var Items: TArray<TFileEntry> := [Sides.Base, Sides.Ours, Sides.Theirs];
    for var I := 0 to 2 do
      if Items[I].Mode <> 0 then
        Result.Stages := Result.Stages +
            [MakeEntry(Sides.Path, Items[I].Mode, Items[I].Id, I + 1)];
  end;
  Result.Tree := WriteTreeOf(Index, Repo.Objects);
end;

// The commits of a list that no other one of it can reach, each of them once
function Independent(const Repo: TRepo; const Ids: TArray<TOid>): TArray<TOid>;
begin
  Result := [];
  for var I := 0 to High(Ids) do
  begin
    var IsKnown := False;
    for var J := 0 to High(Ids) do
      if I <> J then
        if Ids[I] = Ids[J] then
          IsKnown := IsKnown or (J < I)
        else
          IsKnown := IsKnown or IsAncestor(Repo.Objects, Ids[I], Ids[J]);
    if not IsKnown then
      Result := Result + [Ids[I]];
  end;
end;

function MergeOctopus(
  const Repo: TRepo;
  const Head: TOid;
  const Heads: TArray<TOid>;
  const Names: TArray<string>
): TOctopus;
begin
  Result := Default(TOctopus);
  Result.First := Head;
  Result.IsTrivial := True;
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
  var Checkout := TCheckout.Create(Repo, Index);
  var HeadTree := Repo.Objects.ReadCommit(Head).Tree;
  var Current := HeadTree;
  // What is merged so far
  var Known: TArray<TOid> := [Head];
  for var I := 0 to High(Heads) do
  begin
    var Tree := Repo.Objects.ReadCommit(Heads[I]).Tree;
    var Bases: TArray<TOid> := [];
    for var Id in Known do
      Bases := Bases + MergeBases(Repo.Objects, Id, Heads[I]);
    Bases := Independent(Repo, Bases);
    if Length(Bases) = 0 then
    begin
      Note('Unable to find common commit with ' + Names[I]);
      Exit;
    end;
    if (Length(Bases) = 1) and (Bases[0] = Heads[I]) then
    begin
      EmitLine('Already up to date with ' + Names[I]);
      Continue;
    end;
    var IsForward := (Length(Known) = 1) and (Length(Bases) = 1) and (Bases[0] = Known[0]);
    var Merged: TPlainMerge := nil;
    if IsForward then
    begin
      EmitLine('Fast-forwarding to: ' + Names[I]);
      Merged := TPlainMerge.Create;
      Merged.Tree := Tree;
      Merged.IsTrivial := True;
    end
    else
    begin
      EmitLine('Trying simple merge with ' + Names[I]);
      var Labels := Default(TMergeLabels);
      Labels.Ours := 'HEAD';
      Labels.Theirs := Names[I];
      Labels.Base := Repo.Objects.Abbreviate(Bases[0]);
      Merged := MergePlainly(
        Repo,
        Repo.Objects.ReadCommit(Bases[0]).Tree,
        Current,
        Tree,
        Labels
      );
    end;
    var Undo: TProc :=
        procedure
        begin
          // Another one: this one remembers what was in the way
          if Current <> HeadTree then
            TCheckout.Create(Repo, Index).Move(Current, HeadTree);
          Index.Save;
        end;
    try
      Checkout.Conflicts := Merged.Conflicted;
      Checkout.Move(Current, Merged.Tree, TCheckoutReason.ByReset);
    except
      on E: EPit do
      begin
        Note(E.Prefix + E.Message);
        Undo();
        Exit;
      end;
    end;
    WriteAsStored(Repo, Index, Merged.Texts);
    Current := Merged.Tree;
    Result.IsTrivial := Result.IsTrivial and Merged.IsTrivial;
    if not Merged.IsTrivial then
      EmitLine('Simple merge did not work, trying automatic merge.');
    for var Text in Merged.Messages do
      if Text.StartsWith('ERROR') then
        Note(Text)
      else
        EmitLine(Text);
    if Length(Merged.Conflicted) > 0 then
    begin
      Note('fatal: merge program failed');
      if I < High(Heads) then
      begin
        EmitLine('Automated merge did not work.');
        EmitLine('Should not be doing an octopus.');
        Undo();
        Exit;
      end;
      for var Path in Merged.Conflicted do
        Index.Remove(Path);
      for var Entry in Merged.Stages do
        Index.Put(Entry);
      Result.Conflicted := Merged.Conflicted;
    end;
    if IsForward then
    begin
      Known := [Heads[I]];
      Result.First := Heads[I];
    end
    else
      Known := Known + [Heads[I]];
  end;
  Index.Save;
  Result.Tree := Current;
  Result.IsDone := True;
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
    // The values of `-X`
    Choices: TArray<string>;
    NoVerify: Boolean;
    Signing: TSigning;
    SignKey: string;
    // Open an editor for the message
    Edit: Boolean;
    Cleanup: string;
    AutoStash: Boolean;
    // Whether resolutions of the memory of rerere go to the index
    AutoUpdate: Boolean;
    // ort, octopus, ours, resolve or subtree
    Strategy: string;
    // For more than one commit
    Ids: TArray<TOid>;
    Names: TArray<string>;
  end;

const
  MessageFile = 'MERGE_MSG';

// Lets the hooks and the user see the message of a merge. The merge stays unfinished when one of
// them does not want it
function PrepareMergeMessage(const Repo: TRepo; const Settings: TMergeSettings): string;
begin
  var Refuse: TProc :=
      procedure
      begin
        Note('Not committing merge; use ''git commit'' to complete the merge.');
        raise EPit.CreateSilent(1);
      end;
  var Path := Repo.GitPath(MessageFile);
  var Text := Settings.Message;
  WriteText(Path, Text);
  if not Settings.NoVerify and not RunCommitHook(Repo, 'pre-merge-commit', [], Settings.Edit) then
    Refuse();
  var Comment := CommentChar(Repo.Config, Text);
  var Mode := ParseCleanup(Settings.Cleanup, Settings.Edit);
  if Settings.Edit then
  begin
    var Hint := '';
    if Mode = TCleanup.Scissors then
      Hint := ScissorsText(Comment) + NewLine;
    Hint := Hint + 'Please enter a commit message to explain why this merge is necessary,'#10 +
        'especially if it merges an updated upstream into a topic branch.'#10#10;
    if Mode = TCleanup.Scissors then
      Hint := Hint + 'An empty message aborts the commit.'#10
    else
      Hint := Hint + 'Lines starting with ''' + Comment +
          ''' will be ignored, and an empty message aborts'#10'the commit.'#10;
    Text := Text + CommentLines(Hint, Comment);
  end
  else
    // As git gives it to the hook
    Text := Chomp(Text);
  WriteText(Path, Text);
  var Shown := Path;
  if Path.StartsWith(Repo.WorkTree + '/') then
    Shown := Path.Substring(Length(Repo.WorkTree) + 1);
  if not RunCommitHook(Repo, 'prepare-commit-msg', [Shown, 'merge'], Settings.Edit) then
    Refuse();
  if Settings.Edit then
    EditText(Repo, Path, ReadText(Path));
  if not Settings.NoVerify and not RunCommitHook(Repo, 'commit-msg', [Shown], Settings.Edit) then
    Refuse();
  // Only when someone could change it: another program may use the file at the same time
  if Settings.Edit or (HookPath(Repo, 'prepare-commit-msg') <> '') or
      not Settings.NoVerify and (HookPath(Repo, 'commit-msg') <> '') then
    Text := ReadText(Path);
  Result := CleanUp(Text, Mode, Comment);
  if Result = '' then
  begin
    Note('error: Empty commit message.');
    Refuse();
  end;
end;

procedure ShowMerged(const Repo: TRepo; const OldTree, NewTree: TOid);
begin
  var Options := TShowOptions.Default;
  Options.Stat := True;
  Options.Colors := ColorsFor(Repo.Config, 'diff');
  Options.Summary := True;
  ShowChanges(
    Repo,
    DetectRenames(Repo.Objects, DiffTrees(Repo.Objects, OldTree, NewTree)),
    Options
  );
end;

function SquashMessage(const Repo: TRepo; const Head: TOid; const Ids: TArray<TOid>): string;
begin
  Result := 'Squashed commit of the following:' + NewLine;
  var Format := TCommitFormat.Create(Repo, 'medium', False, False, False);
  for var Commit in WalkCommits(Repo.Objects, Ids, [Head], Default(TWalkOptions)) do
    Result := Result + NewLine + Format.Show(Commit);
end;

// Puts local changes aside for the time of a merge
procedure BeginAutoStash(const Repo: TRepo; const Settings: TMergeSettings);
begin
  if not Settings.AutoStash then
    Exit;
  var Id := CreateAutoStash(Repo);
  if not Id.IsZero then
    WriteText(Repo.GitPath(MergeAutoStash), Id.ToHex + NewLine);
end;

// What is left to the user after conflicts
function StopMerge(
  const Repo: TRepo;
  const Settings: TMergeSettings;
  const Conflicted: TArray<string>
): Integer;
begin
  var Message := Settings.Message;
  if Settings.Squash then
    Message := '';
  WriteText(Repo.GitPath('MERGE_MSG'), Message + ConflictList(Conflicted));
  RememberConflicts(Repo, Settings.AutoUpdate);
  EmitLine('Automatic merge failed; fix conflicts and then commit the result.');
  if IsFile(Repo.GitPath(MergeAutoStash)) then
    EmitLine('When finished, apply stashed changes with `git stash pop`');
  Result := 1;
end;

// Makes the commit of a merge whose result is in the index, and tells about it
procedure CommitMerge(
  const Repo: TRepo;
  const Settings: TMergeSettings;
  const Parents: TArray<TOid>;
  const HowMade: string
);
begin
  var Head := Repo.HeadCommit;
  var OldTree := Repo.HeadTree;
  // What `commit` needs when something keeps this from being finished
  var Heads := '';
  for var Id in Settings.Ids do
    Heads := Heads + Id.ToHex + NewLine;
  WriteText(Repo.GitPath('MERGE_HEAD'), Heads);
  if Settings.NoFastForward then
    WriteText(Repo.GitPath('MERGE_MODE'), 'no-ff')
  else
    WriteText(Repo.GitPath('MERGE_MODE'), '');
  var Details := Default(TCommitDetails);
  Details.Parents := Parents;
  Details.Author := Repo.AuthorIdent;
  Details.Signing := Settings.Signing;
  Details.SignKey := Settings.SignKey;
  Details.Message := PrepareMergeMessage(Repo, Settings);
  // The first hook may have changed the index
  Details.Tree := WriteTreeOf(TIndex.Create(Repo.IndexPath, Repo.WorkTree), Repo.Objects);
  var NewId := StoreCommit(Repo, Details);
  Repo.Refs.UpdateFrom('HEAD', Head, NewId, Settings.Action + ': ' + HowMade);
  ClearOperation(Repo);
  if not Settings.Quiet then
  begin
    EmitLine(HowMade);
    if not Settings.NoStat then
      ShowMerged(Repo, OldTree, Details.Tree);
  end;
  RunPostMerge(Repo, False);
end;

// Commits the merged tree, or leaves the commit to the user
function ConcludeMerge(
  const Repo: TRepo;
  const Settings: TMergeSettings;
  const Tree: TOid;
  const Parents: TArray<TOid>;
  HasConflicts: Boolean;
  const Conflicted: TArray<string>
): Integer;
begin
  var Head := Repo.HeadCommit;
  if Settings.Squash then
  begin
    if not HasConflicts and (Settings.Strategy <> 'ort') and not Settings.Quiet then
      Note('Automatic merge went well; stopped before committing as requested');
    WriteText(Repo.GitPath('SQUASH_MSG'), SquashMessage(Repo, Head, Settings.Ids));
    EmitLine('Squash commit -- not updating HEAD');
  end
  else if HasConflicts or Settings.NoCommit then
  begin
    var Text := '';
    for var Id in Settings.Ids do
      Text := Text + Id.ToHex + NewLine;
    WriteText(Repo.GitPath('MERGE_HEAD'), Text);
    var Mode := '';
    if Settings.NoFastForward then
      Mode := 'no-ff';
    WriteText(Repo.GitPath('MERGE_MODE'), Mode);
  end;
  if HasConflicts then
    Exit(StopMerge(Repo, Settings, Conflicted));
  if Settings.Squash or Settings.NoCommit then
  begin
    if not Settings.Squash then
      WriteText(Repo.GitPath('MERGE_MSG'), Settings.Message);
    if not Settings.Quiet and ((Settings.Strategy = 'ort') or not Settings.Squash) then
      Note('Automatic merge went well; stopped before committing as requested');
    if Settings.Squash then
      RunPostMerge(Repo, True);
    Exit(0);
  end;
  CommitMerge(
    Repo,
    Settings,
    Parents,
    'Merge made by the ''' + Settings.Strategy + ''' strategy.'
  );
  Result := 0;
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
  SetOrigHead(Repo);
  var Bases := MergeBases(Repo.Objects, Head, Id);
  if (Length(Bases) = 0) and not Settings.AllowUnrelated then
    raise EPit.Create('refusing to merge unrelated histories');
  if (Length(Bases) = 1) and (Bases[0] = Id) then
  begin
    if not Settings.Quiet then
      EmitLine('Already up to date.');
    RemoveFile(Repo.GitPath('MERGE_MSG'));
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
    BeginAutoStash(Repo, Settings);
    var NewTree := Repo.Objects.ReadCommit(Id).Tree;
    var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
    TCheckout.Create(Repo, Index).Move(OldTree, NewTree, TCheckoutReason.ByMerge);
    Index.Save;
    if Settings.Squash then
    begin
      WriteText(Repo.GitPath('SQUASH_MSG'), SquashMessage(Repo, Head, [Id]));
      EmitLine('Fast-forward');
      EmitLine('Squash commit -- not updating HEAD');
    end
    else
    begin
      if not Settings.Quiet then
        EmitLine('Fast-forward');
      Repo.Refs.UpdateFrom('HEAD', Head, Id, Settings.Action + ': Fast-forward');
      // Of what may have been staged before
      RemoveFile(Repo.GitPath('MERGE_MSG'));
    end;
    if not Settings.Quiet and not Settings.NoStat then
      ShowMerged(Repo, OldTree, NewTree);
    RunPostMerge(Repo, Settings.Squash);
    Exit(0);
  end;
  if Settings.OnlyFastForward then
    raise EPit.Create('Not possible to fast-forward, aborting.');

  BeginAutoStash(Repo, Settings);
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
          #10'Merge with strategy ' + Settings.Strategy + ' failed.',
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
  ApplyChoices(Repo, Settings.Choices, Options);
  var Merged := MergeCommits(Repo.Objects, Head, Id, Options);
  if Settings.Strategy = 'subtree' then
  begin
    // git has an older program for this one, which tells things in another order
    if Merged.HasNoNews then
      EmitLine('Already up to date.');
    for var I := 0 to High(Merged.Messages) do
    begin
      var Lines := Chomp(Merged.Messages[I]).Split([NewLine]);
      if (Length(Lines) = 2) and Lines[1].StartsWith('CONFLICT (add/add)') then
        Merged.Messages[I] := Lines[1] + NewLine + Lines[0] + NewLine;
    end;
  end;
  var HasConflicts := False;
  try
    HasConflicts := ApplyMerge(Repo, Merged);
  except
    on E: EPit do
    begin
      Note(E.Prefix + E.Message);
      Note('Merge with strategy ' + Settings.Strategy + ' failed.');
      Exit(2);
    end;
  end;
  Result := ConcludeMerge(
    Repo,
    Settings,
    Merged.Tree,
    [Head, Id],
    HasConflicts,
    Merged.Conflicted
  );
end;

// The first file with local changes that the other side has changed too, or an empty string
function FirstDirty(const Repo: TRepo; const Base, Theirs: TOid): string;
begin
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
  var Tree := TWorkTree.Create(Repo);
  var Dirty := THashSet<string>.Create;
  try
    for var Change in Tree.Changes(Index, nil, False) do
      Dirty.Add(Change.Path);
    for var Change in DiffTrees(
      Repo.Objects,
      Repo.Objects.ReadCommit(Base).Tree,
      Repo.Objects.ReadCommit(Theirs).Tree
    ) do
      if Dirty.Contains(Change.Path) then
        Exit(Change.Path);
  finally
    Dirty.Free;
  end;
  Result := '';
end;

// The strategy octopus for one commit that changes other files than we do. Returns False and
// changes nothing when it does not.
function MergeTrivially(const Repo: TRepo; const Settings: TMergeSettings): Boolean;
begin
  var Head := Repo.HeadCommit;
  var Bases := MergeBases(Repo.Objects, Head, Settings.Ids[0]);
  EmitLine('Trying really trivial in-index merge...');
  var OldTree := Repo.HeadTree;
  var Merged := MergePlainly(
    Repo,
    Repo.Objects.ReadCommit(Bases[0]).Tree,
    OldTree,
    Repo.Objects.ReadCommit(Settings.Ids[0]).Tree,
    Default(TMergeLabels)
  );
  if not Merged.IsTrivial then
  begin
    if FirstDirty(Repo, Bases[0], Settings.Ids[0]) = '' then
      Note('error: Merge requires file-level merging');
    EmitLine('Nope.');
    Exit(False);
  end;
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
  TCheckout.Create(Repo, Index).Move(OldTree, Merged.Tree, TCheckoutReason.ByMerge);
  Index.Save;
  EmitLine('Wonderful.');
  Result := True;
  CommitMerge(Repo, Settings, [Head, Settings.Ids[0]], 'In-index merge');
end;

procedure ShowPlainMerge(const Merged: TPlainMerge);
begin
  for var Text in Merged.Messages do
    if Text.StartsWith('ERROR') then
      Note(Text)
    else
      EmitLine(Text);
  if Length(Merged.Conflicted) > 0 then
    Note('fatal: merge program failed');
end;

// The strategy resolve: path by path with one merge base
function MergeResolve(const Repo: TRepo; const Settings: TMergeSettings): Integer;
begin
  var Head := Repo.HeadCommit;
  var Labels := Default(TMergeLabels);
  Labels.Ours := 'HEAD';
  Labels.Theirs := Settings.Name;
  Labels.Base := 'base';
  var Dirty := FirstDirty(
    Repo,
    MergeBases(Repo.Objects, Head, Settings.Ids[0])[0],
    Settings.Ids[0]
  );
  if Dirty <> '' then
  begin
    // git tries twice
    Note('error: Entry ''' + Dirty + ''' not uptodate. Cannot merge.');
    Note('error: Entry ''' + Dirty + ''' not uptodate. Cannot merge.');
    Note('Merge with strategy resolve failed.');
    Exit(2);
  end;
  EmitLine('Trying simple merge.');
  var OldTree := Repo.HeadTree;
  var Merged := MergePlainly(
    Repo,
    Repo.Objects.ReadCommit(MergeBases(Repo.Objects, Head, Settings.Ids[0])[0]).Tree,
    OldTree,
    Repo.Objects.ReadCommit(Settings.Ids[0]).Tree,
    Labels
  );
  if not Merged.IsTrivial then
    EmitLine('Simple merge failed, trying Automatic merge.');
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
  var Checkout := TCheckout.Create(Repo, Index);
  Checkout.Conflicts := Merged.Conflicted;
  Checkout.Move(OldTree, Merged.Tree, TCheckoutReason.ByMerge);
  WriteAsStored(Repo, Index, Merged.Texts);
  for var Path in Merged.Conflicted do
    Index.Remove(Path);
  for var Entry in Merged.Stages do
    Index.Put(Entry);
  Index.Save;
  ShowPlainMerge(Merged);
  Result := ConcludeMerge(
    Repo,
    Settings,
    Merged.Tree,
    [Head, Settings.Ids[0]],
    Length(Merged.Conflicted) > 0,
    Merged.Conflicted
  );
end;

// Merges with another strategy than the usual one, or several commits at once
function MergeSeveral(const Repo: TRepo; const Given: TMergeSettings): Integer;
begin
  var Settings := Given;
  var Head := Repo.HeadCommit;
  if Head.IsZero then
    raise EPit.Create('Can merge only exactly one commit into empty head');
  if Settings.OnlyFastForward then
    raise EPit.Create('Not possible to fast-forward, aborting.');
  if not Settings.AllowUnrelated then
    for var Id in Settings.Ids do
      if Length(MergeBases(Repo.Objects, Head, Id)) = 0 then
        raise EPit.Create('refusing to merge unrelated histories');
  Settings.NoFastForward := Settings.NoFastForward or (Settings.Strategy = 'ours');
  BeginAutoStash(Repo, Settings);
  if HasStagedChanges(Repo) then
  begin
    var Names := '';
    for var Change in DiffTreeIndex(
      Repo.Objects,
      Repo.HeadTree,
      TIndex.Create(Repo.IndexPath, Repo.WorkTree)
    ) do
      Names := Names + NewLine + '    ' + Change.Path;
    EmitLine(
      'Error: Your local changes to the following files would be overwritten by merge' + Names
    );
    Note('Merge with strategy ' + Settings.Strategy + ' failed.');
    // As in the merge of one commit
    Repo.Refs.UpdateFrom('HEAD', Head, Head, Settings.Action + ': updating HEAD');
    Exit(2);
  end;
  SetOrigHead(Repo);
  if (Settings.Strategy <> 'ours') and (Length(Settings.Ids) = 1) then
  begin
    var Bases := MergeBases(Repo.Objects, Head, Settings.Ids[0]);
    if (Length(Bases) = 1) and not Settings.NoCommit and not Settings.Squash then
      if MergeTrivially(Repo, Settings) then
        Exit(0);
    if (Settings.Strategy = 'resolve') and (Length(Bases) > 0) then
      Exit(MergeResolve(Repo, Settings));
    if (Settings.Strategy = 'resolve') or (Length(Bases) = 1) then
    begin
      Note('Merge with strategy ' + Settings.Strategy + ' failed.');
      Exit(2);
    end;
  end;
  if Settings.Strategy = 'resolve' then
  begin
    // It only knows two sides
    Note('Merge with strategy resolve failed.');
    Exit(2);
  end;
  if Settings.Strategy = 'ours' then
    Exit(ConcludeMerge(Repo, Settings, Repo.HeadTree, [Head] + Settings.Ids, False, []));
  var Octopus := MergeOctopus(Repo, Head, Settings.Ids, Settings.Names);
  if not Octopus.IsDone then
  begin
    Note('Merge with strategy octopus failed.');
    Exit(2);
  end;
  var Parents: TArray<TOid> := [];
  if (Octopus.First = Head) or Given.NoFastForward then
    Parents := [Head];
  Result := ConcludeMerge(
    Repo,
    Settings,
    Octopus.Tree,
    Parents + Settings.Ids,
    Length(Octopus.Conflicted) > 0,
    Octopus.Conflicted
  );
end;

// Merges, and brings the changes back that were put aside, unless the user has to finish first
function MergeWithAutoStash(const Repo: TRepo; const Settings: TMergeSettings): Integer;
begin
  try
    var Head := Repo.HeadCommit;
    if (Settings.Strategy = 'ort') or (Settings.Strategy = 'subtree') or
        (Length(Settings.Ids) = 1) and
        (IsAncestor(Repo.Objects, Settings.Ids[0], Head) or
        (Settings.Strategy <> 'ours') and
        not Settings.NoFastForward and not Head.IsZero and
        IsAncestor(Repo.Objects, Head, Settings.Ids[0])) then
      Result := DoMerge(Repo, Settings.Ids[0], Settings)
    else
      Result := MergeSeveral(Repo, Settings);
  except
    on E: EPit do
    begin
      if IsFile(Repo.GitPath('MERGE_HEAD')) then
        raise;
      if E.Message <> '' then
        Note(E.Prefix + E.Message);
      EndMergeAutoStash(Repo, True);
      Exit(E.ExitCode);
    end;
  end;
  if (Result = 0) and (Settings.NoCommit or Settings.Squash) then
  begin
    if IsFile(Repo.GitPath(MergeAutoStash)) then
      EmitLine('When finished, apply stashed changes with `git stash pop`');
  end
  else if Result <> 1 then
    EndMergeAutoStash(Repo, True);
end;

// `branch 'a'`, `branches 'a' and 'b'` or `branches 'a', 'b' and 'c'`
function ListNames(const Names: TArray<string>; const One, Many: string): string;
begin
  if Length(Names) = 1 then
    Exit(One + ' ''' + Names[0] + '''');
  Result := Many + ' ''' + string.Join(''', ''', Copy(Names, 0, High(Names))) + ''' and ''' +
      Names[High(Names)] + '''';
end;

// The first line of the message of a merge
function MergeTitle(const Repo: TRepo; const Names: TArray<string>): string;
const
  // Stands for ` (early part)`, which comes after the quotation mark
  EarlyMark = #1;
begin
  var Branches: TArray<string> := [];
  var Remotes: TArray<string> := [];
  var Tags: TArray<string> := [];
  var Others: TArray<string> := [];
  for var Name in Names do
  begin
    var Full := FullRefName(Repo, Name);
    // `side~2` and `side^` are a part of a branch
    var Start := Name.TrimRight(['^']);
    if (Start = Name) and Name.Contains('~') then
    begin
      var Steps: Integer;
      if TryStrToInt(Name.Substring(Name.LastIndexOf('~') + 1), Steps) then
        Start := Name.Substring(0, Name.LastIndexOf('~'));
      if (Steps > 0) and (Start <> Name) then
        Start := Start + EarlyMark;
    end
    else if Start <> Name then
      Start := Start + EarlyMark;
    if (Start <> Name) and
        FullRefName(Repo, Start.Replace(EarlyMark, '')).StartsWith('refs/heads/') then
      Branches := Branches + [Start]
    else if Full.StartsWith('refs/heads/') then
      Branches := Branches + [Name]
    else if Full.StartsWith('refs/tags/') then
      Tags := Tags + [Name]
    else if Full.StartsWith('refs/remotes/') then
      Remotes := Remotes + [ShortRefName(Full)]
    else
      Others := Others + [Name];
  end;
  var Text := '';
  var Add: TProc<TArray<string>, string, string, string> :=
      procedure(Items: TArray<string>; One, Many, Separator: string)
      begin
        if Length(Items) = 0 then
          Exit;
        if Text <> '' then
          Text := Text + Separator;
        Text := Text + ListNames(Items, One, Many);
      end;
  Add(Branches, 'branch', 'branches', ', ');
  Add(Remotes, 'remote-tracking branch', 'remote-tracking branches', ', ');
  Add(Tags, 'tag', 'tags', ', ');
  Add(Others, 'commit', 'commits', '; ');
  Result := 'Merge ' + Text.Replace(EarlyMark + '''', ''' (early part)');
end;

// What the tags say, which goes to the message too
function TagTexts(const Repo: TRepo; const Names: TArray<string>): string;
begin
  Result := '';
  var Count := 0;
  for var Name in Names do
  begin
    var Id: TOid;
    var Kind: TObjectKind;
    var Size: Integer;
    if not FullRefName(Repo, Name).StartsWith('refs/tags/') or
        not TryResolve(Repo, Name, Id) or not Repo.Objects.TryHead(Id, Kind, Size) or
        (Kind <> TObjectKind.Tag) then
      Continue;
    Inc(Count);
    Result := Result + NewLine + '# tag ''' + Name + '''' + NewLine +
        Repo.Objects.ReadTag(Id).Message;
  end;
  // A single one needs no heading
  if Count = 1 then
    Result := NewLine + Result.Substring(Result.IndexOf(NewLine, 1) + 1);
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
  if Repo.Refs.Exists('CHERRY_PICK_HEAD') then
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
  NoFastForward, Quiet, AutoStash: Boolean
): Integer;
begin
  RequireNoOperation(Repo, 'merge');
  var Settings := Default(TMergeSettings);
  Settings.Strategy := 'ort';
  Settings.Ids := [Id];
  Settings.AutoStash := AutoStash;
  Settings.AutoUpdate := WantsAutoUpdate(Repo);
  Settings.Name := Id.ToHex;
  Settings.Action := Action;
  Settings.Message := Message;
  Settings.NoFastForward := NoFastForward;
  Settings.Quiet := Quiet;
  Result := MergeWithAutoStash(Repo, Settings);
end;

function RunMerge(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'm|message= F|file= no-ff ff-only ff squash commit no-commit abort continue quit q|quiet ' +
        'no-edit X|strategy-option= s|strategy= allow-unrelated-histories stat n no-stat ' +
        'autostash no-autostash rerere-autoupdate no-rerere-autoupdate ' +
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
    ResetMerge(Repo, Head, 'HEAD');
    Repo.Refs.SetDirect('ORIG_HEAD', Head);
    Repo.Refs.UpdateFrom('HEAD', Head, Head, 'reset: moving to HEAD');
    ClearOperation(Repo);
    ForgetConflicts(Repo);
    EndMergeAutoStash(Repo, True);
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
    EndMergeAutoStash(Repo, False);
    Exit(0);
  end;
  var Strategy := Args.Get('strategy');
  case Strategy of
    '', 'ort', 'recursive', 'octopus', 'ours', 'resolve', 'subtree': ;
  else
    Note('Could not find merge strategy ''' + Strategy + '''.');
    Note('Available strategies are: octopus ours recursive resolve subtree.');
    Exit(1);
  end;
  if TIndex.Create(Repo.IndexPath, Repo.WorkTree).HasConflicts then
    raise EPit.CreateError(
      'Merging is not possible because you have unmerged files.'#10 +
          'hint: Fix them up in the work tree, and then use ''git add/rm <file>'''#10 +
          'hint: as appropriate to mark resolution and make a commit.'#10 +
          'fatal: Exiting because of an unresolved conflict.',
      128
    );
  RequireNoOperation(Repo, 'merge');
  var Names := Args.All;
  if Length(Names) = 0 then
  begin
    var Upstream := UpstreamOf(Repo, ShortRefName(Repo.Refs.HeadBranch));
    if Upstream = '' then
      raise EPit.Create('No remote for the current branch.');
    Names := [ShortRefName(Upstream)];
  end;
  var Ids: TArray<TOid> := [];
  for var Name in Names do
  begin
    var Id: TOid;
    if not TryResolveCommit(Repo, Name, Id) then
    begin
      Note('merge: ' + Name + ' - not something we can merge');
      Exit(1);
    end;
    Ids := Ids + [Id];
  end;
  var Settings := Default(TMergeSettings);
  if (Length(Ids) > 1) and not Repo.HeadCommit.IsZero then
  begin
    // Only those are merged that nothing else has
    var Wanted := Independent(Repo, [Repo.HeadCommit] + Ids);
    var Kept := TVec<TOid>.Create;
    var KeptNames := TVec<string>.Create;
    for var I := 0 to High(Ids) do
    begin
      var IsWanted := Ids[I] <> Repo.HeadCommit;
      if IsWanted then
      begin
        IsWanted := False;
        for var Id in Wanted do
          IsWanted := IsWanted or (Id = Ids[I]);
      end;
      for var Id in Kept.ToArray do
        IsWanted := IsWanted and (Id <> Ids[I]);
      if not IsWanted then
        Continue;
      Kept.Add(Ids[I]);
      KeptNames.Add(Names[I]);
    end;
    if Kept.Count = 0 then
    begin
      EmitLine('Already up to date.');
      RemoveFile(Repo.GitPath('MERGE_MSG'));
      Exit(0);
    end;
    Ids := Kept.ToArray;
    Names := KeptNames.ToArray;
  end;
  Settings.Name := Names[0];
  Settings.Action := 'merge ' + string.Join(' ', Names);
  Settings.Ids := Ids;
  Settings.Names := Names;
  Settings.Strategy := 'ort';
  if (Strategy = 'ours') or (Strategy = 'octopus') or (Strategy = 'resolve') or
      (Strategy = 'subtree') then
    Settings.Strategy := Strategy
  else if Length(Ids) > 1 then
    Settings.Strategy := 'octopus';
  Settings.AutoUpdate := WantsAutoUpdate(Repo, Args);
  Settings.AutoStash := (Args.Has('autostash') or
      Repo.Config.GetBool('merge.autostash', False)) and not Args.Has('no-autostash');
  // This strategy always makes a commit
  Settings.NoFastForward := Args.Has('no-ff') or (Strategy = 'subtree');
  Settings.OnlyFastForward := Args.Has('ff-only');
  Settings.Squash := Args.Has('squash');
  Settings.NoCommit := Args.Has('no-commit');
  Settings.Quiet := Args.Has('quiet');
  Settings.NoStat := Args.Has('no-stat') or Args.Has('n');
  Settings.AllowUnrelated := Args.Has('allow-unrelated-histories');
  Settings.Choices := Args.GetAll('strategy-option');
  if Settings.Strategy = 'subtree' then
    Settings.Choices := Settings.Choices + ['subtree'];
  // Before anything changes
  var Probe := Default(TMergeOptions);
  ApplyChoices(Repo, Settings.Choices, Probe);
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
    Settings.Message := MergeTitle(Repo, Names) + IntoText(Repo) + NewLine +
        TagTexts(Repo, Names);
  if Args.Has('signoff') then
    Settings.Message := AddSignoff(
      Settings.Message,
      WhoOf(Repo.CommitterIdent),
      '#',
      Repo.Config
    );
  Settings.NoVerify := Args.Has('no-verify');
  Settings.Signing := SigningOf(Args);
  Settings.SignKey := Args.Get('gpg-sign');
  Settings.Edit := Args.Has('edit');
  Settings.Cleanup := Args.Get('cleanup', Repo.Config.Get('commit.cleanup'));
  if Args.Has('verify-signatures') or
      not Args.Has('no-verify-signatures') and
      Repo.Config.GetBool('merge.verifysignatures', False) then
    for var Id in Ids do
      // Not when there is nothing to merge
      if Repo.HeadCommit.IsZero or not IsAncestor(Repo.Objects, Id, Repo.HeadCommit) then
        RequireSignature(Repo, Id, Args.Has('quiet'));
  Result := MergeWithAutoStash(Repo, Settings);
end;

{ cherry-pick and revert }

type
  TPickAction = (Pick, Undo);

  TPickResult = (Done, Conflict, Empty);

  TPickOptions = record
    Action: TPickAction;
    // Of a merge: the parent the changes are taken against, from 1; 0 for no merge
    Mainline: Integer;
    NoCommit: Boolean;
    AddOrigin: Boolean;
    AllowEmpty: Boolean;
    KeepRedundant: Boolean;
    // The values of `-X`
    Choices: TArray<string>;
    Strategy: string;
    Quiet: Boolean;
    AutoUpdate: Boolean;
    Signing: TSigning;
    SignKey: string;
    SignOff: Boolean;
    Edit: Boolean;
    FastForward: Boolean;
  end;

function DescribeCommit(const Repo: TRepo; const Commit: TCommit): string;
begin
  Result := Repo.Objects.Abbreviate(Commit.Id) + ' (' + Commit.Subject + ')';
end;

function MergeByStrategy(
  const Repo: TRepo;
  const Strategy: string;
  const Base, Ours, Theirs: TOid;
  const Options: TMergeOptions
): TTreeMerge;
begin
  if (Strategy <> 'resolve') and (Strategy <> 'ours') then
    Exit(MergeTrees(Repo.Objects, Base, Ours, Theirs, Options));
  Result := TTreeMerge.Create;
  Result.Tree := Ours;
  if Strategy = 'ours' then
    Exit;
  EmitLine('Trying simple merge.');
  var Merged := MergePlainly(Repo, Base, Ours, Theirs, Options.Labels);
  if not Merged.IsTrivial then
    EmitLine('Simple merge failed, trying Automatic merge.');
  ShowPlainMerge(Merged);
  Result.Tree := Merged.Tree;
  Result.Stages := Merged.Stages;
  Result.Conflicted := Merged.Conflicted;
  Result.AsStored := Merged.Texts;
end;

procedure CheckStrategy(const Name: string);
begin
  case Name of
    '', 'ort', 'recursive', 'subtree', 'resolve', 'ours': ;
  else
    raise EPit.CreateFmt('merge strategy ''%s'' is not supported', [Name]);
  end;
end;

function WordOf(Action: TPickAction): string;
begin
  if Action = TPickAction.Undo then
    Result := 'revert'
  else
    Result := 'cherry-pick';
end;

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
            'fatal: ' + WordOf(Options.Action) + ' failed',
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
  ApplyChoices(Repo, Options.Choices, MergeSettings);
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
    Message := AddSignoff(Message, WhoOf(Repo.CommitterIdent), '#', Repo.Config);

  var Head := Repo.HeadCommit;
  var OldTree := Repo.HeadTree;
  var Index: TIndex := nil;
  if Options.NoCommit then
  begin
    // On top of what is staged
    Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
    OldTree := WriteTreeOf(Index, Repo.Objects);
  end;
  var Merged := MergeByStrategy(
    Repo,
    Options.Strategy,
    Base,
    OldTree,
    Theirs,
    MergeSettings
  );
  if Options.NoCommit then
  begin
    var Checkout := TCheckout.Create(Repo, Index);
    Checkout.Conflicts := Merged.Conflicted;
    Checkout.Move(OldTree, Merged.Tree, TCheckoutReason.ByMerge);
    WriteAsStored(Repo, Index, Merged.AsStored);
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
    if not Options.NoCommit or (Options.Action = TPickAction.Undo) then
      Repo.Refs.SetDirect(HeadName, Id);
    Exit(TPickResult.Conflict);
  end;
  if Options.NoCommit then
  begin
    WriteText(Repo.GitPath('MERGE_MSG'), Message);
    if Options.Action = TPickAction.Undo then
      Repo.Refs.SetDirect(HeadName, Id);
    Exit(TPickResult.Done);
  end;
  if Merged.Tree = Repo.HeadTree then
  begin
    var WasEmpty := Commit.Tree = ParentTree;
    if not (Options.KeepRedundant or (Options.AllowEmpty and WasEmpty)) then
    begin
      if Options.Action = TPickAction.Pick then
      begin
        WriteText(Repo.GitPath('MERGE_MSG'), Message);
        Repo.Refs.SetDirect(HeadName, Id);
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
    var Arguments: TArray<string> := ['-e'];
    case Options.Signing of
      TSigning.Always: Arguments := Arguments + ['-S' + Options.SignKey];
      TSigning.Never: Arguments := Arguments + ['--no-gpg-sign'];
    end;
    LogAction := WordOf(Options.Action);
    if RunOther('commit', Arguments) <> 0 then
      raise EPit.CreateSilent(1);
    Exit(TPickResult.Done);
  end;
  Details.Message := PrepareMessage(Repo, Message, 'message');
  Details.Action := 'cherry-pick';
  if Options.Action = TPickAction.Undo then
    Details.Action := 'revert';
  Details.Verbose := not Options.Quiet;
  Details.ShowDate := True;
  MakeCommit(Repo, Details);
  RunPostCommit(Repo);
  Result := TPickResult.Done;
end;

const
  Sequencer = 'sequencer';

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

// Notes where HEAD is, also for a single commit in the middle of a sequence
procedure SaveSafety(const Repo: TRepo);
begin
  if IsDirectory(Repo.GitPath(Sequencer)) then
    WriteText(Repo.GitPath(Sequencer + '/abort-safety'), Repo.HeadCommit.ToHex + NewLine);
end;

// Whether HEAD is where the sequence has left it
function IsWhereLeft(const Repo: TRepo): Boolean;
begin
  var Path := Repo.GitPath(Sequencer + '/abort-safety');
  Result := IsFile(Path) and (ReadText(Path).Trim = Repo.HeadCommit.ToHex);
end;

function LoadTodo(const Repo: TRepo; out Action: TPickAction): TArray<TOid>;
begin
  Result := [];
  Action := TPickAction.Pick;
  var Path := Repo.GitPath(Sequencer + '/todo');
  if IsFile(Path) then
    for var Line in Chomp(ReadText(Path)).Split([NewLine]) do
      if (Line <> '') and not Line.StartsWith('#') then
      begin
        if Line.StartsWith('revert') then
          Action := TPickAction.Undo;
        Result := Result + [ResolveCommit(Repo, Line.Split([' '])[1])];
      end;
end;

// What the later commits of a sequence need after a stop
procedure SaveOptions(const Repo: TRepo; const Options: TPickOptions; const Args: TArgs);
begin
  var Path := Repo.GitPath(Sequencer + '/opts');
  var Add: TProc<string, string> :=
      procedure(Name, Value: string)
      begin
        SetConfigValue(Path, 'options.' + Name, Value, True);
      end;
  if Options.NoCommit then
    Add('no-commit', 'true');
  if Args.Has('edit') then
    Add('edit', 'true')
  else if Args.Has('no-edit') then
    Add('edit', 'false');
  if Options.AllowEmpty or Options.KeepRedundant then
    Add('allow-empty', 'true');
  if Options.KeepRedundant then
    Add('keep-redundant-commits', 'true');
  if Options.SignOff then
    Add('signoff', 'true');
  if Options.AddOrigin then
    Add('record-origin', 'true');
  if Args.Has('ff') then
    Add('allow-ff', 'true');
  if Options.Mainline > 0 then
    Add('mainline', Options.Mainline.ToString);
  if Options.Strategy <> '' then
    Add('strategy', Options.Strategy);
  if Options.Signing = TSigning.Always then
    Add('gpg-sign', Options.SignKey);
  for var Choice in Args.GetAll('strategy-option') do
    Add('strategy-option', Choice);
end;

procedure LoadOptions(const Repo: TRepo; var Options: TPickOptions);
begin
  var Path := Repo.GitPath(Sequencer + '/opts');
  if not IsFile(Path) then
    Exit;
  var Config := TConfig.Create;
  Config.LoadFile(Path);
  Options.NoCommit := Config.GetBool('options.no-commit', False);
  Options.Edit := Config.GetBool('options.edit', False);
  Options.AllowEmpty := Config.GetBool('options.allow-empty', False);
  Options.KeepRedundant := Config.GetBool('options.keep-redundant-commits', False);
  Options.SignOff := Config.GetBool('options.signoff', False);
  Options.AddOrigin := Config.GetBool('options.record-origin', False);
  Options.FastForward := Config.GetBool('options.allow-ff', False);
  Options.Mainline := Config.GetInt('options.mainline', 0);
  Options.Strategy := Config.Get('options.strategy');
  Options.Choices := Config.GetAll('options.strategy-option');
  if Config.TryGet('options.gpg-sign', Options.SignKey) then
    Options.Signing := TSigning.Always;
end;

// Makes the commit the current one when it comes right after HEAD
function FastForwardTo(const Repo: TRepo; const Id: TOid): Boolean;
begin
  var Head := Repo.HeadCommit;
  var Commit := Repo.Objects.ReadCommit(Id);
  Result := (Length(Commit.Parents) = 1) and (Commit.FirstParent = Head);
  if not Result then
    Exit;
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
  TCheckout.Create(Repo, Index).Move(Repo.HeadTree, Commit.Tree);
  Index.Save;
  Repo.Refs.UpdateFrom('HEAD', Head, Id, 'cherry-pick: fast-forward');
end;

procedure RequireNothingStaged(const Repo: TRepo; Action: TPickAction);
begin
  if HasStagedChanges(Repo) then
    raise EPit.CreateError(
      'your local changes would be overwritten by ' + WordOf(Action) + '.'#10 +
          'hint: commit your changes or stash them to proceed.'#10 +
          'fatal: ' + WordOf(Action) + ' failed',
      128
    );
end;

// Picks the commits in order. Stops at the first one that needs help.
function PickAll(
  const Repo: TRepo;
  const Ids: TArray<TOid>;
  const Options: TPickOptions;
  IsSequence: Boolean
): Integer;
begin
  for var I := 0 to High(Ids) do
  begin
    if IsSequence then
      SaveTodo(Repo, Copy(Ids, I, Length(Ids)), Options.Action);
    var Outcome := TPickResult.Done;
    try
      if not (Options.FastForward and FastForwardTo(Repo, Ids[I])) then
        Outcome := PickCommit(Repo, Ids[I], Options);
    except
      on E: EPit do
      begin
        SaveSafety(Repo);
        if (E.Message = '') or E.Message.Contains(#10'fatal: ') then
          raise;
        E.Message := E.Message + #10'fatal: ' + WordOf(Options.Action) + ' failed';
        E.ExitCode := 128;
        raise;
      end;
    end;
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
      if Options.NoCommit then
        Note(
          'hint: after resolving the conflicts, mark the corrected paths'#10 +
              'hint: with ''git add <paths>'' or ''git rm <paths>'''
        )
      else
        Note(
          'hint: After resolving the conflicts, mark them with'#10 +
              'hint: "git add/rm <pathspec>", then run'#10'hint: "git ' + WordOf(Options.Action) +
              ' --continue".'#10'hint: You can instead skip this commit with "git ' +
              WordOf(Options.Action) +
              ' --skip".'#10'hint: To abort and get back to the state before "git ' +
              WordOf(Options.Action) + '",'#10'hint: run "git ' + WordOf(Options.Action) +
              ' --abort".'
        );
      RememberConflicts(Repo, Options.AutoUpdate);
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
      if Options.Action = TPickAction.Pick then
        Note(
          'The previous cherry-pick is now empty, possibly due to conflict resolution.'#10 +
              'If you wish to commit it anyway, use:'#10#10'    git commit --allow-empty'#10#10 +
              'Otherwise, please use ''git cherry-pick --skip'''
        );
      Exit(1);
    end;
  end;
  if IsSequence then
    RemoveTree(Repo.GitPath(Sequencer));
  Result := 0;
end;

function RunPick(const Context: TContext; Action: TPickAction): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'n|no-commit x m|mainline= abort continue skip quit allow-empty keep-redundant-commits ' +
        'X|strategy-option= no-edit ff strategy= rerere-autoupdate no-rerere-autoupdate ' +
        'e|edit S|gpg-sign=? no-gpg-sign s|signoff'
  );
  var Repo := Context.Repo;
  Repo.NeedWorkTree;
  var HeadName := 'CHERRY_PICK_HEAD';
  if Action = TPickAction.Undo then
    HeadName := 'REVERT_HEAD';
  var Options := Default(TPickOptions);
  Options.Action := Action;
  Options.Mainline := Args.GetInt('mainline', 0);
  Options.NoCommit := Args.Has('no-commit');
  Options.AddOrigin := Args.Has('x');
  Options.AllowEmpty := Args.Has('allow-empty');
  Options.KeepRedundant := Args.Has('keep-redundant-commits');
  Options.Choices := Args.GetAll('strategy-option');
  Options.Strategy := Args.Get('strategy');
  CheckStrategy(Options.Strategy);
  if Options.Strategy = 'subtree' then
    Options.Choices := Options.Choices + ['subtree'];
  var Probe := Default(TMergeOptions);
  ApplyChoices(Repo, Options.Choices, Probe);
  Options.AutoUpdate := WantsAutoUpdate(Repo, Args);
  Options.Signing := SigningOf(Args);
  Options.SignKey := Args.Get('gpg-sign');
  Options.SignOff := Args.Has('signoff');
  Options.Edit := Args.Has('edit');
  Options.FastForward := Args.Has('ff');
  if Args.Has('quit') then
  begin
    ClearOperation(Repo);
    RemoveTree(Repo.GitPath(Sequencer));
    Exit(0);
  end;
  if Args.Has('abort') or Args.Has('continue') or Args.Has('skip') then
  begin
    var Fixed: TArray<string> := [
      'no-commit',
      'x',
      'mainline',
      'allow-empty',
      'keep-redundant-commits',
      'strategy',
      'strategy-option',
      'signoff',
      'edit',
      'ff'
    ];
    for var Name in Fixed do
      if Args.Has(Name) then
        for var Way in ['abort', 'continue', 'skip'] do
          if Args.Has(Way) then
            raise EPit.CreateFmt('%s: --%s cannot be used with --%s', [WordOf(Action), Name, Way]);
    var Failed := #10'fatal: ' + WordOf(Action) + ' failed';
    var IsSequence := IsFile(Repo.GitPath(Sequencer + '/todo'));
    var IsStopped := Repo.Refs.Exists('CHERRY_PICK_HEAD') or Repo.Refs.Exists('REVERT_HEAD');
    if not IsSequence and not IsStopped then
      if Args.Has('skip') then
        raise EPit.CreateError('no ' + WordOf(Action) + ' in progress' + Failed, 128)
      else
        raise EPit.CreateError('no cherry-pick or revert in progress' + Failed, 128);
    var Begun := Action;
    var Rest := LoadTodo(Repo, Begun);
    if Args.Has('continue') and IsSequence and (Begun <> Action) then
      raise EPit.CreateError(
        'cannot ' + WordOf(Action) + ' during a ' + WordOf(Begun) + '.' + Failed,
        128
      );
    var Head := Repo.HeadCommit;
    if Args.Has('abort') then
    begin
      var Target := Head;
      if IsSequence then
        Target := TOid.Parse(ReadText(Repo.GitPath(Sequencer + '/head')).Trim);
      if IsSequence and not IsWhereLeft(Repo) then
        // The user has made commits
        Note('warning: You seem to have moved HEAD. Not rewinding, check your HEAD!')
      else
      begin
        ResetMerge(Repo, Target, Target.ToHex);
        SetOrigHead(Repo);
        Repo.Refs.Update('HEAD', Target, 'reset: moving to ' + Target.ToHex);
        ClearOperation(Repo);
        ForgetConflicts(Repo);
      end;
      RemoveTree(Repo.GitPath(Sequencer));
      Exit(0);
    end;
    if Args.Has('skip') then
    begin
      if not Repo.Refs.Exists(HeadName) then
      begin
        if not IsSequence or (Begun <> Action) then
          raise EPit.CreateError('no ' + WordOf(Action) + ' in progress' + Failed, 128);
        if not IsWhereLeft(Repo) then
          raise EPit.CreateError(
            'there is nothing to skip'#10'hint: have you committed already?'#10 +
                'hint: try "git ' + WordOf(Action) + ' --continue"' + Failed,
            128
          );
      end;
      try
        ResetMerge(Repo, Head, Head.ToHex);
      except
        on E: EPit do
        begin
          E.Message := E.Message + #10'error: failed to skip the commit' + Failed;
          raise;
        end;
      end;
      SetOrigHead(Repo);
      Repo.Refs.UpdateFrom('HEAD', Head, Head, 'reset: moving to ' + Head.ToHex);
      ClearOperation(Repo);
      ForgetConflicts(Repo);
    end
    else if IsStopped then
    begin
      // Without a terminal nobody could edit the message
      var Arguments: TArray<string> := [];
      if not TConsole.IsTerminal(TStandardStream.Input) then
        Arguments := ['--no-edit', '--cleanup=strip'];
      Result := RunOther('commit', Arguments);
      if Result <> 0 then
        Exit;
    end;
    if not IsSequence then
      Exit(0);
    LoadOptions(Repo, Options);
    if Options.Strategy = 'subtree' then
      Options.Choices := Options.Choices + ['subtree'];
    Options.Action := Begun;
    if (Length(Rest) > 1) and not Options.NoCommit then
      RequireNothingStaged(Repo, Begun);
    Exit(PickAll(Repo, Copy(Rest, 1, Length(Rest)), Options, True));
  end;

  if Length(Args.All) = 0 then
    raise EPit.CreateError('usage: pit ' + WordOf(Action) + ' [<options>] <commit>...', 129);
  var Doing := 'Cherry-picking';
  if Action = TPickAction.Undo then
    Doing := 'Reverting';
  if TIndex.Create(Repo.IndexPath, Repo.WorkTree).HasConflicts then
    raise EPit.CreateError(
      Doing + ' is not possible because you have unmerged files.'#10 +
          'hint: Fix them up in the work tree, and then use ''git add/rm <file>'''#10 +
          'hint: as appropriate to mark resolution and make a commit.'#10 +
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
    for var Id in Revisions.Shown do
      if not TArray.Contains<TOid>(Ids, Id) then
        Ids := Ids + [Id];
  // One argument for one commit leaves no trace
  var IsSequence := IsRange or (Length(Args.All) > 1);
  if IsSequence then
  begin
    if IsDirectory(Repo.GitPath(Sequencer)) then
    begin
      var Ways := '--continue | --abort | --quit';
      if Repo.Refs.Exists(HeadName) then
        Ways := '--continue | --skip | --abort | --quit';
      raise EPit.CreateError(
        WordOf(Action) + ' is already in progress'#10'hint: try "git ' + WordOf(Action) + ' (' +
            Ways + ')"'#10'fatal: ' + WordOf(Action) + ' failed',
        128
      );
    end;
    MakeDirectories(Repo.GitPath(Sequencer));
    WriteText(Repo.GitPath(Sequencer + '/head'), Repo.HeadCommit.ToHex + NewLine);
    SaveOptions(Repo, Options, Args);
    SaveSafety(Repo);
    SaveTodo(Repo, Ids, Action);
  end;
  if not Options.NoCommit then
    RequireNothingStaged(Repo, Action);
  Result := PickAll(Repo, Ids, Options, IsSequence);
end;

function RunCherryPick(const Context: TContext): Integer;
begin
  Result := RunPick(Context, TPickAction.Pick);
end;

function RunRevert(const Context: TContext): Integer;
begin
  Result := RunPick(Context, TPickAction.Undo);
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
  RegisterCommand('merge-file', 'Merge the changes of two files', RunMergeFile);
end;

end.
