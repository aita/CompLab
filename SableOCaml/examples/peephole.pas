program Peephole;
{ -O の覗き穴の最適化と命令のスケジューリング（21 章 §17、§18）：
  添字の番地の計算と読み書き（AArch64 の [b, i] と [b, i, lsl #3]）、1 から始まる配列の
  番地の補正（定数の足し算の融合、x86-64 の lea）、読み出しと掛け算と割り算が混ざった
  直線の部分（並べ替え）、入れ替え（読み出し 2 つと格納 2 つ） }
const
  N = 40;
var
  a, b: array[1..N] of Integer;
  flags: array[0..N] of Boolean;
  bytes: array[1..N] of Byte;
  i, j, k, s, t: Integer;

procedure Swap(var x, y: Integer);
var t: Integer;
begin
  t := x; x := y; y := t
end;

function Mix(p, q, r: Integer): Integer;
var u, v, w: Integer;
begin
  u := a[p] * 7;
  v := b[q] div 3;
  w := a[r] + b[r];
  Mix := (u + v) * w mod 1000 - (p - 1) + (q + 1)
end;

begin
  for i := 1 to N do begin
    a[i] := (i * 37) mod 101;
    b[N + 1 - i] := i * i - 3 * i;
    bytes[i] := (i * 13) mod 256
  end;
  for i := 0 to N do flags[i] := True;
  i := 2;
  while i * i <= N do begin
    if flags[i] then begin
      j := i * i;
      while j <= N do begin flags[j] := False; j := j + i end
    end;
    i := i + 1
  end;
  k := 0;
  for i := 2 to N do if flags[i] then k := k + 1;
  WriteLn('primes ', k);
  for i := 1 to N div 2 do Swap(a[i], a[N + 1 - i]);
  s := 0;
  for i := 1 to N do s := s + a[i] * i - b[i] div 2 + bytes[i];
  WriteLn('sum ', s);
  t := 0;
  for i := 1 to N - 2 do t := (t + Mix(i, i + 1, i + 2)) mod 100003;
  WriteLn('mix ', t);
  for i := 1 to N - 1 do
    if a[i] > a[i + 1] then begin
      k := a[i]; a[i] := a[i + 1]; a[i + 1] := k
    end;
  for i := 1 to 5 do Write(a[i], ' ');
  WriteLn(a[N])
end.
