program Fib;
{ 再帰の呼び出しだけ：フィボナッチと Ackermann。入力は Fib の n と Ackermann の m, n }
function Fib(n: Integer): Integer;
begin
  if n < 2 then Fib := n
  else Fib := Fib(n - 1) + Fib(n - 2)
end;

function Ack(m, n: Integer): Integer;
begin
  if m = 0 then Ack := n + 1
  else if n = 0 then Ack := Ack(m - 1, 1)
  else Ack := Ack(m - 1, Ack(m, n - 1))
end;

var n, am, an: Integer;
begin
  Read(n, am, an);
  WriteLn('fib(', n, ') = ', Fib(n));
  WriteLn('ack(', am, ', ', an, ') = ', Ack(am, an))
end.
