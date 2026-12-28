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

function UnknownRevision(const Text: string): EPit;

implementation

uses
  Pit.Files,
  Pit.History,
  Pit.Index,
  Pit.Objects,
  Pit.PathSpec,
  Pit.Refs,
  System.SysUtils;

function UnknownRevision(const Text: string): EPit;
begin
  Result := EPit.CreateFmt(
    'ambiguous argument ''%s'': unknown revision or path not in the working tree.'#10 +
        'Use ''--'' to separate paths from revisions, like this:'#10 +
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
    Exit(True);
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

// `NAME@{...}`. Suffix is what is between the braces
function ResolveAt(const Repo: TRepo; const Name, Suffix: string; out Id: TOid): Boolean;
begin
  Id := TOid.Zero;
  var Number: Integer;
  if (Suffix.ToLower = 'u') or (Suffix.ToLower = 'upstream') then
  begin
    var Branch := Name;
    if (Branch = '') or (Branch = 'HEAD') then
      Branch := ShortRefName(Repo.Refs.HeadBranch);
    var Upstream := UpstreamOf(Repo, Branch);
    if Upstream = '' then
      raise EPit.CreateFmt('no upstream configured for branch ''%s''', [Branch]);
    Exit(Repo.Refs.TryRead(Upstream, Id));
  end;
  if not TryStrToInt(Suffix, Number) then
    Exit(False);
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
  var Colon := Text.IndexOf(':');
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
