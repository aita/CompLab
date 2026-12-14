unit Main;
interface
uses Dep;
var a: Integer;
procedure Go;
implementation
const k: Integer = 5;
procedure Go; const j: Char = 'z'; begin a := Dep.b + k; WriteLn('go ', a, j) end;
begin a := 1 end.
