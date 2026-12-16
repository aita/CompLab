program RealRecord;
{ Records of reals copied word by word (up to 64 bytes; larger ones with the
  runtime's copy), passed by value, and a local record written but never read,
  whose stores -O removes (doc/23-real.md §6). Comparisons of reals that a
  branch tests at once, with NaN: not (a < b) is true when either is NaN.
  Constants that RISC-V reads from the literal pool and those it builds. }
type
  Vec = record x, y, z: Real end;
  Ray = record org, dir: Vec end;
  Big = record a: array[1..9] of Real end;
  Mixed = record tag: Char; n: Integer; r: Real end;
var
  i: Integer;
  zero, nan, inf: Real;
  a, b, c: Vec;
  r, q: Ray;
  g, h: Big;
  m1, m2: Mixed;
  vals: array[1..7] of Real;

function Dot(u, v: Vec): Real;
begin
  Dot := u.x * v.x + u.y * v.y + u.z * v.z
end;

procedure Scale(v: Vec; s: Real; var out: Vec);
var w: Vec;
begin
  w := v;
  w.x := w.x * s; w.y := w.y * s; w.z := w.z * s;
  out := w
end;

{ tmp is written and never read: its stores go at -O }
function Len2(v: Vec): Real;
var tmp: Vec;
begin
  tmp := v;
  tmp.x := 0;
  Len2 := Dot(v, v)
end;

procedure Swap(var p, q: Ray);
var t: Ray;
begin
  t := p; p := q; q := t
end;

function Sum(b: Big): Real;
var k: Integer; s: Real;
begin
  s := 0;
  for k := 1 to 9 do s := s + b.a[k];
  b.a[1] := -1;
  Sum := s
end;

procedure Compare(x, y: Real);
begin
  if x < y then Write('<') else Write('.');
  if not (x < y) then Write('!') else Write('.');
  if x <= y then Write('l') else Write('.');
  if not (x <= y) then Write('L') else Write('.');
  if x = y then Write('=') else Write('.');
  if x <> y then Write('#') else Write('.');
  if (x < y) or (y < x) then Write('o') else Write('.');
  WriteLn
end;

begin
  a.x := 1.5; a.y := -2.25; a.z := 0.1;
  b := a;
  b.z := 3;
  Scale(a, 0.3, c);
  WriteLn(Dot(a, b):0:6, ' ', Len2(b):0:6, ' ', Dot(c, b):0:6, ' ', a.z:0:6);
  r.org := a; r.dir := b; q.org := b; Scale(a, -1, q.dir);
  Swap(r, q);
  WriteLn(r.org.z:0:3, ' ', r.dir.x:0:3, ' ', q.dir.z:0:3, ' ', Dot(q.org, r.dir):0:6);
  for i := 1 to 9 do g.a[i] := i * 0.7;
  h := g;
  WriteLn(Sum(h):0:6, ' ', h.a[1]:0:6, ' ', g.a[9]:0:6);
  m1.tag := 'k'; m1.n := 42; m1.r := 1e-300;
  m2 := m1;
  WriteLn(m2.tag, ' ', m2.n, ' ', m2.r * 1e300:0:6);
  zero := 0; inf := 1 / zero; nan := zero / zero;
  vals[1] := 0; vals[2] := -zero; vals[3] := 1; vals[4] := -1; vals[5] := inf; vals[6] := -inf; vals[7] := nan;
  for i := 1 to 7 do
  begin
    Compare(vals[i], 1); Compare(1, vals[i]); Compare(vals[i], vals[i]); Compare(vals[i], nan)
  end;
  WriteLn(0.1 + 0.2:0:17, ' ', 3.0 * 0.7:0:17, ' ', 1e-300 * 1e300:0:17, ' ', 2.0 / 3:0:17)
end.
