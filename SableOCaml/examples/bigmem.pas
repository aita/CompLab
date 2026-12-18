{ Found by the bug hunt (doc/16-props.md, bug 16): both Quad interpreters
  (Python and OCaml --interp) had 32 MiB of guest memory, so a valid program
  with a 64 MiB variable, or 40 New of 1 MiB, stopped with a bad address or
  Runtime error 203, while the machine code ran. The interpreters' memory now
  grows with the heap (doc/03-quad.md §11). }
program BigMem;
type
  Big = array[1..8000000] of Integer;
  Block = array[1..131072] of Integer;
  PBlock = ^Block;
var
  x: Big;
  p: PBlock;
  first: array[1..40] of PBlock;
  i, s: Integer;
begin
  x[8000000] := 5;
  x[1] := 3;
  WriteLn(x[1] + x[8000000]);
  for i := 1 to 40 do
  begin
    New(p);
    p^[1] := i;
    p^[131072] := 2 * i;
    first[i] := p
  end;
  s := 0;
  for i := 1 to 40 do
    s := s + first[i]^[1] + first[i]^[131072] + first[i]^[2];
  WriteLn(s)
end.
