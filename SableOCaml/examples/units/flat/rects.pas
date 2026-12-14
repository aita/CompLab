{ rects.pas with Geometry and Shapes written into the program. }
program Rects;

type
  Point = record
    x, y: Integer
  end;
  Direction = (North, East, South, West);

const
  Dx: array[Direction] of Integer = (0, 1, 0, -1);
  Dy: array[Direction] of Integer = (1, 0, -1, 0);

var
  Origin: Point;
  Moves: Integer;

procedure Move(var p: Point; d: Direction; n: Integer);
begin
  p.x := p.x + n * Dx[d];
  p.y := p.y + n * Dy[d];
  Moves := Moves + 1
end;

function Show(const p: Point): string;
var sx, sy: string;
begin
  Str(p.x, sx);
  Str(p.y, sy);
  Show := '(' + sx + ', ' + sy + ')'
end;

type
  Rect = record
    lo, hi: Point;
  end;
  PRect = ^Rect;

var Made: Integer;

function Min(a, b: Integer): Integer;
begin
  if a < b then Min := a else Min := b
end;

function Max(a, b: Integer): Integer;
begin
  if a > b then Max := a else Max := b
end;

function MakeRect(const a, b: Point): PRect;
var r: PRect;
begin
  New(r);
  r^.lo.x := Min(a.x, b.x); r^.lo.y := Min(a.y, b.y);
  r^.hi.x := Max(a.x, b.x); r^.hi.y := Max(a.y, b.y);
  Made := Made + 1;
  MakeRect := r
end;

function Area(const r: Rect): Integer;
begin
  Area := (r.hi.x - r.lo.x) * (r.hi.y - r.lo.y)
end;

procedure Shift(var r: Rect; d: Direction; n: Integer);
begin
  Move(r.lo, d, n);
  Move(r.hi, d, n)
end;

procedure Corner(const r: Rect; top: Boolean; var p: Point);
begin
  if top then p := r.hi else p := r.lo
end;

var
  a, b, c: Point;
  r: PRect;
  s: Rect;

begin
  Origin.x := 0;
  Origin.y := 0;
  a.x := 4; a.y := 1;
  b := Origin;
  Move(b, North, 3);
  r := MakeRect(a, b);
  WriteLn('rect ', Show(r^.lo), '-', Show(r^.hi), ' area ', Area(r^));
  s := r^;
  Shift(s, East, 2);
  Shift(s, South, 1);
  Corner(s, True, c);
  WriteLn('shifted: top corner ', Show(c), ', area still ', Area(s));
  Corner(s, False, Origin);
  WriteLn('origin is now ', Show(Origin), '; ', Made, ' rect(s), ', Moves, ' moves')
end.
