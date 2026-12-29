unit Pit.Format;

// Shows commits (git-log, "PRETTY FORMATS").

interface

uses
  Pit.Base,
  Pit.Color,
  Pit.DateFormat,
  Pit.MailMap,
  Pit.NotesStore,
  Pit.Objects,
  Pit.Oid,
  Pit.Repo,
  Pit.Signing,
  System.Generics.Collections;

type
  TDecoration = record
    // As in color.decorate: branch, remotebranch, tag, stash or head
    Kind: string;
    Name: string;
  end;

  TFormatOptions = record
    // oneline, short, medium, full, fuller, reference, raw, format:TEXT, tformat:TEXT, a text
    // with `%`, or a name of the configuration
    Name: string;
    Abbreviate: Boolean;
    // 0 for the shortest unique name
    AbbrevSize: Integer;
    Dates: TDateMode;
    // The dates were asked for
    HasDates: Boolean;
    // no, short or full
    Decorate: string;
    // Patterns of the references to show, and not to show
    DecorateRefs, DecorateExclude: TArray<string>;
    // nil for no colors
    Colors: TColors;
    UseMailmap: Boolean;
    // -1 for the default of the format
    TabSize: Integer;
    // The references of the notes to show after the message
    NotesRefs: TArray<string>;
    // Else `%N` stays as it is
    KnowsNotes: Boolean;
    // Show what gpg says about the signature before the commit
    ShowSignature: Boolean;
    class function Default: TFormatOptions; static;
  end;

  // What the walk knows about a commit
  TCommitContext = record
    // `<`, `>`, `=`, `+` or `-`; #0 for none
    Mark: Char;
    // What `%m` shows
    Side: Char;
    // More names after the one of the commit
    Links: TArray<TOid>;
    Source: string;
    // Source is also shown without a template
    ShowsSource: Boolean;
    // The parent the changes are against, when each parent has its own
    From: TOid;
    // Of a walk through a reflog: `main@{0}` in full and short, the identity and the message
    LogName, ShortLogName, LogWho, LogMessage: string;
    class function None: TCommitContext; static;
  end;

  TCommitFormat = class(TRefObject)
  private
    // The last signature that was looked at
    FCheckedId: TOid;
    FCheck: TSignatureCheck;
    FRepo: TRepo;
    FOptions: TFormatOptions;
    FColors: TColors;
    FName: string;
    FIsUser: Boolean;
    FIsOneLine: Boolean;
    FTemplate: string;
    FSeparated: Boolean;
    FMailmap: TMailmap;
    // For `%aN`, also when the names are not to be replaced
    FAllNames: TMailMap;
    FNotes: TNotesReader;
    FNames: TDictionary<TOid, TArray<TDecoration>>;
    procedure Init(const ARepo: TRepo; const Options: TFormatOptions);
    procedure LoadNames;
    function NotesReader: TNotesReader;
    function GetDates: TDateMode;
    function IsDecorated(const Name: string): Boolean;
    function MessageText(const Commit: TCommit): string;
    function DateText(const Ident: string): string;
    function MapIdent(const Ident: string): string;
    function IdentPart(const Ident: string; Part: Char; out Text: string): Boolean;
    function Expand(const Commit: TCommit; const Details: TCommitContext): string;
    // One placeholder at the place, which moves on. False when there is none
    function ExpandOne(
      const Commit: TCommit;
      const Details: TCommitContext;
      var At: Integer;
      var AutoColor: Boolean;
      out Text: string
    ): Boolean;
    function ExpandColor(var At: Integer; var AutoColor: Boolean; out Text: string): Boolean;
    function ExpandDecoration(const Commit: TCommit; const Options: string): string;
    function IdText(const Id: TOid): string;
    function ShortId(const Id: TOid): string;
    function ExpandTabs(const Text: string): string;
    function CheckOf(const Commit: TCommit): TSignatureCheck;
    // For --show-signature, or an empty string
    function SignatureOf(const Commit: TCommit): string;
  public
    // Name is as in TFormatOptions
    constructor Create(
      const ARepo: TRepo;
      const Name: string;
      Abbreviate, IsoDates, Decorate: Boolean
    ); overload;
    constructor Create(const ARepo: TRepo; const Options: TFormatOptions); overload;
    destructor Destroy; override;
    // The commit with a line break at the end. Prefix is shown before its name
    function Show(const Commit: TCommit; const Prefix: string = ''): string; overload;
    function Show(const Commit: TCommit; const Details: TCommitContext): string; overload;
    // ` (HEAD -> main)` with its colors, or an empty string
    function DecorationText(const Id: TOid): string;
    // Who made a tag, as far as the format shows it
    function TaggerText(const Tagger: string): string;
    // Whether a line break goes between commits and not after each one
    property Separated: Boolean read FSeparated;
    // Whether an empty line goes between commits
    function IsLong: Boolean;
    function IsOneLine: Boolean;
    function IsUser: Boolean;
    property Colors: TColors read FColors;
    property Dates: TDateMode read GetDates;
  end;

// The message with trailing spaces and extra empty lines removed (git-stripspace)
function CleanMessage(const Text: string; StripComments: Boolean = False): string;
// The message without its subject
function BodyOf(const Message: string): string;

implementation

uses
  Pit.Describe,
  Pit.Pack,
  Pit.Refs,
  Pit.TextWidth,
  Pit.TrailerText,
  Pit.Wild,
  System.SysUtils;

function CleanMessage(const Text: string; StripComments: Boolean): string;
begin
  var Lines := TVec<string>.Create;
  var Blank := False;
  for var Item in Text.Split([NewLine]) do
  begin
    var Line := Item.TrimRight;
    if StripComments and Line.StartsWith('#') then
      Continue;
    if Line = '' then
    begin
      Blank := Lines.Count > 0;
      Continue;
    end;
    if Blank then
      Lines.Add('');
    Blank := False;
    Lines.Add(Line);
  end;
  if Lines.Count = 0 then
    Exit('');
  Result := string.Join(NewLine, Lines.ToArray) + NewLine;
end;

class function TFormatOptions.Default: TFormatOptions;
begin
  Result := System.Default(TFormatOptions);
  Result.Name := 'medium';
  Result.Decorate := 'no';
  Result.TabSize := -1;
  Result.KnowsNotes := True;
end;

class function TCommitContext.None: TCommitContext;
begin
  Result := System.Default(TCommitContext);
  Result.Side := '>';
end;

constructor TCommitFormat.Create(
  const ARepo: TRepo;
  const Name: string;
  Abbreviate, IsoDates, Decorate: Boolean
);
begin
  inherited Create;
  var Options := TFormatOptions.Default;
  Options.Name := Name;
  Options.Abbreviate := Abbreviate;
  if IsoDates then
    Options.Dates := TDateMode.Parse('iso');
  if Decorate then
    Options.Decorate := 'short';
  Init(ARepo, Options);
end;

constructor TCommitFormat.Create(const ARepo: TRepo; const Options: TFormatOptions);
begin
  inherited Create;
  Init(ARepo, Options);
end;

procedure TCommitFormat.Init(const ARepo: TRepo; const Options: TFormatOptions);
const
  Known: array[0..10] of string = (
    'raw',
    'medium',
    'short',
    'email',
    'mboxrd',
    'fuller',
    'full',
    'oneline',
    'reference',
    'format:',
    'tformat:'
  );
begin
  FRepo := ARepo;
  FOptions := Options;
  FColors := Options.Colors;
  if FColors = nil then
    FColors := TColors.Create(ARepo.Config, False);
  FNames := TDictionary<TOid, TArray<TDecoration>>.Create;
  if Options.UseMailmap then
    FMailmap := TMailmap.Create(ARepo);
  var Name := Options.Name;
  // Names of the configuration can stand for each other
  var Setting := '';
  var Steps := 0;
  while not Name.Contains('%') and not Name.StartsWith('format:') and
      not Name.StartsWith('tformat:') and ARepo.Config.TryGet('pretty.' + Name.ToLower, Setting) do
  begin
    Name := Setting;
    Inc(Steps);
    if Steps > 20 then
      raise EPit.CreateFmt(
        'invalid --pretty format: ''%s'' references an alias which points to itself',
        [Options.Name]
      );
  end;
  FName := '';
  if Name.StartsWith('format:') then
  begin
    FName := 'user';
    FTemplate := Name.Substring(7);
    FSeparated := True;
  end
  else if Name.StartsWith('tformat:') then
  begin
    FName := 'user';
    FTemplate := Name.Substring(8);
  end
  else if Name.Contains('%') or (Name = '') then
  begin
    FName := 'user';
    FTemplate := Name;
  end
  else
    for var Item in Known do
      if (FName = '') and Item.StartsWith(Name) or (Item = Name) then
        FName := Item;
  if (FName = '') or FName.EndsWith(':') then
    raise EPit.CreateFmt('invalid --pretty format: %s', [Options.Name]);
  if (FName = 'email') or (FName = 'mboxrd') then
    raise EPit.CreateError('the format ''' + FName + ''' is not supported');
  if FName = 'reference' then
  begin
    FName := 'user';
    FTemplate := '%C(auto)%h (%s, %ad)';
    if not Options.HasDates then
      FOptions.Dates := TDateMode.Parse('short');
  end;
  FIsUser := FName = 'user';
  FIsOneLine := FName = 'oneline';
  if (Options.Decorate <> 'no') or FTemplate.Contains('%d') or FTemplate.Contains('%D') or
      FTemplate.Contains('%(decorate') then
    LoadNames;
end;

destructor TCommitFormat.Destroy;
begin
  FNames.Free;
  inherited Destroy;
end;

function TCommitFormat.IsDecorated(const Name: string): Boolean;
begin
  var Fits: TFunc<string, Boolean> :=
      function(Pattern: string): Boolean
      begin
        var Full := Pattern;
        if not Full.StartsWith('refs/') and (Full <> 'HEAD') then
          Full := 'refs/' + Full;
        if HasWildcards(Full) then
          Exit(WildMatch(Full, Name, False));
        Result := (Name = Full) or Name.StartsWith(Full.TrimRight(['/']) + '/');
      end;
  for var Pattern in FOptions.DecorateExclude do
    if Fits(Pattern) then
      Exit(False);
  if Length(FOptions.DecorateRefs) = 0 then
    Exit(True);
  for var Pattern in FOptions.DecorateRefs do
    if Fits(Pattern) then
      Exit(True);
  Result := False;
end;

procedure TCommitFormat.LoadNames;
begin
  var Head := FRepo.HeadCommit;
  var Branch := FRepo.Refs.HeadBranch;
  var IsFull := FOptions.Decorate = 'full';
  var Add: TProc<TOid, string, string> :=
      procedure(Id: TOid; Kind, Name: string)
      begin
        var Item := Default(TDecoration);
        Item.Kind := Kind;
        Item.Name := Name;
        var Old: TArray<TDecoration>;
        if not FNames.TryGetValue(Id, Old) then
          Old := [];
        FNames.AddOrSetValue(Id, Old + [Item]);
      end;
  // The boundary of a shallow history
  for var Id in FRepo.Objects.ShallowIds do
    Add(Id, 'grafted', 'grafted');
  var ShownName: TFunc<string, string> :=
      function(Name: string): string
      begin
        if IsFull then
          Result := Name
        else
          Result := ShortRefName(Name);
      end;
  var IsBranchShown := (Branch <> '') and IsDecorated(Branch);
  if not Head.IsZero and IsDecorated('HEAD') then
    if IsBranchShown then
    begin
      Add(Head, 'head', 'HEAD -> ');
      Add(Head, 'branch', ShownName(Branch));
    end
    else
      Add(Head, 'head', 'HEAD');
  var Groups: TArray<string> := ['refs/tags/', 'refs/stash', 'refs/remotes/', 'refs/heads/'];
  if (Length(FOptions.DecorateRefs) > 0) or (Length(FOptions.DecorateExclude) > 0) then
    Groups := ['refs/'];
  for var Group in Groups do
  begin
    var Items: TArray<TRef>;
    if Group.EndsWith('/') then
      Items := FRepo.Refs.List(Group)
    else
    begin
      var Single := Default(TRef);
      Single.Name := Group;
      if not FRepo.Refs.TryRead(Group, Single.Id) then
        Continue;
      Items := [Single];
    end;
    // git has the last one first
    for var I := High(Items) downto 0 do
    begin
      var Item := Items[I];
      if (Item.Name = Branch) and IsBranchShown and IsDecorated('HEAD') or
          not IsDecorated(Item.Name) then
        Continue;
      var Id: TOid;
      if not FRepo.Objects.TryPeel(Item.Id, TObjectKind.Commit, Id) then
        Continue;
      if Item.Name.StartsWith('refs/tags/') then
        Add(Id, 'tag', 'tag: ' + ShownName(Item.Name))
      else if Item.Name.StartsWith('refs/remotes/') then
        Add(Id, 'remotebranch', ShownName(Item.Name))
      else if Item.Name.StartsWith('refs/heads/') then
        Add(Id, 'branch', ShownName(Item.Name))
      else if Item.Name = 'refs/stash' then
        Add(Id, 'stash', ShownName(Item.Name))
      else
        Add(Id, '', ShownName(Item.Name));
    end;
  end;
end;

function TCommitFormat.GetDates: TDateMode;
begin
  Result := FOptions.Dates;
end;

function TCommitFormat.IsLong: Boolean;
begin
  Result := not FIsOneLine and not FIsUser;
end;

function TCommitFormat.IsOneLine: Boolean;
begin
  Result := FIsOneLine;
end;

function TCommitFormat.IsUser: Boolean;
begin
  Result := FIsUser;
end;

function TCommitFormat.ShortId(const Id: TOid): string;
begin
  if FOptions.AbbrevSize > 0 then
    Result := FRepo.Objects.Abbreviate(Id, FOptions.AbbrevSize)
  else
    Result := FRepo.Objects.Abbreviate(Id);
end;

function TCommitFormat.IdText(const Id: TOid): string;
begin
  if FOptions.Abbreviate then
    Result := ShortId(Id)
  else
    Result := Id.ToHex;
end;

function TCommitFormat.DateText(const Ident: string): string;
begin
  Result := FOptions.Dates.ShowIdent(Ident);
end;

function TCommitFormat.MapIdent(const Ident: string): string;
begin
  Result := Ident;
  if FMailmap <> nil then
    Result := FMailmap.MapIdent(Ident);
end;

function WhoText(const Ident: string): string;
begin
  Result := Ident.Substring(0, Ident.LastIndexOf('>') + 1);
end;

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
  Result := string.Join(NewLine, Copy(Lines, I, Length(Lines)));
end;

// The message from its first line with text on
function MessageOf(const Commit: TCommit): string;
begin
  Result := Commit.Message;
  while Result.StartsWith(NewLine) do
    Result := Result.Substring(1);
end;

// The subject as a part of a file name (`%f`)
function FileNameOf(const Subject: string): string;
begin
  Result := '';
  var IsBreak := False;
  for var B in BytesOf(Subject) do
  begin
    var C := Chr(B);
    if CharInSet(C, ['a'..'z', 'A'..'Z', '0'..'9', '.', '_']) then
    begin
      if IsBreak and (Result <> '') then
        Result := Result + '-';
      IsBreak := False;
      // Two dots have a meaning in names
      if (C <> '.') or not Result.EndsWith('.') then
        Result := Result + C;
    end
    else
      IsBreak := True;
  end;
  Result := Result.TrimRight(['.', '-']);
end;

function TCommitFormat.NotesReader: TNotesReader;
begin
  if FNotes = nil then
  begin
    var Refs := FOptions.NotesRefs;
    if Length(Refs) = 0 then
      Refs := DisplayedNotesRefs(FRepo, True, []);
    FNotes := TNotesReader.Create(FRepo, Refs);
  end;
  Result := FNotes;
end;

function TCommitFormat.IdentPart(const Ident: string; Part: Char; out Text: string): Boolean;
begin
  var Name: string;
  var Email: string;
  var Time: Int64;
  var Zone: string;
  SplitIdent(Ident, Name, Email, Time, Zone);
  if CharInSet(Part, ['N', 'E', 'L']) then
  begin
    if FAllNames = nil then
      FAllNames := TMailMap.Create(FRepo);
    FAllNames.Map(Name, Email);
    Part := Chr(Ord(Part) + 32);
  end;
  Result := True;
  Text := '';
  case Part of
    'n': Text := Name;
    'e': Text := Email;
    'l': Text := Email.Split(['@'])[0];
    't': Text := Time.ToString;
    'd': Text := DateText(Ident);
    'D': Text := TDateMode.Parse('rfc').Show(Time, Zone);
    'r': Text := TDateMode.Parse('relative').Show(Time, Zone);
    'i': Text := TDateMode.Parse('iso').Show(Time, Zone);
    'I': Text := TDateMode.Parse('iso-strict').Show(Time, Zone);
    's': Text := TDateMode.Parse('short').Show(Time, Zone);
    'h': Text := TDateMode.Parse('human').Show(Time, Zone);
  else
    Result := False;
  end;
end;

function TCommitFormat.DecorationText(const Id: TOid): string;
begin
  Result := '';
  var Items: TArray<TDecoration>;
  if not FNames.TryGetValue(Id, Items) then
    Exit;
  Result := FColors.Paint('diff.commit', ' (');
  var IsFirst := True;
  var AfterHead := False;
  for var Item in Items do
  begin
    if not IsFirst and not AfterHead then
      Result := Result + FColors.Paint('diff.commit', ', ');
    IsFirst := False;
    AfterHead := False;
    var Slot := 'decorate.' + Item.Kind;
    if (Item.Kind = 'head') and Item.Name.EndsWith('> ') then
    begin
      Result := Result + FColors.Paint(Slot, 'HEAD') + FColors.Paint('diff.commit', ' -> ');
      AfterHead := True;
    end
    else if Item.Kind = 'tag' then
      Result := Result + FColors.Paint(Slot, 'tag: ') + FColors.Paint(Slot, Item.Name.Substring(5))
    else
      Result := Result + FColors.Paint(Slot, Item.Name);
  end;
  Result := Result + FColors.Paint('diff.commit', ')');
end;

function TCommitFormat.TaggerText(const Tagger: string): string;
begin
  case FName of
    'oneline': Result := '';
    'fuller':
      Result := 'Tagger:     ' + WhoText(Tagger) + NewLine + 'TaggerDate: ' + DateText(Tagger) +
          NewLine;
  else
    Result := 'Tagger: ' + WhoText(Tagger) + NewLine;
    if FName = 'medium' then
      Result := Result + 'Date:   ' + DateText(Tagger) + NewLine;
  end;
end;

// `%xNN`, and `%%` for a percent sign, in the values of options
function UnescapeValue(const Text: string): string;
begin
  Result := '';
  var I := 1;
  while I <= Length(Text) do
  begin
    var Code: Integer;
    if (Text[I] = '%') and (Copy(Text, I + 1, 1) = 'x') and
        TryStrToInt('$' + Copy(Text, I + 2, 2), Code) then
    begin
      Result := Result + Chr(Code);
      Inc(I, 4);
      Continue;
    end;
    if (Text[I] = '%') and (Copy(Text, I + 1, 1) = '%') then
      Inc(I);
    Result := Result + Text[I];
    Inc(I);
  end;
end;

function TCommitFormat.ExpandDecoration(const Commit: TCommit; const Options: string): string;
begin
  Result := '';
  var Items: TArray<TDecoration>;
  if not FNames.TryGetValue(Commit.Id, Items) then
    Exit;
  var Prefix := ' (';
  var Suffix: string := ')';
  var Separator := ', ';
  var Pointer_ := ' -> ';
  var Tag := 'tag: ';
  if Options <> '' then
    for var Item in Options.Split([',']) do
    begin
      var Value := UnescapeValue(Item.Substring(Item.IndexOf('=') + 1));
      if Item.StartsWith('prefix=') then
        Prefix := Value
      else if Item.StartsWith('suffix=') then
        Suffix := Value
      else if Item.StartsWith('separator=') then
        Separator := Value
      else if Item.StartsWith('pointer=') then
        Pointer_ := Value
      else if Item.StartsWith('tag=') then
        Tag := Value;
    end;
  Result := Prefix;
  var NeedsSeparator := False;
  for var Item in Items do
  begin
    if NeedsSeparator then
      Result := Result + Separator;
    NeedsSeparator := True;
    if (Item.Kind = 'head') and Item.Name.EndsWith('> ') then
    begin
      Result := Result + 'HEAD' + Pointer_;
      NeedsSeparator := False;
    end
    else if Item.Kind = 'tag' then
      Result := Result + Tag + Item.Name.Substring(5)
    else
      Result := Result + Item.Name;
  end;
  Result := Result + Suffix;
end;

// After `%C`
function TCommitFormat.ExpandColor(
  var At: Integer;
  var AutoColor: Boolean;
  out Text: string
): Boolean;
begin
  Text := '';
  var Rest := Copy(FTemplate, At, Length(FTemplate));
  if Rest.StartsWith('(') then
  begin
    var Stop := Rest.IndexOf(')');
    if Stop < 0 then
      Exit(False);
    var Name := Rest.Substring(1, Stop - 1);
    Inc(At, Stop + 1);
    var Always := False;
    if Name = 'auto' then
    begin
      AutoColor := FColors.Enabled;
      Exit(True);
    end;
    if Name.StartsWith('auto,') then
      Name := Name.Substring(5)
    else if Name.StartsWith('always,') then
    begin
      Name := Name.Substring(7);
      Always := True;
    end;
    if FColors.Enabled or Always then
      Text := ParseColor(Name);
    Exit(True);
  end;
  var Names: TArray<string> := ['red', 'green', 'blue', 'reset'];
  for var Name in Names do
    if Rest.StartsWith(Name) then
    begin
      Inc(At, Length(Name));
      if FColors.Enabled then
        Text := ParseColor(Name);
      Exit(True);
    end;
  Result := False;
end;

function TCommitFormat.ExpandOne(
  const Commit: TCommit;
  const Details: TCommitContext;
  var At: Integer;
  var AutoColor: Boolean;
  out Text: string
): Boolean;
begin
  Text := '';
  Result := True;
  var C := FTemplate[At];
  var Start := At;
  Inc(At);
  var Options := '';
  var UsesColor := AutoColor;
  var Paint: TFunc<string, string> :=
      function(Value: string): string
      begin
        if UsesColor then
          Result := FColors.Paint('diff.commit', Value)
        else
          Result := Value;
      end;
  case C of
    '%': Text := '%';
    'n': Text := NewLine;
    'm': Text := Details.Side;
    'H': Text := Paint(Commit.Id.ToHex);
    'h': Text := Paint(ShortId(Commit.Id));
    'T': Text := Commit.Tree.ToHex;
    't': Text := ShortId(Commit.Tree);
    'P', 'p':
    begin
      var Names: TArray<string> := [];
      for var Parent in Commit.Parents do
        if C = 'P' then
          Names := Names + [Parent.ToHex]
        else
          Names := Names + [ShortId(Parent)];
      Text := string.Join(' ', Names);
    end;
    's': Text := Commit.Subject;
    'f': Text := FileNameOf(FirstLine(MessageOf(Commit)));
    'b': Text := BodyOf(Commit.Message);
    'B': Text := MessageOf(Commit);
    'e':
      for var Line in Commit.Extra.Split([NewLine]) do
        if Line.StartsWith('encoding ') then
          Text := Line.Substring(9);
    'S': Text := Details.Source;
    'N':
      if FOptions.KnowsNotes then
        Text := NotesReader.Plain(Commit.Id)
      else
        Result := False;
    'd', 'D':
      if C = 'D' then
        Text := ExpandDecoration(Commit, 'prefix=,suffix=')
      else if AutoColor then
        Text := DecorationText(Commit.Id)
      else
        Text := ExpandDecoration(Commit, '');
    'x':
    begin
      var High := HexDigit(Copy(FTemplate + '  ', At, 1)[1]);
      var Low := HexDigit(Copy(FTemplate + '  ', At + 1, 1)[1]);
      Result := (High >= 0) and (Low >= 0);
      if Result then
      begin
        Text := Chr(High * 16 + Low);
        Inc(At, 2);
      end;
    end;
    'a', 'c':
    begin
      if At > Length(FTemplate) then
      begin
        At := Start;
        Exit(False);
      end;
      if C = 'a' then
        Result := IdentPart(Commit.Author, FTemplate[At], Text)
      else
        Result := IdentPart(Commit.Committer, FTemplate[At], Text);
      Inc(At);
    end;
    'C': Result := ExpandColor(At, AutoColor, Text);
    'G':
    begin
      if At > Length(FTemplate) then
      begin
        At := Start;
        Exit(False);
      end;
      var Part := FTemplate[At];
      Inc(At);
      if CharInSet(Part, ['G', '?', 'S', 'K', 'F', 'P', 'T']) then
      begin
        var Check := CheckOf(Commit);
        case Part of
          'G': Text := Check.Output;
          '?': Text := Check.Status;
          'S': Text := Check.Signer;
          'K': Text := Check.Key;
          'F': Text := Check.Fingerprint;
          'P': Text := Check.PrimaryFingerprint;
          'T': Text := TrustName(Check.Trust);
        end;
      end
      else
        Result := False;
    end;
    'g':
    begin
      if At > Length(FTemplate) then
      begin
        At := Start;
        Exit(False);
      end;
      var Part := FTemplate[At];
      Inc(At);
      case Part of
        'D': Text := Details.LogName;
        'd': Text := Details.ShortLogName;
        's': Text := Details.LogMessage;
        'n', 'N', 'e', 'E':
          if Details.LogWho <> '' then
            Result := IdentPart(Details.LogWho, Part, Text);
      else
        Result := False;
      end;
    end;
    '(':
    begin
      var Stop := FTemplate.IndexOf(')', At - 1);
      Result := False;
      if Stop >= 0 then
      begin
        var Unknown: string;
        var Name := Copy(FTemplate, At, Stop - At + 1);
        var Colon := Name.IndexOf(':');
        if Colon >= 0 then
        begin
          Options := Name.Substring(Colon + 1);
          Name := Name.Substring(0, Colon);
        end;
        if Name = 'trailers' then
          Result := ExpandTrailers(Commit.Message, Options, Text, Unknown)
        else if Name = 'describe' then
        begin
          var Describing: TDescribeOptions;
          Result := TDescribeOptions.TryParse(Options, Describing, Unknown);
          if Result then
            try
              Text := DescribeOf(FRepo, Commit.Id, Describing);
            except
              on EPit do
                Text := '';
            end;
        end
        else if Name = 'decorate' then
        begin
          Text := ExpandDecoration(Commit, Options);
          Result := True;
        end;
        if Result then
          At := Stop + 2;
      end;
    end;
  else
    Result := False;
  end;
  if not Result then
    At := Start;
end;

type
  TPadding = record
    // `<`, `>`, `=` for both sides or `+` for `>>`; #0 for none
    Align: Char;
    Width: Integer;
    // The width counts from the start of the line
    ToColumn: Boolean;
    Cut: string;
  end;

// `%<(20,trunc)` and the like. At is after the `%`
function TryReadPadding(const Template: string; var At: Integer; out Padding: TPadding): Boolean;
begin
  Padding := Default(TPadding);
  var I := At;
  if Copy(Template, I, 2) = '><' then
  begin
    Padding.Align := '=';
    Inc(I, 2);
  end
  else if Copy(Template, I, 2) = '>>' then
  begin
    Padding.Align := '+';
    Inc(I, 2);
  end
  else
  begin
    Padding.Align := Template[I];
    Inc(I);
  end;
  if Copy(Template, I, 1) = '|' then
  begin
    Padding.ToColumn := True;
    Inc(I);
  end;
  var Stop := Template.IndexOf(')', I - 1);
  if (Copy(Template, I, 1) <> '(') or (Stop < 0) then
    Exit(False);
  var Parts := Copy(Template, I + 1, Stop - I).Split([',']);
  if not TryStrToInt(Parts[0].Trim, Padding.Width) or (Padding.Width = 0) then
    Exit(False);
  if Padding.Width < 0 then
    if not Padding.ToColumn then
      Exit(False)
    else
      Inc(Padding.Width, TerminalColumns);
  if Length(Parts) > 1 then
  begin
    Padding.Cut := Parts[1].Trim;
    if (Padding.Cut <> 'trunc') and (Padding.Cut <> 'ltrunc') and (Padding.Cut <> 'mtrunc') then
      Exit(False);
  end;
  At := Stop + 2;
  Result := True;
end;

// Puts two dots in place of the characters that start in the columns from First up to Stop
function CutColumns(const Text: string; First, Stop: Integer): string;
begin
  Result := '';
  var Column := 0;
  var IsCut := False;
  for var C in Text do
  begin
    if (Column >= First) and (Column < Stop) then
    begin
      if not IsCut then
        Result := Result + '..';
      IsCut := True;
    end
    else
      Result := Result + C;
    Inc(Column, CharWidth(C));
  end;
end;

function PadText(const Before, Text: string; Padding: TPadding): string;
begin
  var Width := Padding.Width;
  if Padding.ToColumn then
    Dec(Width, DisplayWidth(Before.Substring(Before.LastIndexOf(NewLine) + 1)));
  if Width <= 0 then
    Exit(Before + Text);
  var Size := DisplayWidth(Text);
  if Size > Width then
  begin
    var Shown := Text;
    case Padding.Cut of
      'trunc': Shown := CutColumns(Text, Width - 2, Size);
      'ltrunc': Shown := CutColumns(Text, 0, Size - (Width - 2));
      'mtrunc':
        Shown := CutColumns(
          Text,
          Width div 2 - 1,
          Width div 2 - 1 + Size - (Width - 2)
        );
    end;
    if Padding.Align = '+' then
    begin
      // Takes the spaces before the text too
      var Head := Before;
      var Excess := DisplayWidth(Shown) - Width;
      while (Excess > 0) and Head.EndsWith(' ') do
      begin
        Head := Head.Substring(0, Length(Head) - 1);
        Dec(Excess);
      end;
      Exit(Head + Shown);
    end;
    Exit(Before + Shown);
  end;
  var Space := Width - Size;
  case Padding.Align of
    '<': Result := Before + Text + StringOfChar(' ', Space);
    '=':
      Result := Before + StringOfChar(' ', Space div 2) + Text +
          StringOfChar(' ', Space - Space div 2);
  else
    Result := Before + StringOfChar(' ', Space) + Text;
  end;
end;

function TCommitFormat.Expand(const Commit: TCommit; const Details: TCommitContext): string;
begin
  // What has come since then
  var Current := '';
  // The text before the last `%w`, which is wrapped already
  var Done := '';
  var Width := 0;
  var FirstIndent := 0;
  var Indent := 0;
  var AutoColor := False;
  var Padding := Default(TPadding);
  var Wrap: TProc :=
      procedure
      begin
        if (Width > 0) or (FirstIndent > 0) or (Indent > 0) then
          Done := Done + WrapText(Current, Width, FirstIndent, Indent)
        else
          Done := Done + Current;
        Current := '';
      end;
  var I := 1;
  while I <= Length(FTemplate) do
  begin
    var Stop := FTemplate.IndexOf('%', I - 1);
    if (Stop < 0) or (Stop = Length(FTemplate) - 1) then
    begin
      Current := Current + Copy(FTemplate, I, Length(FTemplate));
      Break;
    end;
    Current := Current + Copy(FTemplate, I, Stop - I + 1);
    I := Stop + 2;
    var C := FTemplate[I];
    if (C = '<') or (C = '>') then
    begin
      if not TryReadPadding(FTemplate, I, Padding) then
        Current := Current + '%';
      Continue;
    end;
    if (C = 'w') and (Copy(FTemplate, I + 1, 1) = '(') then
    begin
      var Close := FTemplate.IndexOf(')', I);
      if Close > 0 then
      begin
        Wrap();
        var Parts := Copy(FTemplate, I + 2, Close - I - 1).Split([',']);
        Width := StrToIntDef(Parts[0].Trim, 0);
        FirstIndent := 0;
        Indent := 0;
        if Length(Parts) > 1 then
          FirstIndent := StrToIntDef(Parts[1].Trim, 0);
        if Length(Parts) > 2 then
          Indent := StrToIntDef(Parts[2].Trim, 0);
        I := Close + 2;
        Continue;
      end;
    end;
    var Extra := #0;
    var Place := I;
    if CharInSet(C, ['+', '-', ' ']) and (I < Length(FTemplate)) then
    begin
      Extra := C;
      Inc(Place);
    end;
    var Text: string;
    if not ExpandOne(Commit, Details, Place, AutoColor, Text) then
    begin
      Current := Current + '%';
      Continue;
    end;
    // `%C(auto)` ends a color that was set before
    if (C = 'C') and Copy(FTemplate, I, Place - I).StartsWith('C(auto)') and FColors.Enabled and
        (Done + Current <> '') then
      Text := ColorReset;
    I := Place;
    if (Padding.Align <> #0) and (C <> 'n') then
      if Text.StartsWith(#27) and (DisplayWidth(Text) = 0) then
        Current := Current + Text
      else
      begin
        Current := PadText(Current, Text, Padding);
        Padding.Align := #0;
        Continue;
      end;
    case Extra of
      '-':
        if Text = '' then
          while Current.EndsWith(NewLine) do
            Current := Current.Substring(0, Length(Current) - 1);
      '+':
        if Text <> '' then
          Text := NewLine + Text;
      ' ':
        if Text <> '' then
          Text := ' ' + Text;
    end;
    Current := Current + Text;
  end;
  Wrap();
  Result := Done;
end;

function TCommitFormat.ExpandTabs(const Text: string): string;
begin
  if not Text.Contains(#9) then
    Exit(Text);
  var Size := FOptions.TabSize;
  if Size < 0 then
    Size := 8 * Ord((FName = 'medium') or (FName = 'full') or (FName = 'fuller'));
  if Size = 0 then
    Exit(Text);
  Result := '';
  for var Line in Text.Split([NewLine]) do
  begin
    var Shown := '';
    for var C in Line do
      if C = #9 then
        Shown := Shown + StringOfChar(' ', Size - DisplayWidth(Shown) mod Size)
      else
        Shown := Shown + C;
    Result := Result + Shown + NewLine;
  end;
  Result := Result.Substring(0, Length(Result) - 1);
end;

function TCommitFormat.CheckOf(const Commit: TCommit): TSignatureCheck;
begin
  // Several fields can show parts of one check
  if FCheckedId <> Commit.Id then
  begin
    FCheck := CheckCommit(FRepo, Commit.Id);
    FCheckedId := Commit.Id;
  end;
  Result := FCheck;
end;

function TCommitFormat.SignatureOf(const Commit: TCommit): string;
begin
  Result := '';
  if FOptions.ShowSignature then
    Result := CheckOf(Commit).Shown;
end;

function TCommitFormat.Show(const Commit: TCommit; const Prefix: string): string;
begin
  var Details := TCommitContext.None;
  Result := Show(Commit, Details);
  if Prefix <> '' then
    if FName = 'oneline' then
      Result := Prefix + Result
    else if FName <> 'user' then
      Result := 'commit ' + Prefix + Result.Substring(7);
end;

// The message with an indent, and the notes
function TCommitFormat.MessageText(const Commit: TCommit): string;
begin
  var Text := MessageOf(Commit);
  if (Text <> '') and (Text[Length(Text)] <= ' ') then
    Text := Text.TrimRight([#10, ' ', #9]);
  Result := '';
  if (Text <> '') and ((Text[1] > ' ') or (Text.Trim <> '')) then
    Result := IndentText(ExpandTabs(Text) + NewLine, '    ');
  if Length(FOptions.NotesRefs) > 0 then
    Result := Result + NotesReader.Describe(Commit.Id);
end;

function TCommitFormat.Show(const Commit: TCommit; const Details: TCommitContext): string;
begin
  if FIsUser then
  begin
    Result := SignatureOf(Commit) + Expand(Commit, Details);
    if not FSeparated then
      Result := Result + NewLine;
    Exit;
  end;
  var Names := '';
  if FOptions.Decorate <> 'no' then
    Names := DecorationText(Commit.Id);
  var Title := IdText(Commit.Id);
  if Details.Mark <> #0 then
    Title := Details.Mark + ' ' + Title;
  for var Link in Details.Links do
    Title := Title + ' ' + IdText(Link);
  if not Details.From.IsZero then
    Title := Title + ' (from ' + IdText(Details.From) + ')';
  if Details.ShowsSource then
    Title := Title + #9 + Details.Source;
  if FIsOneLine then
  begin
    Result := FColors.Paint('diff.commit', Title) + Names + ' ';
    if Details.LogName <> '' then
      Exit(Result + Details.ShortLogName + ': ' + Details.LogMessage + NewLine);
    Result := Result + SignatureOf(Commit) + Commit.Subject + NewLine;
    if Length(FOptions.NotesRefs) > 0 then
    begin
      // The heading comes at once
      var Notes := NotesReader.Describe(Commit.Id);
      if Notes <> '' then
        Result := Result + Notes.Substring(1) + NewLine;
    end;
    Exit;
  end;
  if (FName = 'medium') and (Details.LogName = '') and not FOptions.ShowSignature and
      (Commit.ParentCount < 2) then
  begin
    // The usual case at once
    var Author := MapIdent(Commit.Author);
    Result := FColors.Paint('diff.commit', 'commit ' + Title) + Names + NewLine + 'Author: ' +
        WhoText(Author) + NewLine + 'Date:   ' + DateText(Author) + NewLine + NewLine +
        MessageText(Commit);
    Exit;
  end;
  Result := FColors.Paint('diff.commit', 'commit ' + Title) + Names + NewLine;
  if Details.LogName <> '' then
    Result := Result + 'Reflog: ' + Details.ShortLogName + ' (' + WhoText(Details.LogWho) + ')' +
        NewLine + 'Reflog message: ' + Details.LogMessage + NewLine;
  Result := Result + SignatureOf(Commit);
  if FName = 'raw' then
  begin
    Result := Result + 'tree ' + Commit.Tree.ToHex + NewLine;
    for var Parent in Commit.Parents do
      Result := Result + 'parent ' + Parent.ToHex + NewLine;
    Result := Result + 'author ' + Commit.Author + NewLine + 'committer ' + Commit.Committer +
        NewLine + Commit.Extra;
  end
  else
  begin
    if Length(Commit.Parents) > 1 then
    begin
      Result := Result + 'Merge:';
      for var Parent in Commit.Parents do
        Result := Result + ' ' + ShortId(Parent);
      Result := Result + NewLine;
    end;
    var Author := MapIdent(Commit.Author);
    var Committer := '';
    if (FName = 'full') or (FName = 'fuller') then
      Committer := MapIdent(Commit.Committer);
    case FName of
      'fuller':
        Result := Result + 'Author:     ' + WhoText(Author) + NewLine + 'AuthorDate: ' +
            DateText(Author) + NewLine + 'Commit:     ' + WhoText(Committer) + NewLine +
            'CommitDate: ' +
            DateText(Committer) + NewLine;
    else
      Result := Result + 'Author: ' + WhoText(Author) + NewLine;
      if FName = 'full' then
        Result := Result + 'Commit: ' + WhoText(Committer) + NewLine;
      if FName = 'medium' then
        Result := Result + 'Date:   ' + DateText(Author) + NewLine;
    end;
  end;
  Result := Result + NewLine;
  if FName = 'short' then
    Result := Result + '    ' + Commit.Subject + NewLine
  else
  begin
    Result := Result + MessageText(Commit);
    Exit;
  end;
  if Length(FOptions.NotesRefs) > 0 then
    Result := Result + NotesReader.Describe(Commit.Id);
end;

end.
