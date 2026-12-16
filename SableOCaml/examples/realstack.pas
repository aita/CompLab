program RealStack;
{ Real temps (not constants) passed past the eighth real argument, which go on
  the stack: computed values, variables, a loop, a recursive call and a nested
  routine with a static link, mixed with integers past the eighth of theirs. }
var
  i: Integer;
  x, y, acc: Real;
  r: array[1..12] of Real;

function Ten(n: Integer; a1, a2, a3, a4, a5, a6, a7, a8, a9, a10: Real): Real;
begin
  if n > 0 then Ten := Ten(n - 1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a1 * 2) - a9
  else Ten := a1 + 2 * a2 + 3 * a3 + 4 * a4 + 5 * a5 + 6 * a6 + 7 * a7 + 8 * a8 + 9 * a9 + 10 * a10
end;

function Both(a1: Real; i1: Integer; a2, a3, a4, a5, a6, a7, a8: Real; i2, i3, i4, i5, i6, i7: Integer;
              a9: Real; i8, i9: Integer; a10: Real; i10: Integer): Real;
begin
  Both := a1 + a2 + a3 + a4 + a5 + a6 + a7 + a8 + a9 * 1000 + a10 * 100000
          + i1 + i2 + i3 + i4 + i5 + i6 + i7 + i8 + i9 * 7 + i10 * 11
end;

function Down(n: Integer; a1, a2, a3, a4, a5, a6, a7, a8, a9, a10: Real): Real;
begin
  if n = 0 then Down := a9 - a10
  else Down := 1 + Down(n - 1, a2, a3, a4, a5, a6, a7, a8, a9, a10 * 0.5, a1 + a9)
end;

function Outer(k: Real): Real;
var t: Real;
  function Inner(a1, a2, a3, a4, a5, a6, a7, a8, a9: Real): Real;
  begin
    Inner := t * (a1 + a2 + a3 + a4 + a5 + a6 + a7 + a8) + a9
  end;
begin
  t := k * 2;
  Outer := Inner(k, k, k, k, k, k, k, k, t / 3)
end;

begin
  x := 1.5; y := -0.25;
  for i := 1 to 12 do r[i] := i / 8;
  x := x + r[3]; y := y * r[5];
  WriteLn(Ten(2, x, y, x, y, x, y, x, y, x * y, x / y):0:6);
  acc := 0;
  for i := 1 to 3 do
    acc := acc + Ten(i, r[i], r[i + 1], r[i + 2], r[i + 3], r[i + 4], r[i + 5], r[i + 6], r[i + 7], r[i + 8], r[i + 9]);
  WriteLn(acc:0:6);
  WriteLn(Both(r[1], 1, y, x, y, x, y, x, y, 2, 3, 4, 5, 6, i, x + y, i * 2, i - 1, y * y, 9):0:6);
  WriteLn(Down(5, 1, 2, 3, 4, 5, 6, 7, 8, x * r[2], y + r[i - 1]):0:6);
  WriteLn(Outer(x):0:6, ' ', Outer(y):0:6)
end.
