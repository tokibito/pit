unit Pit.Command;

// What every command gets, and the table of the commands.

interface

uses
  Pit.Base,
  Pit.Config,
  Pit.Repo,
  System.Generics.Collections;

type
  TContext = class(TRefObject)
  private
    FRepo: TRepo;
    function GetRepo: TRepo;
  public
    Directory: string;
    // `-c name=value`
    Overrides: TArray<string>;
    Arguments: TArray<string>;
    // A path of the user as an absolute one
    function FullPath(const Path: string): string;
    // For commands that also work without a repository: takes over the object names of the one
    // here if there is one, or else the given ones (sha1 when Name is empty)
    procedure AdoptObjectFormat(const Name: string = '');
    // Forgets the repository, whose configuration has changed
    procedure Reopen;
    // The configuration of the repository here, or without one the global one
    function Config: TConfig;
    function GlobalConfig: TConfig;
    property Repo: TRepo read GetRepo;
  end;

  // Returns the exit code
  TCommandProc = function(const Context: TContext): Integer;

var
  // Called with the repository a command works in. Units that need it can not be used from here.
  RepoOpened: reference to procedure(const Repo: TRepo);

procedure RegisterCommand(const Name, Summary: string; const Proc: TCommandProc);
function FindCommand(const Name: string; out Proc: TCommandProc): Boolean;
function CommandList: string;
function CommandSummary(const Name: string): string;
function CommandNames: TArray<string>;
// Runs a command for another one, in the repository of the program
function RunOther(const Name: string; const Arguments: TArray<string>): Integer;

var
  // What the program was started with
  MainContext: TContext;

implementation

uses
  Pit.Files,
  Pit.Oid,
  Pit.Platform,
  System.SysUtils;

type
  TCommandItem = record
    Name: string;
    Summary: string;
    Proc: TCommandProc;
  end;

var
  Commands: TArray<TCommandItem>;

function TContext.GetRepo: TRepo;
begin
  if FRepo = nil then
  begin
    FRepo := FindRepo(Directory, Overrides);
    if Assigned(RepoOpened) then
      RepoOpened(FRepo);
  end;
  Result := FRepo;
end;

procedure TContext.AdoptObjectFormat(const Name: string);
begin
  try
    GetRepo;
  except
    on EPit do
      if Name <> '' then
        UseObjectFormat(Name);
  end;
end;

function TContext.GlobalConfig: TConfig;
begin
  Result := TConfig.Create;
  Result.LoadAll('');
  ApplyOverrides(Result, Overrides);
end;

function TContext.Config: TConfig;
begin
  try
    Result := GetRepo.Config;
  except
    on EPit do
      Result := GlobalConfig;
  end;
end;

procedure TContext.Reopen;
begin
  FRepo := nil;
end;

function TContext.FullPath(const Path: string): string;
begin
  Result := JoinPath(Directory, SlashPath(Path));
end;

procedure RegisterCommand(const Name, Summary: string; const Proc: TCommandProc);
begin
  var Item := Default(TCommandItem);
  Item.Name := Name;
  Item.Summary := Summary;
  Item.Proc := Proc;
  Commands := Commands + [Item];
end;

function FindCommand(const Name: string; out Proc: TCommandProc): Boolean;
begin
  Proc := nil;
  for var Item in Commands do
    if Item.Name = Name then
    begin
      Proc := Item.Proc;
      Exit(True);
    end;
  Result := False;
end;

function CommandSummary(const Name: string): string;
begin
  Result := '';
  for var Item in Commands do
    if Item.Name = Name then
      Result := Item.Summary;
end;

function CommandNames: TArray<string>;
begin
  Result := [];
  for var Item in Commands do
    Result := Result + [Item.Name];
  TArray.Sort<string>(Result);
end;

function RunOther(const Name: string; const Arguments: TArray<string>): Integer;
begin
  var Proc: TCommandProc;
  if not FindCommand(Name, Proc) then
    raise EPit.CreateFmt('BUG: no command %s', [Name]);
  var Before := MainContext.Arguments;
  MainContext.Arguments := Arguments;
  try
    Result := Proc(MainContext);
  finally
    MainContext.Arguments := Before;
  end;
end;

function CommandList: string;
begin
  Result := '';
  for var Item in Commands do
    Result := Result + '  ' + Item.Name.PadRight(14) + Item.Summary + NewLine;
end;

end.
