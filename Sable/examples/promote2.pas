program Promote2;
{ 入れ子の手続きの中での、外側の変数のレジスタ昇格（doc/19-promote.md §5）を試す例 }
{$R-}
var total: Integer;

procedure Bump(var x: Integer);
begin
  x := x + 1000
end;

{ 1. 入れ子の手続きのループが外側の変数を読み書きする：ループの前に 1 回読み、後で 1 回書き戻す }
procedure Sums(n: Integer);
var sum, count: Integer;

  procedure Accumulate(k: Integer);
  var i: Integer;
  begin
    for i := 1 to k do
    begin
      sum := sum + i * n;
      if i mod 3 = 0 then count := count + 1
    end
  end;

begin
  sum := 0;
  count := 0;
  Accumulate(100);
  Accumulate(50);
  WriteLn('sum=', sum, ' count=', count)
end;

{ 2. 2 段の入れ子：外側のフレームは静的リンクの鎖の先。鎖は入口で 1 回だけ辿る }
procedure Outer(m: Integer);
var hits, limit, seed: Integer;
    tab: array[0..6] of Integer;

  procedure Middle(r: Integer);
  var j: Integer;

    procedure Inner(c: Integer);
    var k: Integer;
    begin
      for k := 1 to limit do
      begin
        seed := (seed * 1103 + 12345) mod 65536;
        tab[seed mod 7] := tab[seed mod 7] + 1;
        if seed mod 7 = c then hits := hits + 1
      end
    end;

  begin
    for j := 0 to r do
      Inner(j mod 7)
  end;

begin
  hits := 0;
  limit := m;
  seed := 1;
  for hits := 0 to 6 do tab[hits] := 0;
  hits := 0;
  Middle(20);
  WriteLn('hits=', hits, ' seed=', seed, ' tab0=', tab[0], ' tab6=', tab[6])
end;

{ 3. 呼び出しを挟む：読むかもしれない呼び出しの前に書き戻し、書くかもしれない呼び出しの後で読み直す }
procedure Calls;
var x, y: Integer;

  procedure Show;
  begin
    Write(x, ' ')
  end;

  procedure Grow;
  begin
    x := x + 1000
  end;

  procedure Step(t: Integer);
  var i: Integer;
  begin
    for i := 1 to t do
    begin
      x := x * 2 + i;
      if i mod 2 = 0 then Show
    end;
    x := x - 1
  end;

  procedure Mix;
  begin
    x := x + 1;
    Grow;
    x := x * 3;
    if x > 5000 then
    begin
      y := x;
      Exit
    end;
    y := -x
  end;

  procedure ByRef;
  begin
    Bump(y);                      { y は var 引数に渡されるので昇格しない }
    x := x + y
  end;

begin
  x := 1;
  y := 0;
  Step(5);
  WriteLn;
  Mix;
  WriteLn('x=', x, ' y=', y);
  ByRef;
  WriteLn('x=', x, ' y=', y)
end;

{ 4. 再帰する入れ子の手続き：片方の枝だけが書く。合流の前に書き戻す }
procedure Tree(depth: Integer);
var leaves, nodes: Integer;
    small: Byte;

  procedure Walk(d: Integer);
  begin
    nodes := nodes + 1;
    if d = 0 then
    begin
      leaves := leaves + 1;
      small := small + 7
    end
    else
    begin
      Walk(d - 1);
      Walk(d - 1)
    end
  end;

begin
  leaves := 0;
  nodes := 0;
  small := 250;
  Walk(depth);
  WriteLn('leaves=', leaves, ' nodes=', nodes, ' small=', small)
end;

{ 5. 入れ子の関数がループで外側の配列と上限を読む（上限だけが昇格する） }
procedure Search;
var a: array[1..50] of Integer;
    n, i, found: Integer;

  function Find(x: Integer): Integer;
  var k: Integer;
  begin
    Find := 0;
    for k := 1 to n do
      if a[k] = x then
      begin
        Find := k;
        Exit
      end
  end;

begin
  n := 50;
  for i := 1 to n do a[i] := (i * 37) mod 101;
  found := 0;
  for i := 1 to 100 do
    if Find(i) > 0 then found := found + 1;
  total := total + found;
  WriteLn('found=', found)
end;

begin
  Sums(3);
  Outer(40);
  Calls;
  Tree(6);
  Search;
  WriteLn('total=', total)
end.
