{ Tidying (jump threading) turns the loop's test c < 1, both of whose
  successors lead to the code after the loop, into a jump, after it has
  already threaded the jump to that test: B0 jumps to B2, which only jumps
  to B4. The Lean sablec tidied -O0 code twice (for the quad dump, and again
  in Back.compileFunction), so it bypassed B2 the second time and dropped
  its label from the .s; Python and OCaml tidy once. Found by
  tests/test_props_opt.py (doc/16-props.md, bug 9). }
program WhileFalse;
var c: Integer;
begin
  while (c < 1) and False do
    c := c + 1;
  WriteLn(c)
end.
