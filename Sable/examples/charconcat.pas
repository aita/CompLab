{ Bug 24 (doc/16-props.md): '+' on two Chars was a string only when one side
  was a literal: c + c, c + Chr(66) and 'const A = 'a'; B = A + A' were
  "operator '+' on Char and Char", while A + #66 and 'x' + 'y' passed. The
  book (chapter 2 section 5) says Chars and strings mix freely. Now Char +
  Char is always a string, folded when both sides are constants. }
program CharConcat;
type Lower = 'a'..'z';
const A = 'a';
      B = A + A;
      K = Chr(66) + A;
      D = #67 + Chr(68) + 'E';
var c: Char; l: Lower; s: string; t: string[3];
begin
  c := 'x'; l := 'q';
  s := c + c;
  WriteLn(s, ' ', Length(c + c), ' ', c + Chr(66));
  WriteLn(B, ' ', K, ' ', D, ' ', Length(B), ' ', Length(D));
  WriteLn(l + c + l, ' ', l + l = 'qq', ' ', Pos(c + c, 'axxb'));
  t := c + l + c + l;                    { cut to 3 characters }
  WriteLn(t, ' ', Length(t));
  s := '';
  for c := 'a' to 'e' do s := s + c + UpCase(c);
  WriteLn(s)
end.
