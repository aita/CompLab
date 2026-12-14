program Inline;
{ 末尾再帰はループに、小さな関数は呼び出し元に展開する（doc/21-backopt.md §5）。
  入れ子の手続き、var 引数、実行時エラーを含む }
var g, hits: Integer;
    v: array[1..10] of Integer;

function Gcd(a, b: Integer): Integer;
begin
  if b = 0 then Gcd := a else Gcd := Gcd(b, a mod b)
end;

procedure Count(n: Integer);
{ 手続きの末尾再帰 }
begin
  if n > 0 then begin hits := hits + 1; Count(n - 1) end
end;

function Sq(x: Integer): Integer;
begin
  Sq := x * x
end;

function Abs2(x: Integer): Integer;
begin
  if x < 0 then x := -x;
  Abs2 := x
end;

function Bump: Integer;
{ 大域変数を書き換える：展開しても順序は同じ }
begin
  g := g + 1;
  Bump := g
end;

procedure Swap(var a, b: Integer);
var t: Integer;
begin
  t := a; a := b; b := t
end;

function SumV(n: Integer): Integer;
{ ループを持つ葉の関数も展開できる }
var i, s: Integer;
begin
  s := 0;
  for i := 1 to n do s := s + v[i];
  SumV := s
end;

function Unset(x: Integer): Integer;
{ 結果を代入しないことがある：0 が返る }
begin
  if x > 100 then Unset := x
end;

function Quot(a, b: Integer): Integer;
begin
  Quot := a div b
end;

function Outer(n: Integer): Integer;
var k: Integer;
  function Down(m, acc: Integer): Integer;
  { 入れ子の末尾再帰：静的リンクはそのまま }
  begin
    if m = 0 then Down := acc + k else Down := Down(m - 1, acc + m)
  end;
begin
  k := 1000;
  Outer := Down(n, 0)
end;

var i, x, y, t: Integer;
begin
  WriteLn(Gcd(1071, 462), ' ', Gcd(17, 0), ' ', Gcd(0, 5));
  hits := 0; Count(10000); WriteLn(hits);
  t := 0;
  for i := -5 to 5 do t := t + Sq(i) + Abs2(i) + Unset(i * 30);
  WriteLn(t);
  g := 10;
  WriteLn(Bump + Bump * 10, ' ', g);
  x := 1; y := 2; Swap(x, y); WriteLn(x, ' ', y);
  for i := 1 to 10 do v[i] := i * i;
  WriteLn(SumV(10), ' ', SumV(0), ' ', Outer(10), ' ', Outer(10000));
  for i := 3 downto 0 do WriteLn(Quot(100, i))
end.
