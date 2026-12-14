program StrengthInc;
{ The increment comes before the multiplication in the same block: strength reduction must still terminate }
var i, s, t: Integer;
begin
  i := 0; s := 0;
  while i < 10 do begin t := i; i := i + 1; s := s + t * 3 end;
  WriteLn(s)
end.
