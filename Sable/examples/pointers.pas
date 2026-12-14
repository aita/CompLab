program Pointers;
{ 番地を誘導変数に（doc/21-backopt.md §4）：配列をなめるループは番地そのものを
  1 回の加算で進め、終了判定もその番地で行う。i は消える }
type Row = array[1..20] of Integer;
var a, b: array[1..20] of Row;
    v: array[0..99] of Integer;
    s: packed array[1..30] of Char;
    i, j, k, n, t: Integer;

function Sum(lo, hi: Integer): Integer;
{ 下限も上限も実行時に決まる：終わりの番地は前置ブロックで計算する }
var i, t: Integer;
begin
  t := 0;
  for i := lo to hi do t := t + v[i];
  Sum := t
end;

function Back(n: Integer): Integer;
{ downto：番地は 8 ずつ戻る }
var i, t: Integer;
begin
  t := 0;
  for i := n downto 1 do t := t * 3 + v[i] mod 7;
  Back := t
end;

begin
  for i := 0 to 99 do v[i] := i * i;
  for i := 1 to 20 do
    for j := 1 to 20 do begin
      a[i][j] := i + j;
      b[i][j] := i - j
    end;
  { 行列積の内側：a は 8 ずつ、b は 160 ずつ進む }
  t := 0;
  for i := 1 to 20 do
    for j := 1 to 20 do begin
      n := 0;
      for k := 1 to 20 do n := n + a[i][k] * b[k][j];
      t := t + n mod 1000
    end;
  WriteLn(t);
  WriteLn(Sum(0, 99), ' ', Sum(10, 19), ' ', Sum(5, 4), ' ', Back(99), ' ', Back(0));
  { 文字の配列は 1 ずつ。ループの後で i を読むので i は残る }
  for i := 1 to 30 do s[i] := Chr(Ord('a') + i mod 26);
  n := 0;
  for i := 1 to 30 do if s[i] = 'e' then n := n + i;
  for j := 1 to 5 do Write(s[j]);
  WriteLn(' ', n, ' ', i)
end.
