unit Pit.Stash;

// Puts local changes aside and brings them back: the command stash, and what --autostash of
// merge, pull and rebase does.
//
// A stash is a commit with the files of the work tree. Its parents are HEAD, a commit with the
// index, and one with the untracked files if there are any (see git-stash, "DISCUSSION"). The
// log of refs/stash is the list of them.

interface

uses
  Pit.Oid,
  Pit.Repo;

procedure RegisterStash;

// Puts the changes of tracked files aside and tells about it. Returns zero when there are none
function CreateAutoStash(const Repo: TRepo): TOid;
// Brings them back, or keeps them in the list when they do not fit any more
procedure ApplyAutoStash(const Repo: TRepo; const Id: TOid);
// Adds it to the list without applying it
procedure SaveAutoStash(const Repo: TRepo; const Id: TOid);

const
  MergeAutoStash = 'MERGE_AUTOSTASH';

// Ends the autostash of a merge: applies it, or only keeps it in the list
procedure EndMergeAutoStash(const Repo: TRepo; Apply: Boolean);

implementation

uses
  Pit.Base,
  Pit.Changes,
  Pit.Checkout,
  Pit.Command,
  Pit.Committing,
  Pit.Dates,
  Pit.Drivers,
  Pit.Files,
  Pit.Format,
  Pit.Hunks,
  Pit.Index,
  Pit.Input,
  Pit.Interactive,
  Pit.Merge,
  Pit.Objects,
  Pit.Output,
  Pit.Pack,
  Pit.PathSpec,
  Pit.Refs,
  Pit.Rerere,
  Pit.Revisions,
  Pit.WorkTree,
  System.Generics.Collections,
  System.SysUtils;

const
  StashRef = 'refs/stash';

type
  TStash = record
    // How the user or the list calls it
    Name: string;
    // Its place in the list, or -1 for any other commit
    Number: Integer;
    Id: TOid;
    Base, Index: TOid;
    // Zero when untracked files were left out
    Untracked: TOid;
  end;

  TPushOptions = record
    // Empty for the usual one
    Message: string;
    Untracked: Boolean;
    // Also the ignored files
    All: Boolean;
    // Let the user choose
    Patch: Boolean;
    StagedOnly: Boolean;
    KeepIndex: Boolean;
    Quiet: Boolean;
    Paths: TArray<string>;
  end;

{ Making }

function StashIdent(const Repo: TRepo; Author: Boolean): string;
begin
  try
    if Author then
      Result := Repo.AuthorIdent
    else
      Result := Repo.CommitterIdent;
  except
    on EPit do
    begin
      // Changes can be put aside before the user has a name
      var Known := EnvVar('GIT_AUTHOR_DATE');
      Result := 'git stash <git@stash> ' + DateFrom('GIT_COMMITTER_DATE');
      if Author and (Known <> '') then
        Result := 'git stash <git@stash> ' + DateFrom('GIT_AUTHOR_DATE');
    end;
  end;
end;

function WriteStashCommit(
  const Repo: TRepo;
  const Tree: TOid;
  const Parents: TArray<TOid>;
  const Message: string
): TOid;
begin
  Result := Repo.Objects.Write(
    TObjectKind.Commit,
    BuildCommit(Tree, Parents, StashIdent(Repo, True), StashIdent(Repo, False), Message)
  );
end;

type
  TMadeStash = record
    Id: TOid;
    IndexTree, WorkTree: TOid;
    Message: string;
    Untracked: TArray<string>;
  end;

// Names the paths that are not resolved
function RefuseConflicts(const Index: TIndex): Boolean;
begin
  Result := Index.HasConflicts;
  for var Path in Index.UnmergedPaths do
    EmitLine(Path + ': needs merge');
end;

function CopyOf(const Index: TIndex): TIndex;
begin
  Result := TIndex.Create('', '');
  for var Entry in Index.Entries do
    Result.Put(Entry);
end;

function UntrackedFiles(
  const Index: TIndex;
  const Files: TWorkTree;
  const Spec: TPathSpec;
  WithIgnored: Boolean
): TArray<string>;
begin
  var Ignored: TVec<string> := nil;
  if WithIgnored then
    Ignored := TVec<string>.Create;
  var Found := TVec<string>.Create;
  Found.AddRange(Files.Untracked(Index, Spec, TUntrackedMode.All, Ignored));
  if WithIgnored then
    for var Path in Ignored.ToArray do
      if Spec.Matches(Path) then
        Found.Add(Path);
  Result := [];
  for var Path in Found.ToArray do
    // Not another repository
    if not Path.EndsWith('/') then
      Result := Result + [Path];
end;

// Stores a stash. Returns False when there is nothing to put aside
function MakeStash(
  const Repo: TRepo;
  const Index: TIndex;
  const Options: TPushOptions;
  out Made: TMadeStash
): Boolean;
begin
  Made := Default(TMadeStash);
  var Head := Repo.HeadCommit;
  if Head.IsZero then
  begin
    Note('You do not have the initial commit yet');
    raise EPit.CreateSilent(1);
  end;
  if RefuseConflicts(Index) then
    raise EPit.CreateSilent(1);
  var Spec := TPathSpec.Create(Repo, Options.Paths);
  var Files := TWorkTree.Create(Repo);
  // What has changed in submodules is not saved
  Files.IgnoreInSubmodules := 'all';
  for var Entry in Index.Entries do
    Spec.Matches(Entry.Path);
  if Options.Untracked or Options.All then
    Made.Untracked := UntrackedFiles(Index, Files, Spec, Options.All);
  var Unmatched := Spec.Unmatched;
  if (Unmatched <> '') and not Options.Untracked and not Options.All then
  begin
    Unmatched := RepoPath(Repo, Unmatched);
    var Common := 0;
    if Unmatched.StartsWith(Repo.Prefix) then
      Common := Length(Repo.Prefix);
    Note(
      'error: pathspec '':(,prefix:' + Common.ToString + ')' + Unmatched +
          ''' did not match any file(s) known to git'#10'Did you forget to ''git add''?'
    );
    raise EPit.CreateSilent(1);
  end;

  var Staged := DiffTreeIndex(Repo.Objects, Repo.HeadTree, Index);
  var Unstaged := Files.Changes(Index, Spec, False);
  var HasStaged := False;
  for var Change in Staged do
    HasStaged := HasStaged or Spec.Matches(Change.Path);
  if not HasStaged and (Length(Unstaged) = 0) and (Length(Made.Untracked) = 0) then
    Exit(False);
  if Options.StagedOnly and not HasStaged then
  begin
    Note('No staged changes');
    raise EPit.CreateSilent(1);
  end;
  for var Entry in Index.Entries do
    if Entry.IntentToAdd and not Options.Patch then
    begin
      Note('error: Entry ''' + Entry.Path + ''' not uptodate. Cannot merge.');
      Note('Cannot save the current worktree state');
      raise EPit.CreateSilent(1);
    end;

  for var Change in Unstaged do
    if Files.IsBehindLink(Change.Path) then
    begin
      // The link would get lost
      Note(
        'error: ''' + Change.Path + ''' is beyond a symbolic link'#10 +
            'fatal: Unable to process path ' + Change.Path +
            #10'Cannot save the current worktree state'
      );
      raise EPit.CreateSilent(1);
    end;

  var Branch := '(no branch)';
  if Repo.Refs.HeadBranch <> '' then
    Branch := ShortRefName(Repo.Refs.HeadBranch);
  var Where := Branch + ': ' + Repo.Objects.Abbreviate(Head) + ' ' +
      Repo.Objects.ReadCommit(Head).Subject;
  Made.IndexTree := WriteTreeOf(Index, Repo.Objects);
  var Parents: TArray<TOid> := [
    Head,
    WriteStashCommit(Repo, Made.IndexTree, [Head], 'index on ' + Where + NewLine)
  ];
  if Options.Untracked or Options.All then
  begin
    var Others := TIndex.Create('', '');
    for var Path in Made.Untracked do
      Others.Put(Files.StoreFile(Path));
    Parents := Parents +
        [
          WriteStashCommit(
            Repo,
            WriteTreeOf(Others, Repo.Objects),
            [],
            'untracked files on ' + Where + NewLine
          )
        ];
  end;

  if Options.Patch then
  begin
    var Chosen := TIndex.Create('', '');
    for var Item in FlattenTree(Repo.Objects, Repo.HeadTree) do
      Chosen.Put(MakeEntry(Item.Path, Item.Mode, Item.Id));
    ChooseHunks(Repo, TPatchPurpose.Stash, Repo.HeadTree, Options.Paths, Chosen);
    Made.WorkTree := WriteTreeOf(Chosen, Repo.Objects);
    if Made.WorkTree = Repo.HeadTree then
    begin
      Note('No changes selected');
      raise EPit.CreateSilent(1);
    end;
  end
  else if Options.StagedOnly then
    Made.WorkTree := Made.IndexTree
  else
  begin
    var Work := CopyOf(Index);
    var Added := '';
    for var Change in Staged do
      if Change.Status = 'A' then
        Added := Added + #0 + Change.Path;
    Added := Added + #0;
    for var Change in Unstaged do
      if Change.Status = 'D' then
      begin
        // As git does, where a directory is now
        // and with a new file that is staged only
        if (Files.KindOf(Change.Path) <> TFileKind.fkDirectory) and
            not Added.Contains(#0 + Change.Path + #0) then
          Work.Remove(Change.Path);
      end
      else
        Work.Put(Files.StoreFile(Change.Path, Change.OldMode));
    // Files that were only taken out of the index are written over too
    for var Change in Staged do
      if (Change.Status = 'D') and (Change.OldMode <> ModeSubmodule) and
          Spec.Matches(Change.Path) and
          (Files.KindOf(Change.Path) in [TFileKind.fkFile, TFileKind.fkSymLink]) then
      begin
        // New files below it are only in the index
        for var Entry in Work.Entries do
          if Entry.Path.StartsWith(Change.Path + '/') then
            Work.Remove(Entry.Path);
        Work.Put(Files.StoreFile(Change.Path, Change.OldMode));
      end;
    Made.WorkTree := WriteTreeOf(Work, Repo.Objects);
  end;
  Made.Message := 'WIP on ' + Where;
  if Options.Message <> '' then
    Made.Message := 'On ' + Branch + ': ' + Options.Message;
  Made.Id := WriteStashCommit(Repo, Made.WorkTree, Parents, Made.Message);
  Result := True;
end;

// Adds a commit to the list
procedure StoreStash(const Repo: TRepo; const Id: TOid; const Message: string);
begin
  // Its log is made whatever the configuration says
  Repo.Refs.LoggedToo := StashRef;
  Repo.Refs.Update(StashRef, Id, Message);
end;

// What `git reset` leaves behind
procedure TraceReset(const Repo: TRepo);
begin
  var Head := Repo.HeadCommit;
  Repo.Refs.UpdateDirect('ORIG_HEAD', Head, '');
  Repo.Refs.UpdateFrom('HEAD', Head, Head, 'reset: moving to HEAD');
  ClearOperation(Repo);
end;

// Removes the directories in which nothing is, and returns whether nothing is in this one
function RemoveEmptyBelow(const Repo: TRepo; const Directory: string): Boolean;
begin
  Result := True;
  for var Entry in TFileSystem.Host.ListDirectory(Repo.FullPath(Directory)) do
  begin
    var Path := JoinPath(Directory, Entry.Name);
    if (Entry.Kind <> TFileKind.fkDirectory) or (Entry.Name = '.git') then
      Result := False
    else if not RemoveEmptyBelow(Repo, Path) then
      Result := False;
  end;
  if Result and (Directory <> '') then
    RemoveTree(Repo.FullPath(Directory));
end;

// Takes the change between two trees back in the work tree, also where a file has others too
function TakeBack(const Repo: TRepo; const OldTree, NewTree: TOid): Boolean;
type
  TResult = record
    Path: string;
    Mode: Integer;
    Data: TBytes;
  end;
begin
  Result := True;
  var Files := TWorkTree.Create(Repo);
  var Results := TVec<TResult>.Create;
  var Changes := DiffTrees(Repo.Objects, OldTree, NewTree);
  var Added: string := #0;
  for var Change in Changes do
    if Change.Status = 'A' then
      Added := Added + Change.Path + #0;
  for var Change in Changes do
  begin
    var Item := Default(TResult);
    Item.Path := Change.Path;
    Item.Mode := Change.OldMode;
    var State := StateOf(Repo.FullPath(Change.Path));
    var IsThere := State.Exists and (State.Kind <> TFileKind.fkDirectory);
    var Old: TBytes := [];
    if Change.OldMode <> 0 then
      Old := Repo.Objects.ReadBlob(Change.OldId);
    if Change.Status = 'D' then
    begin
      // What the change has added goes away itself
      var Above := Files.FileAbove(Change.Path);
      var IsBlocked := (Above <> '') and not Added.Contains(#0 + Above + #0);
      if State.Exists and not IsThere then
        for var Path in Files.FilesBelow(Change.Path) do
          IsBlocked := IsBlocked or not Added.Contains(#0 + Path + #0);
      if IsBlocked then
      begin
        Note(
          'error: unable to write file ''' + Change.Path + ''' mode ' +
              IntToOctal(Change.OldMode) + ': Directory not empty'
        );
        Result := False;
      end;
      if IsThere then
      begin
        Note('error: ' + Change.Path + ': already exists in working directory');
        Result := False;
      end;
      Item.Data := Old;
      Results.Add(Item);
      Continue;
    end;
    var FailedAt := 0;
    if not IsThere then
    begin
      Note('error: ' + Change.Path + ': No such file or directory');
      Result := False;
      Continue;
    end;
    var Current := Files.ReadContents(Change.Path, State);
    var New := Repo.Objects.ReadBlob(Change.NewId);
    var Driver := DiffDriverOf(Repo, Change.Path);
    if Driver.IsBinary(Old) or Driver.IsBinary(New) then
    begin
      // git makes a patch without the contents, which it cannot take back then
      Note(
        'error: cannot apply binary patch to ''' + Change.Path + ''' without full index line'
      );
      Note('error: ' + Change.Path + ': patch does not apply');
      Result := False;
      Continue;
    end;
    if (Change.Status = 'A') and not SameBytes(Current, New) then
      FailedAt := 1
    else if Change.Status <> 'A' then
      ApplyChange(Current, New, Old, Item.Data, FailedAt);
    if FailedAt <> 0 then
    begin
      Note('error: patch failed: ' + Change.Path + ':' + FailedAt.ToString);
      Note('error: ' + Change.Path + ': patch does not apply');
      Result := False;
    end;
    if Change.OldMode = Change.NewMode then
      Item.Mode := Files.ModeOf(State, Change.OldMode);
    Results.Add(Item);
  end;
  if not Result then
  begin
    Note('Cannot remove worktree changes');
    Exit;
  end;
  for var Item in Results.ToArray do
    if Item.Mode = 0 then
      Files.Remove(Item.Path)
    else
    begin
      Files.ClearWay(Item.Path);
      Files.WriteStored(Item.Path, Item.Mode, Item.Data);
    end;
end;

// Sets the index, and the files if WithFiles is set, to a tree where the paths match
procedure RestoreMatching(
  const Repo: TRepo;
  const Index: TIndex;
  const Tree: TOid;
  const Spec: TPathSpec;
  WithFiles: Boolean
);
begin
  var Files := TWorkTree.Create(Repo);
  var Wanted := TDictionary<string, TFileEntry>.Create;
  try
    for var Item in FlattenTree(Repo.Objects, Tree) do
      if Spec.Matches(Item.Path) then
        Wanted.Add(Item.Path, Item);
    for var Entry in Index.Entries do
      if Spec.Matches(Entry.Path) and not Wanted.ContainsKey(Entry.Path) then
      begin
        if WithFiles then
          Files.Remove(Entry.Path);
        Index.Remove(Entry.Path);
      end;
    Index.MakeRoom(Wanted.Keys.ToArray);
    for var Item in Wanted.Values do
    begin
      var Entry: TIndexEntry;
      var IsThere := Index.TryGet(Item.Path, Entry);
      var IsKnown := IsThere and (Entry.Id = Item.Id) and (Entry.Mode = Item.Mode);
      if IsThere and Entry.SkipWorktree then
      begin
        // Outside of a sparse checkout
        Entry.Id := Item.Id;
        Entry.Mode := Item.Mode;
        Index.Put(Entry);
        Continue;
      end;
      if WithFiles then
      begin
        var NewMode: Integer;
        var NewId: TOid;
        var Refreshed: Boolean;
        if IsKnown and
            (Files.Check(Index, Entry, NewMode, NewId, Refreshed) = TWorkState.Same) then
          Continue;
        Files.ClearWay(Item.Path);
        Index.Put(Files.WriteEntry(Item.Path, Item.Mode, Item.Id));
      end
      else if not IsKnown then
        Index.Put(MakeEntry(Item.Path, Item.Mode, Item.Id));
    end;
  finally
    Wanted.Free;
  end;
end;

function PushStash(const Repo: TRepo; const Options: TPushOptions): Integer;
begin
  Repo.NeedWorkTree;
  if Options.Patch and (Options.Untracked or Options.All) then
  begin
    Note('Can''t use --patch and --include-untracked or --all at the same time');
    Exit(1);
  end;
  if Options.StagedOnly and (Options.Untracked or Options.All) then
  begin
    Note('Can''t use --staged and --include-untracked or --all at the same time');
    Exit(1);
  end;
  // While the user chooses others may have the index
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, not Options.Patch);
  var Made: TMadeStash;
  if not MakeStash(Repo, Index, Options, Made) then
  begin
    if not Options.Quiet then
      EmitLine('No local changes to save');
    Exit(0);
  end;
  StoreStash(Repo, Made.Id, Made.Message);
  if not Options.Quiet then
    EmitLine('Saved working directory and index state ' + Made.Message);
  Result := 0;

  if Options.Patch then
  begin
    if not TakeBack(Repo, Repo.HeadTree, Made.WorkTree) then
      Exit(1);
    if not Options.KeepIndex then
    begin
      Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
      TCheckout.Create(Repo, Index).ResetIndex(Repo.HeadTree);
      Index.Save;
      TraceReset(Repo);
    end;
    Exit;
  end;
  if Options.StagedOnly then
  begin
    if not TakeBack(Repo, Repo.HeadTree, Made.WorkTree) then
      Exit(1);
    if Options.KeepIndex then
      Exit;
    TCheckout.Create(Repo, Index).ResetIndex(Repo.HeadTree);
    Index.Save;
    TraceReset(Repo);
    Exit;
  end;
  var Files := TWorkTree.Create(Repo);
  for var Path in Made.Untracked do
    Files.Remove(Path);
  if Length(Options.Paths) = 0 then
  begin
    if Options.Untracked or Options.All then
      RemoveEmptyBelow(Repo, '');
    TCheckout.Create(Repo, Index).Force(Repo.HeadTree);
    TraceReset(Repo);
    if Options.KeepIndex then
      TCheckout.Create(Repo, Index).Force(Made.IndexTree);
  end
  else
  begin
    var Spec := TPathSpec.Create(Repo, Options.Paths);
    RestoreMatching(Repo, Index, Repo.HeadTree, Spec, True);
    if Options.KeepIndex then
      RestoreMatching(Repo, Index, Made.IndexTree, Spec, True);
  end;
  Index.Save;
end;

{ Applying }

function LooksLikeStash(const Repo: TRepo; const Id: TOid): Boolean;
begin
  var Commit: TOid;
  Result := Repo.Objects.TryPeel(Id, TObjectKind.Commit, Commit) and
      (Length(Repo.Objects.ReadCommit(Commit).Parents) in [2, 3]);
end;

function StashOf(const Repo: TRepo; const Name: string; const Id: TOid): TStash;
begin
  Result := Default(TStash);
  Result.Name := Name;
  Result.Number := -1;
  Result.Id := Repo.Objects.Peel(Id, TObjectKind.Commit);
  var Parents := Repo.Objects.ReadCommit(Result.Id).Parents;
  Result.Base := Parents[0];
  Result.Index := Parents[1];
  if Length(Parents) > 2 then
    Result.Untracked := Parents[2];
end;

// The stash of the arguments: the last one without any
function FindStash(const Repo: TRepo; const Names: TArray<string>): TStash;
begin
  if Length(Names) > 1 then
  begin
    Note('Too many revisions specified:' + ' ''' + string.Join(''' ''', Names) + '''');
    raise EPit.CreateSilent(1);
  end;
  var Name := StashRef + '@{0}';
  if Length(Names) = 0 then
  begin
    if not Repo.Refs.Exists(StashRef) then
    begin
      Note('No stash entries found.');
      raise EPit.CreateSilent(1);
    end;
  end
  else
  begin
    Name := Names[0];
    if IsDigits(Name) and (Name <> '') then
      Name := StashRef + '@{' + Name + '}';
  end;
  var Id: TOid;
  var Open := Name.IndexOf('@{');
  var Full := '';
  if Open >= 0 then
    Full := FullRefName(Repo, Name.Substring(0, Open))
  else
    Full := FullRefName(Repo, Name);
  if (Open >= 0) and (Full = '') or not TryResolve(Repo, Name, Id) then
    raise EPit.CreateError(Name + ' is not a valid reference');
  if not LooksLikeStash(Repo, Id) then
    raise EPit.CreateFmt('''%s'' is not a stash-like commit', [Name]);
  Result := StashOf(Repo, Name, Id);
  var Number := 0;
  if (Full = StashRef) and
      ((Open < 0) or
      Name.EndsWith('}') and
      TryStrToInt(Name.Substring(Open + 2, Length(Name) - Open - 3), Number)) then
    Result.Number := Number;
end;

// Returns whether all untracked files of the stash are back. The ones that are here stay.
function RestoreUntracked(const Repo: TRepo; const Stash: TStash): Boolean;
begin
  Result := True;
  if Stash.Untracked.IsZero then
    Exit;
  var Files := TWorkTree.Create(Repo);
  for var Item in FlattenTree(Repo.Objects, Repo.Objects.ReadCommit(Stash.Untracked).Tree) do
  begin
    var Blocker := Files.FileAbove(Item.Path);
    if Blocker <> '' then
    begin
      Note('fatal: cannot create directory at ''' + Blocker + ''': File exists');
      Result := False;
      // git stops here
      Break;
    end
    else if StateOf(Repo.FullPath(Item.Path)).Exists then
    begin
      Note(Item.Path + ' already exists, no checkout');
      Result := False;
    end
    else
      Files.WriteEntry(Item.Path, Item.Mode, Item.Id);
  end;
  if not Result then
    Note('error: could not restore untracked files from stash');
end;

// Makes the change between two trees in a copy of the index. As a patch, not as a merge: what does
// not fit is an error.
function ApplyStaged(
  const Repo: TRepo;
  const Index: TIndex;
  const OldTree, NewTree: TOid;
  out Tree: TOid
): Boolean;
begin
  Tree := TOid.Zero;
  var Fits := True;
  var Work := CopyOf(Index);
  var New := TVec<TIndexEntry>.Create;
  var Fail: TProc<string> :=
      procedure(Text: string)
      begin
        Note('error: ' + Text);
        Fits := False;
      end;
  for var Change in DiffTrees(Repo.Objects, OldTree, NewTree) do
  begin
    var Entry: TIndexEntry;
    var IsThere := Index.TryGet(Change.Path, Entry);
    if Change.Status = 'A' then
    begin
      if IsThere then
        Fail(Change.Path + ': already exists in index')
      else
        New.Add(MakeEntry(Change.Path, Change.NewMode, Change.NewId));
      Continue;
    end;
    if not IsThere then
    begin
      Fail(Change.Path + ': does not exist in index');
      Continue;
    end;
    var IsType := (Entry.Mode and $F000) <> (Change.OldMode and $F000);
    if IsType then
    begin
      Fail(Change.Path + ': wrong type');
      Continue;
    end;
    if Entry.Mode <> Change.OldMode then
      Note(
        'warning: ' + Change.Path + ' has type ' + IntToOctal(Entry.Mode) + ', expected ' +
            IntToOctal(Change.OldMode)
      );
    var Id := Change.NewId;
    if Entry.Id <> Change.OldId then
    begin
      var FailedAt := 1;
      var Data: TBytes := [];
      if (Change.Status = 'M') and (Entry.Mode <> ModeSubmodule) then
        if Change.NewId = Change.OldId then
        begin
          FailedAt := 0;
          Id := Entry.Id;
        end
        else
        begin
          if ApplyChange(
            Repo.Objects.ReadBlob(Entry.Id),
            Repo.Objects.ReadBlob(Change.OldId),
            Repo.Objects.ReadBlob(Change.NewId),
            Data,
            FailedAt
          ) then
            Id := Repo.Objects.Write(TObjectKind.Blob, Data);
        end;
      if FailedAt <> 0 then
      begin
        Fail('patch failed: ' + Change.Path + ':' + FailedAt.ToString);
        Fail(Change.Path + ': patch does not apply');
        Continue;
      end;
    end;
    if Change.Status = 'D' then
      Work.Remove(Change.Path)
    else
    begin
      var Mode := Change.NewMode;
      if Change.NewMode = Change.OldMode then
        Mode := Entry.Mode;
      New.Add(MakeEntry(Change.Path, Mode, Id));
    end;
  end;
  if not Fits then
    Exit(False);
  for var Entry in New.ToArray do
  begin
    var Room := Work.Entries;
    for var Other in Room do
      if Other.Path.StartsWith(Entry.Path + '/') or Entry.Path.StartsWith(Other.Path + '/') then
      begin
        Fail('''' + Entry.Path + ''' appears as both a file and as a directory');
        Fail('unable to add cache entry for ' + Entry.Path);
        Exit(False);
      end;
    Work.Put(Entry);
  end;
  Tree := WriteTreeOf(Work, Repo.Objects);
  Result := True;
end;

// Merges the changes of a stash into the index and the work tree. Returns the exit code
function DoApply(
  const Repo: TRepo;
  const Stash: TStash;
  WithIndex, Quiet: Boolean;
  const Labels: TMergeLabels
): Integer;
begin
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
  if RefuseConflicts(Index) then
    Exit(1);
  var BaseTree := Repo.Objects.ReadCommit(Stash.Base).Tree;
  var StashTree := Repo.Objects.ReadCommit(Stash.Id).Tree;
  var IndexTree := Repo.Objects.ReadCommit(Stash.Index).Tree;
  var Current := WriteTreeOf(Index, Repo.Objects);
  var Options := Default(TMergeOptions);
  Options.Labels := Labels;
  case Repo.Config.Get('merge.conflictstyle') of
    'diff3': Options.Style := TConflictStyle.Diff3;
    'zdiff3': Options.Style := TConflictStyle.ZDiff3;
  end;
  var NewIndex := Current;
  if WithIndex and (IndexTree <> BaseTree) and (IndexTree <> Current) then
  begin
    if not ApplyStaged(Repo, Index, BaseTree, IndexTree, NewIndex) then
      raise EPit.CreateError('conflicts in index. Try without --index.');
    // git resets the index in between
    TraceReset(Repo);
    if Current <> Repo.HeadTree then
    begin
      // and does not merge over what was staged and no longer is
      var Names: TArray<string> := [];
      for var Change in DiffTrees(Repo.Objects, Repo.HeadTree, Current) do
        Names := Names + [Change.Path];
      TCheckout.Create(Repo, Index).ResetIndex(Repo.HeadTree);
      Index.Save;
      raise EPit.CreateError(
        'Your local changes to the following files would be overwritten by merge:'#10'  ' +
            string.Join(' ', Names)
      );
    end;
  end;

  Result := 0;
  var Changed: TArray<string> := [];
  if StashTree = BaseTree then
    EmitLine('Already up to date.')
  else
  begin
    var Merged := MergeTrees(Repo.Objects, BaseTree, Current, StashTree, Options);
    var Checkout := TCheckout.Create(Repo, Index);
    // Nothing else has these changes, so they are written outside of a sparse checkout too
    for var Change in DiffTrees(Repo.Objects, Current, Merged.Tree) do
      Changed := Changed + [Change.Path];
    Checkout.Conflicts := Merged.Conflicted + Changed;
    Checkout.Move(Current, Merged.Tree, TCheckoutReason.ByMerge);
    if not Quiet then
      for var Text in Merged.Messages do
        Emit(Text);
    if not Merged.IsClean then
    begin
      for var Path in Merged.Conflicted do
        Index.Remove(Path);
      for var Entry in Merged.Stages do
        Index.Put(Entry);
      Index.Save;
      RememberConflicts(Repo, False);
      if WithIndex then
        Note('Index was not unstashed.');
      Exit(1);
    end;
    if not WithIndex then
      // What is staged stays so, and new files are added
      for var Change in DiffTrees(Repo.Objects, Current, Merged.Tree) do
        if Change.Status <> 'A' then
        begin
          if Index.HasBelow(Change.Path) then
          begin
            // A new file is in a directory of this name
            Note('error: ''' + Change.Path + ''' appears as both a file and as a directory');
            Continue;
          end;
          var Old := MakeEntry(Change.Path, Change.OldMode, Change.OldId);
          var Entry: TIndexEntry;
          Old.SkipWorktree := Index.TryGet(Change.Path, Entry) and Entry.SkipWorktree;
          Index.Put(Old);
        end;
  end;
  if WithIndex then
  begin
    TCheckout.Create(Repo, Index).ResetIndex(NewIndex);
    // One that the stash has deleted is not only left out
    for var Path in Changed do
    begin
      var Entry: TIndexEntry;
      if Index.TryGet(Path, Entry) and Entry.SkipWorktree then
      begin
        Entry.SkipWorktree := False;
        Index.Put(Entry);
      end;
    end;
  end;
  Index.Save;
end;

function ApplyStash(
  const Context: TContext;
  const Stash: TStash;
  WithIndex, Quiet: Boolean
): Integer;
begin
  var Labels := Default(TMergeLabels);
  Labels.Base := 'Stash base';
  Labels.Ours := 'Updated upstream';
  Labels.Theirs := 'Stashed changes';
  if RefuseConflicts(TIndex.Create(Context.Repo.IndexPath, '')) then
    Exit(1);
  try
    Result := DoApply(Context.Repo, Stash, WithIndex, Quiet, Labels);
  except
    on E: EPit do
    begin
      if E.Message <> '' then
        Note(E.Prefix + E.Message);
      Result := E.ExitCode;
      if E.Message.StartsWith('conflicts in index') then
        Exit;
      if WithIndex then
        Note('Index was not unstashed.');
    end;
  end;
  // Also when the rest has failed
  if not RestoreUntracked(Context.Repo, Stash) then
    Result := 1;
  if Quiet then
    Exit;
  var Proc: TCommandProc;
  FindCommand('status', Proc);
  Context.Arguments := [];
  Proc(Context);
end;

procedure DropStash(const Repo: TRepo; const Stash: TStash; Quiet: Boolean);
begin
  var Entries := Repo.Refs.ReadLog(StashRef);
  var At := High(Entries) - Stash.Number;
  var Rest := Copy(Entries, 0, At) + Copy(Entries, At + 1, Length(Entries));
  // Each entry says what was there before
  if At < Length(Rest) then
    if At = 0 then
      Rest[At].OldId := TOid.Zero
    else
      Rest[At].OldId := Rest[At - 1].NewId;
  if Length(Rest) = 0 then
    Repo.Refs.Delete(StashRef)
  else
  begin
    Repo.Refs.RewriteLog(StashRef, Entries, Rest);
    if Stash.Number = 0 then
      Repo.Refs.SetDirect(StashRef, Rest[High(Rest)].NewId);
  end;
  if not Quiet then
    EmitLine('Dropped ' + Stash.Name + ' (' + Stash.Id.ToHex + ')');
end;

procedure NeedEntry(const Stash: TStash);
begin
  if Stash.Number < 0 then
    raise EPit.CreateError('''' + Stash.Name + ''' is not a stash reference');
end;

{ The commands }

const
  // Not for `save`
  PathFlags = ' pathspec-from-file= pathspec-file-nul';
  PushFlags = 'm|message= u|include-untracked a|all k|keep-index no-keep-index S|staged ' +
      'p|patch q|quiet';

function PushOptionsOf(const Arguments: TArray<string>; const Args: TArgs): TPushOptions;
begin
  Result := Default(TPushOptions);
  Result.Message := Args.Get('message');
  Result.Untracked := Args.Has('include-untracked');
  Result.All := Args.Has('all');
  Result.StagedOnly := Args.Has('staged');
  Result.Patch := Args.Has('patch');
  Result.Quiet := Args.Has('quiet');
  // The later one counts; what is chosen by hunks leaves the index as it is
  Result.KeepIndex := Result.Patch;
  for var Text in Arguments do
  begin
    if Text = '--' then
      Break;
    if (Text = '--keep-index') or (Text = '-k') then
      Result.KeepIndex := True
    else if Text = '--no-keep-index' then
      Result.KeepIndex := False
    else if Text.StartsWith('-') and not Text.StartsWith('--') and Args.Has('keep-index') and
        Text.Contains('k') and (Text.IndexOf('m') < 0) then
      Result.KeepIndex := True;
  end;
end;

function RunList(const Repo: TRepo; const Arguments: TArray<string>): Integer;
begin
  var Args := TArgs.Create(Arguments, 'n|max-count= # format|pretty= oneline');
  if Length(Args.All) > 0 then
  begin
    Note('fatal: bad revision ''' + Args.All[0] + '''');
    Exit(1);
  end;
  Result := 0;
  if not Repo.Refs.Exists(StashRef) then
    Exit;
  var Template := Args.Get('pretty', '%gd: %gs');
  if Args.Has('oneline') then
    Template := '%h %gd: %gs';
  if Template.StartsWith('format:') then
    Template := Template.Substring(7)
  else if Template.StartsWith('tformat:') then
    Template := Template.Substring(8);
  var Entries := Repo.Refs.ReadLog(StashRef);
  var Limit := Args.GetInt('max-count', Args.GetInt('#', MaxInt));
  for var I := High(Entries) downto 0 do
  begin
    var Number := High(Entries) - I;
    if Number >= Limit then
      Break;
    var Text := Template
        .Replace('%gd', 'stash@{' + Number.ToString + '}')
        .Replace('%gD', StashRef + '@{' + Number.ToString + '}')
        .Replace('%gs', Entries[I].Message.Replace('%', '%%'));
    if Text.Contains('%') then
      Text := Chomp(
        TCommitFormat.Create(Repo, 'tformat:' + Text, False, False, False).Show(
          Repo.Objects.ReadCommit(Entries[I].NewId)
        )
      );
    EmitLine(Text);
  end;
end;

function RunShow(const Context: TContext; const Arguments: TArray<string>): Integer;
begin
  var Repo := Context.Repo;
  var Flags: TArray<string> := [];
  var Names: TArray<string> := [];
  var WithUntracked := Repo.Config.GetBool('stash.showincludeuntracked', False);
  var OnlyUntracked := False;
  for var Text in Arguments do
    case Text of
      '-u', '--include-untracked': WithUntracked := True;
      '--no-include-untracked':
      begin
        WithUntracked := False;
        OnlyUntracked := False;
      end;
      '--only-untracked': OnlyUntracked := True;
      '--': ;
    else
      if Text.StartsWith('-') then
        Flags := Flags + [Text]
      else
        Names := Names + [Text];
    end;
  var Stash := FindStash(Repo, Names);
  if Length(Flags) = 0 then
  begin
    if Repo.Config.GetBool('stash.showstat', True) then
      Flags := Flags + ['--stat'];
    if Repo.Config.GetBool('stash.showpatch', False) then
      Flags := Flags + ['-p'];
    if Length(Flags) = 0 then
      Exit(0);
  end;
  var OldTree := Repo.Objects.ReadCommit(Stash.Base).Tree;
  var NewTree := Repo.Objects.ReadCommit(Stash.Id).Tree;
  if OnlyUntracked then
  begin
    OldTree := EmptyTree;
    NewTree := EmptyTree;
    // It is not in the database unless a commit has it
    Repo.Objects.Write(TObjectKind.Tree, []);
  end;
  if (WithUntracked or OnlyUntracked) and not Stash.Untracked.IsZero then
  begin
    var Both := TIndex.Create('', '');
    if not OnlyUntracked then
      for var Item in FlattenTree(Repo.Objects, NewTree) do
        Both.Put(MakeEntry(Item.Path, Item.Mode, Item.Id));
    for var Item in FlattenTree(
      Repo.Objects,
      Repo.Objects.ReadCommit(Stash.Untracked).Tree
    ) do
    begin
      if Both.Contains(Item.Path) then
        raise EPit.Create('worktree and untracked commit have duplicate entries: ' + Item.Path);
      Both.Put(MakeEntry(Item.Path, Item.Mode, Item.Id));
    end;
    NewTree := WriteTreeOf(Both, Repo.Objects);
  end;
  var Proc: TCommandProc;
  FindCommand('diff', Proc);
  if not TArray.Contains<string>(Flags, '--ext-diff') then
    Flags := Flags + ['--no-ext-diff'];
  Context.Arguments := Flags + [OldTree.ToHex, NewTree.ToHex];
  Result := Proc(Context);
end;

function RunBranchOf(const Context: TContext; const Arguments: TArray<string>): Integer;
begin
  var Args := TArgs.Create(Arguments, '');
  var Names := Args.All;
  if Length(Names) = 0 then
  begin
    Note('No branch name specified');
    Exit(1);
  end;
  var Stash := FindStash(Context.Repo, Copy(Names, 1, Length(Names)));
  var Proc: TCommandProc;
  FindCommand('checkout', Proc);
  Context.Arguments := ['-b', Names[0], Stash.Base.ToHex];
  Result := Proc(Context);
  if Result <> 0 then
    Exit;
  Result := ApplyStash(Context, Stash, True, False);
  if (Result = 0) and (Stash.Number >= 0) then
    DropStash(Context.Repo, Stash, False);
end;

// The paths of the arguments or of the file with paths
function PathsOf(
  const Context: TContext;
  const Args: TArgs;
  const Given: TArray<string>
): TArray<string>;
begin
  if not Args.Has('pathspec-from-file') then
  begin
    if Args.Has('pathspec-file-nul') then
      raise EPit.Create(
        'the option ''--pathspec-file-nul'' requires ''--pathspec-from-file'''
      );
    Exit(Given);
  end;
  if Args.Has('patch') then
    raise EPit.Create('options ''--pathspec-from-file'' and ''--patch'' cannot be used together');
  if Length(Given) > 0 then
    raise EPit.Create(
      '''--pathspec-from-file'' and pathspec arguments cannot be used together'
    );
  var Name := Args.Get('pathspec-from-file');
  if Name = '-' then
    Exit(SplitItems(TextOf(ReadInput), Args.Has('pathspec-file-nul')));
  if not IsFile(Context.FullPath(Name)) then
    raise EPit.CreateFmt(
      'could not open ''%s'' for reading: No such file or directory',
      [Name]
    );
  Result := SplitItems(ReadText(Context.FullPath(Name)), Args.Has('pathspec-file-nul'));
end;

function RunStash(const Context: TContext): Integer;
const
  Verbs: array[0..10] of string = (
    'push',
    'save',
    'list',
    'show',
    'pop',
    'apply',
    'drop',
    'clear',
    'branch',
    'create',
    'store'
  );
begin
  var Arguments := Context.Arguments;
  var Verb := '';
  if Length(Arguments) > 0 then
    for var Known in Verbs do
      if Arguments[0] = Known then
        Verb := Known;
  var Repo := Context.Repo;
  if Verb = '' then
  begin
    // Only options may follow when `push` is left out
    var Args := TArgs.Create(Arguments, PushFlags + PathFlags);
    if Length(Args.Free) > 0 then
      raise EPit.CreateFmt(
        'subcommand wasn''t specified; ''push'' can''t be assumed due to unexpected token ''%s''',
        [Args.Free[0]]
      );
    var Options := PushOptionsOf(Arguments, Args);
    Options.Paths := PathsOf(Context, Args, Args.AfterDashes);
    Exit(PushStash(Repo, Options));
  end;
  Arguments := Copy(Arguments, 1, Length(Arguments));
  Result := 0;
  case Verb of
    'push':
    begin
      var Args := TArgs.Create(Arguments, PushFlags + PathFlags);
      var Options := PushOptionsOf(Arguments, Args);
      Options.Paths := PathsOf(Context, Args, Args.All);
      Result := PushStash(Repo, Options);
    end;
    'save':
    begin
      var Args := TArgs.Create(Arguments, PushFlags);
      var Options := PushOptionsOf(Arguments, Args);
      if Length(Args.All) > 0 then
        Options.Message := string.Join(' ', Args.All);
      Result := PushStash(Repo, Options);
    end;
    'list': Result := RunList(Repo, Arguments);
    'show': Result := RunShow(Context, Arguments);
    'branch': Result := RunBranchOf(Context, Arguments);
    'clear':
    begin
      if Length(TArgs.Create(Arguments, '').All) > 0 then
        raise EPit.CreateError('git stash clear with arguments is unimplemented');
      if Repo.Refs.Exists(StashRef) then
        Repo.Refs.Delete(StashRef);
    end;
    'create':
    begin
      Repo.NeedWorkTree;
      var Options := Default(TPushOptions);
      Options.Message := string.Join(' ', Arguments);
      var Made: TMadeStash;
      if MakeStash(Repo, TIndex.Create(Repo.IndexPath, Repo.WorkTree), Options, Made) then
        EmitLine(Made.Id.ToHex);
    end;
    'store':
    begin
      var Args := TArgs.Create(Arguments, 'm|message= q|quiet');
      if Length(Args.All) <> 1 then
      begin
        Note('"git stash store" requires one <commit> argument');
        Exit(1);
      end;
      var Id: TOid;
      if not TryResolveCommit(Repo, Args.All[0], Id) then
      begin
        Note('Cannot update ' + StashRef + ' with ' + Args.All[0]);
        Exit(1);
      end;
      if not LooksLikeStash(Repo, Id) then
        raise EPit.CreateFmt('''%s'' is not a stash-like commit', [Id.ToHex]);
      StoreStash(Repo, Id, Args.Get('message', 'Created via "git stash store".'));
    end;
    'drop':
    begin
      var Args := TArgs.Create(Arguments, 'q|quiet');
      var Stash := FindStash(Repo, Args.All);
      NeedEntry(Stash);
      DropStash(Repo, Stash, Args.Has('quiet'));
    end;
  else
    // pop and apply
    Repo.NeedWorkTree;
    var Args := TArgs.Create(Arguments, 'index q|quiet');
    var Stash := FindStash(Repo, Args.All);
    if Verb = 'pop' then
      NeedEntry(Stash);
    Result := ApplyStash(Context, Stash, Args.Has('index'), Args.Has('quiet'));
    if Verb = 'pop' then
      if Result = 0 then
        DropStash(Repo, Stash, Args.Has('quiet'))
      else
        EmitLine('The stash entry is kept in case you need it again.');
  end;
end;

{ For other commands }

function CreateAutoStash(const Repo: TRepo): TOid;
begin
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
  var Options := Default(TPushOptions);
  Options.Message := 'autostash';
  var Made: TMadeStash;
  if Repo.HeadCommit.IsZero or Index.HasConflicts or not MakeStash(Repo, Index, Options, Made) then
    Exit(TOid.Zero);
  Result := Made.Id;
  // First of all, because it may refuse
  TCheckout.Create(Repo, Index).GoBack(Repo.HeadTree);
  Index.Save;
  EmitLine('Created autostash: ' + Repo.Objects.Abbreviate(Result));
end;

procedure SaveAutoStash(const Repo: TRepo; const Id: TOid);
begin
  StoreStash(Repo, Id, 'autostash');
  Note(
    'Autostash exists; creating a new stash entry.'#10 +
        'Your changes are in the stash. Get them back with "git stash pop", or delete'#10 +
        'them with "git stash drop".'
  );
end;

procedure ApplyAutoStash(const Repo: TRepo; const Id: TOid);
begin
  var Labels := Default(TMergeLabels);
  Labels.Base := 'Stash base';
  Labels.Ours := 'Updated upstream';
  Labels.Theirs := 'Stashed changes';
  var Outcome: Integer;
  try
    Outcome := DoApply(Repo, StashOf(Repo, '', Id), False, True, Labels);
  except
    on E: EPit do
    begin
      Note(E.Prefix + E.Message);
      Outcome := E.ExitCode;
    end;
  end;
  if Outcome = 0 then
  begin
    Note('Applied autostash.');
    Exit;
  end;
  StoreStash(Repo, Id, 'autostash');
  Note(
    'Applying autostash resulted in conflicts.'#10 +
        'Your changes are in the stash. Get them back with "git stash pop", or delete'#10 +
        'them with "git stash drop".'
  );
end;

procedure EndMergeAutoStash(const Repo: TRepo; Apply: Boolean);
begin
  var Path := Repo.GitPath(MergeAutoStash);
  if not IsFile(Path) then
    Exit;
  var Id := TOid.Parse(ReadText(Path).Trim);
  if Apply then
    ApplyAutoStash(Repo, Id)
  else
    SaveAutoStash(Repo, Id);
  RemoveFile(Path);
end;

procedure RegisterStash;
begin
  RegisterCommand('stash', 'Put local changes aside and bring them back', RunStash);
end;

end.
