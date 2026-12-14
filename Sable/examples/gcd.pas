program GcdDemo;
function Gcd(a, b: Integer): Integer;
var t: Integer;
begin
  while b <> 0 do
  begin
    t := a mod b;
    a := b;
    b := t
  end;
  Gcd := a
end;

function Sq(x: Integer): Integer;
begin
  Sq := x * x
end;

function SumSq(n: Integer): Integer;
var i, s: Integer;
begin
  s := 0;
  for i := 1 to n do s := s + Sq(i);
  SumSq := s
end;

begin
  WriteLn(Gcd(1071, 462), ' ', Gcd(17, 5), ' ', Gcd(0, 9));
  WriteLn(SumSq(10), ' ', SumSq(100))
end.
