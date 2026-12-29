unit Pit.Revisions;

// Names of objects (gitrevisions).

interface

uses
  Pit.Base,
  Pit.Oid,
  Pit.Pack,
  Pit.Repo;

type
  // The arguments of a command that takes commits: what to show and what to leave out
  TRevisionSet = record
    Shown: TArray<TOid>;
    Hidden: TArray<TOid>;
    // `A...B`
    Symmetric: Boolean;
  end;

function TryResolve(const Repo: TRepo; const Text: string; out Id: TOid): Boolean;
function Resolve(const Repo: TRepo; const Text: string): TOid;
// Also follows tags to the kind
function ResolveKind(const Repo: TRepo; const Text: string; Kind: TObjectKind): TOid;
function ResolveCommit(const Repo: TRepo; const Text: string): TOid;
function TryResolveCommit(const Repo: TRepo; const Text: string; out Id: TOid): Boolean;
// The full name of the reference that Text stands for, or an empty string
function FullRefName(const Repo: TRepo; const Text: string): string;
// Adds one argument: `A`, `^A`, `A..B` or `A...B`. Returns False when it is none
function TryAddRevision(
  const Repo: TRepo;
  const Text: string;
  var Revisions: TRevisionSet
): Boolean;
// The branch that HEAD was on before the last N switches (`@{-N}`), or a name of a commit
function PreviousBranch(const Repo: TRepo; N: Integer): string;
// The full name of the upstream of a branch, or an empty string
function UpstreamOf(const Repo: TRepo; const Branch: string): string;
// The remote-tracking branch `push` would change, or an empty string
function PushTargetOf(const Repo: TRepo; const Branch: string): string;
// The full name of `BRANCH@{upstream}`, `BRANCH@{push}` or `@{-1}`, or an empty string
function RefOfSuffix(const Repo: TRepo; const Text: string): string;
// Whether the name fits more than one reference
function IsAmbiguousRef(const Repo: TRepo; const Text: string): Boolean;
// The shortest name that still stands for the reference
function UniqueRefName(const Repo: TRepo; const Name: string): string;

function UnknownRevision(const Text: string): EPit;

implementation

uses
  Pit.Dates,
  Pit.Files,
  Pit.History,
  Pit.Index,
  Pit.Objects,
  Pit.Output,
  Pit.PathSpec,
  Pit.Refs,
  System.Generics.Collections,
  System.RegularExpressions,
  System.SysUtils;

var
  // The last name there was a warning about
  AmbiguousName: string;

function UnknownRevision(const Text: string): EPit;
begin
  Result := EPit.CreateFmt(
    'ambiguous argument ''%s'': unknown revision or path not in the working tree.'#10 +
        'With ''--'' between them, revisions and paths cannot be mixed up:'#10 +
        '''git <command> [<revision>...] -- [<file>...]''',
    [Text]
  );
end;

const
  SearchOrder: array[0..5] of string = (
    '%s',
    'refs/%s',
    'refs/tags/%s',
    'refs/heads/%s',
    'refs/remotes/%s',
    'refs/remotes/%s/HEAD'
  );

function PreviousBranch(const Repo: TRepo; N: Integer): string;
begin
  var Entries := Repo.Refs.ReadLog('HEAD');
  for var I := High(Entries) downto 0 do
    if Entries[I].Message.StartsWith('checkout: moving from ') then
    begin
      Dec(N);
      if N = 0 then
      begin
        var Rest := Entries[I].Message.Substring(Length('checkout: moving from '));
        Exit(Rest.Substring(0, Rest.IndexOf(' to ')));
      end;
    end;
  Result := '';
end;

function UpstreamOf(const Repo: TRepo; const Branch: string): string;
begin
  var Remote := Repo.Config.Get('branch.' + Branch + '.remote');
  var Merge := Repo.Config.Get('branch.' + Branch + '.merge');
  if (Remote = '') or (Merge = '') then
    Exit('');
  if Remote = '.' then
    Exit(Merge);
  // Through the fetch refspecs of the remote
  for var Spec in Repo.Config.GetAll('remote.' + Remote + '.fetch') do
  begin
    var Text := Spec;
    if Text.StartsWith('+') then
      Text := Text.Substring(1);
    var Parts := Text.Split([':']);
    if Length(Parts) <> 2 then
      Continue;
    if Parts[0] = Merge then
      Exit(Parts[1]);
    if Parts[0].EndsWith('*') and Parts[1].EndsWith('*') then
    begin
      var Head := Parts[0].Substring(0, Length(Parts[0]) - 1);
      if Merge.StartsWith(Head) then
        Exit(Parts[1].Substring(0, Length(Parts[1]) - 1) + Merge.Substring(Length(Head)));
    end;
  end;
  Result := '';
end;

// Through the refspecs of a kind: what Name becomes, or an empty string
function MapRef(const Repo: TRepo; const Key, Name: string): string;
begin
  for var Spec in Repo.Config.GetAll(Key) do
  begin
    var Parts := Spec.TrimLeft(['+']).Split([':']);
    if Length(Parts) = 1 then
      Parts := Parts + [Parts[0]];
    if Parts[0] = Name then
      Exit(Parts[1]);
    if Parts[0].EndsWith('*') and Parts[1].EndsWith('*') then
    begin
      var Head := Parts[0].Substring(0, Length(Parts[0]) - 1);
      if Name.StartsWith(Head) then
        Exit(Parts[1].Substring(0, Length(Parts[1]) - 1) + Name.Substring(Length(Head)));
    end;
  end;
  Result := '';
end;

function PushTargetOf(const Repo: TRepo; const Branch: string): string;
begin
  var Remote := Repo.Config.Get(
    'branch.' + Branch + '.pushremote',
    Repo.Config.Get('remote.pushdefault', Repo.Config.Get('branch.' + Branch + '.remote', 'origin'))
  );
  var Full := 'refs/heads/' + Branch;
  var Target := MapRef(Repo, 'remote.' + Remote + '.push', Full);
  if Target = '' then
    case Repo.Config.Get('push.default', 'simple').ToLower of
      'upstream', 'tracking': Exit(UpstreamOf(Repo, Branch));
      'nothing': raise EPit.Create('push has no destination (push.default is ''nothing'')');
      'simple':
      begin
        Target := Full;
        // Only when the upstream has the same name
        if Remote = Repo.Config.Get('branch.' + Branch + '.remote', 'origin') then
        begin
          var Merge := Repo.Config.Get('branch.' + Branch + '.merge');
          if Merge = '' then
            Exit('');
          if Merge <> Full then
            raise EPit.Create('cannot resolve ''simple'' push to a single destination');
        end;
      end;
    else
      Target := Full;
    end;
  Result := MapRef(Repo, 'remote.' + Remote + '.fetch', Target);
end;

function RefOfSuffix(const Repo: TRepo; const Text: string): string;
begin
  var At := Text.IndexOf('@{');
  if (At < 0) or not Text.EndsWith('}') then
    Exit('');
  var Name := Text.Substring(0, At);
  var Suffix := Text.Substring(At + 2, Length(Text) - At - 3);
  if (Name = '') or (Name = 'HEAD') or (Name = '@') then
    Name := ShortRefName(Repo.Refs.HeadBranch)
  else
    Name := ShortRefName(FullRefName(Repo, Name));
  Result := '';
  case Suffix.ToLower of
    'u', 'upstream': Result := UpstreamOf(Repo, Name);
    'push': Result := PushTargetOf(Repo, Name);
  else
    if (At = 0) and Suffix.StartsWith('-') and IsDigits(Suffix.Substring(1)) then
    begin
      var Previous := PreviousBranch(Repo, StrToInt(Suffix.Substring(1)));
      if Previous <> '' then
        Result := FullRefName(Repo, Previous);
    end;
  end;
end;

function IsAmbiguousRef(const Repo: TRepo; const Text: string): Boolean;
begin
  var Count := 0;
  if IsValidRefName(Text) then
    for var Pattern in SearchOrder do
      if ((Pattern <> '%s') or Text.StartsWith('refs/') or (Text = Text.ToUpper)) and
          Repo.Refs.Exists(Format(Pattern, [Text])) then
        Inc(Count);
  Result := Count > 1;
end;

function UniqueRefName(const Repo: TRepo; const Name: string): string;
begin
  Result := Name;
  // Refs that would be found first under the short name make it ambiguous
  for var I := High(SearchOrder) downto 1 do
  begin
    var Pattern := SearchOrder[I];
    var Head := Pattern.Substring(0, Pattern.IndexOf('%'));
    var Tail := Pattern.Substring(Pattern.IndexOf('%') + 2);
    if not Name.StartsWith(Head) or not Name.EndsWith(Tail) or
        (Length(Name) <= Length(Head) + Length(Tail)) then
      Continue;
    var Short := Name.Substring(Length(Head), Length(Name) - Length(Head) - Length(Tail));
    var IsUnique := True;
    for var J := 0 to High(SearchOrder) do
      if J <> I then
      begin
        var Other := Format(SearchOrder[J], [Short]);
        IsUnique := IsUnique and not ((Other <> Name) and Repo.Refs.Exists(Other));
      end;
    if IsUnique then
      Exit(Short);
  end;
end;

function FullRefName(const Repo: TRepo; const Text: string): string;
begin
  Result := '';
  if Text = '@' then
    Exit('HEAD');
  if not IsValidRefName(Text) then
    Exit;
  for var Pattern in SearchOrder do
  begin
    var Name := Format(Pattern, [Text]);
    // Only names such as HEAD and MERGE_HEAD are outside of refs/
    if (Pattern = '%s') and not Name.StartsWith('refs/') and
        not Name.StartsWith('main-worktree/') and not Name.StartsWith('worktrees/') and
        (Name <> Name.ToUpper) then
      Continue;
    if Repo.Refs.Exists(Name) then
      Exit(Name);
  end;
end;

// The name before any suffix
function ResolveBase(const Repo: TRepo; const Text: string; out Id: TOid): Boolean;
begin
  if TOid.TryParse(Text, Id) then
    Exit(True);
  var Name := FullRefName(Repo, Text);
  if (Name <> '') and Repo.Refs.TryRead(Name, Id) then
  begin
    if (Text <> 'HEAD') and (Text <> AmbiguousName) and IsAmbiguousRef(Repo, Text) and
        Repo.Config.GetBool('core.warnambiguousrefs', True) then
    begin
      // Once is enough
      AmbiguousName := Text;
      Note('warning: refname ''' + Text + ''' is ambiguous.');
    end;
    Exit(True);
  end;
  if IsHex(Text) then
  begin
    var Found := Repo.Objects.FindByPrefix(Text);
    if Length(Found) = 1 then
    begin
      Id := Found[0];
      Exit(True);
    end;
    if Length(Found) > 1 then
    begin
      // A commit is meant when it is the only one
      var Commits := 0;
      for var Other in Found do
      begin
        var Kind: TObjectKind;
        var Size: Integer;
        if Repo.Objects.TryHead(Other, Kind, Size) and (Kind = TObjectKind.Commit) then
        begin
          Inc(Commits);
          Id := Other;
        end;
      end;
      if Commits = 1 then
        Exit(True);
      raise EPit.CreateFmt('ambiguous argument ''%s'': short object ID is ambiguous', [Text]);
    end;
  end;
  // `v1.0-3-gabcdef` of git describe
  var Dash := Text.LastIndexOf('-g');
  if (Dash > 0) and IsHex(Text.Substring(Dash + 2)) then
    Exit(ResolveBase(Repo, Text.Substring(Dash + 2), Id));
  Id := TOid.Zero;
  Result := False;
end;

// `NAME@{DATE}`: the value at that time
function ResolveAtTime(const Repo: TRepo; const Name, Date: string; out Id: TOid): Boolean;
begin
  Id := TOid.Zero;
  var Full := Name;
  if Name = '' then
  begin
    Full := Repo.Refs.HeadBranch;
    if Full = '' then
      Full := 'HEAD';
  end
  else
    Full := FullRefName(Repo, Name);
  if Full = '' then
    Exit(False);
  var Wanted: Int64 := 0;
  try
    Wanted := Int64.Parse(ParseDate(Date).Split([' '])[0]);
  except
    on EPit do
      Exit(False);
  end;
  var Entries := Repo.Refs.ReadLog(Full);
  if Length(Entries) = 0 then
    Exit(False);
  for var I := High(Entries) downto 0 do
  begin
    var Who: string;
    var Email: string;
    var Time: Int64;
    var Zone: string;
    SplitIdent(Entries[I].Who, Who, Email, Time, Zone);
    if Time <= Wanted then
    begin
      Id := Entries[I].NewId;
      Exit(True);
    end;
    if I = 0 then
    begin
      Note(
        'warning: log for ''' + Name + ''' only goes back to ' + FormatDefaultDate(Time, Zone)
      );
      Id := Entries[0].OldId;
      if Id.IsZero then
        Id := Entries[0].NewId;
    end;
  end;
  Result := True;
end;

// The youngest commit from the tips on whose message matches. `!-` in front turns it around.
function FindMessage(
  const Repo: TRepo;
  const Tips: TArray<TOid>;
  const Pattern: string;
  out Id: TOid
): Boolean;
begin
  Id := TOid.Zero;
  var Text := Pattern;
  var IsNegated := False;
  if Text.StartsWith('!') then
  begin
    if Text.StartsWith('!-') then
      IsNegated := True
    else if not Text.StartsWith('!!') then
      Exit(False);
    Text := Text.Substring(1 + Ord(IsNegated));
  end;
  var Expression: TRegEx;
  try
    Expression := TRegEx.Create(Text, [TRegExOption.roMultiLine]);
  except
    on Exception do
      Exit(False);
  end;
  var Queue := TCommitQueue.Create;
  var Seen := THashSet<TOid>.Create;
  try
    for var Tip in Tips do
      if Seen.Add(Tip) then
        Queue.Push(Repo.Objects.ReadCommit(Tip));
    while Queue.Count > 0 do
    begin
      var Commit := Queue.Pop;
      if Expression.IsMatch(Commit.Message) <> IsNegated then
      begin
        Id := Commit.Id;
        Exit(True);
      end;
      for var Parent in Commit.Parents do
        if Seen.Add(Parent) then
          Queue.Push(Repo.Objects.ReadCommit(Parent));
    end;
  finally
    Seen.Free;
  end;
  Result := False;
end;

// `NAME@{...}`. Suffix is what is between the braces
function ResolveAt(const Repo: TRepo; const Name, Suffix: string; out Id: TOid): Boolean;
begin
  Id := TOid.Zero;
  var Number: Integer;
  var IsPush := Suffix.ToLower = 'push';
  if IsPush or (Suffix.ToLower = 'u') or (Suffix.ToLower = 'upstream') then
  begin
    var Branch := Name;
    if (Branch = '') or (Branch = 'HEAD') or (Branch = '@') then
    begin
      Branch := ShortRefName(Repo.Refs.HeadBranch);
      if Branch = '' then
        raise EPit.Create('HEAD does not point to a branch');
    end
    else if not Repo.Refs.Exists('refs/heads/' + Branch) then
      raise EPit.CreateFmt('no such branch: ''%s''', [Branch]);
    if IsPush then
    begin
      var Target := PushTargetOf(Repo, Branch);
      if Target <> '' then
        Exit(Repo.Refs.TryRead(Target, Id));
    end;
    var Upstream := UpstreamOf(Repo, Branch);
    if Upstream = '' then
      raise EPit.CreateFmt('no upstream configured for branch ''%s''', [Branch]);
    Exit(Repo.Refs.TryRead(Upstream, Id));
  end;
  if not TryStrToInt(Suffix, Number) then
    Exit(ResolveAtTime(Repo, Name, Suffix, Id));
  if (Number < 0) and (Name = '') then
  begin
    var Branch := PreviousBranch(Repo, -Number);
    Exit((Branch <> '') and ResolveBase(Repo, Branch, Id));
  end;
  var Full := '';
  if Name = '' then
  begin
    Full := Repo.Refs.HeadBranch;
    if Full = '' then
      Full := 'HEAD';
  end
  else
    Full := FullRefName(Repo, Name);
  if Full = '' then
    Exit(False);
  var Entries := Repo.Refs.ReadLog(Full);
  if Number = 0 then
    Exit(Repo.Refs.TryRead(Full, Id));
  if (Number > Length(Entries)) or
      (Number = Length(Entries)) and
      ((Number = 0) or Entries[0].OldId.IsZero) then
    raise EPit.CreateFmt('log for ''%s'' only has %d entries', [Name, Length(Entries)]);
  if Number = Length(Entries) then
    Id := Entries[0].OldId
  else
  begin
    var Entry := Entries[High(Entries) - Number];
    Id := Entry.NewId;
    // The first of the two entries of a renamed branch has no new commit
    if Id.IsZero then
      Id := Entry.OldId;
  end;
  Result := not Id.IsZero;
end;

function ParseCount(const Text: string; var At: Integer): Integer;
begin
  var Start := At;
  while (At <= Length(Text)) and (Text[At] >= '0') and (Text[At] <= '9') do
    Inc(At);
  if At = Start then
    Exit(1);
  Result := StrToInt(Copy(Text, Start, At - Start));
end;

function ResolvePathIn(
  const Repo: TRepo;
  const Tree: TOid;
  const Path: string;
  out Id: TOid
): Boolean;
begin
  Id := Tree;
  if Path = '' then
    Exit(True);
  for var Part in Path.Split(['/']) do
  begin
    var Kind: TObjectKind;
    var Size: Integer;
    if not Repo.Objects.TryHead(Id, Kind, Size) or (Kind <> TObjectKind.Tree) then
      Exit(False);
    var Found := False;
    for var Entry in Repo.Objects.ReadTree(Id) do
      if Entry.Name = Part then
      begin
        Id := Entry.Id;
        Found := True;
        Break;
      end;
    if not Found then
      Exit(False);
  end;
  Result := True;
end;

function PathArgument(const Repo: TRepo; const Path: string): string;
begin
  if Path.StartsWith('./') or Path.StartsWith('../') then
    Result := RepoPath(Repo, Path)
  else
    Result := Path;
end;

function TryResolve(const Repo: TRepo; const Text: string; out Id: TOid): Boolean;
begin
  Id := TOid.Zero;
  if Text = '' then
    Exit(False);
  if Text.StartsWith(':/') then
  begin
    var Tips: TArray<TOid> := [];
    if not Repo.HeadCommit.IsZero then
      Tips := [Repo.HeadCommit];
    for var Item in Repo.Refs.List do
    begin
      var Tip: TOid;
      if Repo.Objects.TryPeel(Item.Id, TObjectKind.Commit, Tip) then
        Tips := Tips + [Tip];
    end;
    Exit(FindMessage(Repo, Tips, Text.Substring(2), Id));
  end;
  // `:path` and `:N:path` are in the index
  if Text.StartsWith(':') and not Text.StartsWith(':/') then
  begin
    var Path := Text.Substring(1);
    var Stage := 0;
    if (Length(Path) > 2) and (Path[2] = ':') and (Path[1] >= '0') and (Path[1] <= '3') then
    begin
      Stage := Ord(Path[1]) - Ord('0');
      Path := Path.Substring(2);
    end;
    var Entry: TIndexEntry;
    Result := TIndex.Create(Repo.IndexPath, Repo.WorkTree).TryGetStage(
      PathArgument(Repo, Path),
      Stage,
      Entry
    );
    if Result then
      Id := Entry.Id;
    Exit;
  end;
  // Not one in braces
  var Colon := Text.IndexOf(':');
  var Brace := Text.IndexOf('{');
  while (Colon > 0) and (Brace >= 0) and (Brace < Colon) and (Text.IndexOf('}', Brace) > Colon) do
  begin
    var Close := Text.IndexOf('}', Brace);
    Colon := Text.IndexOf(':', Close);
    Brace := Text.IndexOf('{', Close);
  end;
  if Colon > 0 then
  begin
    var Tree: TOid;
    if not TryResolve(Repo, Text.Substring(0, Colon), Tree) then
      Exit(False);
    if not Repo.Objects.TryPeel(Tree, TObjectKind.Tree, Tree) then
      Exit(False);
    Exit(ResolvePathIn(Repo, Tree, PathArgument(Repo, Text.Substring(Colon + 1)), Id));
  end;

  var At := 1;
  while (At <= Length(Text)) and (Text[At] <> '^') and (Text[At] <> '~') and
      not ((Text[At] = '@') and (At < Length(Text)) and (Text[At + 1] = '{')) do
    Inc(At);
  var Name := Copy(Text, 1, At - 1);
  if (At <= Length(Text)) and (Text[At] = '@') then
  begin
    var Close := Text.IndexOf('}', At);
    if Close < 0 then
      Exit(False);
    if not ResolveAt(Repo, Name, Copy(Text, At + 2, Close - At - 1), Id) then
      Exit(False);
    At := Close + 2;
  end
  else if not ResolveBase(Repo, Name, Id) then
    Exit(False);

  while At <= Length(Text) do
  begin
    var Mark := Text[At];
    Inc(At);
    if Mark = '~' then
    begin
      var Count := ParseCount(Text, At);
      if not Repo.Objects.TryPeel(Id, TObjectKind.Commit, Id) then
        Exit(False);
      for var I := 1 to Count do
      begin
        Id := Repo.Objects.ReadCommit(Id).FirstParent;
        if Id.IsZero then
          Exit(False);
      end;
    end
    else if Mark = '^' then
    begin
      if (At <= Length(Text)) and (Text[At] = '{') then
      begin
        var Close := Text.IndexOf('}', At);
        if Close < 0 then
          Exit(False);
        var KindName := Copy(Text, At + 1, Close - At);
        At := Close + 2;
        if KindName = 'object' then
          Continue;
        if KindName.StartsWith('/') then
        begin
          if not Repo.Objects.TryPeel(Id, TObjectKind.Commit, Id) then
            Exit(False);
          if (KindName <> '/') and not FindMessage(Repo, [Id], KindName.Substring(1), Id) then
            Exit(False);
          Continue;
        end;
        var Kind := KindFromName(KindName);
        if (Kind = TObjectKind.Unknown) and (KindName <> '') then
          Exit(False);
        if not Repo.Objects.TryPeel(Id, Kind, Id) then
          Exit(False);
        Continue;
      end;
      var Number := ParseCount(Text, At);
      if not Repo.Objects.TryPeel(Id, TObjectKind.Commit, Id) then
        Exit(False);
      if Number = 0 then
        Continue;
      var Parents := Repo.Objects.ReadCommit(Id).Parents;
      if Number > Length(Parents) then
        Exit(False);
      Id := Parents[Number - 1];
    end
    else
      Exit(False);
  end;
  Result := True;
end;

function Resolve(const Repo: TRepo; const Text: string): TOid;
begin
  if not TryResolve(Repo, Text, Result) then
    raise EPit.CreateFmt('Not a valid object name %s', [Text]);
end;

function ResolveKind(const Repo: TRepo; const Text: string; Kind: TObjectKind): TOid;
begin
  var Id := Resolve(Repo, Text);
  if not Repo.Objects.TryPeel(Id, Kind, Result) then
    raise EPit.CreateFmt('Not a valid object name %s', [Text]);
end;

function TryResolveCommit(const Repo: TRepo; const Text: string; out Id: TOid): Boolean;
begin
  Result := TryResolve(Repo, Text, Id) and Repo.Objects.TryPeel(Id, TObjectKind.Commit, Id);
end;

function ResolveCommit(const Repo: TRepo; const Text: string): TOid;
begin
  if not TryResolveCommit(Repo, Text, Result) then
    raise UnknownRevision(Text);
end;

function OrHead(const Text: string): string;
begin
  Result := Text;
  if Result = '' then
    Result := 'HEAD';
end;

function TryAddRevision(
  const Repo: TRepo;
  const Text: string;
  var Revisions: TRevisionSet
): Boolean;
begin
  var Id: TOid;
  var Dots := Text.IndexOf('...');
  if Dots >= 0 then
  begin
    var Other: TOid;
    if not TryResolveCommit(Repo, OrHead(Text.Substring(0, Dots)), Id) or
        not TryResolveCommit(Repo, OrHead(Text.Substring(Dots + 3)), Other) then
      Exit(False);
    Revisions.Shown := Revisions.Shown + [Id, Other];
    Revisions.Hidden := Revisions.Hidden + MergeBases(Repo.Objects, Id, Other);
    Revisions.Symmetric := True;
    Exit(True);
  end;
  Dots := Text.IndexOf('..');
  if (Dots >= 0) and (Text <> '..') then
  begin
    var Other: TOid;
    if not TryResolveCommit(Repo, OrHead(Text.Substring(0, Dots)), Id) or
        not TryResolveCommit(Repo, OrHead(Text.Substring(Dots + 2)), Other) then
      Exit(False);
    Revisions.Hidden := Revisions.Hidden + [Id];
    Revisions.Shown := Revisions.Shown + [Other];
    Exit(True);
  end;
  // All parents, a commit without them, and a commit without the history of one parent
  for var Suffix in ['^@', '^!', '^-'] do
  begin
    var At := Text.LastIndexOf(Suffix);
    if At <= 0 then
      Continue;
    var Rest := Text.Substring(At + 2);
    var Number := 1;
    if (Rest <> '') and ((Suffix <> '^-') or not TryStrToInt(Rest, Number)) then
      Continue;
    if not TryResolveCommit(Repo, Text.Substring(0, At).TrimLeft(['^']), Id) then
      Exit(False);
    var Parents := Repo.Objects.ReadCommit(Id).Parents;
    if Suffix = '^@' then
    begin
      if Text.StartsWith('^') then
        Revisions.Hidden := Revisions.Hidden + Parents
      else
        Revisions.Shown := Revisions.Shown + Parents;
      Exit(True);
    end;
    if (Suffix = '^-') and (Number > Length(Parents)) then
      Exit(False);
    Revisions.Shown := Revisions.Shown + [Id];
    if Suffix = '^!' then
      Revisions.Hidden := Revisions.Hidden + Parents
    else
      Revisions.Hidden := Revisions.Hidden + [Parents[Number - 1]];
    Exit(True);
  end;
  if Text.StartsWith('^') then
  begin
    Result := TryResolveCommit(Repo, Text.Substring(1), Id);
    if Result then
      Revisions.Hidden := Revisions.Hidden + [Id];
    Exit;
  end;
  Result := TryResolveCommit(Repo, Text, Id);
  if Result then
    Revisions.Shown := Revisions.Shown + [Id];
end;

end.
