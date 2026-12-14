unit Left;

interface
uses Base;

function LeftValue: Integer;

implementation

var seen: Integer;          { Base.Inits when Left was initialised }

function LeftValue: Integer;
begin
  LeftValue := 10 * seen + Base.Inits
end;

begin
  seen := Inits;
  Note('Left')
end.
