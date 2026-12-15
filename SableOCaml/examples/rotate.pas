program Rotate;
{ ループの回転（doc/21-backopt.md §1）：for・while・repeat、入れ子、本体の中の if と Break }
var a: array[1..20] of Integer;

function Count(n: Integer): Integer;
{ while：判定がループのヘッダにある形。回すと判定が底に来る }
var i, c: Integer;
begin
  i := 1; c := 0;
  while i * i <= n do
  begin
    if n mod i = 0 then c := c + 1;
    i := i + 1
  end;
  Count := c
end;

function Triangle(n: Integer): Integer;
{ for の入れ子：内側のループが外側のループの本体にある }
var i, j, s: Integer;
begin
  s := 0;
  for i := 1 to n do
    for j := 1 to i do
      s := s + j;
  Triangle := s
end;

function FirstAbove(n, limit: Integer): Integer;
{ Break で出る口と、判定で出る口の 2 つがあるループ }
var i, k: Integer;
begin
  k := 0;
  for i := 1 to n do
  begin
    if a[i] > limit then
    begin
      k := i;
      Break
    end
  end;
  FirstAbove := k
end;

function Collatz(x: Integer): Integer;
{ repeat：判定がもともと底にある形 }
var steps: Integer;
begin
  steps := 0;
  repeat
    if x mod 2 = 0 then x := x div 2 else x := 3 * x + 1;
    steps := steps + 1
  until x = 1;
  Collatz := steps
end;

var i: Integer;
begin
  for i := 1 to 20 do a[i] := (i * 7) mod 11;
  WriteLn(Count(36), ' ', Count(97), ' ', Count(0));
  WriteLn(Triangle(10), ' ', Triangle(0));
  WriteLn(FirstAbove(20, 8), ' ', FirstAbove(20, 100));
  WriteLn(Collatz(27), ' ', Collatz(1))
end.
