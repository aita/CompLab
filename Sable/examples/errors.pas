program Errors;
{$R+}
var a: array[1..5] of Integer; i: Integer;
begin
  for i := 1 to 5 do a[i] := i;
  WriteLn('before');
  i := 6;
  a[i] := 0;
  WriteLn('not reached')
end.
