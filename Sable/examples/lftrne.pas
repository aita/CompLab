{ Found by review of the LFTR fix (doc/16-props.md, bug 14; doc/21 §4): a loop that
  leaves on i <> n. The original runs no iteration; the pointer test with
  (n - i0)*8 = 2^64 = 0 held only after the first, so -O ran the body once. The
  recursive call keeps P from being inlined, so n is not a constant. }
program LftrNe;
{$R-}
var a: array[0..9] of Integer; big: Integer;
procedure P(n: Integer);
var i, j: Integer;
begin
  if n = -5 then P(n + 1);
  i := 0; j := 0;
  while i = n do
  begin a[j] := a[j] + 1; j := j + 1; i := i + 1 end;
  WriteLn(a[0], ' ', j)
end;
begin big := 2305843009213693952; P(big); P(big + 1); P(0) end.
