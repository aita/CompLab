(* fuzz: a directive's text is trimmed of the lexer's blanks (space, tab, line ends, form feed)
  only: {$R+<VT>} and {$<NBSP>R+} turn nothing on; {$R+<FF>} does. Python, OCaml and Lean
  each trimmed a different set before. *)
program Directive;
var a: array[1..3] of Integer; i, x: Integer;
begin
  i := 4;
  {$R+} x := a[i];
  {$ R+} x := a[i];
  {$R+} x := a[i];
  {$R-} {$R+ } x := a[i];
  WriteLn('unchecked');
  {$	R- ,R+} x := a[i];
  WriteLn('not reached')
end.
