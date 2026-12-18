{$R+}
program LftrTrap;
{ 線形関数テストの置き換え（LFTR、doc/21-backopt.md §4）の誤りの回帰（lftrbreak.pas の続き）。
  判定がループの唯一の出口でも、上限が大きいとポインタの終わりの値が 2⁶⁴ で回り、-O では
  4 周で出て「10 4」を書いていました。正しくは 11 周目の a[j] の範囲検査で実行時エラー 201 です。
  ループに検査（や呼び出し）があり上限が変数なので、今は置き換えません。 }
var a: array[0..9] of Integer;
    big, k: Integer;

procedure P;
var i, j, s: Integer;
begin
  s := 0; j := 0;
  for i := 0 to big do
  begin
    s := s + a[j];
    j := j + 1
  end;
  WriteLn(s, ' ', j)
end;

begin
  for k := 0 to 9 do a[k] := k + 1;
  big := 2305843009213693955;
  P
end.
