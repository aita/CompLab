{ Found by test_folding_agrees_with_run_time (doc/16-props.md, bug 10):
  on the left of =, an untyped [] gave [k] its small set (0..63), which
  dropped k = 255; folded, [] = [255] is FALSE. }
program EmptyLeft;
var k: Integer;
begin
  k := 255;
  WriteLn([] = [k], ' ', [k] = [], ' ', [] <> [k], ' ', [] <= [k], ' ', [k] <= []);
  WriteLn([] = [255], ' ', [] + [k] = [255])
end.
