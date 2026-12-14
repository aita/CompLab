program Hoist;
{ ループの中の定数（doc/21-backopt.md §2）：12 ビットに入らない定数、格納する定数、
  大きな番地の補正、呼び出しのあるループ。手続きの呼び出しは RISC-V では jal 1 命令 }
var big: array[1000..1300] of Integer;
    flags: array[0..99] of Boolean;

function Mix(n: Integer): Integer;
var i, h: Integer;
begin
  h := 0;
  for i := 1 to n do
    h := (h * 1103515245 + 12345 + i) mod 2147483648;
  Mix := h
end;

procedure Mark(n: Integer);
var i: Integer;
begin
  for i := 0 to n - 1 do flags[i] := True
end;

function Twice(x: Integer): Integer;
begin
  Twice := x + x
end;

function Calls(n: Integer): Integer;
{ ループに呼び出しがある：定数は残りの callee-saved レジスタの数だけ前に出す }
var i, s: Integer;
begin
  s := 0;
  for i := 1 to n do
    s := (s + Twice(i) * 100000) mod 1000000007;
  Calls := s
end;

var i, c: Integer;
begin
  WriteLn(Mix(10), ' ', Mix(1000));
  Mark(50);
  c := 0;
  for i := 0 to 99 do if flags[i] then c := c + 1;
  WriteLn(c);
  for i := 1000 to 1300 do big[i] := i * 3000;
  c := 0;
  for i := 1300 downto 1000 do c := c + big[i] div 1000;
  WriteLn(c);
  WriteLn(Calls(100), ' ', Calls(0))
end.
