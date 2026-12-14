program ChrWrap;
{ Chr makes a Char: a run-time value wraps to the byte exactly as a folded one }
var i: Integer;
begin
  i := -134;
  WriteLn(UpCase(Chr(i)), UpCase(Chr(-134)));
  i := 321;
  WriteLn(Chr(i), Ord(Chr(i)))
end.
