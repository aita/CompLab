program p; var s: string;
function F: string; begin F := 'a' end;
begin F[1] := 'x'; Copy(s, 1, 2)[1] := 'y' end.
