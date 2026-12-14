program Sieve;
{ エラトステネスのふるい：Boolean の配列を r 回ふるい直して素数を数える。入力は n と r }
const MaxN = 4000000;
var flags: array[0..MaxN] of Boolean;

function Primes(n: Integer): Integer;
var i, j, count: Integer;
begin
  for i := 0 to n do flags[i] := True;
  flags[0] := False;
  flags[1] := False;
  i := 2;
  while i * i <= n do
  begin
    if flags[i] then
    begin
      j := i * i;
      while j <= n do
      begin
        flags[j] := False;
        j := j + i
      end
    end;
    i := i + 1
  end;
  count := 0;
  for i := 0 to n do
    if flags[i] then count := count + 1;
  Primes := count
end;

var n, r, rep, total: Integer;
begin
  Read(n, r);
  total := 0;
  for rep := 1 to r do total := total + Primes(n - rep + 1);
  WriteLn(total)
end.
