program HugeOffset;
{ 添字の下限 × 要素の大きさが 64 ビットも越える配列。番地は 2^64 を法として計算するので、
  Quad の off も 64 ビットに収める（Python は Q.signed、OCaml は Int64 で同じ値になる） }
{$R-}
type
  Big = array[4611686018427387904..4611686018427387907] of Integer;          { lo × 8 = 2^65 }
  Neg = array[-4611686018427387907..-4611686018427387904] of Integer;        { lo × 8 = -2^65 - 24 }
  Pair = record a, b: Integer end;
  Pairs = array[1152921504606846976..1152921504606846978] of Pair;          { lo × 16 = 2^64 }
  Rec = record x: Integer; big: Big; y: Integer end;
var
  u: Big; v: Neg; p: Pairs; r: Rec;
  i: Integer;
begin
  for i := 4611686018427387904 to 4611686018427387907 do u[i] := i - 4611686018427387900;
  for i := -4611686018427387907 to -4611686018427387904 do v[i] := i + 4611686018427387910;
  for i := 1152921504606846976 to 1152921504606846978 do
  begin
    p[i].a := i - 1152921504606846970;
    p[i].b := -p[i].a
  end;
  r.x := 11; r.y := 22;
  for i := 4611686018427387904 to 4611686018427387907 do r.big[i] := u[i] * 100;
  for i := 4611686018427387904 to 4611686018427387907 do Write(u[i], ' ', r.big[i], ' ');
  WriteLn;
  for i := -4611686018427387907 to -4611686018427387904 do Write(v[i], ' ');
  WriteLn;
  for i := 1152921504606846976 to 1152921504606846978 do Write(p[i].a, ' ', p[i].b, ' ');
  WriteLn;
  WriteLn(u[4611686018427387905], ' ', v[-4611686018427387905], ' ', p[1152921504606846977].b, ' ', r.x, ' ', r.y)
end.
