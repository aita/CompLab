program DivConst;
{ -O が 2 のべきの乗除算をシフトにする（21 章 §11 I）。div は 0 の方へ丸め、mod は被除数の符号を持つ。
  負の数、最小の整数、0 以上と分かっている数（and、Ord、mod の後）と、2 のべきでない定数を試す }
const MinInt = -9223372036854775807 - 1;
var
  i, x, y, s: Integer;
  w: array[1..12] of Integer;
  c: Char;

function Code(x: Integer): Integer;
begin
  Code := x div 2 + x mod 2 * 10 + x div 8 * 100 + x mod 8 * 1000 + x div 1024 * 10000 + x mod 1024 * 100000
end;

begin
  w[1] := 0; w[2] := 1; w[3] := -1; w[4] := 7; w[5] := -7; w[6] := 8; w[7] := -8;
  w[8] := 1023; w[9] := -1025; w[10] := 4611686018427387904; w[11] := MinInt; w[12] := MinInt + 1;
  for i := 1 to 12 do
  begin
    x := w[i];
    WriteLn(x, ': ', x div 2, ' ', x mod 2, ' ', x div 4, ' ', x mod 4, ' ', x div 1024, ' ', x mod 1024,
            ' ', x div 4611686018427387904, ' ', x mod 4611686018427387904);
    WriteLn('  ', x * 2, ' ', x * 1024, ' ', 8 * x, ' ', x * 4611686018427387904)
  end;
  s := 0;
  for i := -20 to 20 do s := s + Code(i) * (i + 21);
  WriteLn(s);
  s := 0;
  for i := 1 to 300 do
  begin
    y := (i * 37) and 1023;               { 0 以上 }
    s := s + y div 16 + y mod 16
  end;
  WriteLn(s);
  s := 0;
  for c := 'A' to 'z' do s := s + Ord(c) div 4 + Ord(c) mod 8;
  WriteLn(s);
  s := 0;
  for i := -50 to 50 do
  begin
    y := i mod 7;                         { -6..6 }
    s := s + y div 2 * 3 + y mod 2
  end;
  WriteLn(s);
  { 2 のべきでない定数（x86-64 の -O は逆数の掛け算） }
  for i := 1 to 12 do
  begin
    x := w[i];
    WriteLn(x div 3, ' ', x mod 3, ' ', x div (-7), ' ', x mod (-7), ' ', x div 1000000007, ' ', x mod 1000000007,
            ' ', x div 4611686018427387905, ' ', x mod (-4611686018427387903), ' ', x div 9223372036854775807)
  end
end.
