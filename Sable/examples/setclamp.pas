program SetClamp;
{ elements outside a small set's range (0..63) add nothing, as in a set of Byte }
var a, s: set of 0..63; g: set of Byte; x, y: Integer;
begin
  x := 70; y := 3;
  a := [y..x];
  WriteLn(3 in a, ' ', 63 in a, ' ', 2 in a, ' ', 6 in a);
  g := [y..x];
  WriteLn(3 in g, ' ', 70 in g, ' ', 71 in g);
  x := 64; a := [x];
  WriteLn(a = [], ' ', 0 in a);
  x := -1; y := 5; a := [x..y];
  WriteLn(0 in a, ' ', 5 in a, ' ', 6 in a);
  x := -5; y := -1; a := [x..y]; WriteLn(a = []);
  x := 64; y := 100; a := [x..y]; WriteLn(a = []);
  x := 9; y := 4; a := [x..y]; WriteLn(a = []);
  x := 100; s := [1]; WriteLn(36 in (s + [x]), ' ', s + [x] = [1]);
  x := 63; y := 63; a := [x..y, 0]; WriteLn(63 in a, ' ', 0 in a, ' ', 62 in a)
end.
