program Optimistic;
{ i は 1 のまま変わらない。それが分かるのは、i <> 1 の枝が決して取られないと仮定したときだけ }
var i, k, s: Integer;
begin
  i := 1; s := 0;
  for k := 1 to 10 do
  begin
    if i <> 1 then i := i + 1;
    s := s + i
  end;
  WriteLn(s, ' ', i)
end.
