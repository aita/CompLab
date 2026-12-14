unit U;
interface
type T = 0..9; R = record f: Integer end;
const c = 3;
var x: Integer; y: R;
procedure Proc;
function F(i: Integer): Integer;
implementation
procedure Proc; begin end;
function F(i: Integer): Integer; begin F := i end;
end.
