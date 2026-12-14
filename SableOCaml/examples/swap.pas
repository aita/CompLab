program Swap;
{ Copies that become a cycle of φs after copy propagation: the swap problem. }
var a, b, t, i, n: Integer;
    x, y, z: Integer;
    debug: Boolean;
begin
  a := 1; b := 2; n := 7;
  for i := 1 to n do
  begin
    t := a; a := b; b := t;
    Write(a, b, ' ')
  end;
  WriteLn;
  { a rotation of three }
  x := 1; y := 2; z := 3;
  i := 0;
  while i < 5 do
  begin
    t := x; x := y; y := z; z := t;
    Write(x, y, z, ' ');
    i := i + 1
  end;
  WriteLn;
  { constants through a branch that is never taken }
  debug := False;
  n := 10;
  if debug then n := n * 1000;
  a := 0; b := 1;
  for i := 1 to n do
  begin
    t := a + b; a := b; b := t
  end;
  WriteLn('fib ', n, ' = ', a);
  if n * 2 = 20 then WriteLn('folded') else WriteLn('not folded')
end.
