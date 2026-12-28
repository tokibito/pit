unit Pit.Format;

// Shows commits (git-log, "PRETTY FORMATS").

interface

uses
  Pit.Base,
  Pit.Objects,
  Pit.Oid,
  Pit.Repo,
  System.Generics.Collections;

type
  TCommitFormat = class(TRefObject)
  private
    FRepo: TRepo;
    FName: string;
    FTemplate: string;
    FSeparated: Boolean;
    FAbbreviate: Boolean;
    FIsoDates: Boolean;
    FDecorate: Boolean;
    FNames: TDictionary<TOid, string>;
    procedure LoadNames;
    function DateText(const Ident: string): string;
    function Expand(const Commit: TCommit): string;
    function IdText(const Id: TOid): string;
  public
    // Name is oneline, short, medium, full, fuller, raw, format:TEXT, tformat:TEXT or a text
    // with `%`
    constructor Create(
      const ARepo: TRepo;
      const Name: string;
      Abbreviate, IsoDates, Decorate: Boolean
    );
    destructor Destroy; override;
    // What gpg says about the signature is shown before the commit (`--show-signature`)
    ShowSignature: Boolean;
    // The commit with a line break at the end. Prefix is shown before its name
    function Show(const Commit: TCommit; const Prefix: string = ''): string;
    // Whether a line break goes between commits and not after each one
    property Separated: Boolean read FSeparated;
    // Whether an empty line goes between commits
    function IsLong: Boolean;
    function IsOneLine: Boolean;
  end;

// The message with trailing spaces and extra empty lines removed (git-stripspace)
function CleanMessage(const Text: string; StripComments: Boolean = False): string;
function IndentText(const Text, Indent: string): string;

implementation

uses
  Pit.Dates,
  Pit.Pack,
  Pit.Refs,
  Pit.Signing,
  System.SysUtils;

function CleanMessage(const Text: string; StripComments: Boolean): string;
begin
  var Lines := TVec<string>.Create;
  var Blank := False;
  for var Item in Text.Split([NewLine]) do
  begin
    var Line := Item.TrimRight;
    if StripComments and Line.StartsWith('#') then
      Continue;
    if Line = '' then
    begin
      Blank := Lines.Count > 0;
      Continue;
    end;
    if Blank then
      Lines.Add('');
    Blank := False;
    Lines.Add(Line);
  end;
  if Lines.Count = 0 then
    Exit('');
  Result := string.Join(NewLine, Lines.ToArray) + NewLine;
end;

function IndentText(const Text, Indent: string): string;
begin
  if Text = '' then
    Exit('');
  Result := Indent + Chomp(Text).Replace(NewLine, NewLine + Indent) + NewLine;
end;

constructor TCommitFormat.Create(
  const ARepo: TRepo;
  const Name: string;
  Abbreviate, IsoDates, Decorate: Boolean
);
begin
  inherited Create;
  FRepo := ARepo;
  FNames := TDictionary<TOid, string>.Create;
  FAbbreviate := Abbreviate;
  FIsoDates := IsoDates;
  FName := Name;
  if Name.StartsWith('format:') then
  begin
    FName := 'user';
    FTemplate := Name.Substring(7);
    FSeparated := True;
  end
  else if Name.StartsWith('tformat:') then
  begin
    FName := 'user';
    FTemplate := Name.Substring(8);
  end
  else if Name.Contains('%') then
  begin
    FName := 'user';
    FTemplate := Name;
  end
  else
    case Name of
      'oneline', 'short', 'medium', 'full', 'fuller', 'raw': FTemplate := '';
    else
      raise EPit.CreateFmt('invalid --pretty format: %s', [Name]);
    end;
  FDecorate := Decorate;
  if Decorate or FTemplate.Contains('%d') or FTemplate.Contains('%D') then
    LoadNames;
end;

destructor TCommitFormat.Destroy;
begin
  FNames.Free;
  inherited Destroy;
end;

procedure TCommitFormat.LoadNames;
begin
  var Head := FRepo.HeadCommit;
  var Branch := FRepo.Refs.HeadBranch;
  var Add: TProc<TOid, string> :=
      procedure(Id: TOid; Text: string)
      begin
        var Old: string;
        if FNames.TryGetValue(Id, Old) then
          FNames[Id] := Old + ', ' + Text
        else
          FNames.Add(Id, Text);
      end;
  // The boundary of a shallow history
  for var Id in FRepo.Objects.ShallowIds do
    Add(Id, 'grafted');
  if not Head.IsZero then
    if Branch <> '' then
      Add(Head, 'HEAD -> ' + ShortRefName(Branch))
    else
      Add(Head, 'HEAD');
  var Groups: TArray<string> := ['refs/tags/', 'refs/remotes/', 'refs/heads/'];
  for var Group in Groups do
  begin
    var Items := FRepo.Refs.List(Group);
    // git has the last one first
    for var I := High(Items) downto 0 do
    begin
      var Item := Items[I];
      if Item.Name = Branch then
        Continue;
      var Id: TOid;
      if not FRepo.Objects.TryPeel(Item.Id, TObjectKind.Commit, Id) then
        Continue;
      if Group = 'refs/tags/' then
        Add(Id, 'tag: ' + ShortRefName(Item.Name))
      else
        Add(Id, ShortRefName(Item.Name));
    end;
  end;
end;

function TCommitFormat.IsLong: Boolean;
begin
  Result := (FName <> 'oneline') and (FName <> 'user');
end;

function TCommitFormat.IsOneLine: Boolean;
begin
  Result := FName = 'oneline';
end;

function TCommitFormat.IdText(const Id: TOid): string;
begin
  if FAbbreviate then
    Result := FRepo.Objects.Abbreviate(Id)
  else
    Result := Id.ToHex;
end;

function TCommitFormat.DateText(const Ident: string): string;
begin
  var Name: string;
  var Email: string;
  var Time: Int64;
  var Zone: string;
  SplitIdent(Ident, Name, Email, Time, Zone);
  if FIsoDates then
    Result := FormatIsoDate(Time, Zone)
  else
    Result := FormatDefaultDate(Time, Zone);
end;

function WhoText(const Ident: string): string;
begin
  Result := Ident.Substring(0, Ident.LastIndexOf('>') + 1);
end;

// The message without its subject
function BodyOf(const Message: string): string;
begin
  var Lines := Message.Split([NewLine]);
  var I := 0;
  while (I < Length(Lines)) and (Lines[I].Trim = '') do
    Inc(I);
  while (I < Length(Lines)) and (Lines[I].Trim <> '') do
    Inc(I);
  while (I < Length(Lines)) and (Lines[I].Trim = '') do
    Inc(I);
  Result := string.Join(NewLine, Copy(Lines, I, Length(Lines)));
end;

function TCommitFormat.Expand(const Commit: TCommit): string;
begin
  Result := '';
  var I := 1;
  while I <= Length(FTemplate) do
  begin
    var C := FTemplate[I];
    if (C <> '%') or (I = Length(FTemplate)) then
    begin
      Result := Result + C;
      Inc(I);
      Continue;
    end;
    Inc(I);
    C := FTemplate[I];
    Inc(I);
    case C of
      '%': Result := Result + '%';
      'n': Result := Result + NewLine;
      'H': Result := Result + Commit.Id.ToHex;
      'h': Result := Result + FRepo.Objects.Abbreviate(Commit.Id);
      'T': Result := Result + Commit.Tree.ToHex;
      't': Result := Result + FRepo.Objects.Abbreviate(Commit.Tree);
      'P', 'p':
      begin
        var Names: TArray<string> := [];
        for var Parent in Commit.Parents do
          if C = 'P' then
            Names := Names + [Parent.ToHex]
          else
            Names := Names + [FRepo.Objects.Abbreviate(Parent)];
        Result := Result + string.Join(' ', Names);
      end;
      's': Result := Result + Commit.Subject;
      'G':
      begin
        var Check := CheckCommit(FRepo, Commit.Id);
        var Part := FTemplate[I];
        Inc(I);
        case Part of
          'G': Result := Result + Check.Output;
          '?': Result := Result + Check.Status;
          'S': Result := Result + Check.Signer;
          'K': Result := Result + Check.Key;
          'F': Result := Result + Check.Fingerprint;
          'P': Result := Result + Check.PrimaryFingerprint;
          'T': Result := Result + TrustName(Check.Trust);
        else
          Result := Result + '%G' + Part;
        end;
      end;
      'b': Result := Result + BodyOf(Commit.Message);
      'B': Result := Result + Commit.Message;
      'd', 'D':
      begin
        var Names: string;
        if FNames.TryGetValue(Commit.Id, Names) then
          if C = 'd' then
            Result := Result + ' (' + Names + ')'
          else
            Result := Result + Names;
      end;
      'x':
      begin
        var High := HexDigit(FTemplate[I]);
        var Low := HexDigit(FTemplate[I + 1]);
        Result := Result + Chr(High * 16 + Low);
        Inc(I, 2);
      end;
      'a', 'c':
      begin
        var Ident := Commit.Author;
        if C = 'c' then
          Ident := Commit.Committer;
        var Name: string;
        var Email: string;
        var Time: Int64;
        var Zone: string;
        SplitIdent(Ident, Name, Email, Time, Zone);
        var Part := FTemplate[I];
        Inc(I);
        case Part of
          'n': Result := Result + Name;
          'e': Result := Result + Email;
          't': Result := Result + Time.ToString;
          'd': Result := Result + DateText(Ident);
          'i': Result := Result + FormatIsoDate(Time, Zone);
        else
          Result := Result + '%' + C + Part;
        end;
      end;
    else
      Result := Result + '%' + C;
    end;
  end;
end;

function TCommitFormat.Show(const Commit: TCommit; const Prefix: string): string;
begin
  var Signature := '';
  if ShowSignature then
    Signature := CheckCommit(FRepo, Commit.Id).Shown;
  if FName = 'user' then
  begin
    Result := Signature + Expand(Commit);
    if not FSeparated then
      Result := Result + NewLine;
    Exit;
  end;
  var Names := '';
  if FDecorate and FNames.TryGetValue(Commit.Id, Names) then
    Names := ' (' + Names + ')';
  if FName = 'oneline' then
    Exit(Prefix + IdText(Commit.Id) + Names + ' ' + Signature + Commit.Subject + NewLine);
  Result := 'commit ' + Prefix + IdText(Commit.Id) + Names + NewLine + Signature;
  if FName = 'raw' then
  begin
    Result := Result + 'tree ' + Commit.Tree.ToHex + NewLine;
    for var Parent in Commit.Parents do
      Result := Result + 'parent ' + Parent.ToHex + NewLine;
    Result := Result + 'author ' + Commit.Author + NewLine + 'committer ' + Commit.Committer +
        NewLine + Commit.Extra;
  end
  else
  begin
    if Length(Commit.Parents) > 1 then
    begin
      Result := Result + 'Merge:';
      for var Parent in Commit.Parents do
        Result := Result + ' ' + FRepo.Objects.Abbreviate(Parent);
      Result := Result + NewLine;
    end;
    case FName of
      'fuller':
        Result := Result + 'Author:     ' + WhoText(Commit.Author) + NewLine + 'AuthorDate: ' +
            DateText(Commit.Author) + NewLine + 'Commit:     ' + WhoText(Commit.Committer) +
            NewLine + 'CommitDate: ' + DateText(Commit.Committer) + NewLine;
    else
      Result := Result + 'Author: ' + WhoText(Commit.Author) + NewLine;
      if FName = 'full' then
        Result := Result + 'Commit: ' + WhoText(Commit.Committer) + NewLine;
      if FName = 'medium' then
        Result := Result + 'Date:   ' + DateText(Commit.Author) + NewLine;
    end;
  end;
  Result := Result + NewLine;
  if FName = 'short' then
    Result := Result + '    ' + Commit.Subject + NewLine
  else
    Result := Result + IndentText(Commit.Message.TrimRight + NewLine, '    ');
end;

end.
