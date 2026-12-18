{ Bug 17 (doc/16-props.md): under (*$R+*) an assignment to a subrange and a
  function result were checked (Runtime error 201), but a value argument
  for a subrange parameter and Read into a subrange variable were not:
  'procedure P(x: Small)', Small = 1..10, called as P(t * 3) with t = 5
  got 15. Now a value or const argument is checked as an assignment is,
  where the call's "(" is under (*$R+*); Read is checked too
  (rcheckread.pas). Under (*$R-*) both still pass the value unchecked. }
program RCheckArg;
type
  Small = 1..10;
  Color = (Red, Green, Blue);
  Warm = Red..Green;
  Lower = 'a'..'z';
var
  t: Integer;
  c: Color;
  ch: Char;

procedure P(x: Small); begin WriteLn('P ', x) end;
procedure Q(const x: Small); begin WriteLn('Q ', x) end;
procedure W(w: Warm); begin WriteLn('W ', Ord(w)) end;
procedure L(c: Lower); begin WriteLn('L ', c) end;
procedure B(b: Byte); begin WriteLn('B ', b) end;
function Twice(x: Small): Integer; begin Twice := 2 * x end;

begin
  t := 3;
{$R+}
  P(t * 3); Q(t + 7); P(1); W(Red); L('q');
  WriteLn(Twice(t + 2));
  B(t * 80);                   { Byte is 0..255: checked too }
{$R-}
  t := 5;
  P(t * 3); Q(0);              { unchecked: the values arrive as they are }
  c := Blue; W(c);
  ch := 'A'; L(ch);
{$R+}
  P(t * 2);
  P(t * 3);                    { 15: Runtime error 201 }
  WriteLn('not reached')
end.
