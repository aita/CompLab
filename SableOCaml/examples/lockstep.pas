program LockStep;
{ i と j は同じ歩みで回るので、いつも等しい。それが分かるのは、i = j と仮定して
  ループを回ったときだけ（楽観的な大域値番号付け、26 章 §2） }
var a: array[0..9] of Integer;
    i, j, k, n, s: Integer;
begin
  for k := 0 to 9 do a[k] := k * k;
  n := a[3] + 1;
  i := 0; j := 0; s := 0;
  while i < n do
  begin
    s := s + a[i] * a[j];
    i := i + 1;
    j := j + 1
  end;
  WriteLn(s, ' ', i - j)
end.
