program Latch;
{ -O がループのラッチの写しを消す形（21 章 §10 G）：和の新しい値を φ の temp に直接書く。
  入れ替え（a, b := b, a + b）や、ループの後で古い値と新しい値の両方を読むものは消さない }
var i, j, s, t, a, b, c, last, prev: Integer;
    v: array[1..10] of Integer;
begin
  s := 0;
  for i := 1 to 10 do s := s + i * i;
  WriteLn(s);
  a := 0; b := 1;
  for i := 1 to 20 do
  begin
    c := a + b;
    a := b;
    b := c
  end;
  WriteLn(a, ' ', b);
  prev := 0; last := 0;
  for i := 1 to 10 do
  begin
    prev := last;
    last := last * 3 + i;
    v[i] := last mod 97
  end;
  WriteLn(prev, ' ', last);
  t := 0;
  for i := 1 to 10 do
    for j := i to 10 do
      t := t + v[i] * v[j] - j;
  WriteLn(t);
  s := 1; i := 0;
  while s < 1000 do
  begin
    i := i + 1;
    s := s * 2 + i
  end;
  WriteLn(i, ' ', s)
end.
