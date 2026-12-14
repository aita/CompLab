program Ackermann;
function Ack(m, n: Integer): Integer;
begin
  if m = 0 then Ack := n + 1
  else if n = 0 then Ack := Ack(m - 1, 1)
  else Ack := Ack(m - 1, Ack(m, n - 1))
end;
var m, n: Integer;
begin
  for m := 0 to 3 do
  begin
    for n := 0 to 4 do Write(Ack(m, n):5);
    WriteLn
  end
end.
