{ Found by the property tests (doc/16-props.md, bug 1): comparing two empty
  set constructors, which have no element to give them a type, crashed lowering. }
program EmptySet;
begin
  WriteLn([] = [], ' ', [] <> [], ' ', [] <= [])
end.
