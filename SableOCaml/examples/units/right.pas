unit Right;

interface
uses Base;

function RightValue: Integer;

implementation

var seen: Integer;

function RightValue: Integer;
begin
  RightValue := 10 * seen + Inits
end;

begin
  seen := Base.Inits;
  Note('Right')
end.
