program Promote;
{ 入れ子の手続きが使う変数（フレームに住む）のレジスタ昇格（doc/19-promote.md）を試す例 }
{$R-}
var total: Integer;

procedure Bump(var x: Integer);
begin
  x := x + 1000
end;

{ 1. 入れ子の手続きが読み書きする変数。外側のループでの読み出しは呼び出しの後だけ読み直す }
procedure Counter;
var count, sum, i: Integer;

  procedure Add(k: Integer);
  begin
    count := count + k
  end;

  function Twice: Integer;
  begin
    Twice := 2 * count
  end;

begin
  for i := 1 to 5 do
  begin
    Add(i);
    sum := sum + count
  end;
  WriteLn('count=', count, ' sum=', sum, ' twice=', Twice)
end;

{ 2. 入れ子の手続き同士の相互再帰（forward） }
procedure Parity(n: Integer);
var steps: Integer;

  function IsOdd(k: Integer): Boolean; forward;

  function IsEven(k: Integer): Boolean;
  begin
    Inc(steps);
    if k = 0 then IsEven := True else IsEven := IsOdd(k - 1)
  end;

  function IsOdd(k: Integer): Boolean;
  begin
    Inc(steps);
    if k = 0 then IsOdd := False else IsOdd := IsEven(k - 1)
  end;

begin
  steps := 100;
  WriteLn(n, ' even=', IsEven(n), ' steps=', steps);
  steps := steps * 2;
  WriteLn(n, ' odd=', IsOdd(n), ' steps=', steps)
end;

{ 3. var 引数に渡される変数は昇格しない。同じ手続きの別の変数は昇格する }
procedure ByRef;
var a, b: Integer;

  procedure Show;
  begin
    WriteLn('a=', a, ' b=', b)
  end;

begin
  a := 1;
  b := 2;
  Bump(a);
  Show;
  b := b + a;
  Bump(a);
  Show
end;

{ 4. Byte の変数：代入は 1 バイトに切り詰める }
procedure Bytes(n: Integer);
var c: Byte;
    i: Integer;

  procedure Show;
  begin
    Write(c, ' ')
  end;

begin
  c := n;
  Show;
  for i := 1 to 3 do
  begin
    c := c + 100;
    Show
  end;
  c := -1;
  Show;
  c := c * 3;
  WriteLn(c)
end;

{ 5. 外側のループは入れ子の手続きを呼ばない：読み出しはループの外に出せる }
procedure Hoist(n: Integer);
var limit, step, acc, i: Integer;

  procedure Setup;
  begin
    limit := n * 10;
    step := 3
  end;

  procedure Report;
  begin
    WriteLn('acc=', acc, ' limit=', limit)
  end;

begin
  Setup;
  i := 0;
  while i < limit do
  begin
    acc := acc + step * i;
    i := i + step
  end;
  Report;
  { 呼び出すがその変数に触れないループ：書き戻しはループの前に 1 回 }
  for i := 1 to 4 do
  begin
    total := total + limit;
    Report
  end
end;

{ 6. 関数の結果がフレームに住む（入れ子の関数が書く） }
function Result3(x: Integer): Integer;
  procedure SetIt;
  begin
    Result3 := x * 3
  end;
begin
  if x > 10 then SetIt else Result3 := x
end;

begin
  Counter;
  Parity(7);
  Parity(10);
  ByRef;
  Bytes(300);
  Hoist(5);
  WriteLn('total=', total, ' r=', Result3(14), ' ', Result3(4))
end.
