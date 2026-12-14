{ The program passes Geometry's Points to Shapes and gets Shapes' Rects
  back; a Point from either unit is the same type. }
program Rects;
uses Geometry, Shapes;

var
  a, b, c: Point;
  r: PRect;
  s: Shapes.Rect;

begin
  a.x := 4; a.y := 1;
  b := Origin;
  Move(b, North, 3);
  r := MakeRect(a, b);
  WriteLn('rect ', Show(r^.lo), '-', Show(r^.hi), ' area ', Area(r^));
  s := r^;
  Shift(s, East, 2);
  Shapes.Shift(s, Geometry.South, 1);
  Corner(s, True, c);
  WriteLn('shifted: top corner ', Show(c), ', area still ', Area(s));
  Corner(s, False, Geometry.Origin);
  WriteLn('origin is now ', Show(Origin), '; ', Made, ' rect(s), ', Moves, ' moves')
end.
