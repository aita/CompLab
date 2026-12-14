program MatMul;
{ 整数の行列の積 C := A * B を r 回。入力は n と r。A と B は線形合同法で埋める }
const MaxN = 300;
type Matrix = array[1..MaxN, 1..MaxN] of Integer;
var a, b, c: Matrix;

procedure Fill(n, seed: Integer);
var i, j, x: Integer;
begin
  x := seed;
  for i := 1 to n do
    for j := 1 to n do
    begin
      x := (x * 1103515245 + 12345) mod 2147483648;
      a[i, j] := x mod 1000 - 500;
      x := (x * 1103515245 + 12345) mod 2147483648;
      b[i, j] := x mod 1000 - 500
    end
end;

procedure Multiply(n: Integer);
var i, j, k, sum: Integer;
begin
  for i := 1 to n do
    for j := 1 to n do
    begin
      sum := 0;
      for k := 1 to n do
        sum := sum + a[i, k] * b[k, j];
      c[i, j] := sum
    end
end;

function Trace(n: Integer): Integer;
var i, j, t: Integer;
begin
  t := 0;
  for i := 1 to n do
    for j := 1 to n do
      t := (t * 31 + c[i, j]) mod 1000000007;
  Trace := t
end;

var n, r, rep, check: Integer;
begin
  Read(n, r);
  check := 0;
  for rep := 1 to r do
  begin
    Fill(n, rep);
    Multiply(n);
    check := (check + Trace(n)) mod 1000000007
  end;
  WriteLn(check)
end.
