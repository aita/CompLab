{ The program declares variables of a unit's record type, reads and writes
  the unit's variables, and uses its constants: all of it by address in
  the unit's own data, from the program's object file. }
program Records;
uses Geometry;

var
  p, q: Point;
  d: Direction;
  path: array[1..6] of Direction;
  i: Integer;

begin
  WriteLn(Title, ': origin ', Show(Origin));
  p := Origin;
  path[1] := North; path[2] := North; path[3] := East;
  path[4] := South; path[5] := West;  path[6] := West;
  for i := 1 to 6 do
  begin
    d := path[i];
    Move(p, d, i);
    if d in Horizontal then Write('h') else Write('v')
  end;
  WriteLn;
  WriteLn('p = ', Show(p), ' after ', Moves, ' moves, ', Manhattan(p, Origin), ' from the origin');
  Origin.x := 10;                     { the unit's variable, written by the program }
  Geometry.Origin.y := -3;
  q := Origin;
  WriteLn('origin moved to ', Show(q), ', ', Geometry.Manhattan(p, Geometry.Origin), ' away');
  Geometry.Moves := 0;
  Move(Origin, West, 4);
  WriteLn(Show(Origin), ' ', Moves, ' ', SizeOf(Point), ' ', Dx[East] + Geometry.Dy[North]);
  if East in Geometry.Horizontal then WriteLn('East is horizontal')
end.
