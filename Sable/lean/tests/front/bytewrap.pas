program ByteWrap;
{$R-}
var x: Byte; i: Integer; c: Char;
procedure P(const k: Integer); forward;
procedure P(const k: Integer); begin WriteLn('p', k) end;
begin
  x := 250; for i := 1 to 10 do x := x + 1; WriteLn(x); Inc(x, 300); WriteLn(x);
  c := 'y'; Inc(c, 3); WriteLn(Ord(c)); Dec(x, 100); WriteLn(x);
  P(7); WriteLn(#$41)
end.
