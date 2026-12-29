unit Pit.Signing;

// Makes and checks signatures of commits and tags with gpg, gpgsm or ssh-keygen (gitformat-signature).

interface

uses
  Pit.Base,
  Pit.Oid,
  Pit.Repo,
  System.SysUtils;

type
  TTrustLevel = (Undefined, Never, Marginal, Fully, Ultimate);

  TSignatureCheck = record
    // As `%G?` shows it: G, B, U, X, Y, R, E, or N for no signature
    Status: Char;
    Signer: string;
    Key: string;
    Fingerprint: string;
    PrimaryFingerprint: string;
    Trust: TTrustLevel;
    // What the program has told the user
    Output: string;
    // What it has told git
    Raw: string;
    // The signed contents
    Payload: TBytes;
    HasSignature: Boolean;
    // The program has accepted it
    Passed: Boolean;
    // What `log --show-signature` shows
    function Shown: string;
    // Whether it counts for verify-commit and verify-tag
    function IsGood: Boolean;
  end;

// Whether commits are to be signed: Option is `-S`, NoOption `--no-gpg-sign`
function WantsSignature(const Repo: TRepo; Option, NoOption: Boolean): Boolean;
// The signature of the contents. Key is empty for the configured one. Raises EPit when it fails
function SignContents(const Repo: TRepo; const Data: TBytes; const Key: string = ''): string;
// A commit as it is stored, with a signature
function SignCommit(const Repo: TRepo; const Data: TBytes; const Key: string = ''): TBytes;
// A tag as it is stored, with a signature
function SignTag(const Repo: TRepo; const Data: TBytes; const Key: string = ''): TBytes;

// Seconds is when the signer says it was signed: allowed signers can have a time
function CheckSignature(
  const Repo: TRepo;
  const Payload: TBytes;
  const Signature: string;
  const Seconds: Int64
): TSignatureCheck;
function CheckCommit(const Repo: TRepo; const Id: TOid): TSignatureCheck;
function CheckTag(const Repo: TRepo; const Id: TOid): TSignatureCheck;
// Splits the contents of a tag, or of a message, before its signature
procedure SplitSignature(const Text: string; out Payload, Signature: string);
// For `merge --verify-signatures` and `pull`: raises unless the commit has a trusted signature
procedure RequireSignature(const Repo: TRepo; const Id: TOid; Quiet: Boolean = False);
function TrustName(Trust: TTrustLevel): string;
// `tag -v` and `verify-tag`
function VerifyTag(const Repo: TRepo; const Name: string; WithPayload, AsRaw: Boolean): Boolean;

procedure RegisterSigning;

implementation

uses
  Pit.Command,
  Pit.Dates,
  Pit.Files,
  Pit.Objects,
  Pit.Output,
  Pit.Pack,
  Pit.Platform,
  Pit.Revisions,
  Puy.OS,
  Puy.Process,
  System.Generics.Collections,
  System.IOUtils;

const
  NotSigned = 'N';

var
  TempCount: Integer;
  // The same commit is asked for more than once by a format
  Checked: TDictionary<TOid, TSignatureCheck>;

function TSignatureCheck.IsGood: Boolean;
begin
  Result := Passed and ((Status = 'G') or (Status = 'U'));
end;

function TSignatureCheck.Shown: string;
begin
  Result := Output;
  if HasSignature and (Output = '') then
    Result := 'No signature' + NewLine;
end;

// The two lines git writes for a setting it does not know
function BadSetting(const Name, Value: string): EPit;
begin
  Result := EPit.Create(
    'error: invalid value for ''' + Name + ''': ''' + Value + ''''#10 +
        'fatal: unable to parse ''' + Name + ''' from command-line config'
  );
  Result.Prefix := '';
end;

function TrustName(Trust: TTrustLevel): string;
begin
  case Trust of
    TTrustLevel.Never: Result := 'never';
    TTrustLevel.Marginal: Result := 'marginal';
    TTrustLevel.Fully: Result := 'fully';
    TTrustLevel.Ultimate: Result := 'ultimate';
  else
    Result := 'undefined';
  end;
end;

function MinimumTrust(const Repo: TRepo; out IsGiven: Boolean): TTrustLevel;
begin
  Result := TTrustLevel.Undefined;
  var Name: string;
  IsGiven := Repo.Config.TryGet('gpg.mintrustlevel', Name);
  if not IsGiven then
    Exit;
  case Name.ToLower of
    'undefined': Result := TTrustLevel.Undefined;
    'never': Result := TTrustLevel.Never;
    'marginal': Result := TTrustLevel.Marginal;
    'fully': Result := TTrustLevel.Fully;
    'ultimate': Result := TTrustLevel.Ultimate;
  else
    raise BadSetting('gpg.mintrustlevel', Name);
  end;
end;

function FormatOf(const Repo: TRepo): string;
begin
  Result := Repo.Config.Get('gpg.format', 'openpgp');
  if (Result <> 'openpgp') and (Result <> 'x509') and (Result <> 'ssh') then
    raise BadSetting('gpg.format', Result);
end;

function ProgramOf(const Repo: TRepo; const Format: string): string;
begin
  var Usual := 'gpg';
  if Format = 'x509' then
    Usual := 'gpgsm'
  else if Format = 'ssh' then
    Usual := 'ssh-keygen';
  Result := Repo.Config.Get('gpg.' + Format + '.program');
  if (Result = '') and (Format = 'openpgp') then
    Result := Repo.Config.Get('gpg.program');
  if Result = '' then
    Result := Usual;
  Result := ExpandHome(Result);
end;

function StartProgram(
  const Repo: TRepo;
  const Format: string;
  const Args: TArray<string>
): TCommand;
begin
  var Name := ProgramOf(Repo, Format);
  if FindProgram(Name) = '' then
    raise EPit.CreateError('cannot run ' + Name + ': No such file or directory', 128);
  FlushOutput;
  Result := TCommand.Create(Name).Args(Args);
  if Repo.WorkTree <> '' then
    Result.Dir(Repo.WorkTree);
end;

function TempFile(const Data: TBytes): string;
begin
  Inc(TempCount);
  Result := TempDirectory + '/.pit-sign-' + GetProcessId.ToString + '-' + TempCount.ToString;
  WriteNewFile(Result, Data);
  // Only the user may read it, and ssh wants a key to be like that
  if not IsWindows then
    TFile.SetPermissions(
      Result,
      [TFilePermission.fpOwnerRead, TFilePermission.fpOwnerWrite]
    );
end;

function WantsSignature(const Repo: TRepo; Option, NoOption: Boolean): Boolean;
begin
  Result := Option or not NoOption and Repo.Config.GetBool('commit.gpgsign', False);
end;

{ Making signatures }

function SigningKey(const Repo: TRepo; const Format, Given: string): string;
begin
  Result := Given;
  if Result = '' then
    Result := Repo.Config.Get('user.signingkey');
  if Result <> '' then
    Exit;
  if Format <> 'ssh' then
    Exit(Repo.CommitterIdent.Substring(0, Repo.CommitterIdent.LastIndexOf('>') + 1));
  var Line := Repo.Config.Get('gpg.ssh.defaultkeycommand');
  if Line = '' then
    raise EPit.Create(
      'either user.signingkey or gpg.ssh.defaultKeyCommand needs to be configured'
    );
  FlushOutput;
  var Output := ShellCommand(Line, []).Stdin(TStdio.Null).Stderr(TStdio.Inherit).Output(False);
  var Found := FirstLine(Output.StdoutText).Trim;
  if not Output.Status.Success then
    raise EPit.CreateFmt('gpg.ssh.defaultKeyCommand failed: %s %s', [Line, Found]);
  if not (Found.StartsWith('key::') or Found.StartsWith('ssh-')) then
    raise EPit.CreateFmt(
      'gpg.ssh.defaultKeyCommand succeeded but returned no keys: %s %s',
      [Found, '']
    );
  Result := Found;
end;

function SignWithSsh(const Repo: TRepo; const Data: TBytes; const Key: string): string;
begin
  var Contents := TempFile(Data);
  var KeyFile := '';
  var HasTemp := False;
  try
    // The key itself is in place of its file when it starts like this
    if Key.StartsWith('key::') or Key.StartsWith('ssh-') then
    begin
      var Text := Key;
      if Text.StartsWith('key::') then
        Text := Text.Substring(5);
      KeyFile := TempFile(BytesOf(Text));
      HasTemp := True;
    end
    else
      KeyFile := ExpandHome(Key);
    var Args: TArray<string> := ['-Y', 'sign', '-n', 'git', '-f', KeyFile];
    if HasTemp then
      Args := Args + ['-U'];
    var Output := StartProgram(Repo, 'ssh', Args + [Contents]).Stdin(TStdio.Null).Output(False);
    if not Output.Status.Success then
    begin
      if Output.StderrText.Contains('usage:') then
        Note(
          'error: ssh-keygen -Y sign is needed for ssh signing (available in openssh version 8.2p1+)'
        );
      raise EPit.CreateError(Output.StderrText, 128);
    end;
    Result := TextOf(ReadFile(Contents + '.sig')).Replace(#13#10, NewLine);
  finally
    RemoveFile(Contents);
    RemoveFile(Contents + '.sig');
    if HasTemp then
      RemoveFile(KeyFile);
  end;
end;

function SignContents(const Repo: TRepo; const Data: TBytes; const Key: string): string;
begin
  var Format := FormatOf(Repo);
  var Name := SigningKey(Repo, Format, Key);
  if Format = 'ssh' then
    Exit(SignWithSsh(Repo, Data, Name));
  var Output := StartProgram(Repo, Format, ['--status-fd=2', '-bsau', Name])
      .Input(Data)
      .Output(
        False
      );
  var IsMade := (NewLine + Output.StderrText).Contains(#10'[GNUPG:] SIG_CREATED ');
  if not Output.Status.Success or not IsMade then
    raise EPit.CreateError('gpg failed to sign the data:'#10 + Output.StderrText, 128);
  // Windows may give CR LF
  Result := Output.StdoutText.Replace(#13#10, NewLine);
end;

function HeaderName: string;
begin
  Result := 'gpgsig';
  if ObjectFormat <> 'sha1' then
    Result := 'gpgsig-' + ObjectFormat;
end;

function SignCommit(const Repo: TRepo; const Data: TBytes; const Key: string): TBytes;
begin
  var Signature := '';
  try
    Signature := SignContents(Repo, Data, Key);
  except
    on E: EPit do
    begin
      // An error of the program, not one of the configuration
      if E.Prefix <> 'error: ' then
        raise;
      Note(E.Prefix + E.Message);
      raise EPit.Create('failed to write commit object');
    end;
  end;
  // After the other headers
  var Stop := 0;
  while (Stop + 1 < Length(Data)) and not ((Data[Stop] = 10) and (Data[Stop + 1] = 10)) do
    Inc(Stop);
  var Target := TByteBuilder.Create;
  Target.Add(Data, 0, Stop + 1);
  Target.AddLine(HeaderName + ' ' + Chomp(Signature).Replace(NewLine, NewLine + ' '));
  Target.Add(Data, Stop + 1, Length(Data) - Stop - 1);
  Result := Target.ToBytes;
end;

function SignTag(const Repo: TRepo; const Data: TBytes; const Key: string): TBytes;
begin
  try
    Result := Data + BytesOf(SignContents(Repo, Data, Key));
  except
    on E: EPit do
    begin
      if E.Prefix <> 'error: ' then
        raise;
      Note(E.Prefix + E.Message);
      var Text := TextOf(Data);
      WriteText(
        Repo.GitPath('TAG_EDITMSG'),
        Text.Substring(Text.IndexOf(NewLine + NewLine) + 2)
      );
      var Path := Repo.GitPath('TAG_EDITMSG');
      if (Repo.WorkTree <> '') and Path.StartsWith(Repo.WorkTree + '/') then
        Path := Path.Substring(Length(Repo.WorkTree) + 1);
      raise EPit.CreateError(
        'unable to sign the tag'#10'The tag message has been left in ' + Path,
        128
      );
    end;
  end;
end;

{ Checking signatures }

const
  Starts: array[0..3] of string = (
    '-----BEGIN PGP SIGNATURE-----',
    '-----BEGIN PGP MESSAGE-----',
    '-----BEGIN SIGNED MESSAGE-----',
    '-----BEGIN SSH SIGNATURE-----'
  );

function FormatOfSignature(const Signature: string): string;
begin
  if Signature.StartsWith(Starts[3]) then
    Result := 'ssh'
  else if Signature.StartsWith(Starts[2]) then
    Result := 'x509'
  else
    Result := 'openpgp';
end;

procedure SplitSignature(const Text: string; out Payload, Signature: string);
begin
  Payload := Text;
  Signature := '';
  // The last one counts
  var At := -1;
  for var Start in Starts do
  begin
    var From := 0;
    while True do
    begin
      var Found := Text.IndexOf(Start, From);
      if Found < 0 then
        Break;
      if ((Found = 0) or (Text[Found] = #10)) and (Found > At) then
        At := Found;
      From := Found + 1;
    end;
  end;
  if At < 0 then
    Exit;
  Payload := Text.Substring(0, At);
  Signature := Text.Substring(At);
end;

// Reads the lines for programs (GnuPG, doc/DETAILS)
procedure ReadGpgStatus(var Check: TSignatureCheck);
begin
  Check.Status := 'E';
  for var Line in Check.Raw.Split([NewLine]) do
  begin
    if not Line.StartsWith('[GNUPG:] ') then
      Continue;
    var Words := Line.Substring(9).TrimRight([#13]).Split([' ']);
    // The words after the second one are a name
    var Rest := '';
    if Length(Words) > 2 then
      Rest := string.Join(' ', Copy(Words, 2, Length(Words)));
    case Words[0] of
      'GOODSIG', 'BADSIG', 'EXPSIG', 'EXPKEYSIG', 'REVKEYSIG':
      begin
        case Words[0] of
          'GOODSIG': Check.Status := 'G';
          'BADSIG': Check.Status := 'B';
          'EXPSIG': Check.Status := 'X';
          'EXPKEYSIG': Check.Status := 'Y';
        else
          Check.Status := 'R';
        end;
        if Length(Words) > 1 then
          Check.Key := Words[1];
        Check.Signer := Rest;
      end;
      'ERRSIG':
      begin
        Check.Status := 'E';
        if Length(Words) > 1 then
          Check.Key := Words[1];
      end;
      'VALIDSIG':
      begin
        if Length(Words) > 1 then
          Check.Fingerprint := Words[1];
        if Length(Words) > 10 then
          Check.PrimaryFingerprint := Words[10];
      end;
      'TRUST_NEVER': Check.Trust := TTrustLevel.Never;
      'TRUST_MARGINAL': Check.Trust := TTrustLevel.Marginal;
      'TRUST_FULLY': Check.Trust := TTrustLevel.Fully;
      'TRUST_ULTIMATE': Check.Trust := TTrustLevel.Ultimate;
    end;
  end;
  if (Check.Status = 'G') and (Check.Trust <= TTrustLevel.Never) then
    Check.Status := 'U';
end;

function CheckWithSsh(
  const Repo: TRepo;
  const Payload: TBytes;
  const SignaturePath: string;
  const Seconds: Int64
): TSignatureCheck;
begin
  Result := Default(TSignatureCheck);
  Result.Status := NotSigned;
  var Allowed := ExpandHome(Repo.Config.Get('gpg.ssh.allowedsignersfile'));
  if (Allowed = '') or not IsFile(Repo.FullPath(Allowed)) and not IsFile(Allowed) then
  begin
    Note(
      'error: gpg.ssh.allowedSignersFile needs to be configured and exist for ssh signature ' +
          'verification'
    );
    Exit;
  end;
  // In the time of this computer
  var Zone := LocalZone(Seconds);
  var Date := FormatIsoDate(Seconds, Zone);
  var Time := '-Overify-time=' +
      Date.Substring(0, 19)
          .Replace('-', '')
          .Replace(':', '')
          .Replace(
            ' ',
            ''
          );
  Result.Status := 'B';
  var Found := StartProgram(
    Repo,
    'ssh',
    ['-Y', 'find-principals', '-f', Allowed, '-s', SignaturePath, Time]
  ).Stdin(TStdio.Null).Output(False);
  if Found.StderrText.Contains('usage:') then
    Note(
      'error: ssh-keygen -Y find-principals/verify is needed for ssh signature verification ' +
          '(available in openssh version 8.2p1+)'
    );
  var Principals: TArray<string> := [];
  if Found.Status.Success then
    for var Line in Found.StdoutText.Split([NewLine]) do
      if Line.Trim <> '' then
        Principals := Principals + [Line.Trim];
  var Text := '';
  var IsPassed := False;
  if Length(Principals) = 0 then
  begin
    // Nobody we know: whether it is a signature of the contents at all
    var Output := StartProgram(
      Repo,
      'ssh',
      ['-Y', 'check-novalidate', '-n', 'git', '-s', SignaturePath, Time]
    ).Input(Payload).Output(False);
    Text := Output.StdoutText + Found.StderrText + Output.StderrText;
  end
  else
    for var Principal in Principals do
    begin
      var Args: TArray<string> := [
        '-Y',
        'verify',
        '-n',
        'git',
        '-f',
        Allowed,
        '-I',
        Principal,
        '-s',
        SignaturePath,
        Time
      ];
      var Revoked := ExpandHome(Repo.Config.Get('gpg.ssh.revocationfile'));
      if Revoked <> '' then
        if IsFile(JoinPath(Repo.WorkTree, Revoked)) then
          Args := Args + ['-r', Revoked]
        else
          Note(
            'warning: ssh signing revocation file configured but not found: ' + Revoked
          );
      var Output := StartProgram(Repo, 'ssh', Args).Input(Payload).Output(False);
      Text := Output.StdoutText + Output.StderrText;
      IsPassed := Output.Status.Success and Output.StdoutText.StartsWith('Good');
      if IsPassed then
        Break;
    end;
  Result.Output := Text;
  Result.Raw := Text;
  // `Good "git" signature for NAME with TYPE key FINGERPRINT`
  var Line := FirstLine(Text).TrimRight([#13]);
  var KeyAt := Line.LastIndexOf(' key ');
  if Line.StartsWith('Good "git" signature for ') and (Length(Principals) > 0) then
  begin
    Result.Passed := IsPassed;
    Result.Status := 'G';
    Result.Trust := TTrustLevel.Fully;
    var With_ := Line.LastIndexOf(' with ');
    if With_ > 25 then
      Result.Signer := Line.Substring(25, With_ - 25);
  end
  else if Line.StartsWith('Good "git" signature with ') then
    Result.Status := 'U'
  else
    Exit;
  if KeyAt >= 0 then
  begin
    Result.Fingerprint := Line.Substring(KeyAt + 5);
    Result.Key := Result.Fingerprint;
  end;
end;

function CheckSignature(
  const Repo: TRepo;
  const Payload: TBytes;
  const Signature: string;
  const Seconds: Int64
): TSignatureCheck;
begin
  Result := Default(TSignatureCheck);
  Result.Status := NotSigned;
  if Signature = '' then
  begin
    Result.Payload := Payload;
    Exit;
  end;
  var Format := FormatOfSignature(Signature);
  var Path := TempFile(BytesOf(Signature));
  try
    if Format = 'ssh' then
      Result := CheckWithSsh(Repo, Payload, Path, Seconds)
    else
    begin
      var Args: TArray<string> := ['--status-fd=1', '--verify', Path, '-'];
      if Format = 'openpgp' then
        Args := ['--keyid-format=long'] + Args;
      var Output := StartProgram(Repo, Format, Args).Input(Payload).Output(False);
      Result.Raw := Output.StdoutText;
      Result.Output := Output.StderrText;
      Result.Passed := Output.Status.Success;
      ReadGpgStatus(Result);
    end;
  finally
    RemoveFile(Path);
  end;
  Result.Payload := Payload;
  Result.HasSignature := True;
end;

// The commit without its signature, and the signature
procedure SplitCommit(const Data: TBytes; out Payload: TBytes; out Signature: string);
begin
  var Utf8 := IsUtf8(Data);
  var Text := ToLossless(Data, Utf8);
  var Head := Text.IndexOf(NewLine + NewLine);
  if Head < 0 then
    Head := Length(Text);
  var Kept := '';
  Signature := '';
  var IsOurs := False;
  var IsOther := False;
  for var Line in Text.Substring(0, Head).Split([NewLine]) do
  begin
    if Line.StartsWith(' ') and (IsOurs or IsOther) then
    begin
      if IsOurs then
        Signature := Signature + Line.Substring(1) + NewLine;
      Continue;
    end;
    IsOurs := Line.StartsWith(HeaderName + ' ');
    // The signature for the names of the other kind is not part of the contents either
    IsOther := not IsOurs and (Line.StartsWith('gpgsig ') or Line.StartsWith('gpgsig-sha256 '));
    if IsOurs then
      Signature := Line.Substring(Length(HeaderName) + 1) + NewLine
    else if not IsOther then
      Kept := Kept + Line + NewLine;
  end;
  Payload := FromLossless(Kept + Text.Substring(Head + 1), Utf8);
end;

function CheckCommit(const Repo: TRepo; const Id: TOid): TSignatureCheck;
begin
  if Checked.TryGetValue(Id, Result) then
    Exit;
  var Payload: TBytes;
  var Signature: string;
  SplitCommit(Repo.Objects.ReadKind(Id, TObjectKind.Commit), Payload, Signature);
  var Commit := Repo.Objects.ReadCommit(Id);
  Result := CheckSignature(Repo, Payload, Signature, Commit.Time);
  Checked.AddOrSetValue(Id, Result);
end;

function CheckTag(const Repo: TRepo; const Id: TOid): TSignatureCheck;
begin
  var Data := Repo.Objects.ReadKind(Id, TObjectKind.Tag);
  var Utf8 := IsUtf8(Data);
  var Payload: string;
  var Signature: string;
  SplitSignature(ToLossless(Data, Utf8), Payload, Signature);
  var Name: string;
  var Email: string;
  var Time: Int64;
  var Zone: string;
  SplitIdent(ParseTag(Data).Tagger, Name, Email, Time, Zone);
  Result := CheckSignature(Repo, FromLossless(Payload, Utf8), Signature, Time);
end;

procedure RequireSignature(const Repo: TRepo; const Id: TOid; Quiet: Boolean);
begin
  var Check := CheckCommit(Repo, Id);
  var Name := Repo.Objects.Abbreviate(Id);
  var IsGiven: Boolean;
  var Minimum := MinimumTrust(Repo, IsGiven);
  // Without a setting a key nobody vouches for is not enough
  if (Check.Status = 'U') and not (IsGiven and Check.Passed) or
      Check.IsGood and (Check.Trust < Minimum) then
    raise EPit.CreateFmt(
      'Commit %s has an untrusted GPG signature, allegedly by %s.',
      [Name, Check.Signer]
    );
  case Check.Status of
    'G', 'U': ;
    'B':
      raise EPit.CreateFmt(
        'Commit %s has a bad GPG signature allegedly by %s.',
        [Name, Check.Signer]
      );
  else
    raise EPit.CreateFmt('Commit %s does not have a GPG signature.', [Name]);
  end;
  if not Quiet then
    EmitLine('Commit ' + Name + ' has a good GPG signature by ' + Check.Signer);
end;

{ Commands }

function IsAccepted(const Repo: TRepo; const Check: TSignatureCheck): Boolean;
begin
  var UnusedFlag: Boolean;
  var Minimum := MinimumTrust(Repo, UnusedFlag);
  Result := Check.IsGood and (Check.Trust >= Minimum);
end;

procedure ShowCheck(const Check: TSignatureCheck; WithPayload, AsRaw: Boolean);
begin
  if WithPayload and Check.HasSignature then
    EmitBytes(Check.Payload);
  FlushOutput;
  if AsRaw then
    ErrorBytes(BytesOf(Check.Raw))
  else
    ErrorBytes(BytesOf(Check.Output));
end;

function RunVerifyCommit(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'v|verbose raw');
  var Repo := Context.Repo;
  var UnusedFlag: Boolean;
  MinimumTrust(Repo, UnusedFlag);
  if Length(Args.All) = 0 then
    raise EPit.CreateError('usage: pit verify-commit [-v | --verbose] [--raw] <commit>...', 129);
  Result := 0;
  for var Name in Args.All do
  begin
    var Id: TOid;
    if not TryResolve(Repo, Name, Id) then
    begin
      Note('error: commit ''' + Name + ''' not found.');
      Result := 1;
      Continue;
    end;
    if not Repo.Objects.TryPeel(Id, TObjectKind.Commit, Id) then
    begin
      Note(
        'error: ' + Name + ': cannot verify a non-commit object of type ' +
            KindNames[Repo.Objects.Read(Id).Kind] + '.'
      );
      Result := 1;
      Continue;
    end;
    var Check := CheckCommit(Repo, Id);
    ShowCheck(Check, Args.Has('verbose'), Args.Has('raw'));
    if not IsAccepted(Repo, Check) then
      Result := 1;
  end;
end;

function VerifyTag(const Repo: TRepo; const Name: string; WithPayload, AsRaw: Boolean): Boolean;
begin
  var Id: TOid;
  if not TryResolve(Repo, Name, Id) then
  begin
    Note('error: tag ''' + Name + ''' not found.');
    Exit(False);
  end;
  var Kind := Repo.Objects.Read(Id).Kind;
  if Kind <> TObjectKind.Tag then
  begin
    Note(
      'error: ' + Name + ': cannot verify a non-tag object of type ' + KindNames[Kind] + '.'
    );
    Exit(False);
  end;
  var Check := CheckTag(Repo, Id);
  if not Check.HasSignature then
  begin
    if WithPayload then
      EmitBytes(Check.Payload);
    Note('error: no signature found');
    Exit(False);
  end;
  ShowCheck(Check, WithPayload, AsRaw);
  Result := IsAccepted(Repo, Check);
end;

function RunVerifyTag(const Context: TContext): Integer;
begin
  var Args := TArgs.Create(Context.Arguments, 'v|verbose raw');
  if Length(Args.All) = 0 then
    raise EPit.CreateError('usage: pit verify-tag [-v | --verbose] [--raw] <tag>...', 129);
  Result := 0;
  for var Name in Args.All do
    if not VerifyTag(Context.Repo, Name, Args.Has('verbose'), Args.Has('raw')) then
      Result := 1;
end;

procedure RegisterSigning;
begin
  RegisterCommand('verify-commit', 'Check the signatures of commits', RunVerifyCommit);
  RegisterCommand('verify-tag', 'Check the signatures of tags', RunVerifyTag);
end;

initialization
  Checked := TDictionary<TOid, TSignatureCheck>.Create;
finalization
  Checked.Free;
end.
