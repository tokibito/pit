unit Pit.Misc;

// Small commands: version, var, check-ref-format, column, mktree, mktag, get-tar-commit-id and
// merge-tree.

interface

const
  PitVersion = '0.1.1';

procedure RegisterMisc;

implementation

uses
  Pit.Base,
  Pit.Command,
  Pit.Config,
  Pit.Files,
  Pit.History,
  Pit.Input,
  Pit.Merge,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.PatchText,
  Pit.Platform,
  Pit.Refs,
  Pit.Repo,
  Pit.Revisions,
  Puy.OS,
  System.Math,
  System.SysUtils;

function RunVersion(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'build-options');
  EmitLine('pit version ' + PitVersion);
  if Args.Has('build-options') then
  begin
    var Processor := 'other';
    case TOSVersion.Architecture of
      TOSVersion.TArchitecture.arIntelX64: Processor := 'x86_64';
      TOSVersion.TArchitecture.arARM64: Processor := 'aarch64';
    end;
    EmitLine('cpu: ' + Processor);
    EmitLine('no commit associated with this build');
    EmitLine('sizeof-long: 8');
    EmitLine('sizeof-size_t: 8');
    EmitLine('shell-path: ' + ShellProgram);
  end;
  Result := 0;
end;

function RunVar(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'l');
  var Repo: TRepo := nil;
  try
    Repo := Context.Repo;
  except
    on EPit do
      Repo := nil;
  end;
  if Repo = nil then
    raise EPit.Create('not a git repository (or any of the parent directories): .git');
  var Editor := EnvVar('GIT_EDITOR');
  if Editor = '' then
    Editor := Repo.Config.Get('core.editor', EnvVar('VISUAL'));
  if Editor = '' then
    Editor := EnvVar('EDITOR');
  if Editor = '' then
    Editor := 'vi';
  var Sequence := EnvVar('GIT_SEQUENCE_EDITOR');
  if Sequence = '' then
    Sequence := Repo.Config.Get('sequence.editor', Editor);
  var Pager := EnvVar('GIT_PAGER');
  if Pager = '' then
    Pager := Repo.Config.Get('core.pager', EnvVar('PAGER'));
  if Pager = '' then
    Pager := 'less';
  var Branch := Repo.Config.Get('init.defaultbranch', 'master');
  var GlobalFiles: TArray<string> := [];
  if EnvVar('GIT_CONFIG_GLOBAL') <> '' then
    GlobalFiles := [EnvVar('GIT_CONFIG_GLOBAL')]
  else
  begin
    var Home := EnvVar('XDG_CONFIG_HOME');
    if Home = '' then
      Home := JoinPath(HomeDirectory, '.config');
    GlobalFiles := [Home + '/git/config', JoinPath(HomeDirectory, '.gitconfig')];
  end;
  var ValueOf: TFunc<string, TArray<string>> :=
      function(Name: string): TArray<string>
      begin
        case Name of
          'GIT_COMMITTER_IDENT': Result := [Repo.CommitterIdent];
          'GIT_AUTHOR_IDENT': Result := [Repo.AuthorIdent];
          'GIT_EDITOR': Result := [Editor];
          'GIT_SEQUENCE_EDITOR': Result := [Sequence];
          'GIT_PAGER': Result := [Pager];
          'GIT_DEFAULT_BRANCH': Result := [Branch];
          'GIT_SHELL_PATH': Result := [ShellProgram];
          'GIT_ATTR_SYSTEM':
          begin
            Result := [ParentOf(SystemConfigPath) + '/gitattributes'];
            if EnvVar('GIT_ATTR_NOSYSTEM') <> '' then
              Result := [];
          end;
          'GIT_ATTR_GLOBAL':
            Result := [
              Repo.Config.Get(
                'core.attributesfile',
                JoinPath(HomeDirectory, '.config/git/attributes')
              )
            ];
          'GIT_CONFIG_SYSTEM':
          begin
            Result := [SystemConfigPath];
            if EnvVar('GIT_CONFIG_SYSTEM') <> '' then
              Result := [EnvVar('GIT_CONFIG_SYSTEM')];
            if EnvVar('GIT_CONFIG_NOSYSTEM') <> '' then
              Result := [];
          end;
          'GIT_CONFIG_GLOBAL': Result := GlobalFiles;
        else
          raise EPit.CreateError('usage: pit var (-l | <variable>)', 129);
        end;
      end;
  Result := 0;
  if Args.Has('l') then
  begin
    if Length(Args.All) > 0 then
      raise EPit.CreateError('usage: pit var (-l | <variable>)', 129);
    for var Entry in Repo.Config.Entries do
      if Entry.Bare then
        EmitLine(Entry.Key)
      else
        EmitLine(Entry.Key + '=' + Entry.Value);
    for var Name in [
      'GIT_COMMITTER_IDENT',
      'GIT_AUTHOR_IDENT',
      'GIT_EDITOR',
      'GIT_SEQUENCE_EDITOR',
      'GIT_PAGER',
      'GIT_DEFAULT_BRANCH',
      'GIT_SHELL_PATH',
      'GIT_ATTR_SYSTEM',
      'GIT_ATTR_GLOBAL',
      'GIT_CONFIG_SYSTEM',
      'GIT_CONFIG_GLOBAL'
    ] do
      for var Value in ValueOf(Name) do
        EmitLine(Name + '=' + Value);
    Exit;
  end;
  if Length(Args.All) <> 1 then
    raise EPit.CreateError('usage: pit var (-l | <variable>)', 129);
  var Values := ValueOf(Args.All[0]);
  if Length(Values) = 0 then
    Exit(1);
  for var Value in Values do
    EmitLine(Value);
end;

function RunCheckRefFormat(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'normalize|print branch allow-onelevel no-allow-onelevel refspec-pattern'
  );
  var Names := Args.All;
  if Length(Names) <> 1 then
    raise EPit.CreateError('usage: pit check-ref-format [--normalize] [<options>] <refname>', 129);
  var Name := Names[0];
  if Args.Has('branch') then
  begin
    if Name.StartsWith('@{-') and Name.EndsWith('}') then
    begin
      var Number: Integer;
      if TryStrToInt(Name.Substring(3, Length(Name) - 4), Number) then
      begin
        var Branch := PreviousBranch(Context.Repo, Number);
        if Branch <> '' then
          Name := Branch;
      end;
    end;
    if not IsValidRefName('refs/heads/' + Name) or Name.StartsWith('-') or (Name = 'HEAD') then
      raise EPit.CreateFmt('''%s'' is not a valid branch name', [Names[0]]);
    EmitLine(Name);
    Exit(0);
  end;
  if Args.Has('print') then
  begin
    while Name.StartsWith('/') do
      Name := Name.Substring(1);
    while Name.Contains('//') do
      Name := Name.Replace('//', '/');
  end;
  var Checked := Name;
  if Args.Has('refspec-pattern') then
  begin
    var Star := Checked.IndexOf('*');
    if Star >= 0 then
      Checked := Checked.Substring(0, Star) + 'x' + Checked.Substring(Star + 1);
  end;
  if not Args.Has('allow-onelevel') and not Checked.Contains('/') or
      not IsValidRefName(Checked) then
    Exit(1);
  if Args.Has('print') then
    EmitLine(Name);
  Result := 0;
end;

{ column }

// How wide a text is on the screen, without escape sequences
function ShownWidth(const Text: string): Integer;
begin
  Result := 0;
  var I := 1;
  while I <= Length(Text) do
  begin
    var C := Text[I];
    if (C = #27) and (I < Length(Text)) and (Text[I + 1] = '[') then
    begin
      Inc(I, 2);
      while (I <= Length(Text)) and not CharInSet(Text[I], ['A'..'Z', 'a'..'z']) do
        Inc(I);
    end
    else if (C >= #$1100) and
        ((C <= #$115F) or (C >= #$2E80) and (C <= #$A4CF) or
        (C >= #$AC00) and (C <= #$D7A3) or (C >= #$F900) and (C <= #$FAFF) or
        (C >= #$FE30) and (C <= #$FE6F) or (C >= #$FF00) and (C <= #$FF60)) then
      Inc(Result, 2)
    else
      Inc(Result);
    Inc(I);
  end;
end;

function RunColumn(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'command= mode=? raw-mode= width= indent= nl= padding='
  );
  var Items := InputLines;
  var Mode := Args.Get('mode');
  if Args.Has('command') then
  begin
    Mode := '';
    try
      Mode := Context.Repo.Config.Get(
        'column.' + Args.Get('command'),
        Context.Repo.Config.Get('column.ui')
      );
    except
      on EPit do
        Mode := '';
    end;
    if Mode = '' then
      Mode := 'never';
  end;
  var IsOn := Args.Has('mode') or Args.Has('command');
  var Layout := 'column';
  var IsDense := False;
  for var Part in Mode.Split([',', ' ']) do
    case Part of
      '', 'always': ;
      // The output of this command is no terminal as far as it knows
      'auto': IsOn := Args.Has('command') and False;
      'never': IsOn := False;
      'plain', 'column', 'row': Layout := Part;
      'dense': IsDense := True;
      'nodense': IsDense := False;
    else
      raise EPit.CreateError('unsupported option ''' + Part + '''', 129);
    end;
  var Indent := Args.Get('indent').Replace('\n', NewLine);
  var LineEnd := Args.Get('nl', NewLine).Replace('\n', NewLine);
  var Padding := Args.GetInt('padding', 1);
  if Padding < 0 then
    raise EPit.CreateFmt('%s must be non-negative', ['--padding']);
  // The last column of a terminal stays empty
  var Width := Args.GetInt('width', StrToIntDef(EnvVar('COLUMNS'), 80) - 1);
  Result := 0;
  if not IsOn or (Layout = 'plain') then
  begin
    for var Item in Items do
      if IsOn then
        Emit(Indent + Item + LineEnd)
      else
        EmitLine(Item);
    Exit;
  end;
  if Length(Items) = 0 then
    Exit;
  var Room := Width - Length(Indent);
  var Widths: TArray<Integer> := [];
  var Widest := 0;
  for var Item in Items do
  begin
    Widths := Widths + [ShownWidth(Item)];
    Widest := Max(Widest, Widths[High(Widths)]);
  end;
  var Count := Length(Items);
  var Columns := Max(Room div (Widest + Padding), 1);
  var Rows := (Count + Columns - 1) div Columns;
  var At: TFunc<Integer, Integer, Integer, Integer, Integer> :=
      function(Row, Column, AllRows, AllColumns: Integer): Integer
      begin
        if Layout = 'column' then
          Result := Column * AllRows + Row
        else
          Result := Row * AllColumns + Column;
      end;
  var ColumnWidths: TArray<Integer> := [];
  var Measure: TProc<Integer, Integer> :=
      procedure(AllRows, AllColumns: Integer)
      begin
        ColumnWidths := [];
        for var Column := 0 to AllColumns - 1 do
        begin
          var Highest := 0;
          for var Row := 0 to AllRows - 1 do
          begin
            var Index := At(Row, Column, AllRows, AllColumns);
            if Index < Count then
              Highest := Max(Highest, Widths[Index]);
          end;
          ColumnWidths := ColumnWidths + [Highest + Padding];
        end;
      end;
  if IsDense then
  begin
    // As few rows as there is room for
    while Rows > 1 do
    begin
      var LessRows := Rows - 1;
      var MoreColumns := (Count + LessRows - 1) div LessRows;
      Measure(LessRows, MoreColumns);
      var Total := 0;
      for var Value in ColumnWidths do
        Inc(Total, Value);
      if Total > Room then
        Break;
      Rows := LessRows;
      Columns := MoreColumns;
    end;
    Measure(Rows, Columns);
  end
  else
    for var I := 1 to Columns do
      ColumnWidths := ColumnWidths + [Widest + Padding];
  for var Row := 0 to Rows - 1 do
  begin
    var Line := '';
    for var Column := 0 to Columns - 1 do
    begin
      var Index := At(Row, Column, Rows, Columns);
      if Index >= Count then
        Continue;
      var Next := At(Row, Column + 1, Rows, Columns);
      Line := Line + Items[Index];
      // The last one of a row is not filled up
      if (Column < Columns - 1) and (Next < Count) then
        Line := Line + StringOfChar(' ', ColumnWidths[Column] - Widths[Index]);
    end;
    if Line <> '' then
      Emit(Indent + Line + LineEnd);
  end;
end;

{ mktree and mktag }

function RunMkTree(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'z missing batch');
  var Repo := Context.Repo;
  var Entries: TArray<TTreeEntry> := [];
  var Finish: TProc :=
      procedure
      begin
        SortTree(Entries);
        EmitLine(Repo.Objects.Write(TObjectKind.Tree, BuildTree(Entries)).ToHex);
        Entries := [];
      end;
  var Lines: TArray<string> := [];
  var Text := TextOf(ReadInput);
  var Stop: string := NewLine;
  if Args.Has('z') then
    Stop := #0;
  if Text.EndsWith(Stop) then
    Text := Copy(Text, 1, Length(Text) - 1);
  if Text <> '' then
    Lines := Text.Split([Stop]);
  Result := 0;
  for var Line in Lines do
  begin
    if Line = '' then
    begin
      if not Args.Has('batch') then
        raise EPit.Create('input format error: (blank line only valid in batch mode)');
      Finish();
      Continue;
    end;
    var Tab := Line.IndexOf(#9);
    var Words: TArray<string> := [];
    if Tab > 0 then
      Words := Line.Substring(0, Tab).Split([' ']);
    var Entry := Default(TTreeEntry);
    if (Length(Words) <> 3) or not TOid.TryParse(Words[2], Entry.Id) then
      raise EPit.CreateFmt('input format error: %s', [Line]);
    Entry.Mode := OctalToInt(Words[0]);
    Entry.Name := Line.Substring(Tab + 1);
    if Entry.Name.StartsWith('"') and not Args.Has('z') then
    begin
      var At := 1;
      Entry.Name := UnquoteName(Entry.Name, At);
    end;
    if Entry.Name.Contains('/') then
      raise EPit.CreateFmt('path %s contains slash', [Entry.Name]);
    var Wanted := 'blob';
    if Entry.IsTree then
      Wanted := 'tree'
    else if Entry.Mode = ModeSubmodule then
      Wanted := 'commit';
    if Wanted <> Words[1] then
      raise EPit.CreateFmt(
        'entry ''%s'' object type (%s) doesn''t match mode type (%s)',
        [Entry.Name, Words[1], Wanted]
      );
    if Entry.Mode <> ModeSubmodule then
    begin
      var Kind: TObjectKind;
      var Size: Integer;
      if Repo.Objects.TryHead(Entry.Id, Kind, Size) then
      begin
        if KindNames[Kind] <> Wanted then
          raise EPit.CreateFmt(
            'entry ''%s'' object %s is a %s but specified type was (%s)',
            [Entry.Name, Entry.Id.ToHex, KindNames[Kind], Wanted]
          );
      end
      else if not Args.Has('missing') then
        raise EPit.CreateFmt(
          'entry ''%s'' object %s is unavailable',
          [Entry.Name, Entry.Id.ToHex]
        );
    end;
    Entries := Entries + [Entry];
  end;
  if (Length(Entries) > 0) or not Args.Has('batch') then
    Finish();
end;

function RunMkTag(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'strict no-strict');
  var Repo := Context.Repo;
  var Data := ReadInput;
  var IsLenient := False;
  var Fail: TProc<string> :=
      procedure(Text: string)
      begin
        if IsLenient then
        begin
          Note('warning: tag input does not pass fsck: ' + Text);
          Exit;
        end;
        Note('error: tag input does not pass fsck: ' + Text);
        raise EPit.Create('tag on stdin did not pass our strict fsck check');
      end;
  var Lines := TextOf(Data).Split([NewLine]);
  var LineAt: TFunc<Integer, string> :=
      function(Index: Integer): string
      begin
        Result := '';
        if Index < Length(Lines) then
          Result := Lines[Index];
      end;
  var Target: TOid;
  if not LineAt(0).StartsWith('object ') then
    Fail('missingObject: invalid format - expected ''object'' line');
  if not TOid.TryParse(LineAt(0).Substring(7), Target) then
    Fail('badObjectSha1: invalid ''object'' line format - bad sha1');
  if not LineAt(1).StartsWith('type ') then
    Fail('missingTypeEntry: invalid format - expected ''type'' line');
  var Kind := KindFromName(LineAt(1).Substring(5));
  if Kind = TObjectKind.Unknown then
    Fail('badType: invalid ''type'' value');
  if not LineAt(2).StartsWith('tag ') then
    Fail('missingTagEntry: invalid format - expected ''tag'' line');
  if not Args.Has('no-strict') and not IsValidRefName('refs/tags/' + LineAt(2).Substring(4)) then
    Fail('badTagName: invalid ''tag'' name: ' + LineAt(2).Substring(4));
  if not LineAt(3).StartsWith('tagger ') then
  begin
    IsLenient := Args.Has('no-strict');
    Fail('missingTaggerEntry: invalid format - expected ''tagger'' line');
    IsLenient := False;
  end
  else
  begin
    var Ident := LineAt(3).Substring(7);
    var Close := Ident.LastIndexOf('>');
    var Parts: TArray<string> := [];
    if Close > 0 then
      Parts := Ident.Substring(Close + 1).Split([' ']);
    if Close <= 0 then
      Fail('missingEmail: invalid author/committer line - missing email');
    if Ident.StartsWith('<') then
      Fail('missingNameBeforeEmail: invalid author/committer line - missing space before email');
    if (Length(Parts) <> 3) or not IsDigits(Parts[1]) then
      Fail('badDate: invalid author/committer line - bad date');
    if (Length(Parts[2]) <> 5) or not CharInSet(Parts[2][1], ['+', '-']) then
      Fail('badTimezone: invalid author/committer line - bad time zone');
    if (Length(Lines) > 4) and (LineAt(4) <> '') and not Args.Has('no-strict') then
      Fail('extraHeaderEntry: invalid format - extra header(s) after ''tagger''');
  end;
  var Actual: TObjectKind;
  var Size: Integer;
  if not Repo.Objects.TryHead(Target, Actual, Size) then
    raise EPit.CreateFmt('could not read tagged object ''%s''', [Target.ToHex]);
  if Actual <> Kind then
    raise EPit.CreateFmt(
      'object ''%s'' tagged as ''%s'', but is a ''%s'' type',
      [Target.ToHex, KindNames[Kind], KindNames[Actual]]
    );
  EmitLine(Repo.Objects.Write(TObjectKind.Tag, Data).ToHex);
  Result := 0;
end;

// The name of the commit in the first header of an archive
function RunGetTarCommitId(const Context: TContext): Integer;
const
  BlockSize = 512;
begin
  TArgs.Create(Context.Arguments, '');
  var Data := ReadInput;
  if Length(Data) < 2 * BlockSize then
    raise EPit.CreateError('git get-tar-commit-id: EOF before reading tar header', 128);
  // A header for everything has the type g
  if Data[156] <> Ord('g') then
    Exit(1);
  var Text := TextOf(Data, BlockSize, BlockSize);
  var Start := Text.IndexOf(' comment=');
  if (Start < 0) or not IsDigits(Text.Substring(0, Start)) then
    Exit(1);
  var Rest := Text.Substring(Start + 9);
  var Stop := Rest.IndexOf(NewLine);
  if Stop < 0 then
    Exit(1);
  EmitLine(Rest.Substring(0, Stop));
  Result := 0;
end;

{ merge-tree }

// What a message of a merge is about, for programs: the paths, the kind and the message
function MessageFields(const Text: string): TArray<string>;
begin
  var Kind := '';
  var Paths: TArray<string> := [];
  // Takes the text between two others
  var Between: TFunc<string, string, string> :=
      function(Start, Stop: string): string
      begin
        var At := Text.IndexOf(Start);
        if At < 0 then
          Exit('');
        Result := Text.Substring(At + Length(Start));
        if Stop <> '' then
          Result := Result.Substring(0, (Result + Stop).IndexOf(Stop));
      end;
  var Line := Chomp(Text);
  if Line.StartsWith('Auto-merging ') then
  begin
    Kind := 'Auto-merging';
    Paths := [Line.Substring(13)];
  end
  else if Line.StartsWith('warning: Cannot merge binary files: ') then
  begin
    Kind := 'CONFLICT (binary)';
    Paths := [Between('files: ', ' (')];
  end
  else if Line.StartsWith('CONFLICT (') then
  begin
    var Name := Between('CONFLICT (', '): ');
    var Rest := Between('): ', '');
    Kind := 'CONFLICT (' + Name + ')';
    case Name of
      'content', 'add/add':
      begin
        Kind := 'CONFLICT (contents)';
        Paths := [Chomp(Between(' conflict in ', ''))];
      end;
      'rename/rename':
        if Rest.Contains(' and to ') then
          Paths := [
            Rest.Substring(0, Rest.IndexOf(' renamed to ')),
            Between(' renamed to ', ' in '),
            Between(' and to ', ' in ')
          ];
      'modify/delete': Paths := [Rest.Substring(0, Rest.IndexOf(' deleted in '))];
      'rename/delete':
        Paths := [
          Between(' renamed to ', ' in '),
          Rest.Substring(0, Rest.IndexOf(' renamed to '))
        ];
      'file location':
      begin
        Kind := 'CONFLICT (directory rename suggested)';
        var Old := Rest.Substring(0, Rest.IndexOf(' added in '));
        if Rest.Contains(' renamed to ') then
          Old := Rest.Substring(0, Rest.IndexOf(' renamed to '));
        Paths := [Chomp(Between('be moved to ', '')).TrimRight(['.']), Old];
      end;
    end;
  end;
  Result := [Length(Paths).ToString] + Paths + [Kind, Text];
end;

function RunMergeTree(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'write-tree trivial-merge messages no-messages name-only allow-unrelated-histories stdin ' +
        'merge-base= z X|strategy-option='
  );
  if Args.Has('trivial-merge') then
    raise EPit.CreateError('unknown option `trivial-merge''', 129);
  var Repo := Context.Repo;
  var Options := Default(TMergeOptions);
  for var Text in Args.GetAll('strategy-option') do
    case Text of
      'ours': Options.Favor := TFavor.Ours;
      'theirs': Options.Favor := TFavor.Theirs;
    else
      raise EPit.CreateFmt('unknown strategy option: -X%s', [Text]);
    end;
  if Repo.Config.Get('merge.conflictstyle') = 'diff3' then
    Options.Style := TConflictStyle.Diff3;
  var WithZeros := Args.Has('z') or Args.Has('stdin');
  var Stop: string := NewLine;
  if WithZeros then
    Stop := #0;
  // Returns whether there are no conflicts
  var MergeOne: TFunc<string, string, string, Boolean> :=
      function(BaseName, OursName, TheirsName: string): Boolean
      begin
        var Merged: TTreeMerge := nil;
        Options.Labels.Ours := OursName;
        Options.Labels.Theirs := TheirsName;
        if BaseName <> '' then
        begin
          var Base: TOid;
          if not TryResolve(Repo, BaseName, Base) then
            raise EPit.CreateFmt('could not parse as tree ''%s''', [BaseName]);
          Options.Labels.Base := Repo.Objects.Abbreviate(Base);
          Merged := MergeTrees(
            Repo.Objects,
            Repo.Objects.Peel(Base, TObjectKind.Tree),
            ResolveKind(Repo, OursName, TObjectKind.Tree),
            ResolveKind(Repo, TheirsName, TObjectKind.Tree),
            Options
          );
        end
        else
        begin
          var Ours: TOid;
          var Theirs: TOid;
          for var Name in [OursName, TheirsName] do
          begin
            var Id: TOid;
            if not TryResolveCommit(Repo, Name, Id) then
            begin
              Note('merge-tree: ' + Name + ' - not something we can merge');
              raise EPit.CreateSilent(1);
            end;
          end;
          Ours := ResolveCommit(Repo, OursName);
          Theirs := ResolveCommit(Repo, TheirsName);
          var Bases := MergeBases(Repo.Objects, Ours, Theirs);
          if (Length(Bases) = 0) and not Args.Has('allow-unrelated-histories') then
            raise EPit.Create('refusing to merge unrelated histories');
          Options.Labels.Base := 'merged common ancestors';
          if Length(Bases) = 1 then
            Options.Labels.Base := Repo.Objects.Abbreviate(Bases[0])
          else if Length(Bases) = 0 then
            Options.Labels.Base := 'empty tree';
          Merged := MergeCommits(Repo.Objects, Ours, Theirs, Options);
        end;
        Result := Merged.IsClean;
        if Args.Has('stdin') then
          Emit(Ord(Result).ToString + Stop);
        Emit(Merged.Tree.ToHex + Stop);
        if not Result then
        begin
          var Last := '';
          for var Entry in Merged.Stages do
          begin
            var Path := Entry.Path;
            if not WithZeros then
              Path := QuotePath(Path);
            if Args.Has('name-only') then
            begin
              if Entry.Path <> Last then
                Emit(Path + Stop);
              Last := Entry.Path;
            end
            else
              Emit(
                IntToOctal(Entry.Mode) + ' ' + Entry.Id.ToHex + ' ' + Entry.Stage.ToString + #9 +
                    Path + Stop
              );
          end;
        end;
        if Args.Has('messages') or not Args.Has('no-messages') and not Result then
        begin
          Emit(Stop);
          var Lines: TArray<string> := [];
          for var Text in Merged.Messages do
            for var Line in Chomp(Text).Split([NewLine]) do
              if Line.StartsWith('warning: Cannot merge binary') and (Length(Lines) > 0) then
                // Before the line about the merge
                Lines := Copy(Lines, 0, High(Lines)) + [Line + NewLine, Lines[High(Lines)]]
              else
                Lines := Lines + [Line + NewLine];
          for var Text in Lines do
            if WithZeros then
              for var Field in MessageFields(Text) do
                Emit(Field + Stop)
            else
              Emit(Text);
        end;
        if Args.Has('stdin') then
          Emit(Stop);
      end;
  Result := 0;
  if Args.Has('stdin') then
  begin
    if Args.Has('merge-base') then
      raise EPit.Create('options ''--merge-base'' and ''--stdin'' cannot be used together');
    for var Line in InputLines do
    begin
      var Words := Line.Trim.Split([' ']);
      if (Length(Words) = 4) and (Words[1] = '--') then
        MergeOne(Words[0], Words[2], Words[3])
      else if Length(Words) = 2 then
        MergeOne('', Words[0], Words[1])
      else
        raise EPit.CreateFmt('malformed input line: ''%s''.', [Line]);
    end;
    Exit;
  end;
  if Length(Args.All) <> 2 then
    raise EPit.CreateError(
      'usage: pit merge-tree [--write-tree] [<options>] <branch1> <branch2>',
      129
    );
  if not MergeOne(Args.Get('merge-base'), Args.All[0], Args.All[1]) then
    Result := 1;
end;

procedure RegisterMisc;
begin
  RegisterCommand('version', 'Show the version of pit', RunVersion);
  RegisterCommand('var', 'Show the values pit works with', RunVar);
  RegisterCommand(
    'check-ref-format',
    'Tell whether a name can be one of a reference',
    RunCheckRefFormat
  );
  RegisterCommand('column', 'Show a list in columns', RunColumn);
  RegisterCommand('mktree', 'Store a tree of a listing', RunMkTree);
  RegisterCommand('mktag', 'Store a tag of its text after checking it', RunMkTag);
  RegisterCommand('get-tar-commit-id', 'Find the commit an archive was made of', RunGetTarCommitId);
  RegisterCommand('merge-tree', 'Merge without files or an index', RunMergeTree);
end;

end.
