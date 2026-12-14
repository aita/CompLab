program p;
procedure q(var x: Integer); begin end;
function f(a: Integer): Integer; begin f := a end;
begin q(1); q; f(1); x := f; break; Inc(3); WriteLn(f(1, 2)) end.
