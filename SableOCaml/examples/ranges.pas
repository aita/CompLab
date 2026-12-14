program Ranges;
{$R+}
{ Range checks in loops: those the bounds of the loop prove are removed,
  the one that can fail stays. }
const N = 20;
var a: array[1..N] of Integer;
    b: array[0..9, 0..9] of Integer;
    i, j, s: Integer;
begin
  for i := 1 to N do a[i] := i * i;
  s := 0;
  for i := N downto 1 do s := s + a[i];
  WriteLn('sum of squares ', s);
  for i := 0 to 9 do
    for j := 0 to 9 do
      b[i, j] := i * 10 + j;
  s := 0;
  i := 0;
  while i < 10 do
  begin
    s := s + b[i, 9 - i];
    i := i + 1
  end;
  WriteLn('anti-diagonal ', s);
  for i := 1 to N + 1 do
    a[i] := 0;
  WriteLn('not reached')
end.
