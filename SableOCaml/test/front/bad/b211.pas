program D;
var a, m: Integer;
function Dv(a, b: Integer): Integer; begin Dv := a div b end;
function Md(a, b: Integer): Integer; begin Md := a mod b end;
function Sh(a, b: Integer): Integer; begin Sh := (a shl b) + (a shr b) end;
begin
  a := -9223372036854775807 - 1; m := 7;
  WriteLn(Dv(a, -1), ' ', Md(a, -1), ' ', a div (-1), ' ', a mod (-1), ' ', Dv(a, 1), ' ', Md(a, 3));
  WriteLn(Dv(m, 2), ' ', Dv(-m, 2), ' ', Md(m, -3), ' ', Md(-m, 3), ' ', Dv(m, -1), ' ', m div (-2), ' ', -m mod 4);
  WriteLn(Sh(m, 63), ' ', Sh(-m, 60), ' ', Sh(m, 64 + 3), ' ', Sh(m, -1))
end.
