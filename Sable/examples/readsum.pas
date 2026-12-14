program ReadSum;
var n, x, i, s: Integer; name: string;
begin
  ReadLn(name);
  Read(n);
  s := 0;
  for i := 1 to n do begin Read(x); s := s + x end;
  WriteLn('hello ', name, ', sum = ', s)
end.
