unit Pit.NotesRewrite;

// Takes the notes of a commit over to the one that has replaced it (git-notes, `notes.rewriteRef`).

interface

uses
  Pit.Oid,
  Pit.Repo;

// Command is `amend`, `rebase` or another name in `notes.rewrite.COMMAND`. Does nothing unless the
// settings name references. Message is the one of the commits with the notes.
// Author is the one of these commits, or empty for the usual one.
procedure RewriteNotes(
  const Repo: TRepo;
  const Command, Message: string;
  const OldIds, NewIds: TArray<TOid>;
  const Author: string = ''
);
// Both notes with an empty line in between
function JoinNotes(const Old, New: string): string;
// The lines of both, each one once and in order
function SortNotes(const Old, New: string): string;

implementation

uses
  Pit.Base,
  Pit.NotesStore,
  Pit.Objects,
  Pit.Output,
  Pit.Pack,
  Pit.Wild,
  System.Generics.Collections,
  System.SysUtils;

function JoinNotes(const Old, New: string): string;
begin
  if Old = '' then
    Exit(New);
  if New = '' then
    Exit(Old);
  Result := Old;
  if not Result.EndsWith(NewLine) then
    Result := Result + NewLine;
  Result := Result + NewLine + New;
end;

function SortNotes(const Old, New: string): string;
begin
  var Lines: TArray<string> := [];
  for var Line in (Old + NewLine + New).Split([NewLine]) do
    if (Line <> '') and not TArray.Contains<string>(Lines, Line) then
      Lines := Lines + [Line];
  TArray.Sort<string>(Lines);
  Result := string.Join(NewLine, Lines);
  if Result <> '' then
    Result := Result + NewLine;
end;

// The references with the notes to take over
function RefsToRewrite(const Repo: TRepo): TArray<string>;
begin
  var Patterns: TArray<string> := [];
  if EnvVar('GIT_NOTES_REWRITE_REF') <> '' then
    Patterns := EnvVar('GIT_NOTES_REWRITE_REF').Split([':'])
  else
    Patterns := Repo.Config.GetAll('notes.rewriteref');
  Result := [];
  for var Pattern in Patterns do
  begin
    if Pattern = '' then
      Continue;
    if not Pattern.StartsWith('refs/notes/') then
    begin
      Note('warning: Refusing to rewrite notes in ' + Pattern + ' (outside of refs/notes/)');
      Continue;
    end;
    var Names: TArray<string> := [];
    if HasWildcards(Pattern) then
    begin
      for var Item in Repo.Refs.List('refs/notes/') do
        if WildMatch(Pattern, Item.Name, False) then
          Names := Names + [Item.Name];
    end
    else if Repo.Refs.Exists(Pattern) then
      Names := [Pattern]
    else
      Note('warning: notes ref ' + Pattern + ' is invalid');
    for var Name in Names do
      if not TArray.Contains<string>(Result, Name) then
        Result := Result + [Name];
  end;
end;

procedure RewriteNotes(
  const Repo: TRepo;
  const Command, Message: string;
  const OldIds, NewIds: TArray<TOid>;
  const Author: string
);
begin
  if not Repo.Config.GetBool('notes.rewrite.' + Command, True) then
    Exit;
  var Mode := EnvVar('GIT_NOTES_REWRITE_MODE');
  var Source := 'GIT_NOTES_REWRITE_MODE';
  if Mode = '' then
  begin
    Mode := Repo.Config.Get('notes.rewritemode', 'concatenate');
    Source := 'notes.rewriteMode';
  end;
  case Mode of
    'overwrite', 'ignore', 'concatenate', 'cat_sort_uniq': ;
  else
    Note('error: Bad ' + Source + ' value: ''' + Mode + '''');
    Mode := 'concatenate';
  end;
  for var Ref in RefsToRewrite(Repo) do
  begin
    var Notes := TNotes.Create(Repo, Ref);
    var HasNotes := False;
    for var I := 0 to High(OldIds) do
    begin
      var Item: TOid;
      if not Notes.TryGet(OldIds[I], Item) then
        Continue;
      // git stores a commit in any case
      HasNotes := True;
      var Old: TOid;
      if Notes.TryGet(NewIds[I], Old) then
      begin
        if (Mode = 'ignore') or (Old = Item) and (Mode <> 'cat_sort_uniq') then
          Continue;
        if Mode <> 'overwrite' then
        begin
          var Text := '';
          var OldText := TextOf(Repo.Objects.ReadBlob(Old));
          var NewText := TextOf(Repo.Objects.ReadBlob(Item));
          if Mode = 'concatenate' then
            Text := JoinNotes(OldText, NewText)
          else
            Text := SortNotes(OldText, NewText);
          Item := Repo.Objects.Write(TObjectKind.Blob, BytesOf(Text));
        end;
      end;
      Notes.Put(NewIds[I], Item);
    end;
    if HasNotes then
      Notes.Save(Message, Author);
  end;
end;

end.
