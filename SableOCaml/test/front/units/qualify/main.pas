program m;
uses U;
var a: U.T; p: ^U.T; r: U.R;
begin
  U.x := 1; a := U.c; U.Proc; U.y.f := 2; r.f := U.F(3);
  U.Nope := 1; U.T := 2; U.c := 3; U.Proc := 4; U := 5; WriteLn(U);
  WriteLn(SizeOf(U.R), High(U.T), U.Zed)
end.
