program r; function F(n: Integer): Integer; begin if n = 0 then F := 0 else F := F(n - 1) + 1 end; begin writeln(F(20000)) end.
