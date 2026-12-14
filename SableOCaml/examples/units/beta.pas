unit Beta;

interface

const
  Name = 'beta';
  Size = 5;
var
  Count: Integer;

function Value: Integer;
procedure Bump;

implementation

{ Private names of the same spelling as Alpha's are no trouble: they are
  local to this unit's object file. }
var hidden: Integer;

function Value: Integer;
begin
  Value := 200 + Count
end;

procedure Bump;
begin
  hidden := hidden + 1;
  Count := Count + 10 * hidden
end;

begin
  Count := 2
end.
