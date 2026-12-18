{ Bug 19 (doc/16-props.md): Read of an integer too big for 64 bits wrapped
  silently: the input 18446744073709551617 (2^64 + 1) was read as 1. Now
  it is Runtime error 106 (Invalid numeric format), as an input with no
  digits is, in every runtime (rt.s on the three targets, the interpreters).
  MaxInt and exactly -MaxInt - 1 still read; leading zeros do not count.
  The input is readbig.in. }
program ReadBig;
var
  a: Integer;
  k: Integer;
begin
  for k := 1 to 6 do
  begin
    Read(a);
    WriteLn(a)
  end
end.
