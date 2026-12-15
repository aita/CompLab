program RealArith;
{ Arithmetic on reals, the special values, and Write's formats. }
const
  Big = 1.0e308;
  Tiny = 4.9406564584124654e-324;
var
  x, y, z, zero, inf, nan: Real;
  i: Integer;
  s: string;
  b: Boolean;
begin
  x := 1.5; y := -2.25; i := 7;
  WriteLn(x + y, x - y, x * y, x / y);
  WriteLn(x + i, i - x, i * y, i / 2, 7 / 2);
  WriteLn(1 / 3);
  WriteLn(0.1 + 0.2, 0.1 + 0.2 = 0.3, 0.1 + 0.2 > 0.3);
  { formats }
  WriteLn(x:0, '|', x:1, '|', x:8, '|', x:10, '|', x:30);
  WriteLn(x:0:0, '|', x:0:1, '|', x:8:3, '|', y:8:3, '|', x:3:5, '|', 2.5:0:0, '|', 3.5:0:0);
  WriteLn(123456789.125:0:2, '|', 0.000123:0:8, '|', -0.0005:0:3, '|', 1e20:0:1);
  WriteLn(1e-300, 1e300, 12345.678e-10);
  WriteLn(9.9999999999999e10:20, 0.95:0:1, 0.25:0:1, 0.35:0:1);
  Str(x:7:2, s); WriteLn('[', s, ']');
  Str(y, s); WriteLn('[', s, ']');
  { zero and its sign }
  zero := 0;
  z := -zero;
  WriteLn(zero, z, zero = z, z:0:2);
  WriteLn(1 / zero > Big, -1 / zero < -Big);
  { infinities and NaN }
  inf := 1 / zero;
  nan := zero / zero;
  WriteLn(inf, -inf, nan);
  WriteLn(inf:8, '|', nan:8, '|', -inf:0:2, '|', nan:5:1);
  WriteLn(inf > Big, inf = inf, inf - inf = inf - inf);
  b := nan = nan; WriteLn(b, nan <> nan, nan < 1, nan > 1, nan <= nan, nan >= 0);
  z := Big; WriteLn(z * 10, -z * 10, Tiny, Tiny / 2, Tiny * 0.5 = 0);
  WriteLn(Abs(y), Abs(-zero), Sqr(y), Sqr(i), Abs(-inf));
  { conversions }
  x := i; WriteLn(x);
  x := 9007199254740993; WriteLn(x:0:0);
  WriteLn(Trunc(2.9), Trunc(-2.9), Round(2.5), Round(-2.5), Round(2.4999999999999996), Round(-3.5));
  WriteLn(Int(-2.7), Frac(-2.75), Int(1e300) = 1e300, Frac(inf) = Frac(inf));
  WriteLn(Trunc(9.2e18), ' ', Round(-9.2e18))
end.
