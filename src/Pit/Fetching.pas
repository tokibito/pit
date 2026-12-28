unit Pit.Fetching;

// Gets objects from another repository and keeps the boundary of a shallow history. Used by
// clone, fetch and pull.

interface

uses
  Pit.Base,
  Pit.Oid,
  Pit.Output,
  Pit.RefSpecs,
  Pit.Repo,
  Pit.Transport;

type
  // The options `--depth` and the like
  TDepthLimit = record
    Depth: Integer;
    IsRelative: Boolean;
    Since: Int64;
    ExcludedRefs: TArray<string>;
    class function FromArgs(const Args: TArgs; const Repo: TRepo): TDepthLimit; static;
    function IsSet: Boolean;
  end;

  TDownload = record
    Remote: TRemote;
    // What the other side has
    Refs: TArray<TRemoteRef>;
    // What is wanted of it, with the names for the mark of a pack of a partial clone
    Wanted: TArray<TRemoteRef>;
    Limit: TDepthLimit;
    Filter: string;
    IsPromisor: Boolean;
    // As if nothing were here (--refetch)
    IsFresh: Boolean;
    // Do not store as loose objects
    KeepsPack: Boolean;
    // Take over the boundary of the other side, as a clone does
    TakesShallow: Boolean;
    // --reject-shallow
    RejectsShallow: Boolean;
    // Commits or patterns of references to negotiate with, instead of all
    Tips: TArray<string>;
    // Wanted objects whose history would need a new boundary, which is not taken over
    Refused: TArray<TOid>;
  end;

const
  DepthOptions = ' depth= deepen= shallow-since= shallow-exclude= unshallow ';

// Gets what is missing. Returns whether something was asked for
function Run(const Repo: TRepo; var Download: TDownload): Boolean;
// Opens the remote with the options that fetches have in common
function OpenForFetch(
  const Repo: TRepo;
  const Directory: string;
  const Settings: TRemoteSettings;
  const Args: TArgs
): TRemote;

// Whether the last of the options `--NAME` and `--no-NAME` is the given one
function LastOption(const Arguments: TArray<string>; const Name: string): string;
// Whether to ask for messages about the progress
function WantsProgress(const Args: TArgs; const Arguments: TArray<string>): Boolean;

implementation

uses
  Pit.Connected,
  Pit.Dates,
  Pit.Files,
  Pit.History,
  Pit.Negotiation,
  Pit.Objects,
  Pit.Pack,
  Pit.PackWriter,
  Pit.Promisors,
  Pit.Refs,
  Pit.Revisions,
  Pit.Serving,
  Pit.Wild,
  Puy.Console,
  System.Generics.Collections,
  System.SysUtils;

function TDepthLimit.IsSet: Boolean;
begin
  Result := (Depth > 0) or (Since > 0) or (Length(ExcludedRefs) > 0);
end;

class function TDepthLimit.FromArgs(const Args: TArgs; const Repo: TRepo): TDepthLimit;
begin
  Result := Default(TDepthLimit);
  var IsShallow := (Repo <> nil) and (Length(Repo.Objects.ShallowIds) > 0);
  if Args.Has('unshallow') then
  begin
    if Args.Has('depth') then
      raise EPit.Create('options ''--depth'' and ''--unshallow'' cannot be used together');
    if not IsShallow then
      raise EPit.Create('--unshallow on a complete repository does not make sense');
    Result.Depth := InfiniteDepth;
  end;
  if Args.Has('deepen') then
  begin
    if Args.Has('depth') then
      raise EPit.Create('options ''--deepen'' and ''--depth'' cannot be used together');
    if Args.Has('unshallow') then
      raise EPit.Create('options ''--deepen'' and ''--unshallow'' cannot be used together');
    if not TryStrToInt(Args.Get('deepen'), Result.Depth) or (Result.Depth < 0) then
      raise EPit.Create('negative depth in --deepen is not supported');
    Result.IsRelative := True;
  end;
  if Args.Has('depth') then
    if not TryStrToInt(Args.Get('depth'), Result.Depth) or (Result.Depth < 1) then
      raise EPit.CreateFmt('depth %s is not a positive number', [Args.Get('depth')]);
  if Args.Has('shallow-since') then
    Result.Since := SecondsAgo(Args.Get('shallow-since'));
  Result.ExcludedRefs := Args.GetAll('shallow-exclude');
end;

function LastOption(const Arguments: TArray<string>; const Name: string): string;
begin
  Result := '';
  for var Text in Arguments do
  begin
    if Text = '--' then
      Break;
    if (Text = '--' + Name) or (Text = '--no-' + Name) then
      Result := Text;
  end;
end;

function WantsProgress(const Args: TArgs; const Arguments: TArray<string>): Boolean;
begin
  case LastOption(Arguments, 'progress') of
    '--progress': Exit(True);
    '--no-progress': Exit(False);
  end;
  Result := not Args.Has('quiet') and TConsole.IsTerminal(TStandardStream.Error);
end;

function OpenForFetch(
  const Repo: TRepo;
  const Directory: string;
  const Settings: TRemoteSettings;
  const Args: TArgs
): TRemote;
begin
  var Options := DefaultOptions;
  Options.Program_ := Args.Get('upload-pack', Settings.UploadPack);
  Options.Proxy := Settings.Proxy;
  Options.ServerOptions := Args.GetAll('server-option');
  Options.Quiet := Args.Has('quiet');
  if Args.Has('ipv4') then
    Options.AddressFamily := '-4'
  else if Args.Has('ipv6') then
    Options.AddressFamily := '-6';
  Result := OpenRemote(Settings.Url, Directory, Repo.Config, Options);
end;

// Which of the objects are here with all that they refer to
function CompleteOnes(
  const Repo: TRepo;
  const Ids: TArray<TOid>;
  const Tips: THashSet<TOid>
): THashSet<TOid>;
begin
  Result := THashSet<TOid>.Create;
  var Doubtful: TArray<TOid> := [];
  for var Id in Ids do
    if Tips.Contains(Id) then
      Result.Add(Id)
    // It may be left over from something that is gone, and lack what it refers to
    else if Repo.Objects.Exists(Id) then
      Doubtful := Doubtful + [Id];
  if Length(Doubtful) = 0 then
    Exit;
  var NeedsFiles := not IsPartial(Repo);
  var AreAll := CheckConnected(Repo.Objects, Doubtful, Tips.ToArray, [], NeedsFiles).IsComplete;
  for var Id in Doubtful do
    if AreAll or
        CheckConnected(Repo.Objects, [Id], Tips.ToArray, [], NeedsFiles).IsComplete then
      Result.Add(Id);
end;

function MakeNegotiator(
  const Repo: TRepo;
  const Download: TDownload;
  const Tips: THashSet<TOid>
): TNegotiator;
begin
  if Download.IsFresh or
      (Repo.Config.Get('fetch.negotiationalgorithm').ToLower = 'noop') then
    Exit(nil);
  Result := TNegotiator.Create(Repo.Objects);
  if Length(Download.Tips) > 0 then
  begin
    for var Text in Download.Tips do
    begin
      if HasWildcards(Text) then
      begin
        for var Item in Repo.Refs.List do
        begin
          var Id: TOid;
          if WildMatch(Text, Item.Name, False) and
              Repo.Objects.TryPeel(Item.Id, TObjectKind.Commit, Id) then
            Result.AddTip(Id);
        end;
        Continue;
      end;
      Result.AddTip(ResolveCommit(Repo, Text));
    end;
    Exit;
  end;
  for var Ref in Download.Refs do
  begin
    var Id: TOid;
    if Tips.Contains(Ref.Id) and Repo.Objects.TryPeel(Ref.Id, TObjectKind.Commit, Id) then
      Result.AddKnown(Id);
  end;
  for var Tip in Tips do
  begin
    var Id: TOid;
    if Repo.Objects.TryPeel(Tip, TObjectKind.Commit, Id) then
      Result.AddTip(Id);
  end;
end;

procedure UpdateShallow(const Repo: TRepo; const Request: TFetchRequest);
begin
  if (Length(Request.NewShallow) = 0) and (Length(Request.Unshallow) = 0) then
    Exit;
  var Kept: TArray<TOid> := [];
  for var Id in Repo.Objects.ShallowIds do
    if not TArray.Contains<TOid>(Request.Unshallow, Id) and
        not TArray.Contains<TOid>(Request.NewShallow, Id) then
      Kept := Kept + [Id];
  Repo.Objects.SetShallow(Kept + Request.NewShallow);
end;

function Run(const Repo: TRepo; var Download: TDownload): Boolean;
begin
  Download.Refused := [];
  var Tips := THashSet<TOid>.Create;
  var Seen := THashSet<TOid>.Create;
  try
    for var Item in Repo.Refs.List do
      if Repo.Objects.Exists(Item.Id) then
        Tips.Add(Item.Id);
    if not Repo.HeadCommit.IsZero and Repo.Objects.Exists(Repo.HeadCommit) then
      Tips.Add(Repo.HeadCommit);
    var Request := Default(TFetchRequest);
    var Lines := '';
    for var Item in Download.Wanted do
    begin
      Lines := Lines + Item.Id.ToHex + ' ' + Item.Name + NewLine;
      if Seen.Add(Item.Id) then
        Request.Wants := Request.Wants + [Item.Id];
    end;
    if not Download.IsFresh and not Download.Limit.IsSet then
    begin
      var Complete := CompleteOnes(Repo, Request.Wants, Tips);
      try
        var Missing: TArray<TOid> := [];
        for var Id in Request.Wants do
          if not Complete.Contains(Id) then
            Missing := Missing + [Id];
        Request.Wants := Missing;
      finally
        Complete.Free;
      end;
    end;
    if Length(Request.Wants) = 0 then
      Exit(False);
    Request.Negotiator := MakeNegotiator(Repo, Download, Tips);
    Request.Shallow := Repo.Objects.ShallowIds;
    Request.Depth := Download.Limit.Depth;
    Request.IsRelative := Download.Limit.IsRelative;
    Request.Since := Download.Limit.Since;
    Request.ExcludedRefs := Download.Limit.ExcludedRefs;
    Request.Filter := Download.Filter;
    Request.WantsTags := True;
    Download.Remote.Repo := Repo;
    var Pack := Download.Remote.Fetch(Request);
    if Download.RejectsShallow and not Download.Limit.IsSet and
        (Length(Request.NewShallow) > 0) then
      raise EPit.Create('source repository is shallow, reject to clone.');
    if Download.IsPromisor then
      SavePromisorPack(Repo, IndexPack(Repo.Objects, Pack), Lines)
    else if Download.KeepsPack then
      SavePack(Repo.Objects, IndexPack(Repo.Objects, Pack))
    else if BE32(Pack, 8) > 0 then
      StorePack(Repo, Pack, 'fetch');
    if Download.Limit.IsSet or Download.TakesShallow then
      UpdateShallow(Repo, Request)
    else if Length(Request.NewShallow) > 0 then
      // The other side is shallow itself: only what does not need its boundary is taken
      for var Id in Request.Wants do
      begin
        var Connection := CheckConnected(
          Repo.Objects,
          [Id],
          Tips.ToArray,
          Request.NewShallow,
          not Download.IsPromisor
        );
        if Length(Connection.NewShallow) > 0 then
          Download.Refused := Download.Refused + [Id];
      end;
    var Taken: TArray<TOid> := [];
    for var Id in Request.Wants do
      if not TArray.Contains<TOid>(Download.Refused, Id) then
        Taken := Taken + [Id];
    // Into an empty repository the pack was made for exactly this. Looking at all of its trees
    // would take as long as half of the clone.
    var Connection := CheckConnected(
      Repo.Objects,
      Taken,
      Tips.ToArray,
      [],
      not Download.IsPromisor and (Tips.Count > 0)
    );
    if not Connection.IsComplete then
      raise EPit.CreateFmt(
        '%s did not send all necessary objects'#10'fatal: missing %s',
        [Download.Remote.Url, Connection.Missing.ToHex]
      );
  finally
    Tips.Free;
    Seen.Free;
  end;
  Result := True;
end;

end.
