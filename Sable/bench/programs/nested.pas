program Nested;
{ 入れ子の手続きが外側の変数を使う（静的リンク）。持ち主のループは入れ子の手続きを呼ばないので
  レジスタ昇格（doc/19）が効く。内側の手続きのループは、外側の変数を毎回静的リンク越しに読み書きする。
  入力は n と r }
function Run(n, r: Integer): Integer;
var total, count, lo, hi, step, i, rep: Integer;

  procedure Setup(k: Integer);
  begin
    lo := k mod 7;
    hi := n + k mod 5;
    step := 1 + k mod 3
  end;

  procedure Accumulate;
  var j: Integer;

    function Weight(x: Integer): Integer;
    begin
      Weight := x * step + lo
    end;

  begin
    j := lo;
    while j < hi do
    begin
      total := total + Weight(j);
      count := count + 1;
      j := j + step
    end
  end;

  function Mix(x: Integer): Integer;
  begin
    Mix := (x * 31 + total) mod 65521
  end;

begin
  total := 0;
  count := 0;
  for rep := 1 to r do
  begin
    Setup(rep);
    i := lo;
    while i < hi do
    begin
      total := (total + i * step) mod 1000000007;
      i := i + step
    end;
    Accumulate;
    total := total mod 1000000007;
    for i := 1 to 100 do total := total + Mix(i)
  end;
  Run := (total + count) mod 1000000007
end;

var n, r: Integer;
begin
  Read(n, r);
  WriteLn(Run(n, r))
end.
