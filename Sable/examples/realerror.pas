program RealError;
{ Run-time error 207, invalid floating point operation: the square root of a
  negative number, the logarithm of one that is not positive, and a real
  that does not fit an Integer when Trunc or Round converts it. }
var x: Real; k: Integer;
begin
  x := 1e18;
  for k := 1 to 3 do begin
    WriteLn(Trunc(x), ' ', Round(-x), ' ', Sqrt(x):0:0, ' ', Ln(x):0:3);
    x := x * 10
  end;
  WriteLn('not reached')
end.
