program SetMix;
{ Sets in a register and sets in memory meet in assignments, operators and comparisons }
var g: set of 0..63; b: set of 0..200; i, j: Integer;
begin
  g := [0,1]; i := 1; j := 0;
  WriteLn([i] + [j] = g, ' ', g = [i]+[j], ' ', [i]+[j] >= g, ' ', [i]+[j] <= g);
  b := [i] + [j];  WriteLn(1 in b, ' ', 0 in b, ' ', 2 in b);
  b := g; WriteLn(1 in b, ' ', 0 in b);
  g := [i] + [j]; WriteLn(1 in g, ' ', 0 in g);
  b := ([i] + [j]) + g; WriteLn(1 in b, ' ', 0 in b);
  g := ([i]+[j]) * g; WriteLn(1 in g, ' ', 0 in g);
  WriteLn(b = g, ' ', g = b)
end.
