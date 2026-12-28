unit Pit.Am;

// Makes commits of the patches of a mailbox (git-am). What is still to be done is kept in
// `rebase-apply` as git does, so that either program can go on.

interface

procedure RegisterAm;

implementation

uses
  Pit.Apply,
  Pit.Base,
  Pit.Changes,
  Pit.Checkout,
  Pit.Command,
  Pit.CommitPatch,
  Pit.Committing,
  Pit.Dates,
  Pit.Files,
  Pit.Format,
  Pit.Hooks,
  Pit.Index,
  Pit.Input,
  Pit.Mail,
  Pit.Merge,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.PatchText,
  Pit.Platform,
  Pit.Repo,
  Pit.Rerere,
  Pit.Trailers,
  Pit.WorkTree,
  System.Generics.Collections,
  System.SysUtils;

const
  StateFolder = 'rebase-apply';

type
  // What to do with a mail that has no patch
  TEmptyAction = (Stop, Drop, Keep);

  TMailRun = class(TRefObject)
  private
    FRepo: TRepo;
    FArgs: TArgs;
    // The mail that is worked on and the last one
    FNext, FLast: Integer;
    FMail: TMailOptions;
    FThreeWay, FSignOff, FQuiet: Boolean;
    FApplyOptions: TArray<string>;
    // `Name <email>`, and the date as the mail has it
    FAuthor, FDate: string;
    FMessage: string;
    function StatePath(const Name: string): string;
    function ReadState(const Name: string): string;
    procedure WriteState(const Name, Text: string);
    function PatchName: string;
    procedure Say(const Text: string);
    procedure LoadState;
    procedure ShowHelp;
    procedure StopHere;
    procedure ReadPatch;
    procedure Advance;
    procedure EditMessage;
    procedure MakeCommit;
    procedure Finish;
    function ApplyTo(const IndexPath: string; Quiet: Boolean): Integer;
    function MergePatch: Boolean;
    function EmptyAction: TEmptyAction;
  public
    constructor Create(const ARepo: TRepo; const AArgs: TArgs);
    function InProgress: Boolean;
    procedure Start(const Mails: TArray<TBytes>);
    procedure Run(IsResumed: Boolean);
    procedure Resolved(AllowEmpty: Boolean);
    procedure Skip;
    procedure Abort;
    procedure Quit;
    procedure ShowPatch(const Kind: string);
  end;

constructor TMailRun.Create(const ARepo: TRepo; const AArgs: TArgs);
begin
  inherited Create;
  FRepo := ARepo;
  FArgs := AArgs;
end;

function TMailRun.StatePath(const Name: string): string;
begin
  Result := FRepo.GitPath(StateFolder + '/' + Name);
end;

function TMailRun.ReadState(const Name: string): string;
begin
  Result := '';
  if IsFile(StatePath(Name)) then
    Result := ReadText(StatePath(Name)).TrimRight([#10, #13]);
end;

procedure TMailRun.WriteState(const Name, Text: string);
begin
  if Text = '' then
    WriteText(StatePath(Name), '')
  else
    WriteText(StatePath(Name), Text + NewLine);
end;

function TMailRun.InProgress: Boolean;
begin
  Result := IsDirectory(FRepo.GitPath(StateFolder)) and IsFile(StatePath('last')) and
      IsFile(StatePath('next'));
end;

function TMailRun.PatchName: string;
begin
  Result := PadNumber(FNext, 4);
end;

procedure TMailRun.Say(const Text: string);
begin
  if not FQuiet then
    EmitLine(Text);
end;

const
  Flags: array[Boolean] of string = ('f', 't');

procedure TMailRun.Start(const Mails: TArray<TBytes>);
begin
  var Folder := FRepo.GitPath(StateFolder);
  if IsDirectory(Folder) then
    RemoveTree(Folder);
  var Config := FRepo.Config;
  FNext := 1;
  FLast := Length(Mails);
  FThreeWay := Config.GetBool('am.threeway', False) and not FArgs.Has('no-3way') or
      FArgs.Has('3way');
  FQuiet := FArgs.Has('quiet');
  FSignOff := FArgs.Has('signoff');
  FMail.KeepSubject := FArgs.Has('keep');
  FMail.KeepNonPatch := FArgs.Has('keep-non-patch');
  FMail.AddMessageId := (Config.GetBool('am.messageid', False) or FArgs.Has('message-id')) and
      not FArgs.Has('no-message-id');
  FMail.NoRecode := FArgs.Has('no-utf8');
  FMail.Scissors := Config.GetBool('mailinfo.scissors', False);
  if FArgs.Has('scissors') then
    FMail.Scissors := True;
  if FArgs.Has('no-scissors') then
    FMail.Scissors := False;
  for var Name in ['whitespace', 'C', 'p', 'directory', 'exclude', 'include'] do
    for var Value in FArgs.GetAll(Name) do
      if Length(Name) = 1 then
        FApplyOptions := FApplyOptions + ['-' + Name + Value]
      else
        FApplyOptions := FApplyOptions + ['--' + Name + '=' + Value];
  for var Name in ['ignore-whitespace', 'reject'] do
    if FArgs.Has(Name) then
      FApplyOptions := FApplyOptions + ['--' + Name];

  var Head := FRepo.HeadCommit;
  var Index := TIndex.Create(FRepo.IndexPath, FRepo.WorkTree);
  var Dirty: TArray<string> := Index.UnmergedPaths;
  for var Change in DiffTreeIndex(FRepo.Objects, FRepo.HeadTree, Index) do
    if not TArray.Contains<string>(Dirty, Change.Path) then
      Dirty := Dirty + [Change.Path];

  MakeDirectories(Folder);
  for var I := 0 to High(Mails) do
    WriteFile(StatePath(PadNumber(I + 1, 4)), Mails[I]);
  WriteState('threeway', Flags[FThreeWay]);
  WriteState('quiet', Flags[FQuiet]);
  WriteState('sign', Flags[FSignOff]);
  WriteState('utf8', Flags[not FMail.NoRecode]);
  var Keep := 'f';
  if FMail.KeepSubject then
    Keep := 't'
  else if FMail.KeepNonPatch then
    Keep := 'b';
  WriteState('keep', Keep);
  WriteState('messageid', Flags[FMail.AddMessageId]);
  var Scissors := '';
  if FArgs.Has('scissors') then
    Scissors := 't'
  else if FArgs.Has('no-scissors') then
    Scissors := 'f';
  WriteState('scissors', Scissors);
  WriteState('quoted-cr', FArgs.Get('quoted-cr'));
  var Line := '';
  for var Option in FApplyOptions do
    Line := Line + ' ' + QuoteForShell(Option);
  WriteState('apply-opt', Line);
  WriteText(StatePath('applying'), '');
  if Head.IsZero then
    WriteState('abort-safety', '')
  else
  begin
    WriteState('abort-safety', Head.ToHex);
    FRepo.Refs.SetDirect('ORIG_HEAD', Head);
  end;
  // From here on git can go on with it
  WriteState('next', FNext.ToString);
  WriteState('last', FLast.ToString);
  if Length(Dirty) > 0 then
  begin
    WriteText(StatePath('dirtyindex'), '');
    raise EPit.CreateFmt(
      'Dirty index: cannot apply patches (dirty: %s)',
      [string.Join(' ', Dirty)]
    );
  end;
end;

procedure TMailRun.LoadState;
begin
  FNext := StrToInt(ReadState('next'));
  FLast := StrToInt(ReadState('last'));
  FThreeWay := ReadState('threeway') = 't';
  if FArgs.Has('3way') then
    FThreeWay := True;
  if FArgs.Has('no-3way') then
    FThreeWay := False;
  FQuiet := (ReadState('quiet') = 't') or FArgs.Has('quiet');
  FSignOff := (ReadState('sign') = 't') or FArgs.Has('signoff');
  FMail.NoRecode := ReadState('utf8') = 'f';
  FMail.KeepSubject := ReadState('keep') = 't';
  FMail.KeepNonPatch := ReadState('keep') = 'b';
  FMail.AddMessageId := ReadState('messageid') = 't';
  FMail.Scissors := FRepo.Config.GetBool('mailinfo.scissors', False);
  if ReadState('scissors') = 't' then
    FMail.Scissors := True;
  if ReadState('scissors') = 'f' then
    FMail.Scissors := False;
  FApplyOptions := SplitCommandLine(ReadState('apply-opt'));
  FMessage := '';
  if IsFile(StatePath('final-commit')) then
    FMessage := ReadText(StatePath('final-commit'));
  FAuthor := '';
  FDate := '';
  if IsFile(StatePath('author-script')) then
  begin
    var Name := '';
    var Email := '';
    var Date := '';
    // A name can have a line break, so that not each line is one assignment
    for var Word in SplitCommandLine(ReadText(StatePath('author-script'))) do
      if Word.StartsWith('GIT_AUTHOR_NAME=') then
        Name := Word.Substring(16)
      else if Word.StartsWith('GIT_AUTHOR_EMAIL=') then
        Email := Word.Substring(17)
      else if Word.StartsWith('GIT_AUTHOR_DATE=') then
        Date := Word.Substring(16);
    FAuthor := Name + ' <' + Email + '>';
    FDate := Date;
  end;
end;

procedure TMailRun.ShowHelp;
begin
  var Text := FArgs.Get('resolvemsg');
  if Text = '' then
  begin
    var Options := '';
    if FArgs.Has('quiet') then
      Options := '';
    Text := 'When you have resolved this problem, run "git am' + Options + ' --continue".'#10 +
        'If you prefer to skip this patch, run "git am' + Options + ' --skip" instead.'#10;
    if FArgs.Has('allow-empty') or
        (Length(ReadFile(StatePath('patch'))) = 0) and
        IsFile(StatePath('patch')) then
      Text := Text + 'To record the empty patch as an empty commit, run "git am' + Options +
          ' --allow-empty".'#10;
    Text := Text + 'To restore the original branch and stop patching, run "git am' + Options +
        ' --abort".';
  end;
  EmitLine(Text);
end;

// Ends the command and leaves the patch to the user
procedure TMailRun.StopHere;
begin
  ShowHelp;
  raise EPit.CreateSilent(128);
end;

function TMailRun.EmptyAction: TEmptyAction;
begin
  case FArgs.Get('empty') of
    'drop': Result := TEmptyAction.Drop;
    'keep': Result := TEmptyAction.Keep;
  else
    Result := TEmptyAction.Stop;
  end;
end;

// Takes the mail apart and keeps the parts for a later start
procedure TMailRun.ReadPatch;
begin
  var Info := ReadMail(ReadFile(StatePath(PatchName)), FMail);
  WriteText(StatePath('info'), MailInfoText(Info));
  WriteFile(StatePath('msg'), Info.Message);
  WriteFile(StatePath('patch'), Info.Patch);
  FMessage := CleanMessage(Info.Subject + NewLine + NewLine + TextOf(Info.Message));
  if Info.HasQuotedReturn and (FArgs.Get('quoted-cr', 'warn') = 'warn') then
    Note('warning: quoted CRLF detected');
  FAuthor := Info.Author + ' <' + Info.Email + '>';
  FDate := Info.Date;
  WriteText(
    StatePath('author-script'),
    'GIT_AUTHOR_NAME=' + QuoteForShell(Info.Author) + NewLine + 'GIT_AUTHOR_EMAIL=' +
        QuoteForShell(Info.Email) + NewLine + 'GIT_AUTHOR_DATE=' + QuoteForShell(Info.Date) +
        NewLine
  );
  if FSignOff then
  begin
    var Who := FRepo.CommitterIdent;
    FMessage := AddSignoff(
      FMessage,
      Who.Substring(0, Who.LastIndexOf('>') + 1),
      CommentChar(FRepo.Config),
      FRepo.Config
    );
  end;
  WriteText(StatePath('final-commit'), FMessage);
end;

procedure TMailRun.Advance;
begin
  Inc(FNext);
  WriteState('next', FNext.ToString);
  for var Name in ['author-script', 'final-commit', 'patch-merge-index'] do
    RemoveFile(StatePath(Name));
end;

procedure TMailRun.Finish;
begin
  RemoveTree(FRepo.GitPath(StateFolder));
end;

// The hook applypatch-msg can change the message, or end the command
procedure TMailRun.EditMessage;
begin
  if FArgs.Has('no-verify') then
    Exit;
  if RunHook(FRepo, 'applypatch-msg', [StatePath('final-commit')]) <> 0 then
    raise EPit.CreateSilent(1);
  FMessage := ReadText(StatePath('final-commit'));
end;

procedure TMailRun.MakeCommit;
begin
  if not FArgs.Has('no-verify') and (RunHook(FRepo, 'pre-applypatch', []) <> 0) then
    raise EPit.CreateSilent(1);
  var Index := TIndex.Create(FRepo.IndexPath, FRepo.WorkTree);
  var Head := FRepo.HeadCommit;
  var Parents: TArray<TOid> := [];
  if not Head.IsZero then
    Parents := [Head]
  else
    Note('applying to an empty history');
  if FAuthor.StartsWith(' <') then
    raise EPit.CreateFmt('empty ident name (for %s) not allowed', [FAuthor.Trim]);
  var Author := FAuthor + ' ';
  if FArgs.Has('ignore-date') then
    Author := Author + DateFrom('')
  else if FDate = '' then
    Author := Author + DateFrom('GIT_AUTHOR_DATE')
  else
    Author := Author + ParseDate(FDate);
  var Committer := FRepo.CommitterIdent;
  if FArgs.Has('committer-date-is-author-date') then
    Committer := Committer.Substring(0, Committer.LastIndexOf('>') + 1) +
        Author.Substring(Author.LastIndexOf('>') + 1);
  var Details := Default(TCommitDetails);
  Details.Tree := WriteTreeOf(Index, FRepo.Objects);
  Details.Parents := Parents;
  Details.Head := Head;
  Details.Author := Author;
  Details.Committer := Committer;
  Details.Message := FMessage;
  Details.Action := 'am';
  Details.Signing := SigningOf(FArgs);
  Details.SignKey := FArgs.Get('gpg-sign');
  var Id := Pit.Committing.MakeCommit(FRepo, Details);
  WriteState('abort-safety', Id.ToHex);
  RunHook(FRepo, 'post-applypatch', []);
end;

function ApplySettings(
  const Arguments: TArray<string>;
  out Options: TApplyOptions
): TPatchSettings;
begin
  Options := TApplyOptions.Default;
  Result := TPatchSettings.Default;
  var Args := TArgs.Create(
    Arguments,
    'whitespace= C= p= directory= exclude= include= ignore-whitespace reject'
  );
  if Args.Has('whitespace') and
      not ParseWhitespaceAction(Args.Get('whitespace'), Options.Whitespace) then
    raise EPit.CreateError(
      'unrecognized whitespace option ''' + Args.Get('whitespace') + '''',
      129
    );
  if Args.Has('C') then
    Options.MinContext := Args.GetInt('C', 0);
  Options.IgnoreSpaceChange := Args.Has('ignore-whitespace');
  Options.KeepRejects := Args.Has('reject');
  for var Text in Arguments do
    for var Name in ['--include=', '--exclude='] do
      if Text.StartsWith(Name) then
      begin
        var Rule := Default(TPathRule);
        Rule.Excluded := Name = '--exclude=';
        Rule.Pattern := Text.Substring(Length(Name));
        Options.Rules := Options.Rules + [Rule];
      end;
  Result.Strip := Args.GetInt('p', 1);
  Result.StripKnown := Args.Has('p');
  if Args.Get('directory') <> '' then
    Result.Root := Args.Get('directory').TrimRight(['/']) + '/';
end;

// Applies the patch to the files and the index, or only to another index
function TMailRun.ApplyTo(const IndexPath: string; Quiet: Boolean): Integer;
begin
  var Options: TApplyOptions;
  var Settings := ApplySettings(FApplyOptions, Options);
  var Setting := FRepo.Config.Get('apply.whitespace');
  if (Setting <> '') and (string.Join(' ', FApplyOptions).IndexOf('--whitespace') < 0) then
    ParseWhitespaceAction(Setting, Options.Whitespace);
  Options.Source := '.git/' + StateFolder + '/patch';
  Options.Quiet := Quiet;
  if IndexPath <> '' then
  begin
    Options.Cached := True;
    Options.KeepRejects := False;
    Options.IndexPath := IndexPath;
  end
  else
    Options.WithIndex := True;
  try
    var Patches := ParsePatch(ReadFile(StatePath('patch')), Settings);
    if Length(Patches) = 0 then
    begin
      if not Quiet then
        Note('error: No valid patches in input (allow with "--allow-empty")');
      Exit(128);
    end;
    Result := ApplyPatches(FRepo, FRepo.WorkTree, SelectPatches(Patches, Options.Rules), Options);
  except
    on E: EPatch do
    begin
      if not Quiet then
        Note('error: ' + E.Message);
      Result := 128;
    end;
    on E: EPit do
    begin
      if not Quiet and (E.Message <> '') then
        Note(E.Prefix + E.Message);
      Result := E.ExitCode;
    end;
  end;
end;

// Sets the paths that differ from the tree, in the index and the files. Other local changes stay.
procedure ResetPaths(const Repo: TRepo; const Target: TOid);
begin
  var Index := TIndex.Create(Repo.IndexPath, Repo.WorkTree, True);
  var Tree := TWorkTree.Create(Repo);
  var Wanted := TDictionary<string, TFileEntry>.Create;
  try
    for var Item in FlattenTree(Repo.Objects, Target) do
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

// Applies the patch to the files it was made for and merges the result. False when there are
// conflicts or the files are not known.
function TMailRun.MergePatch: Boolean;
begin
  var Options: TApplyOptions;
  var Settings := ApplySettings(FApplyOptions, Options);
  var Patches := SelectPatches(ParsePatch(ReadFile(StatePath('patch')), Settings), Options.Rules);
  var BasePath := StatePath('patch-merge-index');
  RemoveFile(BasePath);
  var Base := TIndex.Create(BasePath, '', True);
  for var Item in Patches do
  begin
    if Item.IsNew then
      Continue;
    var Name := Item.OldName;
    var Ids: TArray<TOid> := [];
    if (Item.OldId <> '') and IsHex(Item.OldId) then
      Ids := FRepo.Objects.FindByPrefix(Item.OldId);
    var Entry: TIndexEntry;
    if (Item.OldId = '') and (Length(Item.Hunks) = 0) and not Item.IsBinary then
    begin
      // Only the name or the mode changes: the file is as it is now
      if TIndex.Create(FRepo.IndexPath, FRepo.WorkTree).TryGet(Name, Entry) then
        Ids := [Entry.Id];
    end;
    if Length(Ids) <> 1 then
    begin
      Note('error: sha1 information is lacking or useless (' + Name + ').');
      Note('error: could not build fake ancestor');
      Exit(False);
    end;
    var Mode := Item.OldMode;
    if Mode = 0 then
      Mode := ModeFile;
    Base.Put(MakeEntry(Name, Mode, Ids[0]));
  end;
  Base.Save;
  var BaseTree := WriteTreeOf(TIndex.Create(BasePath, ''), FRepo.Objects);
  Say('Using index info to reconstruct a base tree...');
  if not FQuiet then
  begin
    var Known := TDictionary<string, TFileEntry>.Create;
    try
      for var Entry in FlattenTree(FRepo.Objects, FRepo.HeadTree) do
        Known.Add(Entry.Path, Entry);
      for var Entry in TIndex.Create(BasePath, '').Entries do
      begin
        var Old: TFileEntry;
        if not Known.TryGetValue(Entry.Path, Old) then
          EmitLine('A'#9 + QuotePath(Entry.Path))
        else if (Old.Id <> Entry.Id) or (Old.Mode <> Entry.Mode) then
          EmitLine('M'#9 + QuotePath(Entry.Path));
      end;
    finally
      Known.Free;
    end;
  end;
  if ApplyTo(BasePath, False) <> 0 then
  begin
    Note(
      'error: Did you hand edit your patch?'#10'It does not apply to blobs recorded in its index.'
    );
    Exit(False);
  end;
  var TheirTree := WriteTreeOf(TIndex.Create(BasePath, ''), FRepo.Objects);
  Say('Falling back to patching base and 3-way merge...');
  var MergeSettings := Default(TMergeOptions);
  MergeSettings.Labels.Ours := 'HEAD';
  MergeSettings.Labels.Theirs := FirstLine(FMessage);
  MergeSettings.Labels.Base := 'constructed merge base';
  if FRepo.Config.Get('merge.conflictstyle') = 'diff3' then
    MergeSettings.Style := TConflictStyle.Diff3;
  var HeadTree := FRepo.HeadTree;
  var Merged := MergeTrees(FRepo.Objects, BaseTree, HeadTree, TheirTree, MergeSettings);
  var Index := TIndex.Create(FRepo.IndexPath, FRepo.WorkTree, True);
  TCheckout.Create(FRepo, Index).Move(HeadTree, Merged.Tree, TCheckoutReason.ByMerge);
  for var Path in Merged.Conflicted do
    Index.Remove(Path);
  for var Entry in Merged.Stages do
    Index.Put(Entry);
  Index.Save;
  if not FQuiet or not Merged.IsClean then
    for var Text in Merged.Messages do
      Emit(Text);
  Result := Merged.IsClean;
  if Result then
    Exit;
  RememberConflicts(FRepo, WantsAutoUpdate(FRepo, FArgs));
  Note('error: Failed to merge in the changes.');
end;

procedure TMailRun.Run(IsResumed: Boolean);
begin
  if IsResumed then
    LoadState;
  RemoveFile(StatePath('dirtyindex'));
  while FNext <= FLast do
  begin
    if not IsFile(StatePath(PatchName)) then
    begin
      Advance;
      Continue;
    end;
    if not IsResumed then
      ReadPatch;
    IsResumed := False;
    EditMessage;
    var Applied := False;
    if Length(ReadFile(StatePath('patch'))) = 0 then
    begin
      case EmptyAction of
        TEmptyAction.Drop:
        begin
          Say('Skipping: ' + FirstLine(FMessage));
          Advance;
          Continue;
        end;
        TEmptyAction.Keep:
        begin
          Say('Creating an empty commit: ' + FirstLine(FMessage));
          MakeCommit;
          Advance;
          Continue;
        end;
      else
        EmitLine('Patch is empty.');
        StopHere;
      end;
    end;
    Say('Applying: ' + FirstLine(FMessage));
    var Outcome := ApplyTo('', FThreeWay);
    Applied := Outcome = 0;
    if not Applied and FThreeWay then
    begin
      Applied := MergePatch;
      if Applied then
      begin
        var Index := TIndex.Create(FRepo.IndexPath, FRepo.WorkTree);
        if Length(DiffTreeIndex(FRepo.Objects, FRepo.HeadTree, Index)) = 0 then
        begin
          Say('No changes -- Patch already applied.');
          Advance;
          Continue;
        end;
      end;
    end;
    if not Applied then
    begin
      EmitLine('Patch failed at ' + PatchName + ' ' + FirstLine(FMessage));
      if FRepo.Config.GetBool('advice.amworkdir', True) then
        Note('hint: Use ''git am --show-current-patch=diff'' to see the failed patch');
      StopHere;
    end;
    MakeCommit;
    Advance;
  end;
  Finish;
end;

procedure TMailRun.Resolved(AllowEmpty: Boolean);
begin
  LoadState;
  Say('Applying: ' + FirstLine(FMessage));
  var Index := TIndex.Create(FRepo.IndexPath, FRepo.WorkTree);
  if not Index.HasConflicts and
      (Length(DiffTreeIndex(FRepo.Objects, FRepo.HeadTree, Index)) = 0) then
    if AllowEmpty and (Length(ReadFile(StatePath('patch'))) = 0) then
      EmitLine('No changes - recorded it as an empty commit.')
    else
    begin
      EmitLine(
        'No changes - did you forget to use ''git add''?'#10 +
            'If there is nothing left to stage, chances are that something else'#10 +
            'already introduced the same changes; you might want to skip this patch.'
      );
      StopHere;
    end;
  if Index.HasConflicts then
  begin
    EmitLine(
      'You still have unmerged paths in your index.'#10 +
          'You should ''git add'' each file with resolved conflicts to mark them as such.'#10 +
          'You might run `git rm` on a file to accept "deleted by them" for it.'
    );
    StopHere;
  end;
  RememberConflicts(FRepo, False);
  MakeCommit;
  Advance;
  Run(False);
end;

procedure TMailRun.Skip;
begin
  LoadState;
  ForgetConflicts(FRepo);
  ResetPaths(FRepo, FRepo.HeadTree);
  Advance;
  Run(False);
end;

procedure TMailRun.Abort;
begin
  // Nothing was done because of changes that were there before
  if IsFile(StatePath('dirtyindex')) then
  begin
    Finish;
    Exit;
  end;
  ForgetConflicts(FRepo);
  var Head := FRepo.HeadCommit;
  var Safe := ReadState('abort-safety');
  var IsMoved := False;
  if Head.IsZero then
    IsMoved := Safe <> ''
  else
    IsMoved := Safe <> Head.ToHex;
  if IsMoved then
  begin
    Note(
      'warning: You seem to have moved HEAD since the last ''am'' failure.'#10 +
          'Not rewinding to ORIG_HEAD'
    );
    Finish;
    Exit;
  end;
  var Origin: TOid;
  if FRepo.Refs.TryRead('ORIG_HEAD', Origin) and not Head.IsZero then
  begin
    ResetPaths(FRepo, FRepo.Objects.ReadCommit(Origin).Tree);
    FRepo.Refs.UpdateFrom('HEAD', Head, Origin, 'am --abort');
  end
  else
    ResetPaths(FRepo, EmptyTree);
  Finish;
end;

procedure TMailRun.Quit;
begin
  Finish;
end;

procedure TMailRun.ShowPatch(const Kind: string);
begin
  LoadState;
  case Kind of
    'raw': EmitBytes(ReadFile(StatePath(PatchName)));
    'diff': EmitBytes(ReadFile(StatePath('patch')));
  else
    raise EPit.CreateError(
      'invalid value for ''--show-current-patch'': ''' + Kind + '''',
      129
    );
  end;
end;

// Whether a file looks like a mail or a mailbox
function LooksLikeMail(const Data: TBytes): Boolean;
begin
  var Text := ToLossless(Copy(Data, 0, 4096), False);
  var Lines := Text.Split([NewLine]);
  var First := 0;
  while (First < High(Lines)) and (Lines[First].Trim = '') do
    Inc(First);
  if Lines[First].StartsWith('From ') or Lines[First].StartsWith('From: ') then
    Exit(True);
  // Only headers up to the first empty line
  for var I := First to High(Lines) do
  begin
    var Line := Lines[I].TrimRight([#13]);
    if Line = '' then
      Exit(I > First);
    var Colon := Line.IndexOf(':');
    if not Line.StartsWith(' ') and not Line.StartsWith(#9) and
        ((Colon <= 0) or Line.Substring(0, Colon).Contains(' ')) then
      Exit(False);
  end;
  Result := False;
end;

function LoadMails(const Context: TContext; const Args: TArgs): TArray<TBytes>;
begin
  Result := [];
  var Format := Args.Get('patch-format');
  case Format of
    '', 'mbox', 'mboxrd': ;
  else
    raise EPit.CreateError('invalid value for ''--patch-format'': ''' + Format + '''', 129);
  end;
  var KeepReturn := (Context.Repo.Config.GetBool('am.keepcr', False) or Args.Has('keep-cr')) and
      not Args.Has('no-keep-cr');
  var Names := Args.All;
  if Length(Names) = 0 then
    Names := ['-'];
  for var Name in Names do
  begin
    var Path := Context.FullPath(Name);
    var Sources: TArray<TBytes> := [];
    if Name = '-' then
      Sources := [ReadInput]
    else if IsDirectory(Path) then
      for var FileName in MaildirFiles(Path) do
        Sources := Sources + [ReadFile(FileName)]
    else if IsFile(Path) then
      Sources := [ReadFile(Path)]
    else
      raise EPit.CreateFmt('could not open ''%s'' for reading: No such file or directory', [Name]);
    for var Source in Sources do
    begin
      if (Format = '') and (Length(Source) > 0) and not LooksLikeMail(Source) then
      begin
        Note('Patch format detection failed.');
        raise EPit.CreateSilent(128);
      end;
      var Mails: TArray<TBytes> := [];
      SplitMailbox(Source, True, KeepReturn, Format = 'mboxrd', Mails);
      Result := Result + Mails;
    end;
  end;
end;

function RunAm(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    '3|3way no-3way q|quiet s|signoff no-signoff u|utf8 no-utf8 k|keep b|keep-non-patch ' +
        'm|message-id no-message-id keep-cr no-keep-cr c|scissors no-scissors quoted-cr= ' +
        'whitespace= ignore-space-change|ignore-whitespace C= p= directory= exclude= include= ' +
        'reject patch-format= r|resolved|continue skip abort quit show-current-patch=? ' +
        'allow-empty empty= committer-date-is-author-date ignore-date resolvemsg= ' +
        'S|gpg-sign=? no-gpg-sign n|no-verify rerere-autoupdate no-rerere-autoupdate'
  );
  var Repo := Context.Repo;
  Repo.NeedWorkTree;
  Result := 0;
  case Args.Get('empty', 'stop') of
    'stop', 'drop', 'keep': ;
  else
    raise EPit.CreateError('invalid value for ''--empty'': ''' + Args.Get('empty') + '''', 129);
  end;
  var Runner := TMailRun.Create(Repo, Args);
  var Verb := '';
  for var Name in ['continue', 'skip', 'abort', 'quit', 'show-current-patch', 'allow-empty'] do
    if Args.Has(Name) then
    begin
      if Verb <> '' then
        raise EPit.CreateError('--' + Name + ' is incompatible with --' + Verb, 129);
      Verb := Name;
    end;
  if Runner.InProgress then
  begin
    if Verb = '' then
      raise EPit.CreateFmt(
        'previous rebase directory %s still exists but mbox given.',
        ['.git/' + StateFolder]
      );
  end
  else
  begin
    if IsDirectory(Repo.GitPath(StateFolder)) then
    begin
      // Left behind by something else
      if Verb = 'abort' then
      begin
        RemoveTree(Repo.GitPath(StateFolder));
        Exit;
      end;
      raise EPit.CreateFmt(
        'Stray %s directory found.'#10'Use "git am --abort" to remove it.',
        ['.git/' + StateFolder]
      );
    end;
    if Verb <> '' then
      raise EPit.Create('Resolve operation not in progress, we are not resuming.');
  end;
  case Verb of
    'continue': Runner.Resolved(False);
    'allow-empty': Runner.Resolved(True);
    'skip': Runner.Skip;
    'abort': Runner.Abort;
    'quit': Runner.Quit;
    'show-current-patch':
    begin
      var Kind := Args.Get(Verb);
      if Kind = '' then
        Kind := 'raw';
      Runner.ShowPatch(Kind);
    end;
  else
    var Mails := LoadMails(Context, Args);
    Runner.Start(Mails);
    Runner.Run(False);
  end;
end;

procedure RegisterAm;
begin
  RegisterCommand('am', 'Apply the patches of a mailbox as commits', RunAm);
end;

end.
