{ Found while reading the code for bug 5 (doc/16-props.md, bug 6): a Byte
  value parameter given 300 under R- holds 300 when it lives in a register
  and 44 when it lives in memory (here, because a nested routine reads it).
  Passing a value parameter is an assignment: both must print 44. }
program ByteParam;
{$R-}
var n: Integer;

procedure Show(b: Byte);
begin
  WriteLn(b)
end;

procedure ShowNested(b: Byte);
  procedure Inner;
  begin
    WriteLn(b)
  end;
begin
  Inner
end;

begin
  n := 300;
  Show(n);
  ShowNested(n)
end.
