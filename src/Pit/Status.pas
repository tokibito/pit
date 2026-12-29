unit Pit.Status;

// What git status shows, and which operation is going on.

interface

uses
  Pit.Base,
  Pit.Changes,
  Pit.Color,
  Pit.Index,
  Pit.PathSpec,
  Pit.Repo,
  Pit.WorkTree;

type
  TOperation = (None, Merging, CherryPicking, Reverting, Rebasing, ApplyingMail);

  TStatus = class(TRefObject)
  private
    FRepo: TRepo;
    procedure ShowChanges(const Slot: string; const Changes: TArray<TChange>);
    procedure Header(ForCommit: Boolean);
    procedure TrackingLines(const Branch: string);
    procedure OperationLines;
    function IsSplitting(const Folder: string): Boolean;
    procedure SubmoduleLines;
    procedure TodoLines(const Folder: string);
    procedure ShowPath(const Slot, Mark, Path: string);
    // Text in the color of `color.status.SLOT`
    function Paint(const Slot, Text: string): string;
    // The two letters of a path
    function PaintCode(const Code: string): string;
  public
    // nil for no colors
    Colors: TColors;
    Index: TIndex;
    Staged: TArray<TChange>;
    // The commit that is made is the first one, also when it takes the place of one
    IsFirst: Boolean;
    Unstaged: TArray<TChange>;
    Unmerged: TArray<string>;
    Untracked: TArray<string>;
    Ignored: TArray<string>;
    // Without AIndex it is about the one in the file
    constructor Create(
      const ARepo: TRepo;
      const Spec: TPathSpec;
      ShowUntracked: Boolean;
      Mode: TUntrackedMode;
      ShowIgnored: Boolean;
      const AIndex: TIndex = nil;
      // Which changes in submodules do not count: none, untracked, dirty or all
      const IgnoreInSubmodules: string = ''
    );
    function HasStaged: Boolean;
    // ForCommit is set when a commit fails because there is nothing to commit
    // Comes before the last line, such as a patch
    Details: string;
    procedure ShowLong(ForCommit: Boolean);
    // Porcelain paths are from the top of the work tree
    procedure ShowShort(WithBranch, Porcelain, WithZeros: Boolean);
  end;

var
  // Shows the commits of changed submodules. Set by the unit for them, which depends on this one
  ShowModules: procedure(
    const Repo: TRepo;
    const Changes: TArray<TChange>;
    Limit: Integer;
    const Title: string
  );

function CurrentOperation(const Repo: TRepo): TOperation;
// The two letters of an unmerged path, such as UU
function ConflictCode(const Index: TIndex; const Path: string): string;
// How the branch stands to its upstream, with line breaks, or an empty string
function TrackingText(const Repo: TRepo; const Branch: string): string;
// `HEAD detached at NAME`, or an empty string when the log does not say where
function DetachedText(const Repo: TRepo): string;

implementation

uses
  Pit.Config,
  Pit.Files,
  Pit.History,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.Refs,
  Pit.Revisions,
  Pit.Sparse,
  System.Generics.Collections,
  System.SysUtils;

function CurrentOperation(const Repo: TRepo): TOperation;
begin
  if IsDirectory(Repo.GitPath('rebase-merge')) then
    Result := TOperation.Rebasing
  else if IsFile(Repo.GitPath('rebase-apply/applying')) then
    Result := TOperation.ApplyingMail
  else if IsFile(Repo.GitPath('MERGE_HEAD')) then
    Result := TOperation.Merging
  else if Repo.Refs.Exists('CHERRY_PICK_HEAD') then
    Result := TOperation.CherryPicking
  else if Repo.Refs.Exists('REVERT_HEAD') then
    Result := TOperation.Reverting
  else
    Result := TOperation.None;
end;

function ConflictCode(const Index: TIndex; const Path: string): string;
begin
  var Stages := 0;
  var Entry: TIndexEntry;
  for var Stage := 1 to 3 do
    if Index.TryGetStage(Path, Stage, Entry) then
      Stages := Stages or (1 shl Stage);
  case Stages shr 1 of
    1: Result := 'DD';
    2: Result := 'AU';
    3: Result := 'UD';
    4: Result := 'UA';
    5: Result := 'DU';
    6: Result := 'AA';
  else
    Result := 'UU';
  end;
end;

constructor TStatus.Create(
  const ARepo: TRepo;
  const Spec: TPathSpec;
  ShowUntracked: Boolean;
  Mode: TUntrackedMode;
  ShowIgnored: Boolean;
  const AIndex: TIndex;
  const IgnoreInSubmodules: string
);
begin
  inherited Create;
  FRepo := ARepo;
  ARepo.NeedWorkTree;
  Index := AIndex;
  if Index = nil then
    Index := TIndex.Create(ARepo.IndexPath, ARepo.WorkTree);
  // As for a diff only the renames between the wanted paths count
  Staged := DiffTreeIndex(ARepo.Objects, ARepo.HeadTree, Index);
  if (Spec <> nil) and not Spec.IsEmpty then
  begin
    var Kept := TVec<TChange>.Create;
    for var Change in Staged do
      if Spec.Matches(Change.Path) then
        Kept.Add(Change);
    Staged := Kept.ToArray;
  end;
  Staged := DetectRenames(ARepo.Objects, Staged);
  var Tree := TWorkTree.Create(ARepo);
  Tree.DefaultIgnore := 'none';
  Tree.IgnoreInSubmodules := IgnoreInSubmodules;
  Unstaged := DetectRenames(
    ARepo.Objects,
    Tree.Changes(Index, Spec, True),
    DefaultRenameScore,
    True,
    nil,
    function(const Change: TChange): TBytes
    begin
      Result := Tree.ReadContents(Change.Path, StateOf(ARepo.FullPath(Change.Path)));
    end
  );
  for var Path in Index.UnmergedPaths do
    if (Spec = nil) or Spec.Matches(Path) then
      Unmerged := Unmerged + [Path];
  if ShowUntracked then
  begin
    var Others: TVec<string> := nil;
    if ShowIgnored then
      Others := TVec<string>.Create;
    Untracked := Tree.Untracked(Index, Spec, Mode, Others);
    if ShowIgnored then
    begin
      Ignored := Others.ToArray;
      TArray.Sort<string>(Ignored);
    end;
  end;
end;

function TStatus.HasStaged: Boolean;
begin
  Result := Length(Staged) > 0;
end;

function Plural(Count: Integer; const Noun: string): string;
begin
  Result := Count.ToString + ' ' + Noun;
  if Count <> 1 then
    Result := Result + 's';
end;

function TrackingText(const Repo: TRepo; const Branch: string): string;
begin
  var Upstream := UpstreamOf(Repo, Branch);
  if Upstream = '' then
    Exit('');
  var Name := ShortRefName(Upstream);
  var Theirs: TOid;
  var Ours: TOid;
  if not Repo.Refs.TryRead(Upstream, Theirs) then
    Exit(
      'Your branch is based on ''' + Name + ''', but the upstream is gone.'#10 +
          '  (use "git branch --unset-upstream" to fixup)'#10
    );
  if not Repo.Refs.TryRead('refs/heads/' + Branch, Ours) then
    Exit('');
  var Ahead: Integer;
  var Behind: Integer;
  CountAheadBehind(Repo.Objects, Ours, Theirs, Ahead, Behind);
  if (Ahead = 0) and (Behind = 0) then
    Result := 'Your branch is up to date with ''' + Name + '''.'#10
  else if Behind = 0 then
    Result := 'Your branch is ahead of ''' + Name + ''' by ' + Plural(Ahead, 'commit') + '.'#10 +
        '  (use "git push" to publish your local commits)'#10
  else if Ahead = 0 then
    Result := 'Your branch is behind ''' + Name + ''' by ' + Plural(Behind, 'commit') +
        ', and can be fast-forwarded.'#10 +
        '  (use "git pull" to update your local branch)'#10
  else
    Result := 'Your branch and ''' + Name + ''' have diverged,'#10 + 'and have ' +
        Ahead.ToString + ' and ' + Behind.ToString + ' different commits each, respectively.'#10 +
        '  (use "git pull" if you want to integrate the remote branch with yours)'#10;
end;

procedure TStatus.TrackingLines(const Branch: string);
begin
  var Text := TrackingText(FRepo, Branch);
  if Text <> '' then
    Emit(Text + NewLine);
end;

function DetachedText(const Repo: TRepo): string;
begin
  // As the last switch said
  var Head := Repo.HeadCommit;
  var Entries := Repo.Refs.ReadLog('HEAD');
  for var I := High(Entries) downto 0 do
  begin
    if not Entries[I].Message.StartsWith('checkout: moving from ') then
      Continue;
    var Text := Entries[I].Message;
    var Target := Text.Substring(Text.LastIndexOf(' to ') + 4);
    var Name := Repo.Objects.Abbreviate(Entries[I].NewId);
    // The reference that was given, as long as it has not moved
    var Full := FullRefName(Repo, Target);
    var Id: TOid;
    if Full.StartsWith('refs/') and Repo.Refs.TryRead(Full, Id) and
        Repo.Objects.TryPeel(Id, TObjectKind.Commit, Id) and (Id = Entries[I].NewId) then
    begin
      Name := Full;
      if not Full.StartsWith('refs/heads/') then
        Name := ShortRefName(Full);
    end;
    if Entries[I].NewId = Head then
      Exit('HEAD detached at ' + Name);
    Exit('HEAD detached from ' + Name);
  end;
  Result := '';
end;

procedure TStatus.Header(ForCommit: Boolean);
begin
  var Branch := FRepo.Refs.HeadBranch;
  var IsRebasing := CurrentOperation(FRepo) = TOperation.Rebasing;
  if Branch <> '' then
  begin
    EmitLine('On branch ' + Paint('branch', ShortRefName(Branch)));
    TrackingLines(ShortRefName(Branch));
  end
  else if not IsRebasing then
  begin
    var Text := DetachedText(FRepo);
    if Text = '' then
      Text := Paint('nobranch', 'Not currently on any branch.')
    else
    begin
      var Name := Text.LastIndexOf(' ') + 1;
      Text := Paint('nobranch', Text.Substring(0, Name)) + Text.Substring(Name);
    end;
    EmitLine(Text);
  end;
  OperationLines;
  if IsFile(FRepo.GitPath('BISECT_LOG')) and IsFile(FRepo.GitPath('BISECT_START')) then
  begin
    var Place := ReadText(FRepo.GitPath('BISECT_START')).Trim;
    var Id: TOid;
    if TOid.TryParse(Place, Id) then
      Place := FRepo.Objects.Abbreviate(Id);
    Emit(
      'You are currently bisecting, started from branch ''' + Place + '''.'#10 +
          '  (use "git bisect reset" to get back to the original branch)'#10#10
    );
  end;
  if IsSparse(FRepo) and (Length(Index.Entries) > 0) then
  begin
    var Skipped := 0;
    for var Entry in Index.Entries do
      if Entry.SkipWorktree then
        Inc(Skipped);
    if Index.WasSparse then
      EmitLine('You are in a sparse checkout.'#10)
    else
      EmitLine(
        'You are in a sparse checkout with ' +
            (100 - 100 * Skipped div Length(Index.Entries)).ToString +
            '% of tracked files present.'#10
      );
  end;
  if IsFirst or FRepo.HeadCommit.IsZero then
    if ForCommit then
      Emit(#10'Initial commit'#10#10)
    else
      Emit(#10'No commits yet'#10#10);
end;

// What a rebase has done and what is left
procedure TStatus.TodoLines(const Folder: string);
const
  Shown = 2;
begin
  var Load: TFunc<string, TArray<string>> :=
      function(Name: string): TArray<string>
      begin
        Result := [];
        if not IsFile(Folder + '/' + Name) then
          Exit;
        for var Line in ReadText(Folder + '/' + Name).Split([NewLine]) do
        begin
          if (Line = '') or Line.StartsWith('#') then
            Continue;
          var Words := Line.Split([' ']);
          var Id: TOid;
          if (Length(Words) > 1) and TOid.TryParse(Words[1], Id) then
            Words[1] := FRepo.Objects.Abbreviate(Id);
          if (Length(Words) = 2) and TOid.TryParse(Line.Split([' '])[1], Id) then
            Words := Words + [''];
          Result := Result + ['   ' + string.Join(' ', Words)];
        end;
      end;
  var Done := Load('done');
  var Next := Load('git-rebase-todo');
  if Length(Done) = 0 then
    EmitLine('No commands done.')
  else
  begin
    if Length(Done) = 1 then
      EmitLine('Last command done (1 command done):')
    else
      EmitLine('Last commands done (' + Length(Done).ToString + ' commands done):');
    var First := Length(Done) - Shown;
    if First < 0 then
      First := 0;
    for var Line in Copy(Done, First, Shown) do
      EmitLine(Line);
    if Length(Done) > Shown then
      EmitLine('  (see more in file .git/rebase-merge/done)');
  end;
  if Length(Next) = 0 then
    EmitLine('No commands remaining.')
  else
  begin
    if Length(Next) = 1 then
      EmitLine('Next command to do (1 remaining command):')
    else
      EmitLine('Next commands to do (' + Length(Next).ToString + ' remaining commands):');
    for var Line in Copy(Next, 0, Shown) do
      EmitLine(Line);
    EmitLine('  (use "git rebase --edit-todo" to view and edit)');
  end;
end;

procedure MergeLines(HasConflicts: Boolean);
begin
  if HasConflicts then
    Emit(
      'You have unmerged paths.'#10'  (fix conflicts and run "git commit")'#10 +
          '  (use "git merge --abort" to abort the merge)'#10#10
    )
  else
    Emit(
      'All conflicts fixed but you are still merging.'#10 +
          '  (use "git commit" to conclude merge)'#10#10
    );
end;

function TStatus.IsSplitting(const Folder: string): Boolean;
begin
  if not IsFile(Folder + '/amend') or (Length(Staged) = 0) and (Length(Unstaged) = 0) then
    Exit(False);
  // The commit that is to be changed was taken back
  var Id: TOid;
  Result := TOid.TryParse(ReadText(Folder + '/amend').Trim, Id) and
      (FRepo.Objects.ReadCommit(Id).FirstParent = FRepo.HeadCommit);
end;

procedure TStatus.OperationLines;
begin
  var HasConflicts := Length(Index.UnmergedPaths) > 0;
  case CurrentOperation(FRepo) of
    TOperation.None:
      // Between two commits of a sequence
      if IsFile(FRepo.GitPath('sequencer/todo')) then
      begin
        var Name := 'cherry-pick';
        if ReadText(FRepo.GitPath('sequencer/todo')).StartsWith('revert') then
          Name := 'revert';
        EmitLine(Name.Substring(0, 1).ToUpper + Name.Substring(1) + ' currently in progress.');
        EmitLine('  (run "git ' + Name + ' --continue" to continue)');
        EmitLine('  (use "git ' + Name + ' --skip" to skip this patch)');
        EmitLine('  (use "git ' + Name + ' --abort" to cancel the ' + Name + ' operation)');
        EmitLine('');
      end;
    TOperation.Merging: MergeLines(HasConflicts);
    TOperation.CherryPicking, TOperation.Reverting:
    begin
      var Name := 'cherry-pick';
      var Text := 'cherry-picking';
      var Path := 'CHERRY_PICK_HEAD';
      if CurrentOperation(FRepo) = TOperation.Reverting then
      begin
        Name := 'revert';
        Text := 'reverting';
        Path := 'REVERT_HEAD';
      end;
      var Id := Resolve(FRepo, Path);
      EmitLine('You are currently ' + Text + ' commit ' + FRepo.Objects.Abbreviate(Id) + '.');
      if HasConflicts then
        EmitLine('  (fix conflicts and run "git ' + Name + ' --continue")')
      else
        EmitLine('  (all conflicts fixed: run "git ' + Name + ' --continue")');
      EmitLine('  (use "git ' + Name + ' --skip" to skip this patch)');
      EmitLine('  (use "git ' + Name + ' --abort" to cancel the ' + Name + ' operation)');
      EmitLine('');
    end;
    TOperation.ApplyingMail:
    begin
      EmitLine('You are in the middle of an am session.');
      // The patch is empty when the mail had none
      if IsFile(FRepo.GitPath('rebase-apply/patch')) and
          (StateOf(FRepo.GitPath('rebase-apply/patch')).Size = 0) then
        EmitLine('The current patch is empty.');
      if Length(Unmerged) > 0 then
        EmitLine('  (fix conflicts and then run "git am --continue")')
      else
        EmitLine('  (fix conflicts and then run "git am --continue")');
      EmitLine('  (use "git am --skip" to skip this patch)');
      EmitLine('  (use "git am --abort" to restore the original branch)');
      EmitLine('');
    end;
    TOperation.Rebasing:
    begin
      var Folder := FRepo.GitPath('rebase-merge');
      var Onto := TOid.Parse(ReadText(Folder + '/onto').Trim);
      var Branch := ReadText(Folder + '/head-name').Trim;
      if FRepo.Refs.HeadBranch = '' then
        EmitLine('interactive rebase in progress; onto ' + FRepo.Objects.Abbreviate(Onto));
      TodoLines(Folder);
      if IsFile(FRepo.GitPath('MERGE_HEAD')) then
      begin
        // A merge that is made again
        EmitLine('');
        MergeLines(HasConflicts);
        Exit;
      end;
      // Without a conflict it has stopped for the user to change something
      var IsEditing := not HasConflicts and not IsFile(FRepo.GitPath('MERGE_MSG'));
      var Text := 'You are currently rebasing';
      if IsEditing then
        if IsSplitting(Folder) then
          Text := 'You are currently splitting a commit while rebasing'
        else
          Text := 'You are currently editing a commit while rebasing';
      if Branch.StartsWith('refs/heads/') then
        Text := Text + ' branch ''' + ShortRefName(Branch) + ''' on ''' +
            FRepo.Objects.Abbreviate(Onto) + ''''
      else if IsEditing then
        Text := Text.Replace('while rebasing', 'during a rebase');
      EmitLine(Text + '.');
      if IsEditing then
      begin
        if IsSplitting(Folder) then
          EmitLine('  (Once your working directory is clean, run "git rebase --continue")')
        else
        begin
          EmitLine('  (use "git commit --amend" to amend the current commit)');
          EmitLine(
            '  (use "git rebase --continue" once you are satisfied with your changes)'
          );
        end;
      end
      else if HasConflicts then
        EmitLine('  (fix conflicts and then run "git rebase --continue")')
      else
        EmitLine('  (all conflicts fixed: run "git rebase --continue")');
      if HasConflicts then
        EmitLine('  (use "git rebase --skip" to skip this patch)');
      if HasConflicts then
        EmitLine('  (use "git rebase --abort" to check out the original branch)');
      EmitLine('');
    end;
  end;
end;

function TStatus.Paint(const Slot, Text: string): string;
begin
  Result := Text;
  if Colors <> nil then
    Result := Colors.Paint('status.' + Slot, Text);
end;

function TStatus.PaintCode(const Code: string): string;
begin
  if (Colors = nil) or not Colors.Enabled then
    Exit(Code);
  if (Code = '??') or (Code = '!!') then
    Exit(Paint('untracked', Code));
  if Code.Contains('U') or (Code = 'AA') or (Code = 'DD') then
    Exit(Paint('unmerged', Code));
  Result := Copy(Code, 1, 1);
  if Result <> ' ' then
    Result := Paint('added', Result);
  if Code[2] = ' ' then
    Result := Result + ' '
  else
    Result := Result + Paint('changed', Copy(Code, 2, 1));
end;

procedure TStatus.ShowPath(const Slot, Mark, Path: string);
begin
  EmitLine(#9 + Paint(Slot, Mark + QuotePath(RelativeTo(FRepo.Prefix, Path))));
end;

// What is different in a submodule, in parentheses
function DirtText(const Change: TChange): string;
begin
  Result := '';
  if (Change.Dirt and DirtCommits) <> 0 then
    Result := ', new commits';
  if (Change.Dirt and DirtModified) <> 0 then
    Result := Result + ', modified content';
  if (Change.Dirt and DirtUntracked) <> 0 then
    Result := Result + ', untracked content';
  if Result <> '' then
    Result := ' (' + Result.Substring(2) + ')';
end;

function LongMark(const Change: TChange): string;
begin
  case Change.Status of
    'A': Result := 'new file:';
    'D': Result := 'deleted:';
    'T': Result := 'typechange:';
    'R': Result := 'renamed:';
  else
    Result := 'modified:';
  end;
  Result := Result.PadRight(12);
end;

procedure TStatus.ShowChanges(const Slot: string; const Changes: TArray<TChange>);
begin
  for var Change in Changes do
    if Change.Status = 'R' then
      EmitLine(
        #9 +
            Paint(
              Slot,
              LongMark(Change) + QuotePath(RelativeTo(FRepo.Prefix, Change.OldPath)) + ' -> ' +
                  QuotePath(RelativeTo(FRepo.Prefix, Change.Path))
            )
      )
    else
      EmitLine(
        #9 +
            Paint(
              Slot,
              LongMark(Change) + QuotePath(RelativeTo(FRepo.Prefix, Change.Path))
            ) + DirtText(Change)
      );
end;

// status.submoduleSummary: yes, no or how many commits
procedure TStatus.SubmoduleLines;
begin
  var Setting := FRepo.Config.Get('status.submodulesummary', 'false');
  var Limit := -1;
  var IsOn: Boolean;
  if not TryStrToInt(Setting, Limit) then
  begin
    Limit := -1;
    if not ParseConfigBool(Setting, IsOn) then
      raise EPit.CreateFmt(
        'bad boolean config value ''%s'' for ''status.submodulesummary''',
        [Setting]
      );
    if not IsOn then
      Exit;
  end;
  if (Limit = 0) or not Assigned(ShowModules) then
    Exit;
  ShowModules(FRepo, Staged, Limit, 'Submodule changes to be committed:');
  ShowModules(FRepo, Unstaged, Limit, 'Submodules changed but not updated:');
end;

procedure TStatus.ShowLong(ForCommit: Boolean);
begin
  Header(ForCommit);
  var IsInitial := FRepo.HeadCommit.IsZero;
  var IsPlain := (CurrentOperation(FRepo) in
      [TOperation.None, TOperation.Rebasing, TOperation.ApplyingMail]) and
      not IsFile(FRepo.GitPath('MERGE_HEAD'));
  var UnstageHint := '  (use "git restore --staged <file>..." to unstage)';
  if IsInitial then
    UnstageHint := '  (use "git rm --cached <file>..." to unstage)';
  if Length(Staged) > 0 then
  begin
    EmitLine('Changes to be committed:');
    if IsPlain then
      EmitLine(UnstageHint);
    ShowChanges('added', Staged);
    EmitLine('');
  end;
  if Length(Unmerged) > 0 then
  begin
    EmitLine('Unmerged paths:');
    if IsPlain then
      EmitLine(UnstageHint);
    // One side has deleted the file, or both have
    var OneSided := False;
    var BothDeleted := False;
    for var Path in Unmerged do
    begin
      var Code := ConflictCode(Index, Path);
      if Code = 'DD' then
        BothDeleted := True
      else if (Code = 'UD') or (Code = 'DU') then
        OneSided := True;
    end;
    if OneSided then
      EmitLine('  (use "git add/rm <file>..." as appropriate to mark resolution)')
    else if BothDeleted then
      EmitLine('  (use "git rm <file>..." to mark resolution)')
    else
      EmitLine('  (use "git add <file>..." to mark resolution)');
    for var Path in Unmerged do
    begin
      var Mark := '';
      case ConflictCode(Index, Path) of
        'DD': Mark := 'both deleted:';
        'AU': Mark := 'added by us:';
        'UD': Mark := 'deleted by them:';
        'UA': Mark := 'added by them:';
        'DU': Mark := 'deleted by us:';
        'AA': Mark := 'both added:';
      else
        Mark := 'both modified:';
      end;
      ShowPath('unmerged', Mark.PadRight(17), Path);
    end;
    EmitLine('');
  end;
  if Length(Unstaged) > 0 then
  begin
    EmitLine('Changes not staged for commit:');
    var HasDeleted := False;
    for var Change in Unstaged do
      HasDeleted := HasDeleted or (Change.Status = 'D');
    if HasDeleted then
      EmitLine('  (use "git add/rm <file>..." to update what will be committed)')
    else
      EmitLine('  (use "git add <file>..." to update what will be committed)');
    EmitLine('  (use "git restore <file>..." to discard changes in working directory)');
    var HasDirt := False;
    for var Change in Unstaged do
      HasDirt := HasDirt or ((Change.Dirt and not DirtCommits) <> 0);
    if HasDirt then
      EmitLine('  (commit or discard the untracked or modified content in submodules)');
    ShowChanges('changed', Unstaged);
    EmitLine('');
  end;
  SubmoduleLines;
  if Length(Untracked) > 0 then
  begin
    EmitLine('Untracked files:');
    EmitLine('  (use "git add <file>..." to include in what will be committed)');
    for var Path in Untracked do
      ShowPath('untracked', '', Path);
    EmitLine('');
  end;
  if Length(Ignored) > 0 then
  begin
    EmitLine('Ignored files:');
    EmitLine('  (use "git add -f <file>..." to include in what will be committed)');
    for var Path in Ignored do
      ShowPath('untracked', '', Path);
    EmitLine('');
  end;
  Emit(Details);
  if Length(Staged) > 0 then
    Exit;
  if Length(Unstaged) + Length(Unmerged) > 0 then
    EmitLine('no changes added to commit (use "git add" and/or "git commit -a")')
  else if Length(Untracked) > 0 then
    EmitLine(
      'nothing added to commit but untracked files present (use "git add" to track)'
    )
  else if IsInitial then
    EmitLine('nothing to commit (create/copy files and use "git add" to track)')
  else if not IsFile(FRepo.GitPath('MERGE_HEAD')) then
    EmitLine('nothing to commit, working tree clean');
end;

procedure TStatus.ShowShort(WithBranch, Porcelain, WithZeros: Boolean);
begin
  if WithBranch then
  begin
    var Branch := FRepo.Refs.HeadBranch;
    var Line := '## ';
    if FRepo.HeadCommit.IsZero then
      Line := Line + 'No commits yet on ';
    if Branch = '' then
      Line := Line + Paint('nobranch', 'HEAD (no branch)')
    else
    begin
      var Short := ShortRefName(Branch);
      Line := Line + Paint('localbranch', Short);
      var Upstream := UpstreamOf(FRepo, Short);
      if Upstream <> '' then
      begin
        Line := Line + '...' + Paint('remotebranch', ShortRefName(Upstream));
        var Theirs: TOid;
        if not FRepo.Refs.TryRead(Upstream, Theirs) then
          Line := Line + ' [gone]'
        else if not FRepo.HeadCommit.IsZero then
        begin
          var Ahead: Integer;
          var Behind: Integer;
          CountAheadBehind(FRepo.Objects, FRepo.HeadCommit, Theirs, Ahead, Behind);
          if (Ahead > 0) and (Behind > 0) then
            Line := Line +
                Format(
                  ' [ahead %s, behind %s]',
                  [Paint('localbranch', Ahead.ToString), Paint('remotebranch', Behind.ToString)]
                )
          else if Ahead > 0 then
            Line := Line + Format(' [ahead %s]', [Paint('localbranch', Ahead.ToString)])
          else if Behind > 0 then
            Line := Line + Format(' [behind %s]', [Paint('remotebranch', Behind.ToString)]);
        end;
      end;
    end;
    if WithZeros then
      Emit(Line + #0)
    else
      EmitLine(Line);
  end;

  // The letters of each path: X for the index and Y for the work tree
  var Codes := TDictionary<string, string>.Create;
  var OldNames := TDictionary<string, string>.Create;
  try
    for var Change in Staged do
    begin
      Codes.Add(Change.Path, Change.Status + ' ');
      if Change.Status = 'R' then
        OldNames.Add(Change.Path, Change.OldPath);
    end;
    for var Change in Unstaged do
    begin
      var Letter := Change.Status;
      // Only for people: a submodule without new commits
      if not Porcelain and (Change.Dirt <> 0) and ((Change.Dirt and DirtCommits) = 0) then
        if (Change.Dirt and DirtModified) <> 0 then
          Letter := 'm'
        else
          Letter := '?';
      var Old: string;
      if Codes.TryGetValue(Change.Path, Old) then
        Codes[Change.Path] := Old[1] + Letter
      else
        Codes.Add(Change.Path, ' ' + Letter);
      if Change.Status = 'R' then
        OldNames.AddOrSetValue(Change.Path, Change.OldPath);
    end;
    for var Path in Unmerged do
      Codes.AddOrSetValue(Path, ConflictCode(Index, Path));
    var ShowName: TFunc<string, string> :=
        function(Path: string): string
        begin
          Result := Path;
          if not Porcelain then
            Result := RelativeTo(FRepo.Prefix, Path);
          if not WithZeros then
            Result := QuotePath(Result, True);
        end;
    var Stop := NewLine;
    if WithZeros then
      Stop := #0;
    var Paths := Codes.Keys.ToArray;
    TArray.Sort<string>(Paths);
    for var Path in Paths do
    begin
      var OldName: string;
      if not OldNames.TryGetValue(Path, OldName) then
        Emit(PaintCode(Codes[Path]) + ' ' + ShowName(Path) + Stop)
      else if WithZeros then
        Emit(Codes[Path] + ' ' + ShowName(Path) + #0 + ShowName(OldName) + #0)
      else
        Emit(PaintCode(Codes[Path]) + ' ' + ShowName(OldName) + ' -> ' + ShowName(Path) + Stop);
    end;
    for var Path in Untracked do
      Emit(PaintCode('??') + ' ' + ShowName(Path) + Stop);
    for var Path in Ignored do
      Emit(PaintCode('!!') + ' ' + ShowName(Path) + Stop);
  finally
    Codes.Free;
    OldNames.Free;
  end;
end;

end.
