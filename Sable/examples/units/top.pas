{ A unit over the diamond: it uses Right before Left (and Base, for Note:
  a unit does not see what the units it uses use). By the time Top is
  initialised the others already are, so the order stays Base, Left, Right. }
unit Top;

interface
uses Base, Right, Left;

function Sum: Integer;

implementation

function Sum: Integer;
begin
  Sum := LeftValue + RightValue
end;

begin
  Note('Top')
end.
