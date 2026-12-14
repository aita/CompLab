{ --interp: more than 8 MiB of frames is a fault (exit 245, a message) }
program StkOvf;
type A = array[0..400000] of Integer;
procedure P(n: Integer);
var a: A;
begin
  a[n] := n; a[400000] := 1;
  if n < 3 then P(n + 1);
  WriteLn(a[n])
end;
begin
  WriteLn('before');
  P(0)
end.
