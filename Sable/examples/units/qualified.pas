{ Two units that declare the same names. With 'uses Alpha, Beta' the later
  one, Beta, hides Alpha; a qualified name U.x reaches either. The
  program's own declarations hide both; and a variable named like a unit
  hides the unit, so that A.x is then a field of the record. }
program Qualified;
uses Alpha, Beta;

var
  Count: Integer;                     { hides Alpha.Count and Beta.Count }
  sizes: array[1..Beta.Size] of Integer;
  lv: Alpha.Level;

procedure Show;
begin
  WriteLn('unqualified: ', Name, ' ', Size, ' ', Value);
  WriteLn('Alpha: ', Alpha.Name, ' ', Alpha.Size, ' ', Alpha.Value, ' ', Alpha.Count);
  WriteLn('Beta:  ', Beta.Name, ' ', Beta.Size, ' ', Beta.Value, ' ', Beta.Count);
  WriteLn('program Count: ', Count)
end;

procedure Shadowed;
type Pair = record Count, Size: Integer end;
var Alpha: Pair;                      { hides the unit Alpha here }
begin
  Alpha.Count := 42;
  Alpha.Size := Beta.Size;
  WriteLn('record Alpha: ', Alpha.Count, ' ', Alpha.Size)
end;

begin
  Count := 7;
  Show;
  Bump;                               { Beta's }
  Alpha.Bump;
  Alpha.Bump;
  Beta.Bump;
  Alpha.Count := Alpha.Count * 100;
  Show;
  Shadowed;
  WriteLn('sizes has ', High(sizes), ' elements');
  lv := Hi;
  WriteLn('Ord(Hi) = ', Ord(lv), ', Ord(Alpha.Mid) = ', Ord(Alpha.Mid))
end.
