unit Pit.Mail;

// Patches as mail: the encoding of headers (RFC 2047), what a mail says about a commit
// (git-mailinfo), and mailboxes (git-mailsplit).

interface

uses
  Pit.Base,
  System.SysUtils;

const
  // The longest line of a header, without and with encoded words
  PlainWidth = 78;
  EncodedWidth = 76;

function IsAscii(const Text: string): Boolean;
// A header, its name included, in lines that are not too long. Phrase is set for a name before an
// address, where more characters have a meaning.
function EncodeHeader(const Start, Text: string): string;
// `Name <address>` as the header Start
function EncodeAddress(const Start, Name, Email: string): string;
// `Wed, 15 Nov 2023 07:13:30 +0900`
function FormatMailDate(const Seconds: Int64; const Zone: string): string;

type
  TMailOptions = record
    // -k and -b
    KeepSubject: Boolean;
    KeepNonPatch: Boolean;
    AddMessageId: Boolean;
    Scissors: Boolean;
    // -n: headers are taken as they are
    NoRecode: Boolean;
    StripReturn: Boolean;
  end;

  TMailInfo = record
    HasAuthor: Boolean;
    Author, Email: string;
    HasSubject: Boolean;
    Subject: string;
    HasDate: Boolean;
    Date: string;
    // The Message-ID with its brackets
    Id: string;
    Message: TBytes;
    Patch: TBytes;
    // Lines of a decoded part ended with CR LF
    HasQuotedReturn: Boolean;
  end;

function ReadMail(const Data: TBytes; const Options: TMailOptions): TMailInfo;
// The lines `Author: ` and so on
function MailInfoText(const Info: TMailInfo): string;

// The mails of a mailbox. False when it does not start with a line `From `; with AllowBare it is
// one mail then.
function SplitMailbox(
  const Data: TBytes;
  AllowBare, KeepReturn, Unescape: Boolean;
  out Mails: TArray<TBytes>
): Boolean;
// The files of a Maildir in the order of their names
function MaildirFiles(const Directory: string): TArray<string>;

procedure RegisterMail;

implementation

uses
  Pit.Command,
  Pit.Dates,
  Pit.Encodings,
  Pit.Files,
  Pit.Input,
  Pit.Oid,
  Pit.Output,
  System.Generics.Collections,
  System.Math,
  System.NetEncoding;

{ Writing }

function IsAscii(const Text: string): Boolean;
begin
  for var C in Text do
    if C >= #128 then
      Exit(False);
  Result := True;
end;

function FormatMailDate(const Seconds: Int64; const Zone: string): string;
begin
  // Wed Nov 15 07:13:30 2023 +0900
  var Words := FormatDefaultDate(Seconds, Zone).Split([' ']);
  Result := Words[0] + ', ' + Words[2] + ' ' + Words[1] + ' ' + Words[4] + ' ' + Words[3] + ' ' +
      Words[5];
end;

// Adds the text as encoded words after Start
function EncodeWords(const Start, Text: string; Phrase: Boolean): string;
const
  Opening = '=?UTF-8?q?';
  Closing = '?=';
begin
  Result := Start + Opening;
  var LineLength := Length(Start) - Start.LastIndexOf(#10) - 1 + Length(Opening);
  var At := 1;
  while At <= Length(Text) do
  begin
    // A character is not split
    var Count := 1;
    if (Text[At] >= #$D800) and (Text[At] < #$DC00) and (At < Length(Text)) then
      Count := 2;
    var Item := Copy(Text, At, Count);
    Inc(At, Count);
    var C := Item[1];
    var IsPlain := (C > ' ') and (C < #127) and (C <> '=') and (C <> '?') and (C <> '_');
    if Phrase then
      IsPlain := CharInSet(C, ['0'..'9', 'A'..'Z', 'a'..'z', '!', '*', '+', '-', '/']);
    var Encoded := '';
    if IsPlain then
      Encoded := Item
    else
      for var B in BytesOf(Item) do
        Encoded := Encoded + '=' + BytesToHex([B]).ToUpper;
    if LineLength + Length(Encoded) + Length(Closing) > EncodedWidth then
    begin
      Result := Result + Closing + NewLine + ' ' + Opening;
      LineLength := 1 + Length(Opening);
    end;
    Result := Result + Encoded;
    Inc(LineLength, Length(Encoded));
  end;
  Result := Result + Closing;
end;

// Breaks the text at spaces
function FoldText(const Start, Text: string): string;
begin
  Result := Start;
  var LineLength := Length(Start) - Start.LastIndexOf(#10) - 1;
  var IsFirst := True;
  for var Word in Text.Split([' ']) do
  begin
    var Extra := Length(Word) + Ord(not IsFirst);
    if (LineLength + Extra > PlainWidth) and (LineLength > 1) then
    begin
      Result := Result + NewLine + ' ' + Word;
      LineLength := 1 + Length(Word);
    end
    else
    begin
      if not IsFirst then
        Result := Result + ' ';
      Result := Result + Word;
      Inc(LineLength, Extra);
    end;
    IsFirst := False;
  end;
end;

function EncodeHeader(const Start, Text: string): string;
begin
  if IsAscii(Text) and not Text.Contains('=?') and not Text.Contains(#10) then
    Result := FoldText(Start, Text)
  else
    Result := EncodeWords(Start, Text, False);
end;

function EncodeAddress(const Start, Name, Email: string): string;
begin
  if not IsAscii(Name) or Name.Contains('=?') then
    Result := EncodeWords(Start, Name, True)
  else
  begin
    var Shown := Name;
    if Name.IndexOfAny(['(', ')', '<', '>', '[', ']', ':', ';', '@', '\', ',', '.', '"']) >= 0 then
      Shown := '"' + Name.Replace('\', '\\').Replace('"', '\"') + '"';
    Result := FoldText(Start, Shown);
  end;
  var LineLength := Length(Result) - Result.LastIndexOf(#10) - 1;
  if LineLength + Length(' <') + Length(Email) + Length('>') > PlainWidth then
    Result := Result + NewLine;
  Result := Result + ' <' + Email + '>';
end;

{ Reading. Lines are kept with one character for each byte. }

function Raw(const Data: TBytes): string;
begin
  Result := ToLossless(Data, False);
end;

function Unraw(const Text: string): TBytes;
begin
  Result := FromLossless(Text, False);
end;

function LinesOf(const Data: TBytes): TArray<string>;
begin
  var Text := Raw(Data);
  if Text = '' then
    Exit([]);
  Result := Text.Split([NewLine]);
  for var I := 0 to High(Result) - 1 do
    Result[I] := Result[I] + NewLine;
  if Result[High(Result)] = '' then
    SetLength(Result, Length(Result) - 1);
end;

function DecodeBase64Lines(const Text: string): TBytes;
begin
  // Only whole groups can be decoded
  var Clean := '';
  for var C in Text do
    if CharInSet(C, ['A'..'Z', 'a'..'z', '0'..'9', '+', '/']) then
      Clean := Clean + C;
  case Length(Clean) mod 4 of
    1: Clean := Copy(Clean, 1, Length(Clean) - 1);
    2: Clean := Clean + '==';
    3: Clean := Clean + '=';
  end;
  Result := TNetEncoding.Base64.DecodeStringToBytes(Clean);
end;

// Q encoding of headers and quoted-printable
function DecodeQuoted(const Text: string; IsHeader: Boolean): string;
begin
  var Target := TStringBuilder.Create;
  try
    var At := 1;
    while At <= Length(Text) do
    begin
      var C := Text[At];
      if IsHeader and (C = '_') then
        C := ' '
      else if C = '=' then
      begin
        // At the end of a line it goes on in the next one
        if not IsHeader and (Copy(Text, At + 1, Length(Text)).TrimLeft([' ', #9, #13]) = #10) then
          Break;
        if (At + 2 <= Length(Text)) and (HexDigit(Text[At + 1]) >= 0) and
            (HexDigit(Text[At + 2]) >= 0) then
        begin
          C := Chr(HexDigit(Text[At + 1]) * 16 + HexDigit(Text[At + 2]));
          Inc(At, 2);
        end;
      end;
      Target.Append(C);
      Inc(At);
    end;
    Result := Target.ToString;
  finally
    Target.Free;
  end;
end;

// The bytes of a text as UTF-8
// ISO-2022-JP, the usual one of Japanese mails, as EUC-JP
function FromIso2022(const Data: TBytes): TBytes;
begin
  var Target := TByteBuilder.Create;
  // How many bytes a character has, and whether they are half-width kana
  var Size := 1;
  var IsKana := False;
  var I := 0;
  while I < Length(Data) do
  begin
    if (Data[I] = 27) and (I + 2 < Length(Data)) then
    begin
      var Mark := Chr(Data[I + 1]) + Chr(Data[I + 2]);
      if (Mark = '$B') or (Mark = '$@') or (Mark = '(B') or (Mark = '(J') or (Mark = '(I') then
      begin
        Size := 1 + Ord(Mark[1] = '$');
        IsKana := Mark = '(I';
        Inc(I, 3);
        Continue;
      end;
    end;
    if (Data[I] <= 32) or (Size = 1) and not IsKana then
      Target.AddByte(Data[I])
    else
    begin
      if IsKana then
        Target.AddByte($8E);
      Target.AddByte(Data[I] or $80);
    end;
    Inc(I);
  end;
  Result := Target.ToBytes;
end;

function ToUtf8(const Text, Charset: string): string;
begin
  case Charset.ToLower of
    '', 'utf-8', 'utf8', 'us-ascii', 'ascii': Result := Text;
    // Each byte is the code of its character
    'iso-8859-1', 'latin1', 'latin-1': Result := Raw(BytesOf(Text));
  else
    if IsAscii(Text) and not Charset.ToLower.StartsWith('iso-2022') and
        not Charset.ToLower.StartsWith('utf-16') then
      Exit(Text);
    // The ones the attribute working-tree-encoding knows too
    var Data := FromLossless(Text, False);
    var Known := CharsetOf(Charset);
    if Charset.ToLower.StartsWith('iso-2022-jp') then
    begin
      Data := FromIso2022(Data);
      Known := TCharset.EucJp;
    end;
    var Converted: TBytes;
    if (Known <> TCharset.Unknown) and DecodeText(Data, Known, Converted) then
      Exit(ToLossless(Converted, False));
    raise EPit.CreateFmt('cannot convert from %s to UTF-8', [Charset]);
  end;
end;

// `=?charset?q?text?=` in the value of a header
function DecodeHeader(const Text: string): string;
begin
  Result := '';
  var At := 1;
  var AfterWord := False;
  while At <= Length(Text) do
  begin
    var Start := Text.IndexOf('=?', At - 1) + 1;
    if Start = 0 then
      Break;
    var Kind := Text.IndexOf('?', Start + 1) + 1;
    var Stop := 0;
    if (Kind > 0) and (Kind + 2 <= Length(Text)) and (Text[Kind + 2] = '?') then
      Stop := Text.IndexOf('?=', Kind + 2) + 1;
    if Stop = 0 then
      Break;
    var Between := Copy(Text, At, Start - At);
    // Spaces between two encoded words do not count
    if not AfterWord or (Between.Trim <> '') then
      Result := Result + Between;
    var Charset := Copy(Text, Start + 2, Kind - Start - 2);
    var Body := Copy(Text, Kind + 3, Stop - Kind - 3);
    case Text[Kind + 1] of
      'q', 'Q': Body := DecodeQuoted(Body, True);
      'b', 'B': Body := Raw(DecodeBase64Lines(Body));
    else
      Break;
    end;
    Result := Result + ToUtf8(Body, Charset);
    AfterWord := True;
    At := Stop + 2;
  end;
  Result := Result + Copy(Text, At, Length(Text));
end;

// One space for each run of them, none at the ends
function CleanSpaces(const Text: string): string;
begin
  Result := '';
  for var Word in Text.Replace(#9, ' ').Replace(#10, ' ').Replace(#13, ' ').Split([' ']) do
    if Word <> '' then
    begin
      if Result <> '' then
        Result := Result + ' ';
      Result := Result + Word;
    end;
end;

function CleanSubject(const Text: string; const Options: TMailOptions): string;
begin
  if Options.KeepSubject then
    Exit(Text);
  var Rest := Text;
  Result := '';
  while Rest <> '' do
  begin
    if CharInSet(Rest[1], [' ', #9, ':']) then
    begin
      Rest := Rest.Substring(1);
      Continue;
    end;
    if Rest.ToLower.StartsWith('re:') then
    begin
      Rest := Rest.Substring(3);
      Continue;
    end;
    if Rest.StartsWith('[') then
    begin
      var Close := Rest.IndexOf(']');
      if Close >= 0 then
      begin
        var Part := Rest.Substring(0, Close + 1);
        Rest := Rest.Substring(Close + 1);
        // Only what names a patch is taken away with -b
        if Options.KeepNonPatch and not Part.Contains('PATCH') then
        begin
          Result := Result + Part;
          if Rest.StartsWith(' ') or Rest.StartsWith(#9) then
            Result := Result + ' ';
        end;
        Continue;
      end;
    end;
    Break;
  end;
  Result := CleanSpaces(Result + Rest);
  if Options.KeepNonPatch and Text.StartsWith('[') and (Rest <> '') and
      not Result.EndsWith(' ' + CleanSpaces(Rest)) and (Result <> CleanSpaces(Rest)) then
    // A bracket and the text after it stay apart
    Result := Copy(Result, 1, Length(Result) - Length(CleanSpaces(Rest))) + ' ' + CleanSpaces(Rest);
end;

// The name and the address in a header `From`
procedure ParseFrom(const Text: string; out Name, Email: string);
begin
  Name := '';
  Email := '';
  var Source := Text;
  var Sign := Source.IndexOf('@');
  if Sign < 0 then
    Exit;
  // The address goes from a space or `<` to a space or `>`
  var Start := Sign;
  while (Start > 0) and not CharInSet(Source[Start], [' ', #9, #10, '<']) do
    Dec(Start);
  var Stop := Sign + 1;
  while (Stop <= Length(Source)) and not CharInSet(Source[Stop], [' ', #9, #10, '>']) do
    Inc(Stop);
  Email := Copy(Source, Start + 1, Stop - Start - 1);
  if (Start > 0) and (Source[Start] = '<') then
    Dec(Start);
  if (Stop <= Length(Source)) and (Source[Stop] = '>') then
    Inc(Stop);
  Name := CleanSpaces(Copy(Source, 1, Start) + ' ' + Copy(Source, Stop, Length(Source)));
  // `address (name)`
  if Name.StartsWith('(') and Name.EndsWith(')') then
    Name := Name.Substring(1, Length(Name) - 2);
  if (Name = '') or (Length(Name) > 60) or (Name.IndexOfAny(['@', '<', '>']) >= 0) then
    Name := Email;
end;

// Takes the quotes and `\` away
function Unquote(const Text: string): string;
begin
  Result := '';
  var IsQuoted := False;
  var At := 1;
  while At <= Length(Text) do
  begin
    if Text[At] = '"' then
      IsQuoted := not IsQuoted
    else
    begin
      if (Text[At] = '\') and IsQuoted and (At < Length(Text)) then
        Inc(At);
      Result := Result + Text[At];
    end;
    Inc(At);
  end;
end;

function IsScissors(const Text: string): Boolean;
const
  MinWidth = 8;
begin
  var First := -1;
  var Last := -1;
  var Marks := 0;
  var HasScissors := False;
  var InMarks := False;
  var Gap := 0;
  var At := 1;
  while At <= Length(Text) do
  begin
    var Two := Copy(Text, At, 2);
    if (Text[At] = ' ') or (Text[At] = #9) then
    begin
      // Spaces between the marks belong to them
      if InMarks then
        Inc(Gap);
      Inc(At);
      Continue;
    end;
    if Text[At] = #10 then
      Break;
    Last := At;
    if First < 0 then
      First := At;
    if (Two = '>8') or (Two = '8<') or (Two = '>%') or (Two = '%<') then
    begin
      Inc(Marks, 2 + Gap);
      HasScissors := True;
      InMarks := True;
      Inc(At);
    end
    else if Text[At] = '-' then
    begin
      Inc(Marks, 1 + Gap);
      InMarks := True;
    end
    else
      InMarks := False;
    Gap := 0;
    Inc(At);
  end;
  Result := HasScissors and (Last - First + 1 >= MinWidth) and (Marks * 3 >= Last - First + 1);
end;

function IsPatchStart(const Line: string): Boolean;
begin
  if Line.StartsWith('diff -') or Line.StartsWith('Index: ') then
    Exit(True);
  if not Line.StartsWith('---') then
    Exit(False);
  var Rest := Line.Substring(3);
  Result := (Rest.Trim = '') or
      Rest.StartsWith(' ') and (Length(Rest) > 1) and
      not CharInSet(Rest[2], [' ', #9, #10, #13]);
end;

type
  TMailReader = class(TRefObject)
  private
    FOptions: TMailOptions;
    FLines: TArray<string>;
    FAt: Integer;
    // Of the mail and of the start of the message
    FHeaders, FInBody: TDictionary<string, string>;
    FBoundaries: TArray<string>;
    FEncoding: string;
    FCharset: string;
    FBase64Rest: string;
    FMessage, FPatch: TStringBuilder;
    FInPatch: Boolean;
    // Before the first line of the message
    FAtStart: Boolean;
    FLastInBody: string;
    FHasQuotedReturn: Boolean;
    function ReadHeader(out Text: string): Boolean;
    procedure ReadHeaders(IsPart: Boolean);
    procedure UseContentType(const Text: string);
    procedure HandleLine(const Line: string);
    function HandleInBody(const Line: string): Boolean;
    procedure HandleDecoded(const Text: string);
    procedure FlushDecoded;
    function BoundaryAt(const Line: string; out IsEnd: Boolean): Boolean;
  public
    constructor Create(const Data: TBytes; const Options: TMailOptions);
    destructor Destroy; override;
    function Run: TMailInfo;
  end;

constructor TMailReader.Create(const Data: TBytes; const Options: TMailOptions);
begin
  inherited Create;
  FOptions := Options;
  FLines := LinesOf(Data);
  FHeaders := TDictionary<string, string>.Create;
  FInBody := TDictionary<string, string>.Create;
  FMessage := TStringBuilder.Create;
  FPatch := TStringBuilder.Create;
  FAtStart := True;
end;

destructor TMailReader.Destroy;
begin
  FHeaders.Free;
  FInBody.Free;
  FMessage.Free;
  FPatch.Free;
  inherited Destroy;
end;

// The name of a header in lower case, or an empty string when the line is none
function HeaderName(const Line: string): string;
begin
  Result := '';
  var Colon := Line.IndexOf(':');
  if Colon <= 0 then
    Exit;
  for var I := 1 to Colon do
    if (Line[I] <= ' ') or (Line[I] >= #127) then
      Exit;
  Result := Line.Substring(0, Colon).ToLower;
end;

// A header with the lines it goes on in
function TMailReader.ReadHeader(out Text: string): Boolean;
begin
  Text := '';
  if FAt > High(FLines) then
    Exit(False);
  var Line := FLines[FAt].TrimRight([#10, #13]);
  if Line = '' then
  begin
    Inc(FAt);
    Exit(False);
  end;
  if HeaderName(Line) = '' then
    // `From ` of the mailbox can be before the headers, anything else is no header
    if (Line.StartsWith('From ') or Line.StartsWith('>From ')) and (FHeaders.Count = 0) then
    begin
      Inc(FAt);
      Exit(ReadHeader(Text));
    end
    else
      Exit(False);
  Text := Line;
  Inc(FAt);
  while (FAt <= High(FLines)) and
      (FLines[FAt].StartsWith(' ') or FLines[FAt].StartsWith(#9)) and
      (FLines[FAt].Trim <> '') do
  begin
    Text := Text + ' ' + FLines[FAt].Trim;
    Inc(FAt);
  end;
  Result := True;
end;

// The value of `name=value` or `name="value"` in a header
function ParameterOf(const Text, Name: string): string;
begin
  var At := Text.ToLower.IndexOf(Name + '=');
  if At < 0 then
    Exit('');
  var Rest := Text.Substring(At + Length(Name) + 1);
  if Rest.StartsWith('"') then
  begin
    Rest := Rest.Substring(1);
    var Close := Rest.IndexOf('"');
    if Close < 0 then
      Close := Length(Rest);
    Exit(Rest.Substring(0, Close));
  end;
  var Stop := Rest.IndexOfAny([';', ' ', #9]);
  if Stop < 0 then
    Stop := Length(Rest);
  Result := Rest.Substring(0, Stop);
end;

procedure TMailReader.UseContentType(const Text: string);
begin
  var Boundary := ParameterOf(Text, 'boundary');
  if Boundary <> '' then
    FBoundaries := FBoundaries + ['--' + Boundary];
  FCharset := ParameterOf(Text, 'charset');
end;

procedure TMailReader.ReadHeaders(IsPart: Boolean);
begin
  FEncoding := '';
  FCharset := '';
  var Text: string;
  while ReadHeader(Text) do
  begin
    var Name := HeaderName(Text);
    var Value := Text.Substring(Length(Name) + 1).Trim;
    case Name of
      'content-type': UseContentType(Value);
      'content-transfer-encoding': FEncoding := Value.ToLower;
      'from', 'subject', 'date', 'message-id':
        // The last one counts
        if not IsPart then
        begin
          if not FOptions.NoRecode then
            Value := DecodeHeader(Value);
          FHeaders.AddOrSetValue(Name, Value);
        end;
    end;
  end;
end;

function TMailReader.BoundaryAt(const Line: string; out IsEnd: Boolean): Boolean;
begin
  IsEnd := False;
  if Length(FBoundaries) = 0 then
    Exit(False);
  var Boundary := FBoundaries[High(FBoundaries)];
  if not Line.StartsWith(Boundary) then
    Exit(False);
  var Rest := Line.Substring(Length(Boundary)).TrimRight;
  IsEnd := Rest = '--';
  Result := IsEnd or (Rest = '');
end;

// Headers at the start of the message stand for the ones of the mail
function TMailReader.HandleInBody(const Line: string): Boolean;
begin
  if (Line.StartsWith(' ') or Line.StartsWith(#9)) and (FLastInBody <> '') then
  begin
    FInBody[FLastInBody] := FInBody[FLastInBody] + ' ' + Line.Trim;
    Exit(True);
  end;
  var Name := HeaderName(Line);
  case Name of
    'from', 'subject', 'date':
      if not FInBody.ContainsKey(Name) then
      begin
        FInBody.Add(Name, DecodeHeader(Line.Substring(Length(Name) + 1).Trim));
        FLastInBody := Name;
        Exit(True);
      end;
  end;
  Result := False;
end;

procedure TMailReader.HandleLine(const Line: string);
begin
  if FInPatch then
  begin
    FPatch.Append(Line);
    Exit;
  end;
  if FAtStart then
  begin
    if Line.Trim = '' then
    begin
      // The empty line after the headers ends them
      if FLastInBody <> '' then
        FAtStart := False;
      Exit;
    end;
    if HandleInBody(Line) then
      Exit;
    FAtStart := False;
  end;
  var Text := Line;
  if not FOptions.NoRecode then
    Text := ToUtf8(Line, FCharset);
  if FOptions.Scissors and IsScissors(Text) then
  begin
    // What was before does not count
    FMessage.Clear;
    FInBody.Clear;
    FLastInBody := '';
    FAtStart := True;
    Exit;
  end;
  if IsPatchStart(Line) then
  begin
    FInPatch := True;
    FPatch.Append(Line);
    Exit;
  end;
  FMessage.Append(Text);
end;

// Lines can go on in the next piece of an encoded part
procedure TMailReader.HandleDecoded(const Text: string);
begin
  FBase64Rest := FBase64Rest + Text;
  while True do
  begin
    var Stop := FBase64Rest.IndexOf(NewLine);
    if Stop < 0 then
      Break;
    var Line := FBase64Rest.Substring(0, Stop + 1);
    FBase64Rest := FBase64Rest.Substring(Stop + 1);
    if Line.EndsWith(#13#10) then
    begin
      FHasQuotedReturn := True;
      if FOptions.StripReturn then
        Line := Copy(Line, 1, Length(Line) - 2) + NewLine;
    end;
    HandleLine(Line);
  end;
end;

procedure TMailReader.FlushDecoded;
begin
  if FBase64Rest <> '' then
    HandleLine(FBase64Rest);
  FBase64Rest := '';
end;

function TMailReader.Run: TMailInfo;
begin
  Result := Default(TMailInfo);
  while (FAt <= High(FLines)) and (FLines[FAt].Trim = '') do
    Inc(FAt);
  var Text: string;
  ReadHeaders(False);
  if Length(FBoundaries) > 0 then
  begin
    // Nothing before the first part counts
    var IsEnd: Boolean;
    while (FAt <= High(FLines)) and not BoundaryAt(FLines[FAt], IsEnd) do
      Inc(FAt);
    Inc(FAt);
    ReadHeaders(True);
  end;
  while FAt <= High(FLines) do
  begin
    var Line := FLines[FAt];
    Inc(FAt);
    var IsEnd: Boolean;
    if BoundaryAt(Line, IsEnd) then
    begin
      FlushDecoded;
      if IsEnd then
      begin
        SetLength(FBoundaries, Length(FBoundaries) - 1);
        // A line break separates the parts
        HandleLine(NewLine);
        while (FAt <= High(FLines)) and
            ((Length(FBoundaries) = 0) or not BoundaryAt(FLines[FAt], IsEnd)) do
          Inc(FAt);
        Continue;
      end;
      ReadHeaders(True);
      Continue;
    end;
    case FEncoding of
      'base64': HandleDecoded(Raw(DecodeBase64Lines(Line)));
      'quoted-printable': HandleDecoded(DecodeQuoted(Line, False));
    else
      if Line.EndsWith(#13#10) then
      begin
        FHasQuotedReturn := True;
        if FOptions.StripReturn then
          Line := Copy(Line, 1, Length(Line) - 2) + NewLine;
      end;
      HandleLine(Line);
    end;
  end;
  FlushDecoded;

  var Find: TFunc<string, string, Boolean> := nil;
  for var Name in ['from', 'subject', 'date'] do
  begin
    var Value: string;
    // git only looks at the headers in the message when a patch follows
    if (not FInPatch or not FInBody.TryGetValue(Name, Value)) and
        not FHeaders.TryGetValue(Name, Value) then
      Continue;
    Value := TextOf(Unraw(Value));
    case Name of
      'from':
      begin
        Result.HasAuthor := True;
        ParseFrom(Unquote(Value), Result.Author, Result.Email);
      end;
      'subject':
      begin
        Result.HasSubject := True;
        Result.Subject := CleanSubject(Value, FOptions);
      end;
      'date':
      begin
        Result.HasDate := True;
        Result.Date := CleanSpaces(Value);
      end;
    end;
  end;
  var Id: string;
  if FHeaders.TryGetValue('message-id', Id) then
    Result.Id := Id;
  if FOptions.AddMessageId and (Result.Id <> '') then
  begin
    if (FMessage.Length > 0) and (FMessage[FMessage.Length - 1] <> NewLine) then
      FMessage.Append(NewLine);
    FMessage.Append('Message-ID: ' + Result.Id + NewLine);
  end;
  Result.Message := Unraw(FMessage.ToString);
  Result.Patch := Unraw(FPatch.ToString);
  Result.HasQuotedReturn := FHasQuotedReturn;
end;

function ReadMail(const Data: TBytes; const Options: TMailOptions): TMailInfo;
begin
  Result := TMailReader.Create(Data, Options).Run;
end;

function MailInfoText(const Info: TMailInfo): string;
begin
  Result := '';
  if Info.HasAuthor then
    Result := 'Author: ' + Info.Author + NewLine + 'Email: ' + Info.Email + NewLine;
  if Info.HasSubject then
    Result := Result + 'Subject: ' + Info.Subject + NewLine;
  if Info.HasDate then
    Result := Result + 'Date: ' + Info.Date + NewLine;
  Result := Result + NewLine;
end;

{ Mailboxes }

// `From who Mon Sep 17 00:00:00 2001`: a time and a year after it tell it from text
function IsFromLine(const Line: string): Boolean;
begin
  if not Line.StartsWith('From ') then
    Exit(False);
  var Words := Line.Trim.Split([' ']);
  for var I := 1 to High(Words) - 1 do
  begin
    var Parts := Words[I].Split([':']);
    if (Length(Parts) < 2) or not IsDigits(Parts[0]) or not IsDigits(Parts[1]) then
      Continue;
    for var J := I + 1 to High(Words) do
      if (Length(Words[J]) = 4) and IsDigits(Words[J]) then
        Exit(True);
  end;
  Result := False;
end;

function SplitMailbox(
  const Data: TBytes;
  AllowBare, KeepReturn, Unescape: Boolean;
  out Mails: TArray<TBytes>
): Boolean;
begin
  Mails := [];
  var Lines := LinesOf(Data);
  var Found := TVec<TBytes>.Create;
  var Target := TStringBuilder.Create;
  try
    var IsFirst := True;
    for var Line in Lines do
    begin
      if IsFirst and (Line.Trim = '') then
        Continue;
      var IsStart := IsFromLine(Line);
      if IsFirst and not IsStart and not AllowBare then
        Exit(False);
      if not IsFirst and IsStart then
      begin
        Found.Add(Unraw(Target.ToString));
        Target.Clear;
      end;
      IsFirst := False;
      var Text := Line;
      if not KeepReturn and Text.EndsWith(#13#10) then
        Text := Copy(Text, 1, Length(Text) - 2) + NewLine;
      if Unescape and Text.StartsWith('>') and Text.TrimLeft(['>']).StartsWith('From ') then
        Text := Text.Substring(1);
      Target.Append(Text);
    end;
    if not IsFirst then
      Found.Add(Unraw(Target.ToString));
  finally
    Target.Free;
  end;
  Mails := Found.ToArray;
  Result := True;
end;

function MaildirFiles(const Directory: string): TArray<string>;
begin
  var Names := TVec<string>.Create;
  for var Folder in ['cur', 'new'] do
    if IsDirectory(Directory + '/' + Folder) then
      for var Entry in TFileSystem.Host.ListDirectory(Directory + '/' + Folder) do
        if not Entry.Name.StartsWith('.') then
          Names.Add(Folder + '/' + Entry.Name);
  Result := Names.ToArray;
  // Numbers in the names count as numbers
  var KeyOf: TFunc<string, string> :=
      function(Name: string): string
      begin
        Result := '';
        var Number := '';
        for var C in Name + '/' do
          if CharInSet(C, ['0'..'9']) then
            Number := Number + C
          else
          begin
            if Number <> '' then
              Result := Result + Number.PadLeft(20, '0');
            Number := '';
            Result := Result + C;
          end;
      end;
  var Keys := TDictionary<string, string>.Create;
  try
    var Sorted: TArray<string> := [];
    for var Name in Result do
    begin
      Keys.AddOrSetValue(KeyOf(Name) + Name, Name);
      Sorted := Sorted + [KeyOf(Name) + Name];
    end;
    TArray.Sort<string>(Sorted);
    for var I := 0 to High(Sorted) do
      Result[I] := Directory + '/' + Keys[Sorted[I]];
  finally
    Keys.Free;
  end;
end;

{ Commands }

function RunMailInfo(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(
    Context.Arguments,
    'k b m|message-id u n encoding= scissors no-scissors quoted-cr='
  );
  if Length(Args.All) <> 2 then
    raise EPit.CreateError('usage: pit mailinfo [<options>] <msg> <patch> < mail >info', 129);
  if (Args.Get('encoding', 'utf-8').ToLower <> 'utf-8') then
    raise EPit.CreateFmt('unsupported encoding: %s', [Args.Get('encoding')]);
  var Options := Default(TMailOptions);
  try
    Options.Scissors := Context.Repo.Config.GetBool('mailinfo.scissors', False);
  except
    on EPit do
      Options.Scissors := False;
  end;
  if Args.Has('scissors') then
    Options.Scissors := True;
  if Args.Has('no-scissors') then
    Options.Scissors := False;
  Options.KeepSubject := Args.Has('k');
  Options.KeepNonPatch := Args.Has('b');
  Options.AddMessageId := Args.Has('message-id');
  Options.NoRecode := Args.Has('n');
  var Quoted := Args.Get('quoted-cr', 'warn');
  if (Quoted <> 'warn') and (Quoted <> 'nowarn') and (Quoted <> 'strip') then
    raise EPit.CreateError('bad action ''' + Quoted + ''' for ''--quoted-cr''', 129);
  Options.StripReturn := Quoted = 'strip';
  var Info := ReadMail(ReadInput, Options);
  if Info.HasQuotedReturn and (Quoted = 'warn') then
    Note('warning: quoted CRLF detected');
  WriteFile(Context.FullPath(Args.All[0]), Info.Message);
  WriteFile(Context.FullPath(Args.All[1]), Info.Patch);
  Emit(MailInfoText(Info));
  Result := 0;
end;

function RunMailSplit(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'b f= d= o= keep-cr mboxrd');
  var Digits := Args.GetInt('d', 4);
  var Number := Args.GetInt('f', 0);
  var Start := Number;
  if not Args.Has('o') then
    raise EPit.CreateError(
      'usage: pit mailsplit [-d<prec>] [-f<n>] [-b] [--keep-cr] -o<directory> ' +
          '[(<mbox>|<Maildir>)...]',
      129
    );
  var Names := Args.All;
  if Length(Names) = 0 then
    Names := ['-'];
  for var Name in Names do
  begin
    var Sources: TArray<TBytes> := [];
    var Path := Context.FullPath(Name);
    if Name = '-' then
      Sources := [ReadInput]
    else if IsDirectory(Path) then
      for var FileName in MaildirFiles(Path) do
        Sources := Sources + [ReadFile(FileName)]
    else if not IsFile(Path) then
      raise EPit.CreateError('cannot stat ' + Name + ': No such file or directory')
    else
      Sources := [ReadFile(Path)];
    for var Source in Sources do
    begin
      if Length(Source) = 0 then
      begin
        Note('error: empty mbox: ''' + Name + '''');
        raise EPit.CreateError('cannot split patches from ' + Name);
      end;
      var Mails: TArray<TBytes>;
      if not SplitMailbox(
        Source,
        Args.Has('b') or IsDirectory(Path) and (Name <> '-'),
        Args.Has('keep-cr'),
        Args.Has('mboxrd'),
        Mails
      ) then
      begin
        Note('corrupt mailbox');
        Exit(1);
      end;
      for var Mail in Mails do
      begin
        Inc(Number);
        var Target := Context.FullPath(Args.Get('o') + '/' + PadNumber(Number, Digits));
        if StateOf(Target).Exists then
          raise EPit.CreateFmt(
            'unable to create ''%s'': File exists',
            [Args.Get('o') + '/' + PadNumber(Number, Digits)]
          );
        WriteFile(Target, Mail);
      end;
    end;
  end;
  EmitLine((Number - Start).ToString);
  Result := 0;
end;

procedure RegisterMail;
begin
  RegisterCommand('mailinfo', 'Take the message and the patch out of a mail', RunMailInfo);
  RegisterCommand('mailsplit', 'Split a mailbox into its mails', RunMailSplit);
end;

end.
