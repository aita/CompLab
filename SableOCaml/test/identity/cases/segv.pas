{ --run: the native stack overflows; killed by SIGSEGV, sable exits 245 }
program Segv;
function F(n: Integer): Integer;
begin
  if n = 0 then F := 0 else F := 1 + F(n - 1)
end;
begin
  WriteLn(F(1000));
  WriteLn(F(3000000))
end.
