unit Pit.Patch;

// Shows changes: patches, statistics and lists of names (git-diff, "GENERATING PATCH TEXT").

interface

uses
  Pit.Base,
  Pit.Changes,
  Pit.Repo,
  System.SysUtils;

type
  TShowOptions = record
    Patch: Boolean;
    Stat: Boolean;
    ShortStat: Boolean;
    NumStat: Boolean;
    Summary: Boolean;
    NameOnly: Boolean;
    NameStatus: Boolean;
    Raw: Boolean;
    Context: Integer;
    FullIndex: Boolean;
    // Show nothing
    Quiet: Boolean;
    // Show the contents as they are and not what the programs of the attributes make of them
    NoTextConv: Boolean;
    // Let the programs of the attributes and of GIT_EXTERNAL_DIFF show the differences
    ExternalDiff: Boolean;
    // Percent; 0 looks for no renames
    RenameScore: Integer;
    // How submodules are shown: short, log or diff
    Submodule: string;
    // Before the paths in patches
    OldPrefix, NewPrefix: string;
    class function Default: TShowOptions; static;
    function HasAny: Boolean;
  end;

procedure ShowChanges(
  const Repo: TRepo;
  const Changes: TArray<TChange>;
  const Options: TShowOptions;
  const ReadNew: TContentReader = nil;
  // Shows the patch of an unmerged path
  const Combined: TProc<TChange> = nil
);

type
  TSubmoduleViewer = procedure(
    const Repo: TRepo;
    const Change: TChange;
    const Options: TShowOptions
  );

var
  // Shows a submodule as log or diff. Set by the unit that knows submodules
  ShowSubmodule: TSubmoduleViewer;

// `create mode`, `rename` and so on, as commit and merge show them
procedure ShowSummary(const Changes: TArray<TChange>);

// `a/{b => c}/d`
function RenameText(const OldPath, NewPath: string): string;

implementation

uses
  Pit.Diff,
  Pit.Drivers,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  System.Math;

class function TShowOptions.Default: TShowOptions;
begin
  Result := System.Default(TShowOptions);
  Result.Context := 3;
  Result.RenameScore := DefaultRenameScore;
  Result.Submodule := 'short';
  Result.OldPrefix := 'a/';
  Result.NewPrefix := 'b/';
end;

function TShowOptions.HasAny: Boolean;
begin
  Result := Patch or Stat or ShortStat or NumStat or Summary or NameOnly or NameStatus or Raw or
      Quiet;
end;

type
  TContents = record
    Old, New: TBytes;
    Driver: TDiffDriver;
    Total: Integer;
    // The new version is a file of the work tree
    IsFile: Boolean;
  end;

function SubmoduleText(const Id: TOid; IsDirty: Boolean = False): TBytes;
begin
  if Id.IsZero then
    Exit([]);
  var Text := 'Subproject commit ' + Id.ToHex;
  if IsDirty then
    Text := Text + '-dirty';
  Result := BytesOf(Text + NewLine);
end;

function LoadContents(
  const Repo: TRepo;
  const Change: TChange;
  const ReadNew: TContentReader
): TContents;
begin
  Result := Default(TContents);
  Result.Driver := DiffDriverOf(Repo, Change.Path);
  if Change.OldMode = ModeSubmodule then
    Result.Old := SubmoduleText(Change.OldId)
  else if (Change.OldMode <> 0) and not Change.OldId.IsZero then
    Result.Old := Repo.Objects.ReadBlob(Change.OldId);
  if Change.NewMode = ModeSubmodule then
    Result.New := SubmoduleText(Change.NewId, (Change.Dirt and not DirtCommits) <> 0)
  else if Change.NewMode <> 0 then
    if Assigned(ReadNew) then
    begin
      Result.New := ReadNew(Change);
      Result.IsFile := True;
    end
    else if not Change.NewId.IsZero then
      Result.New := Repo.Objects.ReadBlob(Change.NewId);
end;

// A name in the lines `---` and `+++`: a tab follows one with spaces
function SideName(const Prefix, Path: string): string;
begin
  Result := QuotePath(Prefix + Path);
  if Path.Contains(' ') then
    Result := Result + #9;
end;

procedure ShowOnePatch(
  const Repo: TRepo;
  const Change: TChange;
  const Contents: TContents;
  const Options: TShowOptions
);
begin
  if Change.Status = 'U' then
  begin
    EmitLine('* Unmerged path ' + QuotePath(Change.Path));
    Exit;
  end;
  var External := '';
  if Options.ExternalDiff then
    External := Contents.Driver.Command;
  if Options.ExternalDiff and (External = '') then
    External := EnvVar('GIT_EXTERNAL_DIFF');
  if Options.ExternalDiff and (External = '') then
    External := Repo.Config.Get('diff.external');
  if External <> '' then
  begin
    var NewId := Change.NewId;
    if Contents.IsFile then
      NewId := TOid.Zero;
    RunExternalDiff(
      Repo,
      External,
      Change.Path,
      Contents.Old,
      Contents.New,
      Change.OldId,
      NewId,
      Change.OldMode,
      Change.NewMode,
      Contents.Total
    );
    Exit;
  end;
  // A program that fails ends the command before the header
  var Old := Contents.Old;
  var New := Contents.New;
  var IsConverted := not Options.NoTextConv and (Contents.Driver.TextConv <> '') and
      (Change.OldMode <> ModeLink) and (Change.NewMode <> ModeLink);
  if IsConverted and (Change.OldId <> Change.NewId) then
  begin
    if Change.OldMode <> 0 then
      Old := ConvertToText(Repo, Contents.Driver, Old, Change.OldId);
    if Change.NewMode <> 0 then
      New := ConvertToText(Repo, Contents.Driver, New, Change.NewId);
  end;
  EmitLine(
    'diff --git ' + QuotePath(Options.OldPrefix + Change.OldPath) + ' ' +
        QuotePath(Options.NewPrefix + Change.Path)
  );
  if Change.OldMode = 0 then
    EmitLine('new file mode ' + IntToOctal(Change.NewMode))
  else if Change.NewMode = 0 then
    EmitLine('deleted file mode ' + IntToOctal(Change.OldMode))
  else if Change.OldMode <> Change.NewMode then
  begin
    EmitLine('old mode ' + IntToOctal(Change.OldMode));
    EmitLine('new mode ' + IntToOctal(Change.NewMode));
  end;
  if Change.Status = 'R' then
  begin
    EmitLine('similarity index ' + Change.Score.ToString + '%');
    EmitLine('rename from ' + QuotePath(Change.OldPath));
    EmitLine('rename to ' + QuotePath(Change.Path));
  end;
  var IsDirtyOnly := Change.OldId = Change.NewId;
  if IsDirtyOnly and ((Change.Dirt = 0) or (Change.NewMode <> ModeSubmodule)) then
    Exit;
  var OldName := '';
  var NewName := '';
  if Options.FullIndex then
  begin
    OldName := Change.OldId.ToHex;
    NewName := Change.NewId.ToHex;
  end
  else
  begin
    OldName := Repo.Objects.Abbreviate(Change.OldId);
    NewName := Repo.Objects.Abbreviate(Change.NewId);
  end;
  var Line := 'index ' + OldName + '..' + NewName;
  if Change.OldMode = Change.NewMode then
    Line := Line + ' ' + IntToOctal(Change.NewMode);
  if not IsDirtyOnly then
    EmitLine(Line);
  var OldSide := '/dev/null';
  if Change.OldMode <> 0 then
    OldSide := SideName(Options.OldPrefix, Change.OldPath);
  var NewSide := '/dev/null';
  if Change.NewMode <> 0 then
    NewSide := SideName(Options.NewPrefix, Change.Path);
  if not IsConverted and (Contents.Driver.IsBinary(Old) or Contents.Driver.IsBinary(New)) then
  begin
    EmitLine('Binary files ' + OldSide.TrimRight + ' and ' + NewSide.TrimRight + ' differ');
    Exit;
  end;
  var Diff := CompareTexts(Old, New);
  if Length(Diff.Hunks) = 0 then
    Exit;
  Diff.FindHeading := Contents.Driver.Heading;
  EmitLine('--- ' + OldSide);
  EmitLine('+++ ' + NewSide);
  var Target := TByteBuilder.Create;
  WriteUnified(Target, Diff, Options.Context);
  EmitBytes(Target.ToBytes);
end;

procedure ShowPatch(
  const Repo: TRepo;
  const Change: TChange;
  const Contents: TContents;
  const Options: TShowOptions
);
begin
  if (Options.Submodule <> 'short') and (Change.Status <> 'U') and
      ((Change.OldMode = ModeSubmodule) or (Change.NewMode = ModeSubmodule)) and
      Assigned(ShowSubmodule) then
  begin
    ShowSubmodule(Repo, Change, Options);
    Exit;
  end;
  if Change.Status <> 'T' then
  begin
    ShowOnePatch(Repo, Change, Contents, Options);
    Exit;
  end;
  // A file that became a link is shown as deleted and made again
  var Old := Change;
  Old.Status := 'D';
  Old.NewMode := 0;
  Old.NewId := TOid.Zero;
  var OldContents := Contents;
  OldContents.New := [];
  ShowOnePatch(Repo, Old, OldContents, Options);
  var New := Change;
  New.Status := 'A';
  New.OldMode := 0;
  New.OldId := TOid.Zero;
  var NewContents := Contents;
  NewContents.Old := [];
  ShowOnePatch(Repo, New, NewContents, Options);
end;

function RenameText(const OldPath, NewPath: string): string;
begin
  if (QuotePath(OldPath) <> OldPath) or (QuotePath(NewPath) <> NewPath) then
    Exit(QuotePath(OldPath) + ' => ' + QuotePath(NewPath));
  // The directories that are the same at the start and at the end
  var Head := 0;
  for var I := 1 to Min(Length(OldPath), Length(NewPath)) do
  begin
    if OldPath[I] <> NewPath[I] then
      Break;
    if OldPath[I] = '/' then
      Head := I;
  end;
  var Tail := 0;
  var I := 0;
  // The slash that ends the common start may also begin the common end
  while (I < Length(OldPath) - Max(Head - 1, 0)) and (I < Length(NewPath) - Max(Head - 1, 0)) and
      (OldPath[Length(OldPath) - I] = NewPath[Length(NewPath) - I]) do
  begin
    Inc(I);
    if OldPath[Length(OldPath) - I + 1] = '/' then
      Tail := I;
  end;
  if Head + Tail = 0 then
    Exit(OldPath + ' => ' + NewPath);
  var OldMiddle := Copy(OldPath, Head + 1, Max(Length(OldPath) - Head - Tail, 0));
  var NewMiddle := Copy(NewPath, Head + 1, Max(Length(NewPath) - Head - Tail, 0));
  Result := Copy(NewPath, 1, Head) + '{' + OldMiddle + ' => ' + NewMiddle + '}' +
      Copy(NewPath, Length(NewPath) - Tail + 1, Tail);
end;

function NameText(const Change: TChange): string;
begin
  if Change.Status = 'R' then
    Exit(RenameText(Change.OldPath, Change.Path));
  Result := QuotePath(Change.Path);
end;

type
  TFileStat = record
    Name: string;
    Added, Deleted: Integer;
    Binary: Boolean;
    OldSize, NewSize: Integer;
    Unmerged: Boolean;
  end;

const
  StatWidth = 80;

function Scale(Value, Width, Highest: Integer): Integer;
begin
  if Value = 0 then
    Exit(0);
  Result := 1 + Integer(Int64(Value) * (Width - 1) div Highest);
end;

procedure ShowStat(const Stats: TArray<TFileStat>);
begin
  var NameWidth := 0;
  var Highest := 0;
  var NumberWidth := 1;
  var HasBinary := False;
  for var Item in Stats do
  begin
    NameWidth := Max(NameWidth, Length(Item.Name));
    if Item.Binary then
      HasBinary := True
    else
      Highest := Max(Highest, Item.Added + Item.Deleted);
  end;
  NumberWidth := Highest.ToString.Length;
  if HasBinary then
    NumberWidth := Max(NumberWidth, 3);
  // ` name | number graph`: the graph gets at least 3/8 of the line when there is not enough room
  var GraphWidth := Highest;
  if NameWidth + NumberWidth + 6 + GraphWidth > StatWidth then
  begin
    GraphWidth := Min(GraphWidth, Max(StatWidth * 3 div 8 - NumberWidth - 6, 6));
    if NameWidth > StatWidth - NumberWidth - 6 - GraphWidth then
      NameWidth := StatWidth - NumberWidth - 6 - GraphWidth
    else
      GraphWidth := Min(Highest, StatWidth - NumberWidth - 6 - NameWidth);
  end;
  for var Item in Stats do
  begin
    var Name := Item.Name;
    if Length(Name) > NameWidth then
    begin
      Name := Copy(Name, Length(Name) - (NameWidth - 3) + 1, NameWidth - 3);
      var Slash := Name.IndexOf('/');
      if Slash >= 0 then
        Name := Name.Substring(Slash);
      Name := '...' + Name;
    end;
    var Line := ' ' + Name.PadRight(NameWidth) + ' | ';
    if Item.Unmerged then
      Line := Line + 'Unmerged'
    else if Item.Binary then
      Line := Line + 'Bin'.PadLeft(NumberWidth) + ' ' + Item.OldSize.ToString + ' -> ' +
          Item.NewSize.ToString + ' bytes'
    else
    begin
      var Total := Item.Added + Item.Deleted;
      Line := Line + Total.ToString.PadLeft(NumberWidth);
      if Total > 0 then
      begin
        var Plus := Item.Added;
        var Minus := Item.Deleted;
        if Highest > GraphWidth then
        begin
          var Both := Scale(Total, GraphWidth, Highest);
          if (Both < 2) and (Plus > 0) and (Minus > 0) then
            Both := 2;
          if Plus < Minus then
          begin
            Plus := Scale(Plus, GraphWidth, Highest);
            Minus := Both - Plus;
          end
          else
          begin
            Minus := Scale(Minus, GraphWidth, Highest);
            Plus := Both - Minus;
          end;
        end;
        Line := Line + ' ' + StringOfChar('+', Plus) + StringOfChar('-', Minus);
      end;
    end;
    EmitLine(Line);
  end;
end;

procedure ShowTotals(const Stats: TArray<TFileStat>);
begin
  var Files := 0;
  var Added := 0;
  var Deleted := 0;
  for var Item in Stats do
  begin
    if Item.Unmerged then
      Continue;
    Inc(Files);
    Inc(Added, Item.Added);
    Inc(Deleted, Item.Deleted);
  end;
  if Length(Stats) = 0 then
    Exit;
  var Line := ' ' + Files.ToString + ' file';
  if Files <> 1 then
    Line := Line + 's';
  Line := Line + ' changed';
  if Files = 0 then
  begin
    EmitLine(Line);
    Exit;
  end;
  if (Added > 0) or (Deleted = 0) then
  begin
    Line := Line + ', ' + Added.ToString + ' insertion';
    if Added <> 1 then
      Line := Line + 's';
    Line := Line + '(+)';
  end;
  if (Deleted > 0) or (Added = 0) then
  begin
    Line := Line + ', ' + Deleted.ToString + ' deletion';
    if Deleted <> 1 then
      Line := Line + 's';
    Line := Line + '(-)';
  end;
  EmitLine(Line);
end;

procedure ShowSummary(const Changes: TArray<TChange>);
begin
  for var Change in Changes do
    case Change.Status of
      'A': EmitLine(' create mode ' + IntToOctal(Change.NewMode) + ' ' + QuotePath(Change.Path));
      'D': EmitLine(' delete mode ' + IntToOctal(Change.OldMode) + ' ' + QuotePath(Change.Path));
      'R':
      begin
        EmitLine(
          ' rename ' + RenameText(Change.OldPath, Change.Path) + ' (' + Change.Score.ToString + '%)'
        );
        if Change.OldMode <> Change.NewMode then
          EmitLine(
            ' mode change ' + IntToOctal(Change.OldMode) + ' => ' + IntToOctal(Change.NewMode)
          );
      end;
      'M', 'T':
        if Change.OldMode <> Change.NewMode then
          EmitLine(
            ' mode change ' + IntToOctal(Change.OldMode) + ' => ' + IntToOctal(Change.NewMode) +
                ' ' + QuotePath(Change.Path)
          );
    end;
end;

function StatusText(const Change: TChange): string;
begin
  Result := Change.Status;
  if Change.Status = 'R' then
    Result := Result + PadNumber(Change.Score, 3);
end;

procedure ShowNames(const Changes: TArray<TChange>; WithStatus: Boolean);
begin
  for var Change in Changes do
    if not WithStatus then
      EmitLine(QuotePath(Change.Path))
    else if Change.Status = 'R' then
      EmitLine(StatusText(Change) + #9 + QuotePath(Change.OldPath) + #9 + QuotePath(Change.Path))
    else
      EmitLine(StatusText(Change) + #9 + QuotePath(Change.Path));
end;

procedure ShowChanges(
  const Repo: TRepo;
  const Changes: TArray<TChange>;
  const Options: TShowOptions;
  const ReadNew: TContentReader;
  const Combined: TProc<TChange>
);
begin
  // These two leave out everything else
  if Options.NameOnly or Options.NameStatus then
  begin
    ShowNames(Changes, Options.NameStatus);
    Exit;
  end;
  var Loaded: TArray<TContents> := [];
  if Options.Patch or Options.Stat or Options.ShortStat or Options.NumStat then
  begin
    SetLength(Loaded, Length(Changes));
    PrefetchChanges(Repo.Objects, Changes, not Assigned(ReadNew));
    for var I := 0 to High(Changes) do
      if Changes[I].Status <> 'U' then
      begin
        Loaded[I] := LoadContents(Repo, Changes[I], ReadNew);
        Loaded[I].Total := Length(Changes);
      end;
  end;

  if Options.Raw then
  begin
    // A search for renames has read the new files
    var IsRead := False;
    if Options.RenameScore > 0 then
      for var Change in Changes do
        IsRead := IsRead or (Change.Status = 'D') or (Change.Status = 'R');
    for var Change in Changes do
    begin
      var NewId := Change.NewId;
      // The work tree has no names of objects, except where the contents had to be compared
      if Assigned(ReadNew) and (Change.OldId <> Change.NewId) and (Change.Status <> 'R') and
          not (IsRead and (Change.Status = 'A')) then
        NewId := TOid.Zero;
      var Line := ':' + IntToOctal(Change.OldMode).PadLeft(6, '0') + ' ' +
          IntToOctal(Change.NewMode).PadLeft(6, '0') + ' ' + Repo.Objects.Abbreviate(Change.OldId) +
          ' ' +
          Repo.Objects.Abbreviate(NewId) + ' ' + StatusText(Change);
      if Change.Status = 'R' then
        Line := Line + #9 + QuotePath(Change.OldPath);
      EmitLine(Line + #9 + QuotePath(Change.Path));
    end;
  end;

  if Options.NumStat or Options.Stat or Options.ShortStat then
  begin
    var Stats: TArray<TFileStat>;
    SetLength(Stats, Length(Changes));
    for var I := 0 to High(Changes) do
    begin
      Stats[I].Name := NameText(Changes[I]);
      Stats[I].Unmerged := Changes[I].Status = 'U';
      Stats[I].OldSize := Length(Loaded[I].Old);
      Stats[I].NewSize := Length(Loaded[I].New);
      Stats[I].Binary := Loaded[I].Driver.IsBinary(Loaded[I].Old) or
          Loaded[I].Driver.IsBinary(Loaded[I].New);
      if not Stats[I].Binary and (Changes[I].OldId <> Changes[I].NewId) then
      begin
        var Diff := CompareTexts(Loaded[I].Old, Loaded[I].New);
        Stats[I].Added := Diff.Added;
        Stats[I].Deleted := Diff.Deleted;
      end;
    end;
    if Options.NumStat then
      for var Item in Stats do
        if Item.Unmerged then
          EmitLine('0'#9'0'#9 + Item.Name)
        else if Item.Binary then
          EmitLine('-'#9'-'#9 + Item.Name)
        else
          EmitLine(Item.Added.ToString + #9 + Item.Deleted.ToString + #9 + Item.Name);
    if Options.Stat then
      ShowStat(Stats);
    if Options.Stat or Options.ShortStat then
      ShowTotals(Stats);
  end;

  if Options.Summary then
    ShowSummary(Changes);

  if Options.Patch then
  begin
    // After a list there is an empty line
    if (Options.Raw or Options.Stat or Options.ShortStat or Options.NumStat or Options.Summary) and
        (Length(Changes) > 0) then
      EmitLine('');
    for var I := 0 to High(Changes) do
      if not Assigned(Combined) then
        ShowPatch(Repo, Changes[I], Loaded[I], Options)
      else if Changes[I].Status = 'U' then
        Combined(Changes[I])
      else if (I = 0) or (Changes[I - 1].Status <> 'U') or
          (Changes[I - 1].Path <> Changes[I].Path) then
        // The patch of an unmerged path already has the difference to our version
        ShowPatch(Repo, Changes[I], Loaded[I], Options);
  end;
end;

end.
