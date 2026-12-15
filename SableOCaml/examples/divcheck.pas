program DivCheck;
{ -O が外す 0 除算の検査（21 章 §12 J）：除数を 0 と比べた分岐の内側、0 にならない値（mod の後に 1 を足す、
  or 1、正の範囲の分岐）。外してはいけないもの（分岐の外側、別の変数を比べたもの）は残り、最後に 200 で止まる }
var i, a, b, s, z: Integer;

function Gcd(a, b: Integer): Integer;
begin
  if b = 0 then Gcd := a else Gcd := Gcd(b, a mod b)
end;

function SafeDiv(a, b: Integer): Integer;
begin
  if b <> 0 then SafeDiv := a div b else SafeDiv := 0
end;

function Pos(a, b: Integer): Integer;
begin
  Pos := 0;
  if b > 0 then Pos := a div b;
  if b < -3 then Pos := a mod b
end;

begin
  WriteLn(Gcd(1071, 462), ' ', Gcd(17, 5), ' ', Gcd(0, 9), ' ', Gcd(9, 0));
  s := 0;
  for i := -10 to 10 do
  begin
    s := s + SafeDiv(100, i) + Pos(1000, i);
    a := i * 13;
    b := a mod 5 + 6;                   { 2..10 }
    s := s + a div b;
    b := (i and 7) + 1;                 { 1..8 }
    s := s + 1000 div b;
    s := s + 999 div (i or 1)           { 奇数 }
  end;
  WriteLn(s);
  z := 0;
  a := 5;
  if a <> 0 then WriteLn(100 div a);
  if a = 0 then WriteLn('zero') else WriteLn(100 mod a);
  WriteLn('last');
  WriteLn(100 div z)
end.
