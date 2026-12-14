program ForByte;
{ the bounds of a for loop are converted to the control variable's type }
var b: Byte; n, k: Integer;
begin
  n := 300; k := 0;
  for b := 0 to n do k := k + 1;
  WriteLn(k, ' ', b);
  k := 0;
  for b := n downto 40 do k := k + 1;
  WriteLn(k, ' ', b);
  k := 0;
  for b := 250 to 255 do k := k + 1;
  WriteLn(k, ' ', b)
end.
