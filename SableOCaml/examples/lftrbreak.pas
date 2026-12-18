program LftrBreak;
{ 線形関数テストの置き換え（LFTR、doc/21-backopt.md §4）の誤りの回帰。
  for の上限が大きく、ループが Break などの別の出口で先に出るとき、
  ポインタの終わりの値 start + (n − i₀)·c が 2⁶⁴ で回り、-O ではポインタが
  早く終わりの値に出会って 4 周で出ていました（正しくは 7 周、28 7）。
  歩幅 c が奇数のとき、上限が定数で (n − i₀)·|c| < 2⁶⁴ のとき、または判定が唯一の出口で、
  呼び出しも検査も内側のループもなく、ポインタを毎周読み書きするときだけ置き換えます。
  実行時の誤りで先に止まる形は lftrtrap.pas にあります。 }
var a: array[0..9] of Integer;
    big, k: Integer;

procedure P;
var i, j, s: Integer;
begin
  s := 0; j := 0;
  for i := 0 to 2305843009213693955 do
  begin
    s := s + a[j];
    j := j + 1;
    if j = 7 then Break
  end;
  WriteLn(s, ' ', j)
end;

procedure Q;
{ 上限が変数：定数で確かめられないので、Break のあるループは置き換えない }
var i, j, s: Integer;
begin
  s := 0; j := 0;
  for i := 0 to big do
  begin
    s := s + a[j];
    j := j + 1;
    if j = 7 then Break
  end;
  WriteLn(s, ' ', j)
end;

procedure R;
{ while で下から：i は −2305843009213693955 から 1 まで }
var i, j, s: Integer;
begin
  s := 0; j := 0;
  i := -2305843009213693955;
  while i <> 1 do
  begin
    s := s * 3 + a[j];
    j := j + 1;
    if j = 5 then Break;
    i := i + 1
  end;
  WriteLn(s, ' ', j)
end;

function Sum(n: Integer): Integer;
{ 上限が変数でも、判定が唯一の出口で毎周 a[i] を読むなら置き換えてよい }
var i, s: Integer;
begin
  s := 0;
  for i := 0 to n do s := s + a[i];
  Sum := s
end;

procedure H;
{ 判定は唯一の出口でも、ループの中の Halt（呼び出し）が先に止める。上限が変数なので置き換えない }
var i, j, s: Integer;
begin
  s := 0; j := 0;
  for i := 0 to big do
  begin
    s := s + a[j];
    j := j + 1;
    if j = 6 then begin WriteLn(s, ' ', j); Halt end
  end;
  WriteLn('not reached')
end;

begin
  for k := 0 to 9 do a[k] := k + 1;
  big := 2305843009213693955;
  P;
  Q;
  R;
  WriteLn(Sum(9));
  H
end.
