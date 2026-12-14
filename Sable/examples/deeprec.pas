program DeepRec;
{ deep recursion: the interpreter keeps up with the machine code }
function D(n: Integer): Integer;
begin
  if n = 0 then D := 0 else D := 1 + D(n - 1)
end;
begin
  WriteLn(D(20000))
end.
