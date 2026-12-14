{ Found by the property tests (doc/16-props.md, bug 3): Succ and Pred of a
  constant were folded without wrapping at 64 bits, so the interpreter printed
  -9223372036854775809 where the machine code printed 9223372036854775807. }
program PredMin;
begin
  WriteLn(Pred(-9223372036854775807 - 1));
  WriteLn(Succ(9223372036854775807))
end.
