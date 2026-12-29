unit Pit.FormatPatch;

// Writes commits as mails with patches (git-format-patch).

interface

procedure RegisterFormatPatch;

implementation

uses
  Pit.Base,
  Pit.Changes,
  Pit.Command,
  Pit.CommitPatch,
  Pit.Files,
  Pit.History,
  Pit.Mail,
  Pit.MailMap,
  Pit.NotesStore,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Patch,
  Pit.PathSpec,
  Pit.RangeDiff,
  Pit.Refs,
  Pit.Repo,
  Pit.RevArgs,
  Pit.Revisions,
  Pit.ShortLog,
  Pit.Trailers,
  Puy.OS,
  Puy.Time,
  System.Generics.Collections,
  System.SysUtils;

const
  // The format is the one of this version of git, which is named at the end of each mail
  GitVersion = '2.43.0';
  MailWidth = 72;
  MimeHeaders =
      'MIME-Version: 1.0'#10'Content-Type: text/plain; charset=UTF-8'#10 +
      'Content-Transfer-Encoding: 8bit'#10;

type
  TThreading = (None, Shallow, Deep);

  TMailSettings = record
    // Between the brackets of a subject, without the numbers
    Prefix: string;
    KeepSubject: Boolean;
    Numbered: Boolean;
    StartNumber: Integer;
    // The number of the last mail
    Total: Integer;
    // After the subject, with their line breaks
    Headers: string;
    Suffix: string;
    MaxName: Integer;
    // v2-
    Version: string;
    NumberedFiles: Boolean;
    Signature: string;
    // `Name <email>`, or empty
    SignOff: string;
    ZeroCommit: Boolean;
    // `Name <email>` of the sender instead of the author, or empty
    From: string;
    ForceFrom: Boolean;
    // Of an attachment, or empty
    Boundary: string;
    IsInline: Boolean;
    Show: TShowOptions;
    // There are statistics before the patch
    HasStat: Boolean;
    EscapeFrom: Boolean;
    Threading: TThreading;
    ReplyTo: string;
    MessageTail: string;
    Notes: TNotesReader;
    // How the series differs from an older version, for a single mail
    Compared: string;
  end;

// The subject as a part of a file name
function CleanName(const Subject: string): string;
begin
  Result := '';
  var IsPending := False;
  for var C in Subject do
  begin
    if not CharInSet(C, ['A'..'Z', 'a'..'z', '0'..'9', '.', '_']) then
    begin
      IsPending := True;
      Continue;
    end;
    // Two dots would be a range
    if (C = '.') and Result.EndsWith('.') and not IsPending then
      Continue;
    if IsPending and (Result <> '') then
      Result := Result + '-';
    IsPending := False;
    Result := Result + C;
  end;
  Result := Result.TrimRight(['.', '-']);
end;

function FileNameOf(
  const Settings: TMailSettings;
  Number: Integer;
  const Subject: string
): string;
begin
  if Settings.NumberedFiles then
    Exit(Number.ToString);
  Result := Settings.Version + PadNumber(Number, 4) + '-' + CleanName(Subject);
  // One less than the option says, as git does
  var Room := Settings.MaxName - Length(Settings.Suffix) - 1;
  if Length(Result) > Room then
    Result := Copy(Result, 1, Room);
  Result := Result + Settings.Suffix;
end;

// `Subject: [PATCH 1/2] ` with the text in lines that are not too long
function SubjectHeader(
  const Settings: TMailSettings;
  Number: Integer;
  const Subject: string
): string;
begin
  var Start := 'Subject: ';
  if not Settings.KeepSubject then
  begin
    var Inner := Settings.Prefix;
    if Settings.Numbered then
    begin
      if Inner <> '' then
        Inner := Inner + ' ';
      Inner := Inner +
          Number.ToString.PadLeft(Length(Settings.Total.ToString), '0') + '/' +
          Settings.Total.ToString;
    end;
    if Inner <> '' then
      Start := Start + '[' + Inner + '] ';
  end;
  Result := EncodeHeader(Start, Subject) + NewLine;
end;

function SplitContact(const Ident: string; out Name, Email: string): Int64;
begin
  var Zone: string;
  SplitIdent(Ident, Name, Email, Result, Zone);
end;

function FromHeader(const Ident: string): string;
begin
  var Name: string;
  var Email: string;
  SplitContact(Ident, Name, Email);
  Result := EncodeAddress('From: ', Name, Email) + NewLine;
end;

function DateHeader(const Ident: string): string;
begin
  var Name: string;
  var Email: string;
  var Time: Int64;
  var Zone: string;
  SplitIdent(Ident, Name, Email, Time, Zone);
  Result := 'Date: ' + FormatMailDate(Time, Zone) + NewLine;
end;

// The message without the subject
function BodyOf(const Message: string): string;
begin
  var Lines := Message.Split([NewLine]);
  var I := 0;
  while (I < Length(Lines)) and (Lines[I].Trim = '') do
    Inc(I);
  while (I < Length(Lines)) and (Lines[I].Trim <> '') do
    Inc(I);
  while (I < Length(Lines)) and (Lines[I].Trim = '') do
    Inc(I);
  Result := string.Join(NewLine, Copy(Lines, I, Length(Lines))).TrimRight([#10, ' ']);
  if Result <> '' then
    Result := Result + NewLine;
end;

function SignatureText(const Settings: TMailSettings): string;
begin
  Result := '';
  if Settings.Signature <> '' then
    Result := '-- ' + NewLine + Chomp(Settings.Signature) + NewLine + NewLine;
end;

function MessageIdOf(const Settings: TMailSettings; const Name: string): string;
begin
  Result := '<' + Name + Settings.MessageTail + '>';
end;

// The headers that put the mails in an order. References are the mails before
function ThreadHeaders(const Id: string; const References: TArray<string>): string;
begin
  Result := '';
  if Id <> '' then
    Result := 'Message-ID: ' + Id + NewLine;
  if Length(References) = 0 then
    Exit;
  Result := Result + 'In-Reply-To: ' + References[High(References)] + NewLine;
  for var I := 0 to High(References) do
    if I = 0 then
      Result := Result + 'References: ' + References[I] + NewLine
    else
      Result := Result + #9 + References[I] + NewLine;
end;

function MailOf(
  const Repo: TRepo;
  const Settings: TMailSettings;
  const Commit: TCommit;
  const Changes: TArray<TChange>;
  Number: Integer;
  const References: TArray<string>;
  // After the patch
  const Footer: string
): TBytes;
begin
  var Target := TByteBuilder.Create;
  var Id := Commit.Id;
  if Settings.ZeroCommit then
    Id := TOid.Zero;
  Target.AddLine('From ' + Id.ToHex + ' Mon Sep 17 00:00:00 2001');
  if Settings.Threading <> TThreading.None then
    Target.AddText(ThreadHeaders(MessageIdOf(Settings, Commit.Id.ToHex), References))
  else
    Target.AddText(ThreadHeaders('', References));
  var Name: string;
  var Email: string;
  SplitContact(Commit.Author, Name, Email);
  var InBody := '';
  if Settings.From <> '' then
  begin
    Target.AddText(FromHeader(Settings.From));
    if Settings.ForceFrom or (Settings.From <> Name + ' <' + Email + '>') then
      InBody := 'From: ' + Name + ' <' + Email + '>' + NewLine + NewLine;
  end
  else
    Target.AddText(FromHeader(Commit.Author));
  Target.AddText(DateHeader(Commit.Author));
  Target.AddText(SubjectHeader(Settings, Number, Commit.Subject));
  var Body := BodyOf(Commit.Message);
  if Settings.SignOff <> '' then
  begin
    // The subject keeps the first part from being taken for trailers
    var Whole := Commit.Subject + NewLine;
    if Body <> '' then
      Whole := Whole + NewLine + Body;
    Body := AddSignoff(
      Whole,
      Settings.SignOff,
      CommentChar(Repo.Config),
      Repo.Config
    ).Substring(Length(Commit.Subject) + 2);
  end;
  if Settings.EscapeFrom then
  begin
    var Lines := Body.Split([NewLine]);
    for var I := 0 to High(Lines) do
      if Lines[I].TrimLeft(['>']).StartsWith('From ') then
        Lines[I] := '>' + Lines[I];
    Body := string.Join(NewLine, Lines);
  end;
  var IsAttached := Settings.Boundary <> '';
  if IsAttached then
    Target.AddText(
      Settings.Headers + 'MIME-Version: 1.0'#10'Content-Type: multipart/mixed; boundary="' +
          Settings.Boundary + '"'#10#10'This is a multi-part message in MIME format.'#10'--' +
          Settings.Boundary + #10'Content-Type: text/plain; charset=UTF-8; format=fixed'#10 +
          'Content-Transfer-Encoding: 8bit'#10#10
    )
  else
  begin
    if not IsAscii(InBody + Commit.Message + Settings.SignOff) then
      Target.AddText(MimeHeaders);
    Target.AddText(Settings.Headers);
  end;
  // Attached texts have the empty line of the header before them already
  if not IsAttached or (InBody + Body <> '') then
    Target.AddText(NewLine);
  Target.AddText(InBody + Body);
  var Notes := '';
  if Settings.Notes <> nil then
    Notes := Settings.Notes.Describe(Commit.Id);

  if Length(Changes) > 0 then
  begin
    var Options := Settings.Show;
    if Settings.HasStat or (Notes + Settings.Compared <> '') then
      Target.AddText('---' + NewLine)
    else
      Target.AddText(NewLine);
    if Notes <> '' then
      Target.AddText(Notes + NewLine);
    if Settings.Compared <> '' then
      Target.AddText(Settings.Compared + NewLine);
    if IsAttached and Settings.HasStat then
    begin
      Options.Patch := False;
      Target.Add(ChangesText(Repo, Changes, Options));
      var FileName := FileNameOf(Settings, Number, FirstLine(Commit.Message.TrimLeft));
      var Kind := 'attachment';
      if Settings.IsInline then
        Kind := 'inline';
      Target.AddText(
        #10#10'--' + Settings.Boundary + #10'Content-Type: text/x-patch; name="' + FileName +
            '"'#10'Content-Transfer-Encoding: 8bit'#10'Content-Disposition: ' + Kind +
            '; filename="' + FileName + '"'#10#10
      );
      var OnlyPatch := Settings.Show;
      OnlyPatch.Stat := False;
      OnlyPatch.Summary := False;
      OnlyPatch.NumStat := False;
      OnlyPatch.ShortStat := False;
      Target.Add(ChangesText(Repo, Changes, OnlyPatch, True));
    end
    else
      Target.Add(ChangesText(Repo, Changes, Options, True));
  end
  else
  begin
    if Notes + Settings.Compared <> '' then
      Target.AddText('---' + NewLine);
    if Notes <> '' then
      Target.AddText(Notes + NewLine);
    if Settings.Compared <> '' then
      Target.AddText(Settings.Compared + NewLine);
  end;
  if Footer <> '' then
    Target.AddText(NewLine + Footer);
  if IsAttached then
    Target.AddText(NewLine + '--' + Settings.Boundary + '--' + NewLine + NewLine + NewLine)
  else
    Target.AddText(SignatureText(Settings));
  Result := Target.ToBytes;
end;

function CoverLetter(
  const Repo: TRepo;
  const Settings: TMailSettings;
  const Commits: TArray<TCommit>;
  const References: TArray<string>;
  const Compared, Footer: string
): TBytes;
begin
  var Target := TByteBuilder.Create;
  var Id := Commits[High(Commits)].Id;
  if Settings.ZeroCommit then
    Id := TOid.Zero;
  Target.AddLine('From ' + Id.ToHex + ' Mon Sep 17 00:00:00 2001');
  if Settings.Threading <> TThreading.None then
    Target.AddText(ThreadHeaders(MessageIdOf(Settings, 'cover'), References))
  else
    Target.AddText(ThreadHeaders('', References));
  var Who := Repo.CommitterIdent;
  if Settings.From <> '' then
    Target.AddText(FromHeader(Settings.From))
  else
    Target.AddText(FromHeader(Who));
  Target.AddText(DateHeader(Who));
  Target.AddText(SubjectHeader(Settings, 0, '*** SUBJECT HERE ***'));
  var Log := TShortLog.Create;
  var Map := TMailMap.Create(Repo);
  var IsPlain := True;
  for var Commit in Commits do
  begin
    var Name: string;
    var Email: string;
    SplitContact(Commit.Author, Name, Email);
    Map.Map(Name, Email);
    Log.Add(Name, CleanLogSubject(Commit.Subject));
    IsPlain := IsPlain and IsAscii(Commit.Message);
  end;
  if not IsPlain then
    Target.AddText(MimeHeaders);
  Target.AddText(Settings.Headers);
  Target.AddText(NewLine + '*** BLURB HERE ***' + NewLine + NewLine);
  var Options := Default(TShortLogOptions);
  Options.Wraps := True;
  Options.Width := MailWidth;
  Options.FirstIndent := 2;
  Options.NextIndent := 4;
  Target.AddText(Log.Text(Options));
  // Everything together, when the commits follow each other
  var OldTree := EmptyTree;
  if Length(Commits[0].Parents) > 0 then
    OldTree := Repo.Objects.ReadCommit(Commits[0].Parents[0]).Tree;
  var Show := TShowOptions.Default;
  Show.Stat := True;
  Show.Summary := True;
  Show.StatWidth := MailWidth;
  Target.Add(
    ChangesText(
      Repo,
      DetectRenames(
        Repo.Objects,
        DiffTrees(Repo.Objects, OldTree, Commits[High(Commits)].Tree)
      ),
      Show
    )
  );
  Target.AddText(NewLine);
  if Compared <> '' then
  begin
    Target.AddText(Compared);
    if Footer <> '' then
      Target.AddText(NewLine);
  end;
  if Footer <> '' then
    Target.AddText(Footer);
  Target.AddText(SignatureText(Settings));
  Result := Target.ToBytes;
end;

// The lines about the commit the first patch is for
function BaseText(const Repo: TRepo; const Name: string; const Commits: TArray<TCommit>): string;
begin
  var Base := TOid.Zero;
  if Name = 'auto' then
  begin
    var Upstream := UpstreamOf(Repo, ShortRefName(Repo.Refs.HeadBranch));
    var Tip: TOid;
    if (Upstream = '') or not Repo.Refs.TryRead(Upstream, Tip) then
      raise EPit.Create(
        'failed to get upstream, if you want to record base commit automatically,'#10 +
            'please use git branch --set-upstream-to to track a remote branch.'#10 +
            'Or you could specify base commit by --base=<base-commit-id> manually'
      );
    var Bases := MergeBases(Repo.Objects, Repo.HeadCommit, Tip);
    if Length(Bases) <> 1 then
      raise EPit.Create('could not find exact merge base');
    Base := Bases[0];
  end
  else
    Base := ResolveCommit(Repo, Name);
  var First := Commits[0];
  for var Commit in Commits do
    if Commit.Id = Base then
      raise EPit.Create('base commit shouldn''t be in revision list');
  if not IsAncestor(Repo.Objects, Base, First.Id) then
    raise EPit.Create('base commit should be the ancestor of revision list');
  Result := 'base-commit: ' + Base.ToHex + NewLine;
  var Walk := Default(TWalkOptions);
  Walk.Order := TWalkOrder.Topological;
  Walk.Reversed := True;
  for var Commit in WalkCommits(Repo.Objects, First.Parents, [Base], Walk) do
    if Length(Commit.Parents) < 2 then
    begin
      var Id := PatchIdOf(Repo, Commit);
      if not Id.IsZero then
        Result := Result + 'prerequisite-patch-id: ' + Id.ToHex + NewLine;
    end;
end;

function ListHeader(const Name: string; const Items: TArray<string>): string;
begin
  Result := '';
  if Length(Items) > 0 then
    Result := Name + ': ' + string.Join(',' + NewLine + '    ', Items) + NewLine;
end;

// An option given with a value, without one, or turned off; the setting is what it is without it
function Choose(
  const Args: TArgs;
  const Name, Setting: string;
  const Bare: string
): string;
begin
  if Args.Has('no-' + Name) then
    Exit('');
  if not Args.Has(Name) then
    Exit(Setting);
  Result := Args.Get(Name);
  if Result = '' then
    Result := Bare;
end;

// The parts for --interdiff and --range-diff, with headings. Indent goes before the lines of the
// first one.
function ComparisonText(
  const Repo: TRepo;
  const Args: TArgs;
  const Commits: TArray<TCommit>;
  const Indent: string
): string;
begin
  Result := '';
  var Head := Commits[High(Commits)];
  var Against := ':' + NewLine;
  var Version: Integer;
  if TryStrToInt(Args.Get('reroll-count'), Version) and (Version > 0) then
    Against := ' against v' + (Version - 1).ToString + Against;
  if Args.Has('interdiff') then
  begin
    var Id: TOid;
    if not TryResolveCommit(Repo, Args.Get('interdiff'), Id) then
      raise EPit.CreateError(
        'malformed object name ''' + Args.Get('interdiff') + '''',
        129
      );
    var Old := Repo.Objects.ReadCommit(Id);
    var Options := TShowOptions.Default;
    Options.Patch := True;
    var Changes := DetectRenames(
      Repo.Objects,
      DiffTrees(Repo.Objects, Old.Tree, Head.Tree)
    );
    Result := 'Interdiff' + Against +
        IndentText(TextOf(ChangesText(Repo, Changes, Options, True)), Indent);
  end;
  if not Args.Has('range-diff') then
    Exit;
  var Previous := Args.Get('range-diff');
  var OldRange := Head.Id.ToHex + '..' + Previous;
  if Previous.Contains('..') or Previous.Contains('^!') or Previous.Contains('^-') then
    OldRange := Previous;
  var NewRange := Head.Id.ToHex;
  if Length(Commits[0].Parents) > 0 then
    NewRange := Commits[0].Parents[0].ToHex + '..' + NewRange;
  var Options := TRangeDiffOptions.Default;
  Options.CreationFactor := Args.GetInt('creation-factor', 60);
  // The mails of a series have no empty line there
  if (Result <> '') and (Indent <> '') then
    Result := Result + NewLine;
  Result := Result + 'Range-diff' + Against +
      TextOf(
        RangeDiffText(
          Repo,
          OldRange,
          NewRange,
          NotesFrom(Repo, Args, Indent <> ''),
          Options
        )
      );
end;

function RunFormatPatch(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'o|output-directory= stdout n|numbered N|no-numbered cover-letter no-cover-letter ' +
        'start-number= subject-prefix= v|reroll-count= rfc s|signoff no-signoff thread=? ' +
        'no-thread in-reply-to= attach=? no-attach inline=? base= no-base suffix= signature= ' +
        'no-signature signature-file= zero-commit full-index binary k|keep-subject to= cc= ' +
        'no-to no-cc add-header= no-add-header from=? no-from force-in-body-from root # ' +
        'max-count= numbered-files filename-max-length= p|no-stat stat summary numstat ' +
        'shortstat U|unified= M|find-renames=? no-renames always q|quiet notes=? no-notes ' +
        'ignore-if-in-upstream pretty= progress first-parent output= no-binary not interdiff= range-diff= ' +
        'creation-factor='
  );
  var Repo := Context.Repo;
  var Config := Repo.Config;
  if Args.Has('no-binary') then
    raise EPit.CreateError('unknown option `no-binary''', 129);
  if Args.Has('stdout') and Args.Has('o') or
      Args.Has('output') and (Args.Has('stdout') or Args.Has('output-directory')) then
    raise EPit.Create(
      'options ''--stdout'', ''--output'', and ''--output-directory'' cannot be used together'
    );
  if Args.Has('numbered') and Args.Has('no-numbered') then
    raise EPit.Create('options ''-n'' and ''-N'' cannot be used together');
  if Args.Has('numbered') and Args.Has('keep-subject') then
    raise EPit.Create('options ''-n'' and ''-k'' cannot be used together');
  if Args.Has('keep-subject') and (Args.Has('subject-prefix') or Args.Has('rfc')) then
    raise EPit.Create('options ''--subject-prefix/--rfc'' and ''-k'' cannot be used together');

  // Which commits
  var Names: TArray<string>;
  var Paths: TArray<string>;
  SplitArguments(Repo, Args, Names, Paths);
  var Spec := TPathSpec.Create(Repo, Paths);
  var HasCount := Args.Has('#') or Args.Has('max-count');
  if Length(Names) = 0 then
    if HasCount or Args.Has('root') then
      Names := ['HEAD']
    else
    begin
      var Upstream := UpstreamOf(Repo, ShortRefName(Repo.Refs.HeadBranch));
      if Upstream = '' then
        Exit(0);
      Names := [Upstream + '..HEAD'];
    end
  else if (Length(Names) = 1) and not HasCount and not Args.Has('root') and
      not Names[0].Contains('..') and not Names[0].StartsWith('^') then
    // Everything since the commit
    Names := [Names[0] + '..HEAD'];
  var Revisions := RevisionsOf(Repo, Names);
  var Walk := Default(TWalkOptions);
  Walk.Order := TWalkOrder.Topological;
  Walk.MaxCount := Args.GetInt('max-count', Args.GetInt('#', -1));
  Walk.FirstParent := Args.Has('first-parent');
  Walk.Reversed := True;
  var Touches := TouchesPaths(Repo, Spec);
  var Upstream := THashSet<TOid>.Create;
  var Commits: TArray<TCommit> := [];
  try
    if Args.Has('ignore-if-in-upstream') then
      for var Commit in WalkCommits(
        Repo.Objects,
        Revisions.Hidden,
        Revisions.Shown,
        Default(TWalkOptions)
      ) do
        if Length(Commit.Parents) < 2 then
          Upstream.Add(PatchIdOf(Repo, Commit));
    Walk.Filter :=
        function(Commit: TCommit): Boolean
        begin
          Result := (Length(Commit.Parents) < 2) and
              (not Assigned(Touches) or Touches(Commit)) and
              ((Upstream.Count = 0) or not Upstream.Contains(PatchIdOf(Repo, Commit)));
        end;
    Commits := WalkCommits(Repo.Objects, Revisions.Shown, Revisions.Hidden, Walk);
  finally
    Upstream.Free;
  end;
  if Length(Commits) = 0 then
    Exit(0);

  // How they are shown
  var Settings := Default(TMailSettings);
  Settings.Show := TShowOptions.Default;
  Settings.Show.Patch := True;
  Settings.Show.StatWidth := MailWidth;
  Settings.Show.Context := Args.GetInt('unified', Config.GetInt('diff.context', 3));
  Settings.Show.FullIndex := Args.Has('full-index');
  Settings.Show.NumStat := Args.Has('numstat');
  Settings.Show.ShortStat := Args.Has('shortstat');
  if Args.Has('stat') or
      not (Args.Has('no-stat') or Args.Has('numstat') or
      Args.Has('shortstat') or Args.Has('summary')) then
    Settings.Show.Stat := True;
  Settings.Show.Summary := Args.Has('summary') or Settings.Show.Stat and not Args.Has('stat');
  Settings.HasStat := Settings.Show.Stat or Settings.Show.NumStat or Settings.Show.ShortStat or
      Settings.Show.Summary;
  if Args.Get('find-renames') <> '' then
    Settings.Show.RenameScore := StrToInt(Args.Get('find-renames').TrimRight(['%']));
  if Args.Has('no-renames') then
    Settings.Show.RenameScore := 0;
  Settings.KeepSubject := Args.Has('keep-subject');
  Settings.StartNumber := Args.GetInt('start-number', 1);
  Settings.Suffix := Args.Get('suffix', Config.Get('format.suffix', '.patch'));
  Settings.MaxName := Args.GetInt(
    'filename-max-length',
    Config.GetInt('format.filenamemaxlength', 64)
  );
  Settings.NumberedFiles := Args.Has('numbered-files');
  Settings.ZeroCommit := Args.Has('zero-commit');
  Settings.EscapeFrom := (Args.Get('pretty') = 'mboxrd') or
      (Config.Get('format.mboxrd', 'false') = 'true');
  if Args.Has('pretty') and (Args.Get('pretty') <> 'mboxrd') and
      (Args.Get('pretty') <> 'email') then
    raise EPit.CreateError('unknown option `pretty''', 129);
  Settings.Prefix := Args.Get('subject-prefix', Config.Get('format.subjectprefix', 'PATCH'));
  if Args.Has('rfc') then
    Settings.Prefix := 'RFC ' + Settings.Prefix;
  var Version := Args.Get('reroll-count');
  if Version <> '' then
  begin
    Settings.Version := 'v' + CleanName(Version) + '-';
    Settings.Prefix := (Settings.Prefix + ' v' + Version).TrimLeft;
  end;

  var HasCover := Args.Has('cover-letter');
  var CoverSetting := Config.Get('format.coverletter', 'false').ToLower;
  if not Args.Has('cover-letter') and not Args.Has('no-cover-letter') then
    HasCover := (CoverSetting = 'true') or (CoverSetting = 'auto') and (Length(Commits) > 1);
  for var Name in ['interdiff', 'range-diff'] do
    if Args.Has(Name) and not HasCover and (Length(Commits) > 1) then
      raise EPit.CreateFmt('--%s requires --cover-letter or single patch', [Name]);
  if Args.Has('creation-factor') and not Args.Has('range-diff') then
    raise EPit.Create('the option ''--creation-factor'' requires ''--range-diff''');
  if not HasCover then
    Settings.Compared := ComparisonText(Repo, Args, Commits, '  ');
  Settings.Total := Settings.StartNumber + Length(Commits) - 1;
  var NumberSetting := Config.Get('format.numbered', 'auto').ToLower;
  Settings.Numbered := Args.Has('numbered') or
      not Args.Has('no-numbered') and not Settings.KeepSubject and
      ((NumberSetting = 'true') or
      (NumberSetting = 'auto') and
      ((Length(Commits) > 1) or HasCover or (Settings.StartNumber > 1)));

  Settings.Signature := Choose(Args, 'signature', Config.Get('format.signature', GitVersion), '');
  var SignatureFile := Args.Get('signature-file', Config.Get('format.signaturefile'));
  if (SignatureFile <> '') and not Args.Has('signature') and not Args.Has('no-signature') then
    Settings.Signature := ReadText(Context.FullPath(SignatureFile));
  var Me := '';
  begin
    var Name: string;
    var Email: string;
    SplitContact(Repo.CommitterIdent, Name, Email);
    Me := Name + ' <' + Email + '>';
    Settings.MessageTail := '.' + TInstant.Now.ToUnixSeconds.ToString + '.git.' + Email;
  end;
  if Args.Has('signoff') or
      Config.GetBool('format.signoff', False) and not Args.Has('no-signoff') then
    Settings.SignOff := Me;
  var FromSetting := Config.Get('format.from', 'false');
  case FromSetting.ToLower of
    'true', 'yes', 'on', '1': FromSetting := Me;
    'false', 'no', 'off', '0': FromSetting := '';
  end;
  Settings.From := Choose(Args, 'from', FromSetting, Me);
  if (Settings.From <> '') and not Settings.From.Contains('<') then
    raise EPit.CreateFmt('invalid ident line: %s', [Settings.From]);
  Settings.ForceFrom := Args.Has('force-in-body-from') or
      Config.GetBool('format.forceinbodyfrom', False);

  // Headers of the settings come before the ones of the options
  var Extra := '';
  if not Args.Has('no-add-header') then
    for var Item in Config.GetAll('format.headers') do
      Extra := Extra + Chomp(Item) + NewLine;
  for var Item in Args.GetAll('add-header') do
    Extra := Extra + Item + NewLine;
  var To_: TArray<string> := [];
  var Cc: TArray<string> := [];
  if not Args.Has('no-add-header') or Args.Has('to') then
  begin
    if not Args.Has('no-to') and not Args.Has('no-add-header') then
      To_ := Config.GetAll('format.to');
    To_ := To_ + Args.GetAll('to');
  end;
  if not Args.Has('no-cc') and not Args.Has('no-add-header') then
    Cc := Config.GetAll('format.cc');
  Cc := Cc + Args.GetAll('cc');
  Settings.Headers := Extra + ListHeader('To', To_) + ListHeader('Cc', Cc);

  if Args.Has('attach') or Args.Has('inline') or
      (Config.Get('format.attach') <> '') and not Args.Has('no-attach') then
  begin
    var Boundary := Args.Get('attach', Args.Get('inline', Config.Get('format.attach')));
    if Boundary = '' then
      Boundary := GitVersion;
    Settings.Boundary := '------------' + Boundary;
    Settings.IsInline := Args.Has('inline');
  end;
  var ThreadText := '';
  case Config.Get('format.thread', 'false').ToLower of
    'deep': ThreadText := 'deep';
    'shallow', 'true', 'yes', 'on', '1': ThreadText := 'shallow';
  end;
  ThreadText := Choose(Args, 'thread', ThreadText, 'shallow');
  case ThreadText of
    '': Settings.Threading := TThreading.None;
    'shallow': Settings.Threading := TThreading.Shallow;
    'deep': Settings.Threading := TThreading.Deep;
  else
    raise EPit.CreateError('option `thread'' expects a style', 129);
  end;
  var ReplyTo := Args.Get('in-reply-to');
  if ReplyTo <> '' then
    ReplyTo := '<' + ReplyTo.Trim.TrimLeft(['<']).TrimRight(['>']) + '>';
  var NotesSetting := Config.Get('format.notes');
  if (Args.Has('notes') or (NotesSetting <> '') and (NotesSetting.ToLower <> 'false')) and
      not Args.Has('no-notes') then
  begin
    var Refs: TArray<string> := [];
    var ShowDefault := not Args.Has('notes') and (NotesSetting.ToLower = 'true');
    for var Item in Args.GetAll('notes') do
      if Item = '' then
        ShowDefault := True
      else
        Refs := Refs + [Item];
    if not Args.Has('notes') and not ShowDefault then
      Refs := [NotesSetting];
    Settings.Notes := TNotesReader.Create(Repo, DisplayedNotesRefs(Repo, ShowDefault, Refs));
  end;
  var Footer := '';
  var BaseName := Args.Get('base');
  if not Args.Has('base') and not Args.Has('no-base') then
    case Config.Get('format.usebaseauto', Config.Get('format.useautobase', 'false')).ToLower of
      'true': BaseName := 'auto';
      'whenable':
        if UpstreamOf(Repo, ShortRefName(Repo.Refs.HeadBranch)) <> '' then
          BaseName := 'auto';
    end;
  if BaseName <> '' then
    Footer := BaseText(Repo, BaseName, Commits);

  // Where they go
  var ToOutput := Args.Has('stdout');
  var Folder := Args.Get('output-directory', Config.Get('format.outputdirectory'));
  var Single := TByteBuilder.Create;
  if not ToOutput and not Args.Has('output') and (Folder <> '') then
    MakeDirectories(Context.FullPath(Folder));
  var IsFirst := True;
  var Send: TProc<string, TBytes> :=
      procedure(Name: string; Mail: TBytes)
      begin
        if ToOutput or Args.Has('output') then
        begin
          var Between: TBytes := [];
          if not IsFirst then
            Between := [10];
          if ToOutput then
          begin
            EmitBytes(Between);
            EmitBytes(Mail);
          end
          else
          begin
            Single.Add(Between);
            Single.Add(Mail);
          end;
        end
        else
        begin
          var Path := Name;
          if Folder <> '' then
            Path := Folder.TrimRight(['/']) + '/' + Name;
          WriteFile(Context.FullPath(Path), Mail);
          if not Args.Has('quiet') then
            EmitLine(Path);
        end;
        IsFirst := False;
      end;
  var References: TArray<string> := [];
  if ReplyTo <> '' then
    References := [ReplyTo];
  if HasCover then
  begin
    Send(
      Settings.Version + PadNumber(0, 4) + '-cover-letter' + Settings.Suffix,
      CoverLetter(
        Repo,
        Settings,
        Commits,
        References,
        ComparisonText(Repo, Args, Commits, ''),
        Footer
      )
    );
    if Settings.Threading <> TThreading.None then
      References := References + [MessageIdOf(Settings, 'cover')];
    Footer := '';
    // It ends with an empty line of its own
    IsFirst := True;
  end;
  var HasRoot := HasCover;
  for var I := 0 to High(Commits) do
  begin
    var Commit := Commits[I];
    var Number := Settings.StartNumber + I;
    Send(
      FileNameOf(Settings, Number, FirstLine(Commit.Message.TrimLeft)),
      MailOf(
        Repo,
        Settings,
        Commit,
        ChangesOf(Repo, Commit, Spec, Settings.Show.RenameScore),
        Number,
        References,
        Footer
      )
    );
    Footer := '';
    // The first mail of a thread is the one the others answer to
    if (Settings.Threading = TThreading.Deep) or
        (Settings.Threading = TThreading.Shallow) and not HasRoot and (ReplyTo = '') then
      References := References + [MessageIdOf(Settings, Commit.Id.ToHex)];
    HasRoot := True;
  end;
  if Args.Has('output') then
    WriteFile(Context.FullPath(Args.Get('output')), Single.ToBytes);
  Result := 0;
end;

procedure RegisterFormatPatch;
begin
  RegisterCommand('format-patch', 'Write commits as mails with patches', RunFormatPatch);
end;

end.
