program Reassoc;
{ 和の葉を順位の順に並べ直すと、ループの外の値どうしの和がループの外に出せる値になり、
  定数は 1 つに畳まれる（26 章 §1） }
var a: array[0..9] of Integer;
    i, n, m, s: Integer;
begin
  for i := 0 to 9 do a[i] := i;
  n := a[3]; m := a[4];
  s := 0;
  for i := 1 to 10 do
    s := s + (i + 1 + n + 2 + m) * 3;
  WriteLn(s)
end.
