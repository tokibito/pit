unit Pit.DirStat;

// The share of the changes in each directory (git-diff, `--dirstat`).

interface

type
  TDirStatMode = (Changes, Lines, Files);

  TDirStatRules = record
    Mode: TDirStatMode;
    // Directories with less are left out
    Permille: Integer;
    // Parents count what is in directories below that are shown
    Cumulative: Boolean;
    // `lines,10,cumulative`
    procedure Add(const Text: string);
    class function Default: TDirStatRules; static;
  end;

  TFileDamage = record
    Path: string;
    Damage: Int64;
  end;

// Lines such as `  12.3% src/`. Items are in the order of the paths
function DirStatText(const Items: TArray<TFileDamage>; const Rules: TDirStatRules): string;

implementation

uses
  Pit.Base,
  System.SysUtils;

class function TDirStatRules.Default: TDirStatRules;
begin
  Result := System.Default(TDirStatRules);
  Result.Permille := 30;
end;

procedure TDirStatRules.Add(const Text: string);
begin
  for var Item in Text.Split([',']) do
    case Item of
      '': ;
      'changes': Mode := TDirStatMode.Changes;
      'lines': Mode := TDirStatMode.Lines;
      'files': Mode := TDirStatMode.Files;
      'cumulative': Cumulative := True;
      'noncumulative': Cumulative := False;
    else
      var Number: Double;
      if not Double.TryParse(Item, Number) or (Number < 0) then
        raise EPit.CreateFmt(
          'Failed to parse --dirstat/-X option parameter:'#10'  Unknown dirstat parameter ''%s''',
          [Item]
        );
      Permille := Trunc(Number * 10 + 0.0001);
    end;
end;

function DirStatText(const Items: TArray<TFileDamage>; const Rules: TDirStatRules): string;
begin
  var Total: Int64 := 0;
  for var Item in Items do
    Inc(Total, Item.Damage);
  if Total = 0 then
    Exit('');
  var Text := '';
  var At := 0;
  // Returns what the parent still has to count
  var Gather: TFunc<string, Int64> := nil;
  Gather :=
      function(Folder: string): Int64
      begin
        var Sum: Int64 := 0;
        var Sources := 0;
        while (At < Length(Items)) and Items[At].Path.StartsWith(Folder) do
        begin
          var Rest := Items[At].Path.Substring(Length(Folder));
          var Slash := Rest.IndexOf('/');
          if Slash >= 0 then
          begin
            Inc(Sum, Gather(Folder + Rest.Substring(0, Slash + 1)));
            Inc(Sources);
          end
          else
          begin
            Inc(Sum, Items[At].Damage);
            Inc(At);
            Inc(Sources, 2);
          end;
        end;
        // A directory with a single directory in it has nothing of its own
        if (Folder <> '') and (Sources <> 1) and (Sum > 0) then
        begin
          var Share := Sum * 1000 div Total;
          if Share >= Rules.Permille then
          begin
            Text := Text + Format('%4d.%d%% ', [Share div 10, Share mod 10]) +
                QuotePath(Folder) + NewLine;
            if not Rules.Cumulative then
              Exit(0);
          end;
        end;
        Result := Sum;
      end;
  Gather('');
  Gather := nil;
  Result := Text;
end;

end.
