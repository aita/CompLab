program LoadVN;
{ -O の読み出しの値番号付け（21 章 §10 H）：同じ番地の読み直しを前の値で置き換える。
  間の格納（別の名前の同じ変数、ポインタ、var 引数、添字が同じになる配列の要素）や呼び出し、
  入れ子の手続きが外の変数を書くもの、ループの中の格納では置き換えない }
type
  PRec = ^Rec;
  Rec = record a, b: Integer; next: PRec end;
  Vec = array[1..8] of Integer;
var
  g, h: Integer;
  v: Vec;
  r: Rec;
  p, q: PRec;
  s: array[1..4] of Char;
  i, j, t: Integer;

procedure Bump(var x: Integer);
begin
  x := x + 100
end;

procedure TouchG;
begin
  g := g * 2
end;

function SumTwice(var a: Vec; var b: Vec; k: Integer): Integer;
var x, y: Integer;
begin
  x := a[k];
  b[k] := b[k] + 1;              { a と b は同じ配列かもしれない }
  y := a[k];
  SumTwice := x * 1000 + y
end;

procedure Outer(n: Integer);
var loc, k: Integer;
  procedure Inner;
  begin
    loc := loc + n
  end;
begin
  loc := 1;
  k := loc;
  Inner;
  WriteLn('outer ', k, ' ', loc)
end;

begin
  g := 5; h := 7;
  t := g + h;
  h := 9;                        { 別の大域変数への格納は g を忘れない }
  t := t + g * 10 + h;
  WriteLn('globals ', t);
  Bump(g);                       { var 引数で書く }
  WriteLn('bump ', g);
  TouchG;                        { 呼び出しの中で書く }
  WriteLn('touch ', g, ' ', g + 1);
  for i := 1 to 8 do v[i] := i * i;
  i := 3; j := 3;
  t := v[i];
  v[j] := 77;                    { i = j：同じ要素 }
  WriteLn('alias ', t, ' ', v[i]);
  WriteLn('twice ', SumTwice(v, v, 4), ' ', SumTwice(v, v, 5));
  New(p); q := p;
  p^.a := 1; p^.b := 2;
  t := p^.a;
  q^.a := 42;                    { p と q は同じレコード }
  WriteLn('ptr ', t, ' ', p^.a, ' ', p^.b);
  r.a := 3; r.b := 4;
  t := r.a + r.b;
  r.b := 10;                     { r.a はそのまま }
  WriteLn('rec ', t, ' ', r.a + r.b);
  s[1] := 'x'; s[2] := 'y';
  WriteLn('chars ', s[1], s[2], s[1]);
  t := 0;
  for i := 1 to 8 do
  begin
    t := t + v[2];               { ループの中で v[2] を書く }
    if i = 4 then v[2] := 1000
  end;
  WriteLn('loop ', t, ' ', v[2]);
  Outer(6)
end.
