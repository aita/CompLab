program Peel;
{ -O が末尾再帰をループにした手続きの入口に、ループのヘッダの判定を写す形（21 章 §9）：早く返る経路は
  フレームを作らない。結果を返す関数、手続き、var 引数、ループの中で呼ぶもの }
var calls: Integer;

function Sum(n, acc: Integer): Integer;
begin
  if n <= 0 then Sum := acc
  else
  begin
    Inc(calls);
    Sum := Sum(n - 1, acc + n)
  end
end;

function Depth(n, k: Integer): Integer;
begin
  if n = 0 then Depth := k
  else if n mod 2 = 0 then Depth := Depth(n div 2, k + 1)
  else Depth := Depth(n - 1, Depth(n div 2, 0) + k)
end;

procedure Count(n: Integer; var c: Integer);
begin
  if n < 1 then Exit;
  c := c + n;
  WriteLn('count ', n);
  Count(n - 3, c)
end;

function Steps(a, b: Integer): Integer;
begin
  if b = 0 then Steps := a
  else
  begin
    WriteLn(a, ' mod ', b);
    Steps := Steps(b, a mod b)
  end
end;

var c, i: Integer;
begin
  calls := 0;
  WriteLn(Sum(10, 0), ' ', calls);
  for i := 0 to 6 do Write(Depth(i * 7, 0), ' ');
  WriteLn;
  c := 0;
  Count(10, c);
  WriteLn(c);
  WriteLn(Steps(1071, 462));
  WriteLn(Steps(5, 0));
  WriteLn(Steps(7, 0 * c))
end.
