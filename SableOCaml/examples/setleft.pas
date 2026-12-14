{ Found by test_machine_code_agrees_with_interpreter (doc/16-props.md, bug 8):
  [i] + [j] is a set in memory (its elements are Integers), g a set in one
  register. With the memory set on the left of = or <=, the lowering passes
  g's bits to __rt_set_eq / __rt_set_le as if they were an address. }
program SetLeft;
var g: set of 0..63; i, j: Integer;
begin
  g := [0, 1];
  i := 1;
  WriteLn([i] + [j] = g, ' ', [i] + [j] <= g, ' ', [i] + [j] >= g);
  WriteLn(g = [i] + [j], ' ', g <= [i] + [j], ' ', g >= [i] + [j])
end.
