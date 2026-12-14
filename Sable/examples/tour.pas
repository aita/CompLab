program Tour;
{$R+}
const N = 10;
var a: array[0..N - 1] of Integer;
    i, s: Integer;
begin
  for i := 0 to N - 1 do a[i] := i * i;
  s := 0;
  for i := 0 to N - 1 do s := s + a[i];
  WriteLn('sum = ', s)
end.
