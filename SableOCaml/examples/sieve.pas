program Sieve;
{ エラトステネスの篩：1000 以下の素数の個数と、最後の 5 つ }
const N = 1000;
var composite: array[2..N] of Boolean;
    i, j, count: Integer;
begin
  for i := 2 to N do composite[i] := False;
  i := 2;
  while i * i <= N do
  begin
    if not composite[i] then
    begin
      j := i * i;
      while j <= N do begin composite[j] := True; j := j + i end
    end;
    Inc(i)
  end;
  count := 0;
  for i := 2 to N do
    if not composite[i] then Inc(count);
  WriteLn('primes below ', N, ': ', count);
  j := 0;
  for i := N downto 2 do
    if not composite[i] and (j < 5) then begin Write(i:5); Inc(j) end;
  WriteLn
end.
