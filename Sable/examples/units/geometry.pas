{ A unit that exports types, constants and variables: a record type, an
  enumeration with a set constant, a typed constant, and two variables
  that the program reads and writes directly. }
unit Geometry;

interface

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
  Origin: Point;              { a record variable, in the unit's .bss }
  Moves: Integer;

procedure Move(var p: Point; d: Direction; n: Integer);
function  Manhattan(const a, b: Point): Integer;
function  Show(const p: Point): string;

implementation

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

begin
  Origin.x := 0;
  Origin.y := 0
end.
