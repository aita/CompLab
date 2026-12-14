program Matrix;
{$R+}
const N = 4;
type Mat = array[1..N, 1..N] of Integer;
var a, b, c: Mat; i, j, k, s: Integer; trace: Integer;
begin
  for i := 1 to N do
    for j := 1 to N do
    begin
      a[i, j] := i + j;
      if i = j then b[i, j] := 2 else b[i, j] := 0
    end;
  for i := 1 to N do
    for j := 1 to N do
    begin
      s := 0;
      for k := 1 to N do s := s + a[i, k] * b[k, j];
      c[i, j] := s
    end;
  trace := 0;
  for i := 1 to N do
  begin
    for j := 1 to N do Write(c[i, j]:4);
    WriteLn;
    trace := trace + c[i][i]
  end;
  WriteLn('trace = ', trace)
end.
