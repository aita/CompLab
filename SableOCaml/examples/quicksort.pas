program QuickSort;
{$R+}
const N = 20;
type Vec = array[1..N] of Integer;
var a: Vec; i: Integer; seed: Integer;

function Random(m: Integer): Integer;
begin
  seed := (seed * 1103515245 + 12345) mod 2147483648;
  Random := seed mod m
end;

procedure Sort(var v: Vec; lo, hi: Integer);
var i, j, pivot, t: Integer;
begin
  i := lo; j := hi;
  pivot := v[(lo + hi) div 2];
  repeat
    while v[i] < pivot do Inc(i);
    while v[j] > pivot do Dec(j);
    if i <= j then
    begin
      t := v[i]; v[i] := v[j]; v[j] := t;
      Inc(i); Dec(j)
    end
  until i > j;
  if lo < j then Sort(v, lo, j);
  if i < hi then Sort(v, i, hi)
end;

begin
  seed := 42;
  for i := 1 to N do a[i] := Random(1000);
  Sort(a, 1, N);
  for i := 1 to N do Write(a[i], ' ');
  WriteLn;
  for i := 1 to N - 1 do
    if a[i] > a[i + 1] then WriteLn('not sorted at ', i)
end.
