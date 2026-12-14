{ A unit whose interface is written in another unit's types: Rect is made
  of Geometry's Points, and Shift takes a Geometry.Direction. Because the
  interface of Geometry is read once per compilation, its Point is one type
  wherever it is seen from. }
unit Shapes;

interface
uses Geometry;

type
  Rect = record
    lo, hi: Point;
  end;
  PRect = ^Rect;

var Made: Integer;

function  MakeRect(const a, b: Geometry.Point): PRect;
function  Area(const r: Rect): Integer;
procedure Shift(var r: Rect; d: Geometry.Direction; n: Integer);
procedure Corner(const r: Rect; top: Boolean; var p: Point);

implementation

function Min(a, b: Integer): Integer;
begin
  if a < b then Min := a else Min := b
end;

function Max(a, b: Integer): Integer;
begin
  if a > b then Max := a else Max := b
end;

function MakeRect(const a, b: Geometry.Point): PRect;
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

procedure Shift(var r: Rect; d: Geometry.Direction; n: Integer);
begin
  Move(r.lo, d, n);
  Move(r.hi, d, n)
end;

procedure Corner(const r: Rect; top: Boolean; var p: Point);
begin
  if top then p := r.hi else p := r.lo
end;

end.
