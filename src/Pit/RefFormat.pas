unit Pit.RefFormat;

// The formats of `for-each-ref`, `branch` and `tag` (git-for-each-ref, "FIELD NAMES").

interface

uses
  Pit.Base,
  Pit.Oid,
  Pit.Pack,
  Pit.Refs,
  Pit.Repo,
  System.SysUtils;

type
  TQuoting = (None, Shell, Perl, Python, Tcl);

  // A field of a reference as text, and as a number when it is one
  TFieldValue = record
    Text: string;
    IsNumber: Boolean;
    Number: Int64;
  end;

  TFormatPart = record
    // Between the parentheses, or literal text
    IsField: Boolean;
    Text: string;
  end;

  TRefFormat = class(TRefObject)
  private
    FRepo: TRepo;
    FParts: TArray<TFormatPart>;
    FQuoting: TQuoting;
    // Of the reference that was read last
    FObjectId: TOid;
    FObject: TRawObject;
    procedure Load(const Id: TOid);
    function HeaderOf(const Name: string): string;
    function PersonField(const Name, Role, Part, Option: string): TFieldValue;
    function ContentsField(const Name, Option: string): string;
    function NameField(const Full, Option: string): string;
    function TrackField(const Item: TRef; IsPush: Boolean; const Option: string): string;
  public
    constructor Create(
      const ARepo: TRepo;
      const Template: string;
      AQuoting: TQuoting = TQuoting.None
    );
    // Raises for a field there is none of
    function FieldOf(const Item: TRef; const Field: string): TFieldValue;
    function Render(const Item: TRef): string;
  end;

// Orders `v1.10` after `v1.9`
function CompareVersions(const A, B: string): Integer;
// A date in the style of `--date=`
function FormatDateAs(const Seconds: Int64; const Zone, Style: string): string;

implementation

uses
  Pit.Dates,
  Pit.Describe,
  Pit.Files,
  Pit.History,
  Pit.MailMap,
  Pit.Objects,
  Pit.Output,
  Pit.Revisions,
  Pit.ShortLog,
  Pit.Trailers,
  Puy.Time,
  System.Generics.Collections,
  System.Math;

function CompareVersions(const A, B: string): Integer;
begin
  var I := 1;
  var J := 1;
  while (I <= Length(A)) and (J <= Length(B)) do
  begin
    if CharInSet(A[I], ['0'..'9']) and CharInSet(B[J], ['0'..'9']) then
    begin
      var X := I;
      while (I <= Length(A)) and CharInSet(A[I], ['0'..'9']) do
        Inc(I);
      var Y := J;
      while (J <= Length(B)) and CharInSet(B[J], ['0'..'9']) do
        Inc(J);
      var Left := Copy(A, X, I - X);
      var Right := Copy(B, Y, J - Y);
      // Digits after a zero are like the ones of a fraction
      if Left.StartsWith('0') or Right.StartsWith('0') then
      begin
        if Left <> Right then
        begin
          var Size := Min(Length(Left), Length(Right));
          var Order := CompareStr(Copy(Left, 1, Size), Copy(Right, 1, Size));
          if Order <> 0 then
            Exit(Sign(Order));
          Exit(Sign(Length(Right) - Length(Left)));
        end;
        Continue;
      end;
      if Length(Left) <> Length(Right) then
        Exit(Sign(Length(Left) - Length(Right)));
      if Left <> Right then
        Exit(Sign(CompareStr(Left, Right)));
      Continue;
    end;
    if A[I] <> B[J] then
      Exit(Sign(Ord(A[I]) - Ord(B[J])));
    Inc(I);
    Inc(J);
  end;
  Result := Sign((Length(A) - I) - (Length(B) - J));
end;

function RelativeDate(const Seconds: Int64): string;
begin
  var Passed := TInstant.Now.ToUnixSeconds - Seconds;
  if Passed < 0 then
    Exit('in the future');
  var Count: TFunc<Int64, string, string> :=
      function(Number: Int64; Name: string): string
      begin
        Result := Number.ToString + ' ' + Name;
        if Number <> 1 then
          Result := Result + 's';
      end;
  if Passed < 90 then
    Exit(Count(Passed, 'second') + ' ago');
  Passed := (Passed + 30) div 60;
  if Passed < 90 then
    Exit(Count(Passed, 'minute') + ' ago');
  Passed := (Passed + 30) div 60;
  if Passed < 36 then
    Exit(Count(Passed, 'hour') + ' ago');
  Passed := (Passed + 12) div 24;
  if Passed < 14 then
    Exit(Count(Passed, 'day') + ' ago');
  if Passed < 70 then
    Exit(Count((Passed + 3) div 7, 'week') + ' ago');
  if Passed < 365 then
    Exit(Count((Passed + 15) div 30, 'month') + ' ago');
  if Passed < 1825 then
  begin
    var Months := (Passed * 12 * 2 + 365) div (365 * 2);
    Result := Count(Months div 12, 'year');
    if Months mod 12 > 0 then
      Result := Result + ', ' + Count(Months mod 12, 'month');
    Exit(Result + ' ago');
  end;
  Result := Count((Passed + 183) div 365, 'year') + ' ago';
end;

function FormatDateAs(const Seconds: Int64; const Zone, Style: string): string;
begin
  var Name := Style;
  var Shown := Zone;
  var IsLocal := (Name = 'local') or Name.EndsWith('-local');
  if IsLocal then
  begin
    Name := Name.Substring(0, Max(Length(Name) - 6, 0));
    // The zone of this computer at that time
    Shown := ParseDate('@' + Seconds.ToString).Split([' '])[1];
  end;
  var Default := FormatDefaultDate(Seconds, Shown);
  // Wed Nov 15 07:13:30 2023 +0900
  var Words := Default.Split([' ']);
  var Iso := FormatIsoDate(Seconds, Shown);
  case Name of
    '', 'default':
      // The zone goes without saying
      if IsLocal then
        Result := string.Join(' ', Copy(Words, 0, 5))
      else
        Result := Default;
    'iso', 'iso8601': Result := Iso;
    'iso-strict', 'iso8601-strict':
    begin
      var ZoneText := Shown.Substring(0, 3) + ':' + Shown.Substring(3);
      if Shown = '+0000' then
        ZoneText := 'Z';
      Result := Iso.Substring(0, 10) + 'T' + Iso.Substring(11, 8) + ZoneText;
    end;
    'short': Result := Iso.Substring(0, 10);
    'raw': Result := Seconds.ToString + ' ' + Shown;
    'unix': Result := Seconds.ToString;
    'rfc', 'rfc2822':
      Result := Words[0] + ', ' + Words[2] + ' ' + Words[1] + ' ' + Words[4] + ' ' + Words[3] +
          ' ' +
          Words[5];
    'relative': Result := RelativeDate(Seconds);
  else
    if not Name.StartsWith('format:') then
      raise EPit.CreateFmt('unknown date format %s', [Style]);
    Result := '';
    var Template := Name.Substring(7);
    var I := 1;
    while I <= Length(Template) do
    begin
      if (Template[I] <> '%') or (I = Length(Template)) then
      begin
        Result := Result + Template[I];
        Inc(I);
        Continue;
      end;
      Inc(I);
      case Template[I] of
        '%': Result := Result + '%';
        'n': Result := Result + NewLine;
        't': Result := Result + #9;
        'Y': Result := Result + Iso.Substring(0, 4);
        'y': Result := Result + Iso.Substring(2, 2);
        'm': Result := Result + Iso.Substring(5, 2);
        'd': Result := Result + Iso.Substring(8, 2);
        'e': Result := Result + Words[2].PadLeft(2);
        'H': Result := Result + Iso.Substring(11, 2);
        'M': Result := Result + Iso.Substring(14, 2);
        'S': Result := Result + Iso.Substring(17, 2);
        'F': Result := Result + Iso.Substring(0, 10);
        'T': Result := Result + Iso.Substring(11, 8);
        'R': Result := Result + Iso.Substring(11, 5);
        'z': Result := Result + Shown;
        'Z': Result := Result + '';
        's': Result := Result + Seconds.ToString;
        'a': Result := Result + Words[0];
        'b', 'h': Result := Result + Words[1];
        'c': Result := Result + Words[0] + ' ' + Words[1] + ' ' + Words[2].PadLeft(2) + ' ' +
            Words[3] + ' ' + Words[4];
        'D': Result := Result + Iso.Substring(5, 2) + '/' + Iso.Substring(8, 2) + '/' +
            Iso.Substring(2, 2);
      else
        raise EPit.CreateFmt('unknown date format %s', [Style]);
      end;
      Inc(I);
    end;
  end;
end;

{ TRefFormat }

constructor TRefFormat.Create(const ARepo: TRepo; const Template: string; AQuoting: TQuoting);
begin
  inherited Create;
  FRepo := ARepo;
  FQuoting := AQuoting;
  var Text := '';
  var AddText: TProc :=
      procedure
      begin
        if Text = '' then
          Exit;
        var Part := Default(TFormatPart);
        Part.Text := Text;
        FParts := FParts + [Part];
        Text := '';
      end;
  var I := 1;
  while I <= Length(Template) do
  begin
    if (Template[I] = '%') and (I < Length(Template)) then
    begin
      var Next := Template[I + 1];
      if Next = '(' then
      begin
        // A format of a date can have parentheses of its own
        var Depth := 0;
        var Stop := I + 1;
        while Stop <= Length(Template) do
        begin
          if Template[Stop] = '(' then
            Inc(Depth)
          else if Template[Stop] = ')' then
          begin
            Dec(Depth);
            if Depth = 0 then
              Break;
          end;
          Inc(Stop);
        end;
        if Stop > Length(Template) then
          raise EPit.CreateFmt('malformed format string %s', [Copy(Template, I, Length(Template))]);
        AddText();
        var Part := Default(TFormatPart);
        Part.IsField := True;
        Part.Text := Copy(Template, I + 2, Stop - I - 2);
        FParts := FParts + [Part];
        I := Stop + 1;
        Continue;
      end;
      if Next = '%' then
      begin
        Text := Text + '%';
        Inc(I, 2);
        Continue;
      end;
      if (I + 2 <= Length(Template)) and (HexDigit(Next) >= 0) and
          (HexDigit(Template[I + 2]) >= 0) then
      begin
        Text := Text + Chr(HexDigit(Next) * 16 + HexDigit(Template[I + 2]));
        Inc(I, 3);
        Continue;
      end;
    end;
    Text := Text + Template[I];
    Inc(I);
  end;
  AddText();
end;

procedure TRefFormat.Load(const Id: TOid);
begin
  if FObjectId = Id then
    Exit;
  FObject := FRepo.Objects.Read(Id);
  FObjectId := Id;
end;

// The value of a line of the headers
function TRefFormat.HeaderOf(const Name: string): string;
begin
  Result := '';
  if (FObject.Kind <> TObjectKind.Commit) and (FObject.Kind <> TObjectKind.Tag) then
    Exit;
  for var Line in TextOf(FObject.Data).Split([NewLine]) do
  begin
    if Line = '' then
      Break;
    if Line.StartsWith(Name + ' ') then
      Exit(Line.Substring(Length(Name) + 1));
  end;
end;

function TRefFormat.PersonField(const Name, Role, Part, Option: string): TFieldValue;
begin
  Result := Default(TFieldValue);
  var Ident := HeaderOf(Role);
  if Role = 'creator' then
    if FObject.Kind = TObjectKind.Tag then
      Ident := HeaderOf('tagger')
    else
      Ident := HeaderOf('committer');
  if Part = 'date' then
    Result.IsNumber := True;
  if Ident = '' then
    Exit;
  var Person: string;
  var Email: string;
  var Time: Int64;
  var Zone: string;
  SplitIdent(Ident, Person, Email, Time, Zone);
  var Options := Option.Split([',']);
  if ((Part = 'name') or (Part = 'email')) and TArray.Contains<string>(Options, 'mailmap') then
    TMailMap.Create(FRepo).Map(Person, Email);
  case Part of
    '': Result.Text := Ident;
    'name': Result.Text := Person;
    'email':
    begin
      Result.Text := '<' + Email + '>';
      for var Item in Options do
        case Item of
          '', 'mailmap': ;
          'trim': Result.Text := Email;
          'localpart': Result.Text := Email.Substring(0, (Email + '@').IndexOf('@'));
        else
          raise EPit.CreateFmt('unrecognized %%(%s) argument: %s', [Name, Option]);
        end;
    end;
    'date':
    begin
      Result.Number := Time;
      Result.Text := FormatDateAs(Time, Zone, Option);
    end;
  end;
end;

// Splits the message of a commit or tag. The signature of a tag is a part of its own
procedure SplitContents(const Data: TBytes; out Message, Signature: string);
begin
  var Text := TextOf(Data);
  var Start := Text.IndexOf(#10#10);
  Message := '';
  Signature := '';
  if Start < 0 then
    Exit;
  Message := Text.Substring(Start + 2).TrimLeft([#10]);
  for var Mark in [
    '-----BEGIN PGP SIGNATURE-----',
    '-----BEGIN PGP MESSAGE-----',
    '-----BEGIN SSH SIGNATURE-----',
    '-----BEGIN SIGNED MESSAGE-----'
  ] do
  begin
    var At := (#10 + Message).IndexOf(#10 + Mark);
    if At >= 0 then
    begin
      Signature := Message.Substring(At);
      Message := Message.Substring(0, At);
    end;
  end;
end;

function TRefFormat.ContentsField(const Name, Option: string): string;
begin
  Result := '';
  if (FObject.Kind <> TObjectKind.Commit) and (FObject.Kind <> TObjectKind.Tag) then
    Exit;
  var Message: string;
  var Signature: string;
  SplitContents(FObject.Data, Message, Signature);
  // The subject is the first part
  var Stop := (Message + #10#10).IndexOf(#10#10);
  var Subject := Message.Substring(0, Stop).TrimRight([#10]);
  var Body := Message.Substring(Stop).TrimLeft([#10]);
  case Name of
    'subject':
    begin
      Result := Subject.Replace(NewLine, ' ');
      if Option = 'sanitize' then
      begin
        var Clean := '';
        var Gap := False;
        for var C in Subject do
          if CharInSet(C, ['A'..'Z', 'a'..'z', '0'..'9', '.', '_']) then
          begin
            if (C = '.') and Clean.EndsWith('.') and not Gap then
              Continue;
            if Gap and (Clean <> '') then
              Clean := Clean + '-';
            Gap := False;
            Clean := Clean + C;
          end
          else
            Gap := True;
        Result := Clean.TrimRight(['.', '-']);
      end;
      Exit;
    end;
    'body': Exit(Body + Signature);
  end;
  if Name = 'trailers' then
  begin
    var Only := False;
    var Unfold := False;
    var ValueOnly := False;
    var KeyOnly := False;
    var Separator: string := NewLine;
    var KeyValue := ': ';
    var Keys: TArray<string> := [];
    var HasSeparator := False;
    for var Item in Option.Split([',']) do
      if (Item = 'only') or (Item = 'only=true') or (Item = 'only=yes') then
        Only := True
      else if (Item = 'unfold') or (Item = 'unfold=true') or (Item = 'unfold=yes') then
        Unfold := True
      else if (Item = 'valueonly') or (Item = 'valueonly=true') then
        ValueOnly := True
      else if (Item = 'keyonly') or (Item = 'keyonly=true') then
        KeyOnly := True
      else if Item.StartsWith('key=') then
      begin
        Keys := Keys + [Item.Substring(4).TrimRight([':']).ToLower];
        Only := True;
      end
      else if Item.StartsWith('separator=') then
      begin
        Separator := Item.Substring(10)
            .Replace('%x2C', ',')
            .Replace('%x2c', ',')
            .Replace('%n', NewLine);
        HasSeparator := True;
      end
      else if Item.StartsWith('key_value_separator=') then
        KeyValue := Item.Substring(20).Replace('%x2C', ',').Replace('%n', NewLine)
      else if Item <> '' then
        raise EPit.CreateFmt('unknown %%(trailers) argument: %s', [Item]);
    var Lines: TArray<string> := [];
    // Without a wish for something else the lines stay as they are
    if not (Only or Unfold or ValueOnly or KeyOnly) and (KeyValue = ': ') then
    begin
      Lines := TrailerLines(Message);
      if HasSeparator then
      begin
        for var I := 0 to High(Lines) do
          if I = 0 then
            Result := Lines[I]
          else if Lines[I].StartsWith(' ') or Lines[I].StartsWith(#9) then
            Result := Result + NewLine + Lines[I]
          else
            Result := Result + Separator + Lines[I];
        Exit;
      end;
      if Length(Lines) > 0 then
        Result := string.Join(NewLine, Lines) + NewLine;
      Exit;
    end;
    for var Trailer in TrailersOf(Message) do
    begin
      var Value := Trailer.Folded;
      if Unfold then
        Value := Trailer.Value;
      if (Length(Keys) > 0) and not TArray.Contains<string>(Keys, Trailer.Name.ToLower) then
        Continue;
      if KeyOnly and not ValueOnly then
        Lines := Lines + [Trailer.Name]
      else if ValueOnly and not KeyOnly then
        Lines := Lines + [Value]
      else
        Lines := Lines + [Trailer.Name + KeyValue + Value];
    end;
    Result := string.Join(Separator, Lines);
    if (Length(Lines) > 0) and not HasSeparator then
      Result := Result + NewLine;
    Exit;
  end;
  // contents
  if Option = '' then
    Exit(Message + Signature);
  if Option.StartsWith('trailers') then
    Exit(ContentsField('trailers', Option.Substring(9)));
  if Option.StartsWith('lines=') then
  begin
    var Count := StrToIntDef(Option.Substring(6), -1);
    if Count < 0 then
      raise EPit.CreateFmt('positive value expected contents:lines=%s', [Option.Substring(6)]);
    var Lines := (Message + Signature).TrimRight([#10]).Split([NewLine]);
    Exit(string.Join(NewLine + '    ', Copy(Lines, 0, Count)));
  end;
  case Option of
    'subject': Result := Subject.Replace(NewLine, ' ');
    'body': Result := Body;
    'signature': Result := Signature;
    'size': Result := Length(BytesOf(Message + Signature)).ToString;
  else
    raise EPit.CreateFmt('unrecognized %%(contents) argument: %s', [Option]);
  end;
end;

// refname and the like: short, lstrip=N, rstrip=N
function TRefFormat.NameField(const Full, Option: string): string;
begin
  Result := Full;
  if (Option = '') or (Full = '') then
    Exit;
  if Option = 'short' then
    Exit(UniqueRefName(FRepo, Full));
  var FromLeft := Option.StartsWith('lstrip=') or Option.StartsWith('strip=');
  var Count: Integer;
  if not FromLeft and not Option.StartsWith('rstrip=') or
      not TryStrToInt(Option.Substring(Option.IndexOf('=') + 1), Count) then
    raise EPit.CreateFmt('unrecognized %%(refname) argument: %s', [Option]);
  var Parts := Full.Split(['/']);
  // A negative number tells how many to keep
  if Count < 0 then
    Count := Max(Length(Parts) + Count, 0);
  if Count >= Length(Parts) then
    Exit('');
  if FromLeft then
    Result := string.Join('/', Copy(Parts, Count, Length(Parts)))
  else
    Result := string.Join('/', Copy(Parts, 0, Length(Parts) - Count));
end;

// upstream and push
function TRefFormat.TrackField(const Item: TRef; IsPush: Boolean; const Option: string): string;
begin
  Result := '';
  if not Item.Name.StartsWith('refs/heads/') then
    Exit;
  var Branch := Item.Name.Substring(11);
  var Target := '';
  if IsPush then
    try
      Target := PushTargetOf(FRepo, Branch);
    except
      on EPit do
        Target := '';
    end
  else
    Target := UpstreamOf(FRepo, Branch);
  if (Option = 'remotename') or (Option = 'remoteref') then
  begin
    var Remote := FRepo.Config.Get('branch.' + Branch + '.remote');
    if IsPush then
      Remote := FRepo.Config.Get(
        'branch.' + Branch + '.pushremote',
        FRepo.Config.Get('remote.pushdefault', Remote)
      );
    if Option = 'remotename' then
      Exit(Remote);
    if IsPush then
    begin
      if FRepo.Config.Get('remote.' + Remote + '.push') <> '' then
        Exit(Item.Name);
      Exit('');
    end;
    Exit(FRepo.Config.Get('branch.' + Branch + '.merge'));
  end;
  if Target = '' then
    Exit;
  var Options := Option.Split([',']);
  if not TArray.Contains<string>(Options, 'track') and (Option <> 'trackshort') then
    Exit(NameField(Target, Option));
  var Theirs: TOid;
  if not FRepo.Refs.TryRead(Target, Theirs) then
  begin
    if Option = 'trackshort' then
      Exit;
    Result := 'gone';
  end
  else
  begin
    var Ahead: Integer;
    var Behind: Integer;
    CountAheadBehind(FRepo.Objects, Item.Id, Theirs, Ahead, Behind);
    if Option = 'trackshort' then
    begin
      if (Ahead > 0) and (Behind > 0) then
        Exit('<>');
      if Ahead > 0 then
        Exit('>');
      if Behind > 0 then
        Exit('<');
      Exit('=');
    end;
    if Ahead > 0 then
      Result := 'ahead ' + Ahead.ToString;
    if (Ahead > 0) and (Behind > 0) then
      Result := Result + ', ';
    if Behind > 0 then
      Result := Result + 'behind ' + Behind.ToString;
  end;
  if (Result <> '') and not TArray.Contains<string>(Options, 'nobracket') then
    Result := '[' + Result + ']';
end;

function TextValue(const Text: string): TFieldValue;
begin
  Result := Default(TFieldValue);
  Result.Text := Text;
end;

function NumberValue(const Number: Int64): TFieldValue;
begin
  Result := Default(TFieldValue);
  Result.Text := Number.ToString;
  Result.IsNumber := True;
  Result.Number := Number;
end;

function TRefFormat.FieldOf(const Item: TRef; const Field: string): TFieldValue;
begin
  Result := Default(TFieldValue);
  var Name := Field;
  var IsPeeled := Name.StartsWith('*');
  if IsPeeled then
    Name := Name.Substring(1);
  var Option := '';
  var Colon := Name.IndexOf(':');
  if Colon >= 0 then
  begin
    Option := Name.Substring(Colon + 1);
    Name := Name.Substring(0, Colon);
  end;
  case Name of
    'refname':
      if IsPeeled then
        Exit(TextValue(NameField(Item.Name, Option) + '^{}'))
      else
        Exit(TextValue(NameField(Item.Name, Option)));
    'symref':
    begin
      var Target := FRepo.Refs.SymbolicTarget(Item.Name);
      Exit(TextValue(NameField(Target, Option)));
    end;
    'upstream': Exit(TextValue(TrackField(Item, False, Option)));
    'push': Exit(TextValue(TrackField(Item, True, Option)));
    'HEAD':
    begin
      Result.Text := ' ';
      if (Item.Name = FRepo.Refs.HeadBranch) or Item.Name.StartsWith('(') then
        Result.Text := '*';
      Exit;
    end;
    'worktreepath':
    begin
      if Item.Name = FRepo.Refs.HeadBranch then
        Result.Text := FRepo.WorkTree;
      Exit;
    end;
    // There are no colors where nobody asks for them
    'color': Exit;
    'ahead-behind':
    begin
      if Option = '' then
        raise EPit.Create('expected format: %(ahead-behind:<committish>)');
      var Base: TOid;
      if not TryResolveCommit(FRepo, Option, Base) then
        raise EPit.CreateFmt('failed to find ''%s''', [Option]);
      var Id: TOid;
      if not FRepo.Objects.TryPeel(Item.Id, TObjectKind.Commit, Id) then
      begin
        Load(Item.Id);
        Note(
          'error: object ' + Item.Id.ToHex + ' is a ' + KindNames[FObject.Kind] +
              ', not a commit'
        );
        Exit;
      end;
      var Ahead: Integer;
      var Behind: Integer;
      CountAheadBehind(FRepo.Objects, Id, Base, Ahead, Behind);
      Result.Text := Ahead.ToString + ' ' + Behind.ToString;
      Exit;
    end;
    'describe':
    begin
      var Options := TDescribeOptions.Default;
      for var Part in Option.Split([',']) do
        if (Part = 'tags') or (Part = 'tags=true') or (Part = 'tags=yes') then
          Options.AllTags := True
        else if Part.StartsWith('abbrev=') then
          Options.Abbrev := StrToInt(Part.Substring(7))
        else if Part.StartsWith('match=') then
          Options.Match := Options.Match + [Part.Substring(6)]
        else if Part.StartsWith('exclude=') then
          Options.Exclude := Options.Exclude + [Part.Substring(8)]
        else if (Part <> '') and (Part <> 'tags=false') and (Part <> 'tags=no') then
          raise EPit.CreateFmt('unrecognized %%(describe) argument: %s', [Part]);
      var Id: TOid;
      if FRepo.Objects.TryPeel(Item.Id, TObjectKind.Commit, Id) then
        try
          Result.Text := DescribeOf(FRepo, Id, Options);
        except
          on EPit do
            Result.Text := '';
        end;
      Exit;
    end;
  end;

  var Id := Item.Id;
  if IsPeeled then
  begin
    Load(Id);
    if FObject.Kind <> TObjectKind.Tag then
      Exit;
    Id := FRepo.Objects.Peel(Id, TObjectKind.Unknown);
  end;
  case Name of
    'objectname':
    begin
      Result.Text := Id.ToHex;
      if Option = 'short' then
        Result.Text := FRepo.Objects.Abbreviate(Id)
      else if Option.StartsWith('short=') then
        Result.Text := FRepo.Objects.Abbreviate(
          Id,
          Max(StrToIntDef(Option.Substring(6), 7), 4)
        )
      else if Option <> '' then
        raise EPit.CreateFmt('unrecognized %%(objectname) argument: %s', [Option]);
      Exit;
    end;
    'objecttype', 'objectsize':
    begin
      var Kind: TObjectKind;
      var Size: Integer;
      if not FRepo.Objects.TryHead(Id, Kind, Size) then
        raise EPit.CreateFmt('missing object %s for %s', [Id.ToHex, Item.Name]);
      if Name = 'objecttype' then
        Exit(TextValue(KindNames[Kind]));
      if Option = 'disk' then
        Exit(NumberValue(FRepo.Objects.DiskSize(Id)));
      if Option <> '' then
        raise EPit.CreateFmt('unrecognized %%(objectsize) argument: %s', [Option]);
      Exit(NumberValue(Size));
    end;
    'deltabase': Exit(TextValue(TOid.Zero.ToHex));
  end;
  Load(Id);
  case Name of
    'tree':
    begin
      Result.Text := HeaderOf('tree');
      if (Result.Text <> '') and Option.StartsWith('short') then
        Result.Text := FRepo.Objects.Abbreviate(TOid.Parse(Result.Text));
    end;
    'parent':
      if FObject.Kind = TObjectKind.Commit then
      begin
        var Names: TArray<string> := [];
        for var Parent in ParseCommit(Id, FObject.Data).Parents do
          if Option.StartsWith('short') then
            Names := Names + [FRepo.Objects.Abbreviate(Parent)]
          else
            Names := Names + [Parent.ToHex];
        Result.Text := string.Join(' ', Names);
      end;
    'numparent':
      if FObject.Kind = TObjectKind.Commit then
        Result := NumberValue(Length(ParseCommit(Id, FObject.Data).Parents));
    'object', 'type', 'tag':
      if FObject.Kind = TObjectKind.Tag then
        Result.Text := HeaderOf(Name);
    'author', 'committer', 'tagger', 'creator':
      Result := PersonField(Name, Name, '', Option);
    'subject', 'body', 'contents', 'trailers':
      Result.Text := ContentsField(Name, Option);
  else
    for var Role in ['author', 'committer', 'tagger', 'creator'] do
      for var Part in ['name', 'email', 'date'] do
        if (Name = Role + Part) and ((Role <> 'creator') or (Part = 'date')) then
          Exit(PersonField(Name, Role, Part, Option));
    raise EPit.CreateFmt('unknown field name: %s', [Name]);
  end;
end;

function QuoteValueFor(const Text: string; Quoting: TQuoting): string;
begin
  case Quoting of
    TQuoting.Shell: Result := '''' + Text.Replace('''', '''\''''').Replace('!', '''\!''') + '''';
    TQuoting.Perl: Result := '''' + Text.Replace('\', '\\').Replace('''', '\''') + '''';
    TQuoting.Python:
      Result := '''' + Text.Replace('\', '\\').Replace('''', '\''').Replace(#10, '\n') + '''';
    TQuoting.Tcl:
    begin
      Result := Text;
      for var C in ['\', '[', ']', '{', '}', '$', '"'] do
        Result := Result.Replace(C, '\' + C);
      Result := '"' +
          Result.Replace(#12, '\f')
              .Replace(#13, '\r')
              .Replace(#10, '\n')
              .Replace(
                #9,
                '\t'
              )
              .Replace(#11, '\v') + '"';
    end;
  else
    Result := Text;
  end;
end;

type
  // A part of the output that ends with %(end)
  TFrame = record
    Text: string;
    IsAlign: Boolean;
    // left, middle or right
    Position: string;
    Width: Integer;
    // Of %(if): the text to compare with, and the outcome
    Comparison: string;
    Expected: string;
    IsTrue: Boolean;
    InThen, InElse: Boolean;
    ThenText: string;
  end;

function TRefFormat.Render(const Item: TRef): string;
begin
  var Frames := TVec<TFrame>.Create;
  Frames.Add(Default(TFrame));
  var AddText: TProc<string> :=
      procedure(Text: string)
      begin
        var Top := Frames.Last;
        Top.Text := Top.Text + Text;
        Frames[Frames.Count - 1] := Top;
      end;
  for var Part in FParts do
  begin
    if not Part.IsField then
    begin
      AddText(Part.Text);
      Continue;
    end;
    var Name := Part.Text;
    var Option := '';
    if Name.Contains(':') then
    begin
      Option := Name.Substring(Name.IndexOf(':') + 1);
      Name := Name.Substring(0, Name.IndexOf(':'));
    end;
    case Name of
      'align':
      begin
        var Frame := Default(TFrame);
        Frame.IsAlign := True;
        Frame.Position := 'left';
        Frame.Width := -1;
        for var Word in Option.Split([',']) do
        begin
          var Text := Word;
          if Text.StartsWith('width=') then
            Text := Text.Substring(6)
          else if Text.StartsWith('position=') then
            Text := Text.Substring(9);
          var Number: Integer;
          if (Text = 'left') or (Text = 'middle') or (Text = 'right') then
            Frame.Position := Text
          else if TryStrToInt(Text, Number) and (Number >= 0) then
            Frame.Width := Number
          else
            raise EPit.CreateFmt('unrecognized %%(align) argument: %s', [Word]);
        end;
        if Frame.Width < 0 then
          raise EPit.Create('positive width expected with the %(align) atom');
        Frames.Add(Frame);
        Continue;
      end;
      'if':
      begin
        var Frame := Default(TFrame);
        if Option.StartsWith('equals=') then
        begin
          Frame.Comparison := '=';
          Frame.Expected := Option.Substring(7);
        end
        else if Option.StartsWith('notequals=') then
        begin
          Frame.Comparison := '!';
          Frame.Expected := Option.Substring(10);
        end
        else if Option <> '' then
          raise EPit.CreateFmt('unrecognized %%(if) argument: %s', [Option]);
        Frames.Add(Frame);
        Continue;
      end;
      'then':
      begin
        var Top := Frames.Last;
        if (Frames.Count < 2) or Top.IsAlign then
          raise EPit.Create('format: %(then) atom used without a %(if) atom');
        if Top.InThen then
          raise EPit.Create('format: %(then) atom used more than once');
        case Top.Comparison of
          '=': Top.IsTrue := Top.Text = Top.Expected;
          '!': Top.IsTrue := Top.Text <> Top.Expected;
        else
          Top.IsTrue := Top.Text.Trim <> '';
        end;
        Top.Text := '';
        Top.InThen := True;
        Frames[Frames.Count - 1] := Top;
        Continue;
      end;
      'else':
      begin
        var Top := Frames.Last;
        if (Frames.Count < 2) or Top.IsAlign then
          raise EPit.Create('format: %(else) atom used without a %(if) atom');
        if not Top.InThen then
          raise EPit.Create('format: %(else) atom used without a %(then) atom');
        Top.ThenText := Top.Text;
        Top.Text := '';
        Top.InElse := True;
        Frames[Frames.Count - 1] := Top;
        Continue;
      end;
      'end':
      begin
        if Frames.Count < 2 then
          raise EPit.Create('format: %(end) atom used without corresponding atom');
        var Top := Frames.Pop;
        var Text := Top.Text;
        if Top.IsAlign then
        begin
          var Gap := Top.Width - DisplayWidth(Text);
          if Gap > 0 then
            case Top.Position of
              'left': Text := Text + StringOfChar(' ', Gap);
              'right': Text := StringOfChar(' ', Gap) + Text;
            else
              Text := StringOfChar(' ', Gap div 2) + Text + StringOfChar(' ', Gap - Gap div 2);
            end;
        end
        else
        begin
          if not Top.InThen then
            raise EPit.Create('format: %(if) atom used without a %(then) atom');
          if Top.InElse and Top.IsTrue then
            Text := Top.ThenText
          else if not Top.InElse and not Top.IsTrue then
            Text := '';
        end;
        // What is inside is quoted as a whole
        if Frames.Count = 1 then
          Text := QuoteValueFor(Text, FQuoting);
        AddText(Text);
        Continue;
      end;
    end;
    var Value := FieldOf(Item, Part.Text).Text;
    if Frames.Count = 1 then
      Value := QuoteValueFor(Value, FQuoting);
    AddText(Value);
  end;
  if Frames.Count > 1 then
    raise EPit.Create('format: %(end) atom missing');
  Result := Frames[0].Text;
end;

end.
