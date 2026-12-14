{ The program calls Many's routines with more than 8 arguments, some of them
  calls with more than 8 arguments themselves. }
program CallMany;
uses Many;

var
  a, b, c, d, e, f, g, h, i: Vec;
  k: Integer;

begin
  WriteLn('dot: ', Dot10(1, 2, 3, 4, 5, 6, 7, 8, 9, 10));
  Fill(a, b, c, d, e, f, g, h, i, 100, 'A');
  WriteLn('fill: ', a.x, ' ', a.y, ' ', e.x, ' ', e.y, ' ', i.x, ' ', i.y);
  k := Dot10(a.x, b.x, c.x, d.x, e.x, f.x, g.x, h.x, i.x, Dot10(1, 1, 1, 1, 1, 1, 1, 1, 1, 1));
  WriteLn('dot again: ', k);
  WriteLn('label: ', Label12(1, 2, 3, 4, 5, 6, 7, 8, Dot10(0, 0, 0, 0, 0, 0, 0, 0, 3, 3), 'sum', i, 3));
  WriteLn('calls: ', Calls)
end.
