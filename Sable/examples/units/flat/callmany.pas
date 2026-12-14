{ callmany.pas with Many written into the program. }
program CallMany;
type
  Vec = record
    x, y: Integer
  end;

var Calls: Integer;

function Dot10(a1, a2, a3, a4, a5, a6, a7, a8, a9, a10: Integer): Integer;
begin
  Calls := Calls + 1;
  Dot10 := a1 * a2 + a3 * a4 + a5 * a6 + a7 * a8 + a9 * a10
end;

procedure Fill(var v1, v2, v3, v4, v5, v6, v7, v8, v9: Vec; base: Integer; tag: Char);
  procedure Put(var v: Vec; k: Integer);
  begin
    v.x := base + k;
    v.y := Ord(tag) * k
  end;
begin
  Calls := Calls + 1;
  Put(v1, 1); Put(v2, 2); Put(v3, 3); Put(v4, 4); Put(v5, 5);
  Put(v6, 6); Put(v7, 7); Put(v8, 8); Put(v9, 9)
end;

function Label12(a1, a2, a3, a4, a5, a6, a7, a8, a9: Integer; s: string; v: Vec; n: Byte): string;
var r, t: string;
begin
  Calls := Calls + 1;
  Str(a1 + a2 + a3 + a4 + a5 + a6 + a7 + a8 + a9 + v.x * v.y, t);
  r := s + '=' + t;
  while n > 0 do
  begin
    r := r + '*';
    n := n - 1
  end;
  Label12 := r
end;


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
