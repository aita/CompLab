program ByteCast;
{ a cast to a one-byte type keeps the low byte, like Chr, folded or not }
type Small = (A0, A1, A2);
const B = Byte(300); C = Char(321); N = Ord(Byte(-1));
var x: Integer; bb: Byte; cc: Char;
begin
  WriteLn(B, ' ', C, ' ', N);
  x := 7;
  WriteLn(Byte(x + 293));
  if Byte(x + 293) = 44 then WriteLn('equal') else WriteLn('different');
  WriteLn(Ord(Char(x + 314)));
  bb := Byte(x * 100); WriteLn(bb);
  cc := Char(x + 249); WriteLn(Ord(cc));
  WriteLn(Ord(Small(x + 249)));
  WriteLn(Integer(Byte(x + 249)) + 1000);
  WriteLn(Ord(Boolean(x - 6)))
end.
