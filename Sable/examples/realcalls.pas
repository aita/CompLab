program RealCalls;
{ Reals live across calls (doc/08-regalloc.md §13): on x86-64, where a call
  clobbers every xmm register, -O splits a real around its calls when a store
  before them and a load after them cost less than spilling it everywhere. }
var
  calls: Integer;

{ Recursive, and not in tail position, so never inlined: every use is a real call. }
function Half(x: Real; n: Integer): Real;
begin
  calls := calls + 1;
  if n <= 0 then Half := x
  else Half := Half(x, n - 1) * 0.5
end;

procedure Touch;
begin
  calls := calls + 1;
  if calls < 0 then begin Touch; calls := calls - 1 end
end;

{ x is used many times after one call: split once, loaded once. }
function Many(x: Real): Real;
var y: Real;
begin
  y := Half(x, 1);
  Many := x * x + x * y - x / 3.0 + x
end;

{ Two calls in a row with nothing between: one save and one restore. }
function Row(x: Real): Real;
begin
  x := x + 1.0;
  Touch;
  Touch;
  Touch;
  Row := x * x + x
end;

{ s lives across the call in the loop and is used once an iteration: spilling
  it costs no more than splitting it, so it stays spilled. }
function Sum(n: Integer): Real;
var s: Real; i: Integer;
begin
  s := 0.0;
  for i := 1 to n do s := s + Half(i, 2);
  Sum := s
end;

{ a and b both cross each call; b is an argument of the second as well. }
function Both(a, b: Real): Real;
var c: Real;
begin
  c := Half(a, 2);
  c := c + Half(b, 1) * a;
  Both := a * b - c + b
end;

{ A real across a call in a branch only. }
function Branchy(x: Real; k: Integer): Real;
var r: Real;
begin
  r := x * 2.0;
  if k > 0 then begin
    Touch;
    r := r + x * r
  end;
  Branchy := r - x
end;

var k: Integer; t: Real;
begin
  calls := 0;
  WriteLn(Many(3.0):0:6);
  WriteLn(Row(2.5):0:6);
  WriteLn(Sum(10):0:6);
  WriteLn(Both(1.5, -2.25):0:6);
  t := 0.0;
  for k := -2 to 2 do t := t + Branchy(k * 0.75, k);
  WriteLn(t:0:6);
  WriteLn(Both(1.0e300, 1.0e-300));
  WriteLn(calls)
end.
