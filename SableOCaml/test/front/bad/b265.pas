program p; const Msg = 'hello'; var p: ^Char; s: string;
procedure Q(var c: Char); begin end;
function F: string; begin F := 'a' end;
begin Msg[1] := 'j'; p := @Msg[1]; Q(Msg[1]); Read(Msg[2]); Inc(Msg[1]); F[1] := 'x'; Copy(s, 1, 2)[1] := 'y' end.
