program RealSinCos;
{ Sin and Cos of the same value in one block, which -O computes with one call
  of SysReal.SinCos (doc/23-real.md §6), against Sin and Cos called apart, in
  routines that call and so are never inlined: the same bits for every value,
  -0, the infinities and NaN included. Also the calls around a value that
  changes between them, Sin twice, and Cos(Sin(x)): each pairs only with a
  call of the other function on the same value. }
var
  i, bad: Integer;
  x, zero, inf, nan: Real;
  v: array[1..24] of Real;

function SinOf(x: Real): Real; begin SinOf := Sin(x) end;
function CosOf(x: Real): Real; begin CosOf := Cos(x) end;

{ The same real: equal and of the same sign (1/x tells -0 from 0), or both NaN. }
function Same(a, b: Real): Boolean;
begin
  if a <> a then Same := b <> b
  else if a = 0 then Same := (b = 0) and ((1 / a > 0) = (1 / b > 0))
  else Same := a = b
end;

procedure Check(x: Real);
var s, c: Real;
begin
  s := Sin(x); c := Cos(x);               { one SinCos at -O }
  if not (Same(s, SinOf(x)) and Same(c, CosOf(x))) then
  begin
    WriteLn('differ at ', x);
    Inc(bad)
  end
end;

{ Cos first, then Sin: also one SinCos. }
function Polar(r, t: Real): Real;
begin
  Polar := r * Cos(t) + 2 * r * Sin(t)
end;

begin
  zero := 0; inf := 1 / zero; nan := zero / zero;
  v[1] := 0; v[2] := -zero; v[3] := inf; v[4] := -inf; v[5] := nan;
  v[6] := 5e-324; v[7] := 1e-9; v[8] := 0.7853981633974483; v[9] := 2.356194490192345;
  v[10] := 1.5707963267948966; v[11] := 3.141592653589793; v[12] := 4.71238898038469;
  v[13] := 6.283185307179586; v[14] := 1e6; v[15] := 1e15 + 0.5; v[16] := 1e22;
  v[17] := 1e300; v[18] := 1.7976931348623157e308; v[19] := -3.0; v[20] := 105414350.0;
  v[21] := -2.5e-5; v[22] := 0.6743; v[23] := 1647099.3291652855; v[24] := -0.1;
  bad := 0;
  for i := 1 to 24 do
  begin
    Check(v[i]); Check(-v[i]);
    WriteLn(v[i]:24, Sin(v[i]):24, Cos(v[i]):24)
  end;
  x := 0.5;
  for i := 1 to 2000 do
  begin
    Check(x); Check(x * 1e8);
    x := x * 1.0137 + 0.01
  end;
  WriteLn(bad, ' differ');
  x := 1.25;
  WriteLn(Polar(2, x):0:15, ' ', Polar(-1, -x):0:15);
  { x changes between Sin and Cos: Cos pairs with a Sin of the new x below }
  zero := Sin(x); x := x + 1; WriteLn(zero:0:15, ' ', Cos(x):0:15);
  { Sin twice, and Cos of a Sin }
  WriteLn(Sin(x) + Sin(x):0:15, ' ', Cos(Sin(x)):0:15, ' ', Sin(Cos(x)):0:15)
end.
