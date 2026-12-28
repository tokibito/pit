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

procedure RegisterCommand(const Name, Summary: string; const Proc: TCommandProc);
function FindCommand(const Name: string; out Proc: TCommandProc): Boolean;
function CommandList: string;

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
    FRepo := FindRepo(Directory, Overrides);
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

function CommandList: string;
begin
  Result := '';
  for var Item in Commands do
    Result := Result + '  ' + Item.Name.PadRight(14) + Item.Summary + NewLine;
end;

end.
