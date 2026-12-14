unit U;
interface
type T = 0..9; R = record f: Integer end; PR = ^R; Col = (Red, Blue);
const c = 3; S = [1, 3, 5]; Greeting: string[8] = 'hey'; Tab: array[1..3] of Integer = (7, 8, 9);
var x: Integer; y: R;
procedure Proc;
function F(i: Integer): Integer;
procedure Swap(var a, b: Integer);
function Name(i: Integer): string;
implementation
const U2 = 2;
procedure Proc; begin WriteLn('proc') end;
function F(i: Integer): Integer; begin F := i * U2 end;
procedure Swap(var a, b: Integer); var t: Integer; begin t := a; a := b; b := t end;
function Name(i: Integer): string; begin Name := 'name' end;
begin x := 0 end.
