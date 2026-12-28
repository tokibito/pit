unit Pit.Todo;

// The list of what a rebase does (see git-rebase, "INTERACTIVE MODE"): reading and writing it,
// and making it from the commits.

interface

uses
  Pit.Objects,
  Pit.Oid,
  Pit.Repo;

type
  TTodoVerb = (
    Pick,
    Reword,
    Edit,
    Squash,
    Fixup,
    Exec,
    Break,
    Drop,
    SetLabel,
    Reset,
    Merge,
    UpdateRef,
    Noop,
    // An empty line, or one with a comment
    Comment,
    // A line that is no command
    Invalid
  );

  TTodoItem = record
    Verb: TTodoVerb;
    // `-C` or `-c` of fixup and merge
    Flag: string;
    // The commit, or zero
    Id: TOid;
    // What comes after the commit, or the argument of the other commands
    Text: string;
    // The line as it was read, for Comment and Invalid
    Line: string;
    class function Create(Verb: TTodoVerb; const Text: string = ''): TTodoItem; static;
    class function ForCommit(Verb: TTodoVerb; const Id: TOid; const Text: string): TTodoItem;
        static;
    function IsCommand: Boolean;
    function IsMelt: Boolean;
  end;

  TTodoOptions = record
    // Leaves out what the other side has already
    DropKnown: Boolean;
    KeepEmpty: Boolean;
    AutoSquash: Boolean;
    // Makes the merges again, with the branches they join
    Merges: Boolean;
    // Commits that do not start at the upstream are moved to it too
    Cousins: Boolean;
    // Moves the other branches along. CurrentBranch is a full name
    UpdateRefs: Boolean;
    CurrentBranch: string;
    Execs: TArray<string>;
    // Commits that this one has are left out too. Can be zero
    Restrict: TOid;
  end;

// Reads a list. Errors gets what is wrong, a line for each error
function ParseTodo(const Repo: TRepo; const Text: string; out Errors: TArray<string>): TArray<
  TTodoItem
>;
// ShortIds is for the user, and Letters writes `p` for `pick`
function FormatTodo(
  const Repo: TRepo;
  const Items: TArray<TTodoItem>;
  ShortIds: Boolean = False;
  Letters: Boolean = False
): string;
function CountCommands(const Items: TArray<TTodoItem>): Integer;

// The commands for the commits that Upstream does not have. A zero Upstream takes all of them.
function MakeTodo(
  const Repo: TRepo;
  const Upstream, Head: TOid;
  const Options: TTodoOptions
): TArray<TTodoItem>;

// The explanation below the list. Range is empty while a rebase is going on
function TodoHelp(const Range: string; Strict: Boolean): string;

implementation

uses
  Pit.Base,
  Pit.Changes,
  Pit.Diff,
  Pit.Format,
  Pit.History,
  Pit.Output,
  Pit.Revisions,
  System.Generics.Collections,
  System.Hash,
  System.SysUtils;

const
  VerbNames: array[TTodoVerb] of string = (
    'pick',
    'reword',
    'edit',
    'squash',
    'fixup',
    'exec',
    'break',
    'drop',
    'label',
    'reset',
    'merge',
    'update-ref',
    'noop',
    '',
    ''
  );
  VerbLetters: array[TTodoVerb] of string = (
    'p',
    'r',
    'e',
    's',
    'f',
    'x',
    'b',
    'd',
    'l',
    't',
    'm',
    'u',
    'noop',
    '',
    ''
  );

{ TTodoItem }

class function TTodoItem.Create(Verb: TTodoVerb; const Text: string): TTodoItem;
begin
  Result := Default(TTodoItem);
  Result.Verb := Verb;
  Result.Text := Text;
end;

class function TTodoItem.ForCommit(
  Verb: TTodoVerb;
  const Id: TOid;
  const Text: string
): TTodoItem;
begin
  Result := TTodoItem.Create(Verb, Text);
  Result.Id := Id;
end;

function TTodoItem.IsCommand: Boolean;
begin
  Result := Verb <> TTodoVerb.Comment;
end;

function TTodoItem.IsMelt: Boolean;
begin
  Result := (Verb = TTodoVerb.Squash) or (Verb = TTodoVerb.Fixup);
end;

function CountCommands(const Items: TArray<TTodoItem>): Integer;
begin
  Result := 0;
  for var Item in Items do
    if Item.IsCommand then
      Inc(Result);
end;

{ Reading and writing }

// Takes the first word off
function TakeWord(var Text: string): string;
begin
  Text := Text.TrimLeft;
  var Space := 0;
  while (Space < Length(Text)) and (Text[Space + 1] > ' ') do
    Inc(Space);
  Result := Text.Substring(0, Space);
  Text := Text.Substring(Space).TrimLeft;
end;

function ParseLine(const Repo: TRepo; const Line: string; out Error: string): TTodoItem;
begin
  Error := '';
  Result := TTodoItem.Create(TTodoVerb.Comment);
  Result.Line := Line;
  if (Line.Trim = '') or Line.TrimLeft.StartsWith('#') then
    Exit;
  var Rest := Line.Trim;
  var Name := TakeWord(Rest);
  Result.Verb := TTodoVerb.Invalid;
  for var Verb := TTodoVerb.Pick to TTodoVerb.Noop do
    if (Name = VerbNames[Verb]) or (Name = VerbLetters[Verb]) then
      Result.Verb := Verb;
  case Result.Verb of
    TTodoVerb.Invalid:
    begin
      Error := 'invalid command ''' + Name + '''';
      Exit;
    end;
    TTodoVerb.Break, TTodoVerb.Noop:
    begin
      if Rest <> '' then
        Error := Name + ' does not accept arguments: ''' + Rest + '''';
      Exit;
    end;
  end;
  if Rest = '' then
  begin
    Error := 'missing arguments for ' + VerbNames[Result.Verb];
    Exit;
  end;
  case Result.Verb of
    TTodoVerb.Exec, TTodoVerb.SetLabel, TTodoVerb.Reset, TTodoVerb.UpdateRef:
    begin
      Result.Text := Rest;
      Exit;
    end;
    TTodoVerb.Fixup, TTodoVerb.Merge:
      if Rest.StartsWith('-C') or Rest.StartsWith('-c') then
        Result.Flag := TakeWord(Rest);
  end;
  if (Result.Verb = TTodoVerb.Merge) and (Result.Flag = '') then
  begin
    Result.Text := Rest;
    Exit;
  end;
  var Given := TakeWord(Rest);
  if not TryResolveCommit(Repo, Given, Result.Id) then
  begin
    Error := 'could not parse ''' + Given + '''';
    Exit;
  end;
  Result.Text := Rest;
end;

function ParseTodo(const Repo: TRepo; const Text: string; out Errors: TArray<string>): TArray<
  TTodoItem
>;
begin
  Errors := [];
  var Items := TVec<TTodoItem>.Create;
  var Number := 0;
  for var Line in Chomp(Text).Split([NewLine]) do
  begin
    Inc(Number);
    var Error: string;
    var Item := ParseLine(Repo, Line.TrimRight([#13]), Error);
    if Error <> '' then
    begin
      Errors := Errors + [Error, 'invalid line ' + Number.ToString + ': ' + Line];
      Item.Verb := TTodoVerb.Invalid;
      Item.Line := Line;
    end;
    Items.Add(Item);
  end;
  Result := Items.ToArray;
end;

function FormatTodo(
  const Repo: TRepo;
  const Items: TArray<TTodoItem>;
  ShortIds, Letters: Boolean
): string;
begin
  var Lines := TByteBuilder.Create;
  for var Item in Items do
  begin
    if (Item.Verb = TTodoVerb.Comment) or (Item.Verb = TTodoVerb.Invalid) then
    begin
      Lines.AddLine(Item.Line);
      Continue;
    end;
    var Line := VerbNames[Item.Verb];
    if Letters then
      Line := VerbLetters[Item.Verb];
    if Item.Flag <> '' then
      Line := Line + ' ' + Item.Flag;
    if not Item.Id.IsZero then
      if ShortIds then
        Line := Line + ' ' + Repo.Objects.Abbreviate(Item.Id)
      else
        Line := Line + ' ' + Item.Id.ToHex;
    if Item.Text <> '' then
      Line := Line + ' ' + Item.Text;
    Lines.AddLine(Line);
  end;
  Result := TextOf(Lines.ToBytes);
end;

function TodoHelp(const Range: string; Strict: Boolean): string;
begin
  Result := NewLine;
  if Range <> '' then
    Result := Result + '# Rebase ' + Range + NewLine;
  Result := Result + '#'#10'# Commands:'#10'# p, pick <commit> = use commit'#10 +
      '# r, reword <commit> = use commit, but edit the commit message'#10 +
      '# e, edit <commit> = use commit, but stop for amending'#10 +
      '# s, squash <commit> = use commit, but meld into previous commit'#10 +
      '# f, fixup [-C | -c] <commit> = like "squash" but keep only the previous'#10 +
      '#                    commit''s log message, unless -C is used, in which case'#10 +
      '#                    keep only this commit''s message; -c is same as -C but'#10 +
      '#                    opens the editor'#10 +
      '# x, exec <command> = run command (the rest of the line) using shell'#10 +
      '# b, break = stop here (continue rebase later with ''git rebase --continue'')'#10 +
      '# d, drop <commit> = remove commit'#10 +
      '# l, label <label> = label current HEAD with a name'#10 +
      '# t, reset <label> = reset HEAD to a label'#10 +
      '# m, merge [-C <commit> | -c <commit>] <label> [# <oneline>]'#10 +
      '#         create a merge commit using the original merge commit''s'#10 +
      '#         message (or the oneline, if no original merge commit was'#10 +
      '#         specified); use -c <commit> to reword the commit message'#10 +
      '# u, update-ref <ref> = track a placeholder for the <ref> to be updated'#10 +
      '#                       to this position in the new commits. The <ref> is'#10 +
      '#                       updated at the end of the rebase'#10'#'#10 +
      '# These lines can be re-ordered; they are executed from top to bottom.'#10'#'#10;
  if Strict then
    Result := Result + '# Do not remove any line. Use ''drop'' explicitly to remove a commit.'#10
  else
    Result := Result + '# If you remove a line here THAT COMMIT WILL BE LOST.'#10;
  Result := Result + '#'#10;
  if Range <> '' then
    Result := Result + '# However, if you remove everything, the rebase will be aborted.'#10'#'#10
  else
    Result := Result + '# You are editing the todo file of an ongoing interactive rebase.'#10 +
        '# To continue rebase after editing, run:'#10'#     git rebase --continue'#10'#'#10;
end;

{ Making the list }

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

function IsEmptyCommit(const Repo: TRepo; const Commit: TCommit): Boolean;
begin
  var Before := EmptyTree;
  if Length(Commit.Parents) > 0 then
    Before := Repo.Objects.ReadCommit(Commit.Parents[0]).Tree;
  Result := Commit.Tree = Before;
end;

type
  TTodoMaker = class(TRefObject)
  private
    FRepo: TRepo;
    FOptions: TTodoOptions;
    FItems: TVec<TTodoItem>;
    FBranches: TDictionary<TOid, string>;
    // The labels of the commits, and which ones are taken
    FLabels: TDictionary<TOid, string>;
    FTaken: THashSet<string>;
    // Commits that are left out
    FDropped: THashSet<TOid>;
    procedure LoadBranches;
    procedure AddRefs(const Id: TOid);
    procedure AddPick(const Commit: TCommit);
    function FreeLabel(const Wanted: string): string;
    procedure MakeWithMerges(
      const Commits: TArray<TCommit>;
      const Upstream, Head: TOid
    );
    procedure Squash;
    procedure AddExecs;
  public
    constructor Create(const Repo: TRepo; const Options: TTodoOptions);
    destructor Destroy; override;
    function Make(const Upstream, Head: TOid): TArray<TTodoItem>;
  end;

constructor TTodoMaker.Create(const Repo: TRepo; const Options: TTodoOptions);
begin
  inherited Create;
  FRepo := Repo;
  FOptions := Options;
  FItems := TVec<TTodoItem>.Create;
  FBranches := TDictionary<TOid, string>.Create;
  FLabels := TDictionary<TOid, string>.Create;
  FTaken := THashSet<string>.Create;
  FDropped := THashSet<TOid>.Create;
end;

destructor TTodoMaker.Destroy;
begin
  FBranches.Free;
  FLabels.Free;
  FTaken.Free;
  FDropped.Free;
  inherited Destroy;
end;

procedure TTodoMaker.LoadBranches;
begin
  for var Item in FRepo.Refs.List('refs/heads/') do
  begin
    if Item.Name = FOptions.CurrentBranch then
      Continue;
    var Known := '';
    if FBranches.TryGetValue(Item.Id, Known) then
      Known := Known + NewLine;
    FBranches.AddOrSetValue(Item.Id, Known + Item.Name);
  end;
end;

// The branches at a commit move with it
procedure TTodoMaker.AddRefs(const Id: TOid);
begin
  var Names: string;
  if not FBranches.TryGetValue(Id, Names) then
    Exit;
  for var Name in Names.Split([NewLine]) do
  begin
    FItems.Add(TTodoItem.Create(TTodoVerb.UpdateRef, Name));
    FItems.Add(TTodoItem.Create(TTodoVerb.Comment));
  end;
end;

// The subject as the user wants it to be in the list
function SubjectOf(const Repo: TRepo; const Commit: TCommit): string;
begin
  var Format := Repo.Config.Get('rebase.instructionformat');
  if Format = '' then
    Exit(Commit.Subject);
  Result := FirstLine(
    TCommitFormat.Create(Repo, 'tformat:' + Format, True, False, False).Show(Commit)
  );
end;

procedure TTodoMaker.AddPick(const Commit: TCommit);
begin
  var Text := SubjectOf(FRepo, Commit);
  if IsEmptyCommit(FRepo, Commit) then
    Text := (Text + ' # empty').TrimLeft;
  FItems.Add(TTodoItem.ForCommit(TTodoVerb.Pick, Commit.Id, Text));
  AddRefs(Commit.Id);
end;

function TTodoMaker.FreeLabel(const Wanted: string): string;
begin
  // What cannot be in the name of a reference becomes `-`
  var Name := '';
  for var C in Wanted do
    if (C > #127) or (C >= '0') and (C <= '9') or (C >= 'A') and (C <= 'Z') or
        (C >= 'a') and (C <= 'z') then
      Name := Name + C
    else if (Name <> '') and not Name.EndsWith('-') then
      Name := Name + '-';
  if Name = '' then
    Name := 'rev';
  Result := Name;
  var Number := 2;
  while not FTaken.Add(Result.ToLower) do
  begin
    Result := Name + '-' + Number.ToString;
    Inc(Number);
  end;
end;

// The branch that a merge says it has merged
function MergedName(const Subject: string): string;
begin
  Result := Subject;
  if Subject.StartsWith('Merge ') then
  begin
    var Open := Subject.IndexOf('''');
    if Open >= 0 then
    begin
      var Close := Subject.IndexOf('''', Open + 1);
      if Close > Open then
        Exit(Subject.Substring(Open + 1, Close - Open - 1));
    end;
    var From := Subject.IndexOf(' from ');
    if Subject.StartsWith('Merge pull request ') and (From > 0) then
      Exit(Subject.Substring(From + 6));
  end;
end;

procedure TTodoMaker.MakeWithMerges(
  const Commits: TArray<TCommit>;
  const Upstream, Head: TOid
);
begin
  var Mine := TDictionary<TOid, TCommit>.Create;
  var Seen := THashSet<TOid>.Create;
  var Lines := TVec<TVec<TCommit>>.Create;
  var Bases: TArray<TOid> := [];
  if not Upstream.IsZero then
    Bases := MergeBases(FRepo.Objects, Upstream, Head);
  try
    FTaken.Add('onto');
    for var Commit in Commits do
      Mine.Add(Commit.Id, Commit);
    for var Id in Bases do
      FLabels.AddOrSetValue(Id, 'onto');
    // The tips of the merged branches, then the one of the whole
    var Tips := TVec<TOid>.Create;
    for var Commit in Commits do
      if Length(Commit.Parents) > 1 then
        for var I := 1 to High(Commit.Parents) do
        begin
          var Parent := Commit.Parents[I];
          if not Mine.ContainsKey(Parent) or FLabels.ContainsKey(Parent) then
            Continue;
          FLabels.Add(Parent, FreeLabel(MergedName(Commit.Subject)));
          Tips.Add(Parent);
        end;
    Tips.Add(Head);
    for var Tip in Tips.ToArray do
    begin
      var Line := TVec<TCommit>.Create;
      var Id := Tip;
      while Mine.ContainsKey(Id) and Seen.Add(Id) do
      begin
        Line.Add(Mine[Id]);
        Id := Mine[Id].FirstParent;
      end;
      if Line.Count = 0 then
        Continue;
      if Mine.ContainsKey(Id) and not FLabels.ContainsKey(Id) then
        FLabels.Add(Id, FreeLabel('branch-point'));
      Lines.Add(Line);
    end;

    FItems.Add(TTodoItem.Create(TTodoVerb.SetLabel, 'onto'));
    for var Line in Lines.ToArray do
    begin
      FItems.Add(TTodoItem.Create(TTodoVerb.Comment));
      var Start := Line.Last.FirstParent;
      var Name: string;
      if Start.IsZero then
        Name := '[new root]'
      else if FLabels.TryGetValue(Start, Name) then
      begin
        if Name <> 'onto' then
          Name := Name + ' # ' + SubjectOf(FRepo, FRepo.Objects.ReadCommit(Start));
      end
      else if FOptions.Cousins then
        Name := 'onto'
      else
        Name := FRepo.Objects.Abbreviate(Start) + ' # ' +
            SubjectOf(FRepo, FRepo.Objects.ReadCommit(Start));
      var Branch: string;
      if FLabels.TryGetValue(Line[0].Id, Branch) then
      begin
        var Title := TTodoItem.Create(TTodoVerb.Comment);
        Title.Line := '# Branch ' + Branch;
        FItems.Add(Title);
      end;
      FItems.Add(TTodoItem.Create(TTodoVerb.Reset, Name));
      for var I := Line.Count - 1 downto 0 do
      begin
        var Commit := Line[I];
        if Length(Commit.Parents) > 1 then
        begin
          var Text := '';
          for var P := 1 to High(Commit.Parents) do
          begin
            var Label_: string;
            if not FLabels.TryGetValue(Commit.Parents[P], Label_) then
              Label_ := Commit.Parents[P].ToHex;
            Text := Text + Label_ + ' ';
          end;
          var Item := TTodoItem.ForCommit(
            TTodoVerb.Merge,
            Commit.Id,
            Text + '# ' + SubjectOf(FRepo, Commit)
          );
          Item.Flag := '-C';
          FItems.Add(Item);
          AddRefs(Commit.Id);
        end
        else if not FDropped.Contains(Commit.Id) then
          AddPick(Commit);
        var Mark: string;
        if FLabels.TryGetValue(Commit.Id, Mark) then
          FItems.Add(TTodoItem.Create(TTodoVerb.SetLabel, Mark));
      end;
    end;
  finally
    Mine.Free;
    Seen.Free;
  end;
end;

// Moves `fixup! x`, `squash! x` and `amend! x` behind the commit with the subject x
procedure TTodoMaker.Squash;
begin
  var Items := FItems.ToArray;
  // For each item the ones that go behind it
  var Followers: TArray<TArray<Integer>>;
  SetLength(Followers, Length(Items));
  var Moved: TArray<Boolean>;
  SetLength(Moved, Length(Items));
  // The item whose followers an item is one of
  var Owner: TArray<Integer>;
  SetLength(Owner, Length(Items));
  var Subjects: TArray<string>;
  SetLength(Subjects, Length(Items));
  for var I := 0 to High(Items) do
  begin
    Owner[I] := I;
    if Items[I].Verb <> TTodoVerb.Pick then
      Continue;
    var Subject := FRepo.Objects.ReadCommit(Items[I].Id).Subject;
    Subjects[I] := Subject;
    var Verb := TTodoVerb.Pick;
    var Flag := '';
    if Subject.StartsWith('fixup! ') then
      Verb := TTodoVerb.Fixup
    else if Subject.StartsWith('squash! ') then
      Verb := TTodoVerb.Squash
    else if Subject.StartsWith('amend! ') then
    begin
      Verb := TTodoVerb.Fixup;
      Flag := '-C';
    end
    else
      Continue;
    var Wanted := Subject;
    while Wanted.StartsWith('fixup! ') or Wanted.StartsWith('squash! ') or
        Wanted.StartsWith('amend! ') do
      Wanted := Wanted.Substring(Wanted.IndexOf('! ') + 2).TrimLeft;
    var Found := -1;
    for var J := 0 to I - 1 do
      if (Found < 0) and (Items[J].Verb = TTodoVerb.Pick) and (Subjects[J] = Wanted) then
        Found := J;
    if (Found < 0) and not Wanted.Contains(' ') then
    begin
      var Id: TOid;
      if TryResolveCommit(FRepo, Wanted, Id) then
        for var J := 0 to I - 1 do
          if (Found < 0) and (Items[J].Verb = TTodoVerb.Pick) and (Items[J].Id = Id) then
            Found := J;
    end;
    for var J := 0 to I - 1 do
      if (Found < 0) and (Items[J].Verb = TTodoVerb.Pick) and
          Subjects[J].StartsWith(Wanted) then
        Found := J;
    if Found < 0 then
      Continue;
    Found := Owner[Found];
    Owner[I] := Found;
    Followers[Found] := Followers[Found] + [I];
    Moved[I] := True;
    Items[I].Verb := Verb;
    Items[I].Flag := Flag;
  end;
  FItems.Clear;
  for var I := 0 to High(Items) do
  begin
    if Moved[I] then
      Continue;
    FItems.Add(Items[I]);
    for var J in Followers[I] do
      FItems.Add(Items[J]);
  end;
end;

// The commands of --exec go behind each commit that is made
procedure TTodoMaker.AddExecs;
begin
  var Items := FItems.ToArray;
  FItems.Clear;
  for var I := 0 to High(Items) do
  begin
    FItems.Add(Items[I]);
    if not (Items[I].Verb in
        [TTodoVerb.Pick, TTodoVerb.Fixup, TTodoVerb.Squash, TTodoVerb.Merge]) or
        (I < High(Items)) and Items[I + 1].IsMelt then
      Continue;
    for var Command in FOptions.Execs do
      FItems.Add(TTodoItem.Create(TTodoVerb.Exec, Command));
  end;
end;

function TTodoMaker.Make(const Upstream, Head: TOid): TArray<TTodoItem>;
begin
  if FOptions.UpdateRefs then
    LoadBranches;
  var Walk := Default(TWalkOptions);
  Walk.Order := TWalkOrder.Topological;
  Walk.Reversed := True;
  var Hidden: TArray<TOid> := [];
  if not Upstream.IsZero then
    Hidden := [Upstream];
  if not FOptions.Restrict.IsZero then
    Hidden := Hidden + [FOptions.Restrict];
  var Commits := TVec<TCommit>.Create;
  var Known := THashSet<string>.Create;
  var HasSkipped := False;
  try
    if FOptions.DropKnown and not Upstream.IsZero then
      for var Commit in WalkCommits(FRepo.Objects, [Upstream], [Head], Walk) do
        if Length(Commit.Parents) < 2 then
          Known.Add(PatchId(FRepo, Commit));
    for var Commit in WalkCommits(FRepo.Objects, [Head], Hidden, Walk) do
    begin
      if Length(Commit.Parents) > 1 then
      begin
        if FOptions.Merges then
          Commits.Add(Commit);
        Continue;
      end;
      if not FOptions.KeepEmpty and IsEmptyCommit(FRepo, Commit) then
        FDropped.Add(Commit.Id)
      else if (Known.Count > 0) and Known.Contains(PatchId(FRepo, Commit)) then
      begin
        Note('warning: skipped previously applied commit ' + FRepo.Objects.Abbreviate(Commit.Id));
        HasSkipped := True;
        FDropped.Add(Commit.Id);
      end;
      // Merges may have to know where it was
      if not FOptions.Merges and FDropped.Contains(Commit.Id) then
        Continue;
      Commits.Add(Commit);
    end;
  finally
    Known.Free;
  end;
  if HasSkipped and FRepo.Config.GetBool('advice.skippedcherrypicks', True) then
    Note(
      'hint: use --reapply-cherry-picks to include skipped commits'#10 +
          'hint: Disable this message with "git config advice.skippedCherryPicks false"'
    );
  if FOptions.Merges and (Commits.Count > FDropped.Count) then
    MakeWithMerges(Commits.ToArray, Upstream, Head)
  else
    for var Commit in Commits.ToArray do
      if not FDropped.Contains(Commit.Id) then
        AddPick(Commit);
  if FOptions.AutoSquash then
    Squash;
  if Length(FOptions.Execs) > 0 then
    AddExecs;
  Result := FItems.ToArray;
end;

function MakeTodo(
  const Repo: TRepo;
  const Upstream, Head: TOid;
  const Options: TTodoOptions
): TArray<TTodoItem>;
begin
  Result := TTodoMaker.Create(Repo, Options).Make(Upstream, Head);
end;

end.
