program RematCases;
{ 再実体化（Sable/doc/08-regalloc.md §12）の境目：呼び出しをまたいで生きる定数
  （12 ビット、32 ビット、64 ビット、負、0、AArch64 の movz・movn・movk、x86-64 の
  xor・mov・movabs）、文字列と大域変数の番地、ローカルな配列（フレームの番地）。
  -O で K の最大と 9、三つの機械で、Python と同じ割り付けになることを見る。 }
var g: array[0..3] of Integer;
    s: Integer;

function Id(x: Integer): Integer;
begin
  Id := x
end;

procedure Mix(n: Integer);
var a: array[0..3] of Integer;
    i: Integer;
begin
  for i := 0 to 3 do a[i] := n + i;
  while n > 0 do
  begin
    s := s + Id(a[n mod 4]) + 4096 + Id(n);
    s := s xor 2147483647;
    s := s + Id(-4097) + 9223372036854775807 - Id(-65536) - 4294967296;
    s := s - 81985529216486895 + Id(g[n mod 4]);
    g[n mod 4] := g[n mod 4] + a[3];
    if n mod 3 = 0 then WriteLn('n = ', n, ' s = ', s);
    n := n - 1
  end
end;

begin
  s := 0;
  g[0] := 1; g[1] := 2; g[2] := 3; g[3] := 4;
  Mix(10);
  WriteLn(s, ' ', g[0], ' ', g[1], ' ', g[2], ' ', g[3])
end.
