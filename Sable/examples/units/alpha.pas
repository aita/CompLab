unit Alpha;

interface

const
  Name = 'alpha';
  Size = 3;
type
  Level = (Lo, Mid, Hi);
var
  Count: Integer;

function Value: Integer;
procedure Bump;

implementation

function Value: Integer;
begin
  Value := 100 + Count
end;

procedure Bump;
begin
  Count := Count + 1
end;

begin
  Count := 1
end.
