program Cases;
type Day = (Mon, Tue, Wed, Thu, Fri, Sat, Sun);
var d: Day; n: Integer; small: set of 0..63; b: Boolean;
    grade: Char;
begin
  for d := Mon to Sun do
    case d of
      Sat, Sun: WriteLn(Ord(d), ' weekend');
      Mon..Wed: if Ord(d) = 1 then WriteLn(Ord(d), ' tuesday') else WriteLn(Ord(d), ' early');
    else
      WriteLn(Ord(d), ' late')
    end;
  small := [1, 3, 5..9, 60];
  n := 0;
  for d := Mon to Sun do ;
  for n := 0 to 63 do
    if n in small then Write(n, ' ');
  WriteLn;
  small := small - [5..8] + [0];
  for n := 0 to 63 do
    if n in small then Write(n, ' ');
  WriteLn;
  b := (65 in small) or ([1, 3] <= small);
  WriteLn(b, ' ', [3] = [3], ' ', Odd(7), ' ', Succ('a'), Pred(10), Chr(66));
  n := 85;
  case n div 10 of
    9, 10: grade := 'A';
    8: grade := 'B';
    7: grade := 'C'
  else grade := 'F'
  end;
  WriteLn('grade ', grade);
  n := -17;
  WriteLn(n div 5, ' ', n mod 5, ' ', Abs(n), ' ', Sqr(n), ' ', n shl 2, ' ', 1 shl 62)
end.
