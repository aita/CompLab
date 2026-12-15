program BigOffset;
{ 添字の下限 × 要素の大きさが 62 ビットを越える配列（SableOCaml の Quad の off は int64、Python は多倍長）。
  範囲検査なしでは、番地は「添字 × 大きさ + (off − 下限 × 大きさ)」と組み立てられる }
{$R-}
type
  Neg = array[-576460752303423488..-576460752303423485] of Integer;
  Pos = array[576460752303423480..576460752303423483] of Integer;
  Rec = record a: Integer; n: Neg; b: Integer end;
  Bytes = array[4611686018427387900..4611686018427387903] of Char;
var
  x: Neg; y: Pos; r: Rec; c: Bytes;
  i: Integer;
begin
  for i := -576460752303423488 to -576460752303423485 do x[i] := i + 576460752303423500;
  for i := 576460752303423480 to 576460752303423483 do y[i] := i - 576460752303423400;
  r.a := 1; r.b := 2;
  for i := -576460752303423488 to -576460752303423485 do r.n[i] := x[i] * 10;
  for i := 4611686018427387900 to 4611686018427387903 do c[i] := Chr(i - 4611686018427387900 + 65);
  for i := -576460752303423488 to -576460752303423485 do Write(x[i], ' ', r.n[i], ' ');
  WriteLn;
  for i := 576460752303423480 to 576460752303423483 do Write(y[i], ' ');
  WriteLn;
  WriteLn(x[-576460752303423486], ' ', y[576460752303423482], ' ', r.a, ' ', r.b);
  for i := 4611686018427387900 to 4611686018427387903 do Write(c[i]);
  WriteLn
end.
