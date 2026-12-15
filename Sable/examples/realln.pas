program RealLn;
var x: Real;
begin
  x := 1;
  WriteLn(Ln(x):0:3);
  x := x - 1;
  WriteLn(Ln(x):0:3);
  WriteLn('not reached')
end.
