{ never ends: --interp runs out of fuel (exit 124), --run out of time (60 s, exit 124) }
program Forever;
var i: Integer;
begin
  WriteLn('start');
  i := 0;
  while True do i := i + 1
end.
