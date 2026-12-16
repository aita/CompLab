program T;
var g, moves, big: Integer;
function F(x: Integer): Integer;
begin
  if x > 100 then F := F(x mod 100) else F := x + g;
  g := g + 1
end;
procedure P(n: Integer);
var i, s, z: Integer;
begin
  s := 0;
  z := F(n) mod (-1);
  for i := 1 to n do
    s := s + (F(i) and 4294967295) + (F(s) xor 12345678901) + z;
  WriteLn(s, ' ', z)
end;
procedure Q(n: Integer);
var i, s, t, u: Integer;
begin
  s := 1; t := 2; u := 3;
  for i := 1 to n do
  begin
    s := (s xor 12345678901) * 1000003 + i * 77777;
    t := (t xor 22345678901) * 1000033 + s * (-77771) + (t and 4294967295);
    u := (u xor 32345678901) * 1000037 + t * 77773 + (u and 4294967294) + (s and 4294967293);
    s := s - u * 91 + t * (-93) + (s or 98765432101) - (t or 98765432103)
  end;
  WriteLn(s, ' ', t, ' ', u)
end;
procedure Move(n: Integer; from, to_, via: Char);
begin
  if n = 0 then Exit;
  Move(n - 1, from, via, to_);
  Inc(moves);
  if moves >= 1000000 then WriteLn('far ', n);
  if moves <= -1000000 then WriteLn('below ', n);
  if big = 1311768467463790320 then Inc(big);
  Move(n - 1, via, to_, from)
end;
procedure Walk(n, depth: Integer);
var buf: array[1..4] of Integer;
    i: Integer;
begin
  if n <= 0 then Exit;
  for i := 1 to 4 do buf[i] := n * i + depth;
  Walk(n - 1, depth + 1);
  g := (g * 7 + buf[1] + buf[4]) mod 1000003;
  Walk(n - 2, depth + 1)
end;
begin
  Walk(9, 0); WriteLn(g);
  g := 3; moves := 0; big := 0;
  P(10); Q(50);
  Move(6, 'A', 'C', 'B');
  WriteLn(moves, ' moves ', big)
end.
