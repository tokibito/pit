unit Pit.CommitCommand;

// The command `commit`.

interface

procedure RegisterCommit;

implementation

uses
  Pit.Base,
  Pit.Basic,
  Pit.Changes,
  Pit.Command,
  Pit.Committing,
  Pit.Dates,
  Pit.Files,
  Pit.History,
  Pit.Hooks,
  Pit.Index,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.Patch,
  Pit.PathSpec,
  Pit.Platform,
  Pit.Refs,
  Pit.Repo,
  Pit.Revisions,
  Pit.Status,
  Pit.Trailers,
  Pit.WorkTree,
  Puy.OS,
  System.SysUtils;

const
  CommitFlags =
      'm|message= F|file= a|all amend allow-empty allow-empty-message C|reuse-message= ' +
      'c|reedit-message= author= date= q|quiet n|no-verify e|edit no-edit i|include o|only ' +
      's|signoff reset-author dry-run v|verbose S|gpg-sign=? no-gpg-sign status no-status ' +
      't|template= cleanup= trailer= fixup= squash= pathspec-from-file= pathspec-file-nul ' +
      'short porcelain long branch z|null u|untracked-files=? no-post-rewrite';
  MessageFile = 'COMMIT_EDITMSG';

function ReadMessageFile(const Context: TContext; const Name: string): string;
begin
  if Name = '-' then
    Exit(TextOf(ReadInput));
  var Path := Context.FullPath(Name);
  if not IsFile(Path) then
    raise EPit.CreateFmt('could not read log file ''%s'': No such file or directory', [Name]);
  Result := ReadText(Path);
end;

function MergeParents(const Repo: TRepo): TArray<TOid>;
begin
  Result := [];
  if IsFile(Repo.GitPath('MERGE_HEAD')) then
    for var Line in Chomp(ReadText(Repo.GitPath('MERGE_HEAD'))).Split([NewLine]) do
      Result := Result + [TOid.Parse(Line)];
end;

// Options that say different things about the same
procedure CheckOptions(const Args: TArgs);
begin
  var Sources: TArray<string> := [];
  if Args.Has('fixup') then
    Sources := Sources + ['--fixup'];
  if Args.Has('reuse-message') then
    Sources := Sources + ['-C'];
  if Args.Has('reedit-message') then
    Sources := Sources + ['-c'];
  if Args.Has('file') then
    Sources := Sources + ['-F'];
  if Length(Sources) > 1 then
  begin
    if (Sources[0] = '-C') and (Sources[1] = '-c') then
      Sources := ['-c', '-C'];
    raise EPit.CreateFmt(
      'options ''%s'' and ''%s'' cannot be used together',
      [Sources[0], Sources[1]]
    );
  end;
  if Args.Has('message') and (Length(Sources) = 1) and (Sources[0] <> '--fixup') then
    raise EPit.CreateFmt(
      'options ''%s'' and ''%s'' cannot be used together',
      ['-m', Sources[0]]
    );
  if Args.Has('squash') and Args.Has('fixup') then
    raise EPit.Create('options ''--squash'' and ''--fixup'' cannot be used together');
  if Args.Has('reset-author') and not Args.Has('amend') and not Args.Has('reuse-message') and
      not Args.Has('reedit-message') then
    raise EPit.Create('--reset-author can be used only with -C, -c or --amend.');
  if Args.Has('reset-author') and Args.Has('author') then
    raise EPit.Create('options ''--reset-author'' and ''--author'' cannot be used together');
  if Args.Has('include') and Args.Has('only') then
    raise EPit.Create('options ''-i/--include'' and ''-o/--only'' cannot be used together');
end;

// `Name <email>` of --author, which can also be a part of one in the history
function AuthorFrom(const Repo: TRepo; const Given: string): string;
begin
  var Open := Given.IndexOf('<');
  var Close := Given.IndexOf('>');
  if (Open >= 0) and (Close > Open) then
    Exit(
      Given.Substring(0, Open).Trim + ' <' + Given.Substring(Open + 1, Close - Open - 1).Trim + '>'
    );
  var Tips: TArray<TOid> := [];
  for var Item in Repo.Refs.List do
  begin
    var Id: TOid;
    if Repo.Objects.TryPeel(Item.Id, TObjectKind.Commit, Id) then
      Tips := Tips + [Id];
  end;
  if not Repo.HeadCommit.IsZero then
    Tips := Tips + [Repo.HeadCommit];
  for var Commit in WalkCommits(Repo.Objects, Tips, [], Default(TWalkOptions)) do
  begin
    var Who := Commit.Author.Substring(0, Commit.Author.LastIndexOf('>') + 1);
    if Who.ToLower.Contains(Given.ToLower) then
      Exit(Who);
  end;
  raise EPit.CreateFmt(
    '--author ''%s'' is not ''Name <email>'' and matches no existing author',
    [Given]
  );
end;

// The identity without the time
function WhoOf(const Ident: string): string;
begin
  Result := Ident.Substring(0, Ident.LastIndexOf('>') + 1);
end;

// What the status says about the commit, for the comments in the editor
function StatusText(const Status: TStatus): string;
begin
  Result := '';
  var Shown := TextOf(
    CaptureOutput(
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

type
  // What the user sees below the message
  THints = record
    Mode: TCleanup;
    Comment: string;
    Verbose: Boolean;
    // MERGE_HEAD or CHERRY_PICK_HEAD, or empty
    Operation: string;
    Author, Committer: string;
    // Empty when nobody has chosen it
    Date: string;
    Changes: TArray<TChange>;
  end;

function HintText(const Repo: TRepo; const Hints: THints; const Status: TStatus): string;
begin
  var C := Hints.Comment;
  if Hints.Operation = '' then
    Result := NewLine
  else
  begin
    var Name := 'merge';
    if Hints.Operation <> 'MERGE_HEAD' then
      Name := 'cherry-pick';
    Result := CommentLines(
      NewLine + 'It looks like you may be committing a ' + Name + '.'#10 +
          'If this is not correct, please run'#10#9'git update-ref -d ' + Hints.Operation +
          #10'and try again.'#10,
      C
    ) + NewLine + NewLine;
  end;
  case Hints.Mode of
    TCleanup.Strip:
      Result := Result +
          CommentLines(
            'Please enter the commit message for your changes. Lines starting'#10'with ''' + C +
                ''' will be ignored, and an empty message aborts the commit.'#10,
            C
          );
    TCleanup.Scissors:
      if Hints.Operation = '' then
        Result := Result +
            CommentLines(
              ScissorsLine(C).Substring(2) +
                  #10'Do not modify or remove the line above.'#10 +
                  'Everything below it will be ignored.'#10,
              C
            );
  else
    Result := Result +
        CommentLines(
          'Please enter the commit message for your changes. Lines starting'#10'with ''' + C +
              ''' will be kept; you may remove them yourself if you want to.'#10 +
              'An empty message aborts the commit.'#10,
          C
        );
  end;
  var Text: string := NewLine;
  if WhoOf(Hints.Author) <> WhoOf(Hints.Committer) then
    Text := Text + 'Author:    ' + WhoOf(Hints.Author) + NewLine;
  if Hints.Date <> '' then
    Text := Text + 'Date:      ' + Hints.Date + NewLine;
  if Text <> NewLine then
    Text := Text + NewLine;
  Result := Result + CommentLines(Text + StatusText(Status), C);
  if not Hints.Verbose then
    Exit;
  Result := Result +
      CommentLines(
        ScissorsLine(C).Substring(2) + #10'Do not modify or remove the line above.'#10 +
            'Everything below it will be ignored.'#10,
        C
      );
  var Options := TShowOptions.Default;
  Options.Patch := True;
  Result := Result + TextOf(
    CaptureOutput(
      procedure
      begin
        ShowChanges(Repo, Hints.Changes, Options);
      end
    )
  );
end;

// Whether nothing is left but lines that were added by --signoff
function IsEmptyMessage(const Text: string): Boolean;
begin
  for var Line in Text.Split([NewLine]) do
    if (Line.Trim <> '') and not Line.StartsWith('Signed-off-by: ') then
      Exit(False);
  Result := True;
end;

function RunCommit(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, CommitFlags);
  var Repo := Context.Repo;
  Repo.NeedWorkTree;
  CheckOptions(Args);
  if Length(Args.GetAll('verbose')) > 1 then
    raise EPit.CreateError('commit -vv is not supported', 129);
  if (Args.Has('fixup') or Args.Has('squash')) and Args.Get('fixup').Contains(':') then
    raise EPit.CreateError('--fixup=amend: and --fixup=reword: are not supported', 129);
  var IsDry := Args.Has('dry-run') or Args.Has('short') or Args.Has('porcelain') or
      Args.Has('long') or Args.Has('null');
  var Head := Repo.HeadCommit;
  var Amend := Args.Has('amend');
  if Amend and Head.IsZero then
    raise EPit.Create('You have nothing to amend.');
  var Operation := CurrentOperation(Repo);
  if Amend and (Operation = TOperation.Merging) then
    raise EPit.Create('You are in the middle of a merge -- cannot amend.');
  if Amend and (Operation = TOperation.CherryPicking) then
    raise EPit.Create('You are in the middle of a cherry-pick -- cannot amend.');

  // The message that is known, and whether the user writes it
  var SourceName := Args.Get('reuse-message', Args.Get('reedit-message'));
  var Reused: TCommit := nil;
  if SourceName <> '' then
  begin
    var Id: TOid;
    if not TryResolveCommit(Repo, SourceName, Id) then
      raise EPit.CreateFmt('could not lookup commit ''%s''', [SourceName]);
    Reused := Repo.Objects.ReadCommit(Id);
  end;
  var UsesEditor := not (Args.Has('message') or Args.Has('file') or Args.Has('reuse-message') or
      Args.Has('fixup'));
  if Args.Has('edit') then
    UsesEditor := True
  else if Args.Has('no-edit') then
    UsesEditor := False;
  var Mode := ParseCleanup(
    Args.Get('cleanup', Repo.Config.Get('commit.cleanup')),
    UsesEditor
  );

  var FileMessage := '';
  if Args.Has('file') then
    FileMessage := ReadMessageFile(Context, Args.Get('file'));

  // The author
  var Old: TCommit := nil;
  if Amend then
    Old := Repo.Objects.ReadCommit(Head);
  var Author := '';
  var HasDate := False;
  if (Reused <> nil) and not Args.Has('reset-author') then
    Author := Reused.Author
  else if Amend and not Args.Has('reset-author') then
    Author := Old.Author
  else if (Operation = TOperation.CherryPicking) and not Args.Has('reset-author') then
    Author := Repo.Objects.ReadCommit(
      TOid.Parse(ReadText(Repo.GitPath('CHERRY_PICK_HEAD')).Trim)
    ).Author;
  HasDate := Author <> '';
  if Author = '' then
    Author := Repo.AuthorIdent;
  if Args.Has('author') then
    Author := AuthorFrom(Repo, Args.Get('author')) +
        Author.Substring(Author.LastIndexOf('>') + 1);
  if Args.Has('date') then
  begin
    Author := WhoOf(Author) + ' ' + ParseDate(Args.Get('date'));
    HasDate := True;
  end;

  // What is committed
  var Names := Args.All;
  if Args.Has('pathspec-from-file') then
  begin
    if Args.Has('all') then
      raise EPit.Create('options ''--pathspec-from-file'' and ''-a'' cannot be used together');
    if Length(Names) > 0 then
      raise EPit.Create(
        '''--pathspec-from-file'' and pathspec arguments cannot be used together'
      );
    var Text := ReadMessageFile(Context, Args.Get('pathspec-from-file'));
    Names := SplitItems(Text, Args.Has('pathspec-file-nul'));
  end
  else if Args.Has('pathspec-file-nul') then
    raise EPit.Create('the option ''--pathspec-file-nul'' requires ''--pathspec-from-file''');
  if (Args.Has('include') or Args.Has('only')) and (Length(Names) = 0) and not Amend then
    raise EPit.Create('No paths with --include/--only does not make sense.');

  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
  var Tree := TWorkTree.Create(Repo);
  var Silent: TProc<string> :=
      procedure(Text: string)
      begin
      end;
  // The index that is committed: another one when only some paths are
  var Partial: TIndex := nil;
  if Length(Names) > 0 then
  begin
    if Args.Has('all') then
      raise EPit.CreateFmt('paths ''%s ...'' with -a does not make sense', [Names[0]]);
    var Spec := TPathSpec.Create(Repo, Names);
    if not Args.Has('include') then
    begin
      if Operation = TOperation.Merging then
        raise EPit.Create('cannot do a partial commit during a merge.');
      if Operation = TOperation.CherryPicking then
        raise EPit.Create('cannot do a partial commit during a cherry-pick.');
      Partial := TIndex.Create('', '');
      for var Item in FlattenTree(Repo.Objects, Repo.HeadTree) do
      begin
        Spec.Matches(Item.Path);
        Partial.Put(MakeEntry(Item.Path, Item.Mode, Item.Id));
      end;
    end;
    for var Entry in Index.Entries do
      Spec.Matches(Entry.Path);
    if not Args.Has('include') then
      Spec.CheckAllMatched;
    UpdateTracked(Index, Tree, Spec, Silent);
    if Partial <> nil then
    begin
      for var Entry in Partial.Entries do
        if Spec.Matches(Entry.Path) and not Index.Contains(Entry.Path) then
          Partial.Remove(Entry.Path);
      for var Entry in Index.Entries do
        if Spec.Matches(Entry.Path) then
          Partial.Put(Entry);
    end;
  end
  else if Args.Has('all') then
    UpdateTracked(Index, Tree, TPathSpec.Create(Repo, []), Silent);
  var Committed := Index;
  if Partial <> nil then
    Committed := Partial;
  // An index that stays as it is does not have to be locked while the hooks run and the user
  // writes the message. Others may change it from now on: it must not be saved again.
  var ChangesIndex := (Length(Names) > 0) or Args.Has('all');
  if not ChangesIndex and not IsDry and not Committed.HasConflicts then
    Index.Save;

  // The first hook may change what is committed
  var UsedIndex := '';
  var NextIndex := '';
  try
    if not Args.Has('no-verify') and not IsDry and not Committed.HasConflicts and
        (HookPath(Repo, 'pre-commit') <> '') then
    begin
      if Partial <> nil then
      begin
        NextIndex := Repo.GitPath('next-index-' + GetProcessId.ToString + '.lock');
        Partial.SaveTo(NextIndex);
        UsedIndex := NextIndex;
      end
      else if ChangesIndex then
      begin
        UsedIndex := AbsolutePath(Index.LockPath);
        Index.SaveTo(UsedIndex);
      end;
      var Name := 'pre-commit';
      if not RunCommitHook(Repo, Name, [], UsesEditor, UsedIndex) then
        Exit(1);
      if UsedIndex <> '' then
        Committed.LoadFrom(UsedIndex)
      else
      begin
        Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree);
        Committed := Index;
      end;
    end;

    if Committed.HasConflicts then
    begin
      for var Path in Committed.UnmergedPaths do
        EmitLine('U'#9 + Path);
      raise EPit.CreateError(
        'Committing is not possible because you have unmerged files.'#10 +
            'hint: Fix them up in the work tree, and then use ''git add/rm <file>'''#10 +
            'hint: as appropriate to mark resolution and make a commit.'#10 +
            'fatal: Exiting because of an unresolved conflict.',
        128
      );
    end;

    var Details := Default(TCommitDetails);
    Details.Head := Head;
    Details.Tree := WriteTreeOf(Committed, Repo.Objects);
    Details.Author := Author;
    Details.Signing := SigningOf(Args);
    Details.SignKey := Args.Get('gpg-sign');
    if Amend then
      Details.Parents := Old.Parents
    else if not Head.IsZero then
      Details.Parents := [Head] + MergeParents(Repo);

    var MakeStatus: TFunc<TStatus> :=
        function: TStatus
        begin
          Result := TStatus.Create(
            Repo,
            TPathSpec.Create(Repo, []),
            True,
            TUntrackedMode.Normal,
            False,
            Committed
          );
        end;
    var ParentTree := EmptyTree;
    if Length(Details.Parents) > 0 then
      ParentTree := Repo.Objects.ReadCommit(Details.Parents[0]).Tree;
    if IsDry then
    begin
      var Status := MakeStatus();
      if Amend then
        Status.Staged := DetectRenames(
          Repo.Objects,
          DiffTrees(Repo.Objects, ParentTree, Details.Tree)
        );
      if Args.Has('short') or Args.Has('porcelain') or Args.Has('null') then
        Status.ShowShort(
          Args.Has('branch'),
          Args.Has('porcelain') or Args.Has('null'),
          Args.Has('null')
        )
      else
        Status.ShowLong(False);
      Exit(Ord(not Status.HasStaged and (Operation <> TOperation.Merging)));
    end;

    if not Args.Has('allow-empty') and (Operation <> TOperation.Merging) and
        // The first commit may not be empty either; an amended merge may
        (Details.Tree = ParentTree) and (Length(Details.Parents) < 2) then
    begin
      if Amend then
      begin
        if Repo.Refs.HeadBranch <> '' then
          EmitLine('On branch ' + ShortRefName(Repo.Refs.HeadBranch));
        EmitLine('No changes');
        Note(
          'You asked to amend the most recent commit, but doing so would make'#10 +
              'it empty. You can repeat your command with --allow-empty, or you can'#10 +
              'remove the commit entirely with "git reset HEAD^".'
        );
        Exit(1);
      end;
      if not Args.Has('quiet') then
        // Of the index that would have been committed
        MakeStatus().ShowLong(True);
      Exit(1);
    end;

    // The message. Kind tells prepare-commit-msg where it is from
    var Message := '';
    var Kind: TArray<string> := [];
    var Template := '';
    for var Text in Args.GetAll('message') do
    begin
      if Message <> '' then
        Message := Message + NewLine;
      Message := Message + Text;
      if not Message.EndsWith(NewLine) then
        Message := Message + NewLine;
    end;
    var AutoSquash := '';
    if Args.Has('fixup') or Args.Has('squash') then
    begin
      var Prefix := 'fixup! ';
      var Name := Args.Get('fixup');
      if Args.Has('squash') then
      begin
        Prefix := 'squash! ';
        Name := Args.Get('squash');
      end;
      var Id: TOid;
      if not TryResolveCommit(Repo, Name, Id) then
        raise EPit.CreateFmt('could not lookup commit ''%s''', [Name]);
      AutoSquash := Prefix + Repo.Objects.ReadCommit(Id).Subject + NewLine;
    end;
    if Args.Has('file') then
    begin
      Message := FileMessage;
      Kind := ['message'];
    end
    else if Args.Has('message') then
      Kind := ['message']
    else if Reused <> nil then
    begin
      Message := Reused.Message;
      Kind := ['commit', SourceName];
    end
    else if Args.Has('fixup') then
      Kind := ['message']
    else if Amend then
    begin
      Message := Old.Message;
      Kind := ['commit', 'HEAD'];
    end
    else if IsFile(Repo.GitPath('MERGE_MSG')) then
    begin
      Message := ReadText(Repo.GitPath('MERGE_MSG'));
      if IsFile(Repo.GitPath('SQUASH_MSG')) then
      begin
        Message := ReadText(Repo.GitPath('SQUASH_MSG')) + Message;
        Kind := ['squash'];
      end
      else
        Kind := ['merge'];
    end
    else if IsFile(Repo.GitPath('SQUASH_MSG')) then
    begin
      Message := ReadText(Repo.GitPath('SQUASH_MSG'));
      Kind := ['squash'];
    end
    else
    begin
      var Path := Args.Get('template');
      if Path <> '' then
        Path := Context.FullPath(Path)
      else
        Path := JoinPath(Repo.WorkTree, ExpandHome(Repo.Config.Get('commit.template')));
      if (Path <> Repo.WorkTree) and
          (Args.Has('template') or
          (Repo.Config.Get('commit.template') <> '')) then
      begin
        if not IsFile(Path) then
          raise EPit.CreateFmt('could not read ''%s'': No such file or directory', [Path]);
        Template := ReadText(Path);
        Message := Template;
        Kind := ['template'];
      end;
    end;
    if AutoSquash <> '' then
      if Message.Trim <> '' then
        Message := AutoSquash + NewLine + Message
      else
        Message := AutoSquash;
    if (AutoSquash <> '') and Args.Has('squash') and (Length(Kind) = 0) then
      Kind := ['message'];

    var Comment := CommentChar(Repo.Config, Message);
    var FromUser := Args.Has('message') or Args.Has('file') or Args.Has('fixup');
    // Something the user has written is cleaned before the hooks see it
    if FromUser and (Mode <> TCleanup.Verbatim) then
      Message := StripSpace(Message, '');
    if Args.Has('signoff') then
      Message := AddSignoff(Message, WhoOf(Repo.CommitterIdent), Comment, Repo.Config);
    if Args.Has('trailer') then
    begin
      var Options := Default(TTrailerOptions);
      Options.Added := Args.GetAll('trailer');
      SetLength(Options.Where, Length(Options.Added));
      SetLength(Options.IfExists, Length(Options.Added));
      SetLength(Options.IfMissing, Length(Options.Added));
      Options.NoDivider := True;
      Options.Directory := Repo.WorkTree;
      Options.Comment := Comment;
      if (Message <> '') and not Message.EndsWith(NewLine) then
        Message := Message + NewLine;
      Message := ApplyTrailers(Message, Repo.Config, Options);
    end;

    var Name: string;
    var Email: string;
    var Time: Int64;
    var Zone: string;
    SplitIdent(Details.Author, Name, Email, Time, Zone);
    var IsVerbose := Args.Has('verbose') or
        (Repo.Config.Get('commit.verbose', 'false').ToLower <> 'false') and
        (Repo.Config.Get('commit.verbose') <> '0') and not Args.Has('no-verbose');
    if UsesEditor and not Args.Has('no-status') and
        (Args.Has('status') or Repo.Config.GetBool('commit.status', True)) then
    begin
      var Hints := Default(THints);
      Hints.Mode := Mode;
      Hints.Comment := Comment;
      Hints.Verbose := IsVerbose;
      if Operation = TOperation.Merging then
        Hints.Operation := 'MERGE_HEAD'
      else if Operation = TOperation.CherryPicking then
        Hints.Operation := 'CHERRY_PICK_HEAD';
      Hints.Author := Details.Author;
      Hints.Committer := Repo.CommitterIdent;
      if HasDate then
        Hints.Date := FormatDefaultDate(Time, Zone);
      Hints.Changes := DetectRenames(
        Repo.Objects,
        DiffTrees(Repo.Objects, ParentTree, Details.Tree)
      );
      var Status := MakeStatus();
      if Amend then
        Status.Staged := Hints.Changes;
      if (Message <> '') and not Message.EndsWith(NewLine) then
        Message := Message + NewLine;
      Message := Message + HintText(Repo, Hints, Status);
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
      [Shown] + Kind,
      UsesEditor,
      UsedIndex
    ) then
      Exit(1);
    Message := ReadText(Path);
    if UsesEditor then
      try
        Message := EditText(Repo, Path, Message);
      except
        on E: EPit do
        begin
          Note(E.Prefix + E.Message);
          Note('Please supply the message using either -m or -F option.');
          Exit(1);
        end;
      end;
    if not Args.Has('no-verify') then
      if not RunCommitHook(Repo, 'commit-msg', [Shown], UsesEditor, UsedIndex) then
        Exit(1);
    Message := ReadText(Path);
    if IsVerbose and UsesEditor then
      Message := CutAtScissors(Message, Comment);
    Message := CleanUp(Message, Mode, Comment);
    if (Template <> '') and not Args.Has('allow-empty-message') and
        (CleanUp(Template, Mode, Comment).Trim <> '') and
        (Message = CleanUp(Template, Mode, Comment)) then
    begin
      Note('Aborting commit; you did not edit the message.');
      Exit(1);
    end;
    if IsEmptyMessage(Message) and not Args.Has('allow-empty-message') then
    begin
      Note('Aborting commit due to empty commit message.');
      Exit(1);
    end;
    Details.Message := Message;

    Details.Action := 'commit';
    if Amend then
      Details.Action := 'commit (amend)'
    else if Head.IsZero then
      Details.Action := 'commit (initial)'
    else if Operation = TOperation.Merging then
      Details.Action := 'commit (merge)'
    else if Operation = TOperation.CherryPicking then
      Details.Action := 'commit (cherry-pick)';
    var Id := MakeCommit(Repo, Details);
    if ChangesIndex then
      Index.Save;
    ClearOperation(Repo);
    RunCommitHook(Repo, 'post-commit', [], UsesEditor);
    if Amend and not Args.Has('no-post-rewrite') then
      RunPostRewrite(Repo, 'amend', [Head], [Id]);
    if not Args.Has('quiet') then
      ShowCommitted(Repo, Id, HasDate, Head.IsZero);
  finally
    if NextIndex <> '' then
      RemoveFile(NextIndex);
  end;
  Result := 0;
end;

procedure RegisterCommit;
begin
  RegisterCommand('commit', 'Store the index as a commit', RunCommit);
end;

end.
