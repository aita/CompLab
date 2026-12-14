{ Found by the property tests (doc/16-props.md, bug 5): a constant out of
  0..255 assigned to a Byte kept in a register was not cut to 8 bits, so g
  printed -1 here and 255 when the same variable lived in memory (in a unit). }
program ByteConst;
{$R-}
var g: Byte;
begin
  g := -1;
  WriteLn(g)
end.
