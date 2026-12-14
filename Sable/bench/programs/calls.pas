program Calls;
{ 小さな関数をたくさん呼ぶ：葉の関数、それを呼ぶ関数、引数 6 個、末尾再帰。入力は n }
function Max(a, b: Integer): Integer;
begin
  if a > b then Max := a else Max := b
end;

function Min(a, b: Integer): Integer;
begin
  if a < b then Min := a else Min := b
end;

function Clamp(x, lo, hi: Integer): Integer;
begin
  Clamp := Max(lo, Min(x, hi))
end;

function Hash3(a, b, c: Integer): Integer;
begin
  Hash3 := (a * 31 + b) * 31 + c
end;

function Gcd(a, b: Integer): Integer;
begin
  if b = 0 then Gcd := a else Gcd := Gcd(b, a mod b)
end;

function SumTo(n, acc: Integer): Integer;
begin
  if n = 0 then SumTo := acc else SumTo := SumTo(n - 1, acc + n)
end;

function Poly(a, b, c, d, e, f: Integer): Integer;
begin
  Poly := a * b + c * d + e * f
end;

function Work(n: Integer): Integer;
var i, t: Integer;
begin
  t := 0;
  for i := 1 to n do
  begin
    t := t + Clamp(Hash3(i, t mod 100, 7) mod 1000, 100, 900);
    t := t + Gcd(i, 360);
    t := t + Poly(i, 2, t mod 10, 3, i mod 7, 5) mod 100;
    if i mod 1000 = 0 then t := t + SumTo(300, 0);
    t := t mod 1000000007
  end;
  Work := t
end;

var n: Integer;
begin
  Read(n);
  WriteLn(Work(n))
end.
