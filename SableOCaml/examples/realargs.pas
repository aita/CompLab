program RealArgs;
{ Mixed integer and real arguments past the eighth of each class, real
  results, var parameters, nesting, records and arrays of reals. }
type
  Vec = record x, y, z: Real end;
  Arr = array[1..5] of Real;
var
  v, w: Vec;
  a: Arr;
  i: Integer;
  s: Real;

function Mix(a1: Real; i1: Integer; a2: Real; i2: Integer; a3, a4, a5, a6, a7, a8, a9, a10: Real;
             i3, i4, i5, i6, i7, i8, i9, i10: Integer): Real;
begin
  Mix := a1 + 2 * a2 + 3 * a3 + 4 * a4 + 5 * a5 + 6 * a6 + 7 * a7 + 8 * a8 + 9 * a9 + 10 * a10
         + i1 * 100 + i2 * 200 + i3 + i4 + i5 + i6 + i7 + i8 + i9 * 1000 + i10 * 10000
end;

procedure Scale(var p: Vec; k: Real);
begin
  p.x := p.x * k; p.y := p.y * k; p.z := p.z * k
end;

function Dot(p, q: Vec): Real;
begin
  Dot := p.x * q.x + p.y * q.y + p.z * q.z
end;

function Sum(n: Integer): Real;
var t: Real;
  procedure Add(k: Integer);
  begin
    t := t + 1 / k
  end;
var j: Integer;
begin
  t := 0;
  for j := 1 to n do Add(j);
  Sum := t
end;

function Fact(n: Integer): Real;
begin
  if n = 0 then Fact := 1 else Fact := n * Fact(n - 1)
end;

procedure Swap(var p, q: Real);
var t: Real;
begin
  t := p; p := q; q := t
end;

begin
  WriteLn(Mix(1.5, 1, 2.5, 2, 3, 4, 5, 6, 7, 8, 9, 10.25, 3, 4, 5, 6, 7, 8, 9, 10):0:4);
  v.x := 1; v.y := 2; v.z := 3;
  w := v;
  Scale(w, 0.5);
  WriteLn(w.x:6:2, w.y:6:2, w.z:6:2, Dot(v, w):8:3);
  for i := 1 to 5 do a[i] := i * 1.25;
  s := 0;
  for i := 5 downto 1 do s := s + a[i] * a[i];
  WriteLn(s:0:6);
  WriteLn(Sum(10):0:15);
  WriteLn(Fact(20):0:0, ' ', Fact(25));
  Swap(a[1], a[5]);
  WriteLn(a[1]:5:2, a[5]:5:2);
  WriteLn(Trunc(Fact(15) / 1e6), ' ', Round(-0.5), ' ', Round(0.5), ' ', Round(1.5), ' ', Trunc(-7.9))
end.
