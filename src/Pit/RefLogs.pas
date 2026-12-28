unit Pit.RefLogs;

// Takes entries out of the logs of references (git-reflog).

interface

uses
  Pit.Command,
  Pit.Refs,
  Pit.Repo,
  System.SysUtils;

type
  TExpiry = record
    // Entries before these times go, seconds since 1970. High(Int64) for all of them
    Total, Unreachable: Int64;
    DryRun, Verbose: Boolean;
    // The old value of an entry becomes the new one of the entry before
    Rewrite: Boolean;
    // The reference gets the value of the last entry that is left
    UpdateRef: Boolean;
  end;

// The time of `now`, `never`, `2.weeks.ago`, `yesterday` or a date. False when it is none
function TryParseAge(const Text: string; out Seconds: Int64): Boolean;
// The limits of the settings for a reference, or 90 and 30 days
function DefaultExpiry(const Repo: TRepo; const RefName: string): TExpiry;
// Refs are the ones of a work tree
procedure ExpireLog(
  const Repo: TRepo;
  const Refs: TRefStore;
  const RefName: string;
  const Limits: TExpiry
);
// `reflog expire`, `reflog delete` and `reflog exists`
function RunLogVerb(
  const Context: TContext;
  const Verb: string;
  const Arguments: TArray<string>
): Integer;

implementation

uses
  Pit.Base,
  Pit.Dates,
  Pit.History,
  Pit.Objects,
  Pit.Oid,
  Pit.Output,
  Pit.Pack,
  Pit.Revisions,
  Pit.Wild,
  Puy.Time,
  System.Generics.Collections;

function TryParseAge(const Text: string; out Seconds: Int64): Boolean;
begin
  Result := True;
  var Now := TInstant.Now.ToUnixSeconds;
  Seconds := 0;
  var Clean := Text.Trim.ToLower;
  case Clean of
    'now', 'all': Seconds := High(Int64);
    'never', 'false': Seconds := 0;
    'yesterday': Seconds := Now - 86400;
    'today': Seconds := Now;
  else
    var Words: TArray<string> := [];
    for var Word in Clean.Replace('.', ' ').Split([' ']) do
      if (Word <> '') and (Word <> 'ago') then
        Words := Words + [Word];
    var Total: Int64 := 0;
    var IsAge := (Length(Words) >= 2) and (Length(Words) mod 2 = 0);
    for var I := 0 to Length(Words) div 2 - 1 do
    begin
      var Count: Int64;
      if not Int64.TryParse(Words[2 * I], Count) then
      begin
        IsAge := False;
        Break;
      end;
      case Words[2 * I + 1].TrimRight(['s']) of
        'second': ;
        'minute': Count := Count * 60;
        'hour': Count := Count * 3600;
        'day': Count := Count * 86400;
        'week': Count := Count * 7 * 86400;
        'fortnight': Count := Count * 14 * 86400;
        'month': Count := Count * 30 * 86400;
        'year': Count := Count * 365 * 86400;
      else
        IsAge := False;
      end;
      Inc(Total, Count);
    end;
    if IsAge then
    begin
      Seconds := Now - Total;
      Exit;
    end;
    try
      Seconds := Int64.Parse(ParseDate(Text).Split([' '])[0]);
    except
      on EPit do
        Result := False;
    end;
  end;
end;

function DefaultExpiry(const Repo: TRepo; const RefName: string): TExpiry;
const
  Day = 86400;
begin
  Result := Default(TExpiry);
  var Now := TInstant.Now.ToUnixSeconds;
  Result.Total := Now - 90 * Day;
  Result.Unreachable := Now - 30 * Day;
  var Seconds: Int64;
  var Use: TFunc<string, Int64, Int64> :=
      function(Key: string; Old: Int64): Int64
      begin
        Result := Old;
        var Text: string;
        if not Repo.Config.TryGet(Key, Text) then
          Exit;
        // A bare number is one of days
        if IsDigits(Text) and (Length(Text) < 6) then
          Text := Text + '.days';
        if not TryParseAge(Text, Result) then
          raise EPit.CreateFmt('bad config value ''%s'' for ''%s''', [Text, Key]);
      end;
  Result.Total := Use('gc.reflogexpire', Result.Total);
  Result.Unreachable := Use('gc.reflogexpireunreachable', Result.Unreachable);
  for var Pattern in Repo.Config.Subsections('gc') do
    if WildMatch(Pattern, RefName, False) then
    begin
      // What such a section leaves out never goes
      Result.Total := Use('gc.' + Pattern + '.reflogexpire', 0);
      Result.Unreachable := Use('gc.' + Pattern + '.reflogexpireunreachable', 0);
    end;
end;

// Writes the entries that are left. Kept are their positions
procedure SaveKept(
  const Refs: TRefStore;
  const RefName: string;
  const Entries, Kept: TArray<TReflogEntry>;
  const Limits: TExpiry
);
begin
  if Limits.DryRun or (Length(Kept) = Length(Entries)) then
    Exit;
  var New := Copy(Kept, 0, Length(Kept));
  if Limits.Rewrite then
    for var I := 0 to High(New) do
      if I = 0 then
        New[I].OldId := TOid.Zero
      else
        New[I].OldId := New[I - 1].NewId;
  Refs.RewriteLog(RefName, Entries, New);
  if Limits.UpdateRef and (Length(New) > 0) and not New[High(New)].NewId.IsZero and
      (Refs.SymbolicTarget(RefName) = '') then
    Refs.SetDirect(RefName, New[High(New)].NewId);
end;

procedure ExpireLog(
  const Repo: TRepo;
  const Refs: TRefStore;
  const RefName: string;
  const Limits: TExpiry
);
begin
  var Entries := Refs.ReadLog(RefName);
  var Kept := TVec<TReflogEntry>.Create;
  var Reached: THashSet<TOid> := nil;
  var IsReached: TFunc<TOid, Boolean> :=
      function(Id: TOid): Boolean
      begin
        var Commit: TOid;
        Result := Id.IsZero or
            Repo.Objects.TryPeel(Id, TObjectKind.Commit, Commit) and Reached.Contains(Commit);
      end;
  try
    for var Entry in Entries do
    begin
      var Who: string;
      var Email: string;
      var Time: Int64;
      var Zone: string;
      SplitIdent(Entry.Who, Who, Email, Time, Zone);
      var IsOld := Time < Limits.Total;
      if not IsOld and (Time < Limits.Unreachable) then
      begin
        if Reached = nil then
        begin
          // What the log of HEAD has can be on any branch
          var Tips: TArray<TOid> := [];
          var Tip: TOid;
          if RefName = 'HEAD' then
          begin
            for var Item in Refs.List do
              if Repo.Objects.TryPeel(Item.Id, TObjectKind.Commit, Tip) then
                Tips := Tips + [Tip];
            if Refs.TryRead('HEAD', Tip) then
              Tips := Tips + [Tip];
          end
          else if Refs.TryRead(RefName, Tip) and
              Repo.Objects.TryPeel(Tip, TObjectKind.Commit, Tip) then
            Tips := [Tip];
          Reached := Reachable(Repo.Objects, Tips);
        end;
        IsOld := not IsReached(Entry.OldId) or not IsReached(Entry.NewId);
      end;
      if Limits.Verbose then
        if not IsOld then
          EmitLine('keep ' + Entry.Message)
        else if Limits.DryRun then
          EmitLine('would prune ' + Entry.Message)
        else
          EmitLine('prune ' + Entry.Message);
      if not IsOld then
        Kept.Add(Entry);
    end;
  finally
    Reached.Free;
  end;
  SaveKept(Refs, RefName, Entries, Kept.ToArray, Limits);
end;

function RunLogVerb(
  const Context: TContext;
  const Verb: string;
  const Arguments: TArray<string>
): Integer;
begin
  Result := 0;
  var Repo := Context.Repo;
  if Verb = 'exists' then
  begin
    var Args := TArgs.Create(Arguments, '');
    if Length(Args.All) <> 1 then
      raise EPit.CreateError('usage: pit reflog exists <ref>', 129);
    if not IsValidRefName(Args.All[0]) and (Args.All[0] <> 'HEAD') then
      raise EPit.CreateFmt('invalid ref format: %s', [Args.All[0]]);
    Exit(Ord(not Repo.Refs.HasLog(Args.All[0])));
  end;
  if Verb = 'expire' then
  begin
    var Args := TArgs.Create(
      Arguments,
      'dry-run verbose rewrite updateref expire= expire-unreachable= all single-worktree'
    );
    var Names := Args.All;
    if Args.Has('all') then
    begin
      Names := ['HEAD'];
      for var Item in Repo.Refs.List do
        Names := Names + [Item.Name];
    end;
    for var Name in Names do
    begin
      var Full := FullRefName(Repo, Name);
      if (Full = '') or not Repo.Refs.HasLog(Full) then
      begin
        if Args.Has('all') then
          Continue;
        Note('error: ' + Name + ' points nowhere!');
        Result := 255;
        Continue;
      end;
      var Limits := DefaultExpiry(Repo, Full);
      Limits.DryRun := Args.Has('dry-run');
      Limits.Verbose := Args.Has('verbose');
      Limits.Rewrite := Args.Has('rewrite');
      Limits.UpdateRef := Args.Has('updateref');
      if Args.Has('expire') and not TryParseAge(Args.Get('expire'), Limits.Total) then
        raise EPit.CreateFmt(
          'invalid timestamp ''%s'' given to ''--expire''',
          [Args.Get('expire')]
        );
      if Args.Has('expire-unreachable') and
          not TryParseAge(Args.Get('expire-unreachable'), Limits.Unreachable) then
        raise EPit.CreateFmt(
          'invalid timestamp ''%s'' given to ''--expire-unreachable''',
          [Args.Get('expire-unreachable')]
        );
      ExpireLog(Repo, Repo.Refs, Full, Limits);
    end;
    Exit;
  end;
  var Args := TArgs.Create(Arguments, 'dry-run verbose rewrite updateref');
  if Length(Args.All) = 0 then
    raise EPit.CreateError('no reflog specified to delete', 255);
  for var Name in Args.All do
  begin
    var Open := Name.IndexOf('@{');
    if (Open < 0) or not Name.EndsWith('}') then
    begin
      Note('error: not a reflog: ' + Name);
      Result := 255;
      Continue;
    end;
    var Full := 'HEAD';
    if Open > 0 then
      Full := FullRefName(Repo, Name.Substring(0, Open));
    if (Full = '') or not Repo.Refs.HasLog(Full) then
    begin
      Note('error: no reflog for ''' + Name + '''');
      Result := 255;
      Continue;
    end;
    var Limits := Default(TExpiry);
    Limits.DryRun := Args.Has('dry-run');
    Limits.Rewrite := Args.Has('rewrite');
    Limits.UpdateRef := Args.Has('updateref');
    var Entries := Repo.Refs.ReadLog(Full);
    var Selector := Name.Substring(Open + 2, Length(Name) - Open - 3);
    var Number: Integer;
    var IsNumber := TryStrToInt(Selector, Number);
    var Before: Int64 := 0;
    if not IsNumber and not TryParseAge(Selector, Before) then
    begin
      Note('error: no reflog for ''' + Name + '''');
      Result := 255;
      Continue;
    end;
    var Kept: TArray<TReflogEntry> := [];
    for var I := 0 to High(Entries) do
    begin
      var Who: string;
      var Email: string;
      var Time: Int64;
      var Zone: string;
      SplitIdent(Entries[I].Who, Who, Email, Time, Zone);
      // A time stands for all entries up to it
      var IsGone := IsNumber and (High(Entries) - I = Number) or not IsNumber and (Time < Before);
      if Args.Has('verbose') then
        if not IsGone then
          EmitLine('keep ' + Entries[I].Message)
        else if Limits.DryRun then
          EmitLine('would prune ' + Entries[I].Message)
        else
          EmitLine('prune ' + Entries[I].Message);
      if not IsGone then
        Kept := Kept + [Entries[I]];
    end;
    SaveKept(Repo.Refs, Full, Entries, Kept, Limits);
  end;
end;

end.
