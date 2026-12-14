program Wrap;
{ フレームを軽くする（doc/21-backopt.md §3）：呼び出しのない早い return はフレームを作らない。
  入口で値がレジスタに入りきらない（spill する）ときは、shrink-wrap をやめて作り直す }
var depth: Integer;

function Fib(n: Integer): Integer;
begin
  if n < 2 then Fib := n
  else Fib := Fib(n - 1) + Fib(n - 2)
end;

function Sum(n: Integer): Integer;
{ 速い道は else の側 }
begin
  if n > 0 then Sum := n + Sum(n - 1)
  else Sum := 0
end;

procedure Walk(n: Integer);
{ 結果のない手続き：早い道は何もせずに戻る }
begin
  if n = 0 then Exit;
  depth := depth + 1;
  Walk(n - 1)
end;

function Outer(n: Integer): Integer;
var acc: Integer;

  function Inner(k: Integer): Integer;
  { 入れ子：遅い道だけが静的リンクを使う }
  begin
    if k <= 0 then Inner := 0
    else Inner := acc + Inner(k - 1)
  end;

begin
  acc := n;
  Outer := Inner(n)
end;

function Many(a, b, c, d, e, f, g, h: Integer): Integer;
{ 入口で 12 個の値が生きる：--k 9 では入口で spill するので shrink-wrap しない }
var p, q, r, s: Integer;
begin
  p := a * b; q := c * d; r := e * f; s := g * h;
  if a = 0 then Many := p + q + r + s + a + b + c + d + e + f + g + h
  else Many := Many(a - 1, b, c, d, e, f, g, h) + p + q + r + s + a + b + c + d + e + f + g + h
end;

begin
  WriteLn(Fib(20), ' ', Sum(100), ' ', Sum(-3));
  depth := 0;
  Walk(37);
  WriteLn(depth, ' ', Outer(10), ' ', Outer(0));
  WriteLn(Many(3, 1, 2, 3, 4, 5, 6, 7))
end.
