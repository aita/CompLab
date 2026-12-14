{ --interp: a recursion deeper than OCaml's own stack would allow (B2) }
program DeepRec;
function F(n: Integer): Integer;
begin
  if n = 0 then F := 0 else F := 1 + F(n - 1)
end;
begin
  WriteLn(F(20000), ' ', F(100000))
end.
