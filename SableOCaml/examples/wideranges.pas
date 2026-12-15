program WideRanges;
{ Ranges at the ends of Integer: a range check over 2^64 - 1 values, case
  labels wider than 2^63, an index whose range only wraps back into the
  array's (the check stays), and i shl 63 in a loop (strength reduction
  multiplies by -2^63). The input is 0. }
{$R+}
const Lo = -9223372036854775807 - 1;
      Hi = 9223372036854775807;
type T1 = Lo..Hi; T2 = -5..Hi; T3 = Lo..0;
var a: array[Lo..Lo + 9] of Integer;
    i, s, n: Integer;
    t: T1; u: T2; v: T3;
begin
  ReadLn(n);
  s := 0;
  for i := 1 to 10 do a[i + 9223372036854775807] := i;
  for i := 1 to 10 do s := s + a[i + 9223372036854775807];
  WriteLn(s);
  s := 0;
  for i := n to n + 5 do s := s + (i shl 63);
  WriteLn(s);
  case n of
    Lo..-5: WriteLn('neg');
    -4..Hi: WriteLn('pos')
  end;
  case n - 7 of
    Lo..-5: WriteLn('neg');
    -4..Hi: WriteLn('pos')
  end;
  case n of
    Lo..Hi: WriteLn('all')
  end;
  t := n; u := n; v := n;
  WriteLn(t, ' ', u, ' ', v);
  v := n + 1;
  WriteLn('unreached')
end.
