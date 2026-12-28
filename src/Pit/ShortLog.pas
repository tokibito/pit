unit Pit.ShortLog;

// The subjects of commits by author (git-shortlog).

interface

uses
  Pit.Base,
  Pit.Objects,
  Pit.Repo,
  Pit.RevArgs,
  System.Generics.Collections;

type
  TShortLogOptions = record
    // Only the numbers
    Summary: Boolean;
    // The most commits first
    ByNumber: Boolean;
    WithEmail: Boolean;
    Wraps: Boolean;
    Width, FirstIndent, NextIndent: Integer;
  end;

  // Commits in groups with names
  TShortLog = class(TRefObject)
  private
    FGroups: TDictionary<string, TVec<string>>;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Add(const Group, Subject: string);
    // Before the others of the group, for commits from new to old
    procedure Insert(const Group, Subject: string);
    function Text(const Options: TShortLogOptions): string;
  end;

// A subject without `[PATCH ...]`
function CleanLogSubject(const Subject: string): string;
// Columns a text takes on the screen
function DisplayWidth(const Text: string): Integer;
// Breaks the text at spaces into lines of the width, with the indents before the first line and
// before the others
function WrapText(const Text: string; Width, FirstIndent, NextIndent: Integer): string;

procedure RegisterShortLog;

implementation

uses
  Pit.Command,
  Pit.CommitPatch,
  Pit.Format,
  Pit.History,
  Pit.Input,
  Pit.MailMap,
  Pit.Oid,
  Pit.Output,
  Pit.PathSpec,
  Pit.TrailerText,
  System.Math,
  System.SysUtils;

constructor TShortLog.Create;
begin
  inherited Create;
  FGroups := TDictionary<string, TVec<string>>.Create;
end;

destructor TShortLog.Destroy;
begin
  FGroups.Free;
  inherited Destroy;
end;

procedure TShortLog.Add(const Group, Subject: string);
begin
  var Items: TVec<string>;
  if not FGroups.TryGetValue(Group, Items) then
  begin
    Items := TVec<string>.Create;
    FGroups.Add(Group, Items);
  end;
  Items.Add(Subject);
end;

procedure TShortLog.Insert(const Group, Subject: string);
begin
  Add(Group, Subject);
  var Items := FGroups[Group];
  for var I := Items.Count - 1 downto 1 do
    Items[I] := Items[I - 1];
  Items[0] := Subject;
end;

function CleanLogSubject(const Subject: string): string;
begin
  Result := Subject.Trim;
  if Result.StartsWith('[PATCH') then
  begin
    var Close := Result.IndexOf(']');
    if Close >= 0 then
      Result := Result.Substring(Close + 1).TrimLeft;
  end;
end;

function DisplayWidth(const Text: string): Integer;
begin
  Result := 0;
  for var C in Text do
    if (C >= #$1100) and
        ((C <= #$115F) or (C >= #$2E80) and (C <= #$A4CF) or
        (C >= #$AC00) and (C <= #$D7A3) or (C >= #$F900) and (C <= #$FAFF) or
        (C >= #$FE30) and (C <= #$FE6F) or (C >= #$FF00) and (C <= #$FF60) or
        (C >= #$FFE0) and (C <= #$FFE6)) then
      Inc(Result, 2)
    else
      Inc(Result);
end;

function WrapText(const Text: string; Width, FirstIndent, NextIndent: Integer): string;
begin
  Result := StringOfChar(' ', FirstIndent);
  if Width <= 0 then
    Exit(Result + Text);
  var Column := FirstIndent;
  var IsFirst := True;
  for var Word in Text.Split([' ']) do
  begin
    var Size := DisplayWidth(Word);
    if IsFirst then
    begin
      if Column + Size > Width then
      begin
        Result := Result.TrimRight([' ']) + NewLine + StringOfChar(' ', NextIndent);
        Column := NextIndent;
      end;
    end
    else if Column + 1 + Size > Width then
    begin
      Result := Result + NewLine + StringOfChar(' ', NextIndent);
      Column := NextIndent;
    end
    else
    begin
      Result := Result + ' ';
      Inc(Column);
    end;
    Result := Result + Word;
    Inc(Column, Size);
    IsFirst := False;
  end;
end;

function TShortLog.Text(const Options: TShortLogOptions): string;
begin
  var Names := FGroups.Keys.ToArray;
  TArray.Sort<string>(Names);
  if Options.ByNumber then
  begin
    var Keys: TArray<string> := [];
    for var I := 0 to High(Names) do
      Keys := Keys + [PadNumber(MaxInt - FGroups[Names[I]].Count, 10) + PadNumber(I, 10)];
    TArray.Sort<string>(Keys);
    var Sorted: TArray<string> := [];
    for var Key in Keys do
      Sorted := Sorted + [Names[StrToInt(Key.Substring(10))]];
    Names := Sorted;
  end;
  var Target := TStringBuilder.Create;
  try
    for var Name in Names do
    begin
      var Items := FGroups[Name];
      if Options.Summary then
      begin
        Target.Append(Items.Count.ToString.PadLeft(6) + #9 + Name + NewLine);
        Continue;
      end;
      Target.Append(Name + ' (' + Items.Count.ToString + '):' + NewLine);
      for var I := 0 to Items.Count - 1 do
        if Options.Wraps then
          Target.Append(
            WrapText(Items[I], Options.Width, Options.FirstIndent, Options.NextIndent) + NewLine
          )
        else
          Target.Append('      ' + Items[I] + NewLine);
      Target.Append(NewLine);
    end;
    Result := Target.ToString;
  finally
    Target.Free;
  end;
end;

// Reads the output of `git log`
procedure ReadLog(
  const Log: TShortLog;
  const Map: TMailMap;
  const Options: TShortLogOptions;
  ByCommitter: Boolean
);
begin
  var Lines := InputLines;
  var Words: TArray<string> := ['Author: ', 'author '];
  if ByCommitter then
    Words := ['Commit: ', 'committer '];
  var Found := TVec<TArray<string>>.Create;
  var I := 0;
  while I <= High(Lines) do
  begin
    var Line := Lines[I];
    Inc(I);
    var Ident := '';
    for var Word in Words do
      if Line.StartsWith(Word) then
        Ident := Line.Substring(Length(Word));
    if Ident = '' then
      Continue;
    var Name: string;
    var Email: string;
    var Time: Int64;
    var Zone: string;
    SplitIdent(Ident, Name, Email, Time, Zone);
    if Map <> nil then
      Map.Map(Name, Email);
    if Options.WithEmail then
      Name := Name + ' <' + Email + '>';
    // The headers go on up to an empty line, and the subject is the first line after it
    while (I <= High(Lines)) and (Lines[I] <> '') do
      Inc(I);
    while (I <= High(Lines)) and (Lines[I] = '') do
      Inc(I);
    var Subject := '';
    if (I <= High(Lines)) and Lines[I].StartsWith('    ') then
      Subject := Lines[I];
    Found.Add([Name, CleanLogSubject(Subject)]);
  end;
  // The log has the newest commit first
  for var J := Found.Count - 1 downto 0 do
    Log.Add(Found[J][0], Found[J][1]);
end;

function RunShortLog(const Context: TContext): Integer;
const
  DefaultWidth = 76;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'c|committer n|numbered s|summary e|email w=? group= format= pretty= all branches tags ' +
        'merges no-merges first-parent max-count= # since= until='
  );
  for var Name in ['since', 'until'] do
    if Args.Has(Name) then
      raise EPit.CreateError('unknown option `' + Name + '''', 129);
  var Options := Default(TShortLogOptions);
  Options.Summary := Args.Has('summary');
  Options.ByNumber := Args.Has('numbered');
  Options.WithEmail := Args.Has('email');
  if Args.Has('w') then
  begin
    Options.Wraps := True;
    Options.Width := DefaultWidth;
    Options.FirstIndent := 6;
    Options.NextIndent := 9;
    var Parts := Args.Get('w').Split([',']);
    if Parts[0] <> '' then
      Options.Width := StrToInt(Parts[0]);
    if Length(Parts) > 1 then
      Options.FirstIndent := StrToInt(Parts[1]);
    if Length(Parts) > 2 then
      Options.NextIndent := StrToInt(Parts[2]);
    if (Options.Width > 0) and
        ((Options.FirstIndent >= Options.Width) or (Options.NextIndent >= Options.Width)) then
      raise EPit.CreateError('wrap width is too small', 129);
  end;
  var Groups := Args.GetAll('group');
  if Args.Has('committer') then
    Groups := Groups + ['committer'];
  if Length(Groups) = 0 then
    Groups := ['author'];

  var Repo: TRepo := nil;
  var Log := TShortLog.Create;
  if (Length(Args.All) = 0) and not Args.HasDashes and
      not (Args.Has('all') or Args.Has('branches') or Args.Has('tags')) then
  begin
    // It also works without a repository
    var Map: TMailMap := nil;
    try
      Map := TMailMap.Create(Context.Repo);
    except
      on EPit do
        Map := nil;
    end;
    ReadLog(Log, Map, Options, Groups[0] = 'committer');
    Emit(Log.Text(Options));
    Exit(0);
  end;
  Repo := Context.Repo;
  var Map := TMailMap.Create(Repo);
  var Names: TArray<string>;
  var Paths: TArray<string>;
  SplitArguments(Repo, Args, Names, Paths);
  for var Item in Repo.Refs.List do
    if Args.Has('all') or Args.Has('branches') and Item.Name.StartsWith('refs/heads/') or
        Args.Has('tags') and Item.Name.StartsWith('refs/tags/') then
      Names := Names + [Item.Id.ToHex];
  if Length(Names) = 0 then
    Names := ['HEAD'];
  var Revisions := RevisionsOf(Repo, Names);
  var Walk := Default(TWalkOptions);
  Walk.FirstParent := Args.Has('first-parent');
  Walk.MaxCount := Args.GetInt('max-count', Args.GetInt('#', -1));
  var Touches := TouchesPaths(Repo, TPathSpec.Create(Repo, Paths));
  Walk.Filter :=
      function(Commit: TCommit): Boolean
      begin
        Result := not (Args.Has('no-merges') and (Length(Commit.Parents) > 1)) and
            not (Args.Has('merges') and (Length(Commit.Parents) < 2)) and
            (not Assigned(Touches) or Touches(Commit));
      end;
  var Format: TCommitFormat := nil;
  if Args.Has('format') or Args.Has('pretty') then
    Format := TCommitFormat.Create(
      Repo,
      'format:' +
          Args.Get('format', Args.Get('pretty'))
              .Replace('tformat:', '')
              .Replace(
                'format:',
                ''
              ),
      True,
      False,
      False
    );
  var NameOf: TFunc<string, string> :=
      function(Ident: string): string
      begin
        var Name: string;
        var Email: string;
        var Time: Int64;
        var Zone: string;
        SplitIdent(Ident, Name, Email, Time, Zone);
        Map.Map(Name, Email);
        Result := Name;
        if Options.WithEmail then
          Result := Name + ' <' + Email + '>';
      end;
  // The oldest commits first
  var Commits := WalkCommits(Repo.Objects, Revisions.Shown, Revisions.Hidden, Walk);
  for var I := High(Commits) downto 0 do
  begin
    var Commit := Commits[I];
    var Subject := '';
    if Format <> nil then
      Subject := Format.Show(Commit)
    else
      Subject := CleanLogSubject(Commit.Subject);
    // A commit counts once for each name
    var Seen: TArray<string> := [];
    var Use: TProc<string> :=
        procedure(Name: string)
        begin
          if TArray.Contains<string>(Seen, Name) then
            Exit;
          Seen := Seen + [Name];
          Log.Add(Name, Subject);
        end;
    for var Group in Groups do
      if Group = 'author' then
        Use(NameOf(Commit.Author))
      else if Group = 'committer' then
        Use(NameOf(Commit.Committer))
      else if Group.StartsWith('trailer:') then
      begin
        for var Trailer in TrailersOf(Commit.Message) do
          if Trailer.Name.ToLower = Group.Substring(8).ToLower then
            if Trailer.Value.Contains('<') and Trailer.Value.Contains('>') then
              Use(NameOf(Trailer.Value))
            else
              Use(Trailer.Value);
      end
      else if Group.StartsWith('format:') or Group.Contains('%') then
      begin
        var Template := Group;
        if not Template.StartsWith('format:') then
          Template := 'format:' + Template;
        Use(TCommitFormat.Create(Repo, Template, True, False, False).Show(Commit));
      end
      else
        raise EPit.CreateError('unknown group type: ' + Group, 129);
  end;
  Emit(Log.Text(Options));
  Result := 0;
end;

procedure RegisterShortLog;
begin
  RegisterCommand('shortlog', 'Show the subjects of commits by author', RunShortLog);
end;

end.
