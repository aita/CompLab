{ Found by the bug hunt (doc/16-props.md, bug 17): OCaml's --interp built
  [i..j] with Int64.to_int of the bounds, which wraps past 2^62, so
  [0..MaxInt] was the empty set there (Python, the machine code and Lean were
  right). The bounds are now clamped to 0..255 as 64-bit integers. }
program SetRangeMax;
var
  b: set of Byte;
  i, j: Integer;

procedure Show;
var k, n: Integer;
begin
  n := 0;
  for k := 0 to 255 do
    if k in b then n := n + 1;
  Write(n, ' ', 0 in b, ' ', 255 in b);
  WriteLn
end;

begin
  i := 0; j := MaxInt; b := [i..j]; Show;
  i := -MaxInt - 1; j := 3; b := [i..j]; Show;
  i := MaxInt; j := MaxInt; b := [i..j]; Show;
  i := 4611686018427387904; j := 9; b := [i..j]; Show;
  i := 250; j := 4611686018427387904 + 1; b := [i..j]; Show;
  i := -4611686018427387905; j := -1; b := [i..j]; Show
end.
