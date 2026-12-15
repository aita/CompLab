program RealMath;
{ The built-in functions on reals, and their special cases. }
var
  i: Integer;
  x, zero, inf, nan: Real;

procedure Show(x: Real);
begin
  WriteLn(x:10:4, Sin(x):22, Cos(x):22, ArcTan(x):22);
  if x > 0 then WriteLn(Sqrt(x):22, Ln(x):22, Exp(x / 10):22)
end;

begin
  WriteLn(Pi, Pi:0:15, Sqrt(2), Sqrt(0.0), Sqrt(1e-310) * 1e155);
  for i := -4 to 8 do Show(i * 0.75);
  Show(1e6); Show(1e15 + 0.5); Show(1e22); Show(-1e300); Show(3.14159265358979);
  WriteLn(Exp(0), Exp(1), Exp(-1), Exp(709.7), Exp(-745), Exp(-746), Exp(710));
  WriteLn(Ln(1), Ln(2), Ln(1e-310), Ln(1.7976931348623157e308));
  WriteLn(ArcTan(1e300), ArcTan(-1e-300), ArcTan(1) * 4 = Pi);
  zero := 0; inf := 1 / zero; nan := zero / zero;
  WriteLn(Sin(inf), Cos(nan), Exp(inf), Exp(-inf), ArcTan(inf), ArcTan(-inf), Ln(inf), Sqrt(inf));
  WriteLn(Sin(-zero), ArcTan(-zero), Exp(nan), Sqr(nan));
  for i := -6 to 6 do Write(Round(i + 0.5), ' ', Round(i - 0.5), ' ');
  WriteLn;
  WriteLn(Round(0.49999999999999994), Round(4503599627370495.5), Round(-4503599627370497.0), Trunc(-0.9));
  WriteLn(Int(2.5), Int(-0.5), Frac(2.5), Frac(-0.5), Int(4503599627370497.0):0:0, Frac(1e20));
  x := 1;
  for i := 1 to 10 do x := x * 0.1;
  WriteLn(x, x = 1e-10)
end.
