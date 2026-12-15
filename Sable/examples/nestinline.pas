program NestInline;
{ -O が入れ子の手続きを持ち主に展開する形（21 章 §11）：外の変数を読み書きする関数、孫が祖父の変数を
  読むもの、兄弟から呼ばれて展開されないもの、再帰する持ち主、var 引数、展開した中の実行時エラー }
var g: Integer;

function Outer(n: Integer): Integer;
var acc, scale, i: Integer;

  function Scaled(x: Integer): Integer;
  begin
    Scaled := x * scale + g
  end;

  procedure Bump(var v: Integer; d: Integer);
  begin
    v := v + d;
    acc := acc + 1
  end;

  procedure Middle(k: Integer);
  var t: Integer;

    function Deep(y: Integer): Integer;
    begin
      Deep := y + scale + t
    end;

  begin
    t := k * 10;
    for i := 1 to 3 do acc := acc + Deep(i)
  end;

  function Sibling(z: Integer): Integer;
  begin
    Sibling := Scaled(z) + 1
  end;

begin
  acc := 0;
  scale := n + 1;
  for i := 1 to 5 do acc := acc + Scaled(i);
  Bump(g, 3);
  Bump(acc, 100);
  Middle(n);
  acc := acc + Sibling(2);
  if n > 0 then acc := acc + Outer(n - 1);
  Outer := acc
end;

function Divide(a, b: Integer): Integer;
var r: Integer;

  procedure Step;
  begin
    r := a div b
  end;

begin
  Step;
  Divide := r
end;

begin
  g := 7;
  WriteLn(Outer(3));
  WriteLn(g);
  WriteLn(Divide(17, 5));
  WriteLn(Divide(1, 0))
end.
