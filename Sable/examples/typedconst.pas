{ Typed constants of the same name in two routines are two variables. }
program tc;
procedure a; const k: Integer = 1; begin writeln(k) end;
procedure b; const k: Integer = 2; begin writeln(k) end;
begin a; b; writeln(3) end.
