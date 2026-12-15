program m;
uses U;
var a: U.T; p: ^U.T; r: U.R; q: U.PR; v: Integer;
begin
  U.x := 1; a := U.c; U.Proc; U.y.f := 2; r.f := U.F(3); New(p); p^ := 4;
  Inc(U.x); U.Swap(U.x, v); with U.y do f := f + 1;
  if U.x in U.S then WriteLn('in');
  case v of U.c: WriteLn('c') end;
  WriteLn(SizeOf(U.R), High(U.T), Low(U.T), U.Greeting, U.Tab[2], Ord(U.Blue), Length(U.Name(1)));
  q := nil; for v := U.c to U.c + 2 do Write(v); WriteLn
end.
