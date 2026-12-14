{ A unit that exports routines with more than 8 parameters: the ninth and
  later go on the stack across the unit boundary as anywhere else, and with
  --dynamic through the PLT. }
unit Many;

interface

type
  Vec = record
    x, y: Integer
  end;

var Calls: Integer;

function  Dot10(a1, a2, a3, a4, a5, a6, a7, a8, a9, a10: Integer): Integer;
procedure Fill(var v1, v2, v3, v4, v5, v6, v7, v8, v9: Vec; base: Integer; tag: Char);
function  Label12(a1, a2, a3, a4, a5, a6, a7, a8, a9: Integer; s: string; v: Vec; n: Byte): string;

implementation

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

end.
