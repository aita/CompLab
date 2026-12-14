{ records.pas with Geometry written into the program. }
program Records;

type
  Point = record
    x, y: Integer
  end;
  Direction = (North, East, South, West);
  Directions = set of Direction;

const
  Horizontal = [East, West];
  Dx: array[Direction] of Integer = (0, 1, 0, -1);
  Dy: array[Direction] of Integer = (1, 0, -1, 0);
  Title = 'geometry';

var
  Origin: Point;
  Moves: Integer;

procedure Move(var p: Point; d: Direction; n: Integer);
begin
  p.x := p.x + n * Dx[d];
  p.y := p.y + n * Dy[d];
  Moves := Moves + 1
end;

function Manhattan(const a, b: Point): Integer;
begin
  Manhattan := Abs(a.x - b.x) + Abs(a.y - b.y)
end;

function Show(const p: Point): string;
var sx, sy: string;
begin
  Str(p.x, sx);
  Str(p.y, sy);
  Show := '(' + sx + ', ' + sy + ')'
end;

var
  p, q: Point;
  d: Direction;
  path: array[1..6] of Direction;
  i: Integer;

begin
  Origin.x := 0;
  Origin.y := 0;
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
  Origin.x := 10;
  Origin.y := -3;
  q := Origin;
  WriteLn('origin moved to ', Show(q), ', ', Manhattan(p, Origin), ' away');
  Moves := 0;
  Move(Origin, West, 4);
  WriteLn(Show(Origin), ' ', Moves, ' ', SizeOf(Point), ' ', Dx[East] + Dy[North]);
  if East in Horizontal then WriteLn('East is horizontal')
end.
