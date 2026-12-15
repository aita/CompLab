{ Routines whose names start with L. Block labels are .L<program>.<routine>.B<n>, so
  .LLNames.Lookup.B3 holds a second ".L" inside the name; the certificate checker must
  read the whole label and not cut it at the inner ".L". }
program LNames;
var
  a: array[1..8] of Integer;
  i, t: Integer;

function Lookup(x: Integer): Integer;
var k, r: Integer;
begin
  r := 0;
  for k := 1 to 8 do
    if a[k] = x then r := k;
  Lookup := r
end;

function List(n: Integer): Integer;
var s: Integer;
begin
  s := 0;
  while n > 0 do begin
    if n mod 2 = 0 then s := s + n else s := s - 1;
    n := n - 1
  end;
  List := s
end;

procedure Loop1(n: Integer);
var j, s: Integer;

  function Li(m: Integer): Integer;
  begin
    if m > n then Li := m - n else Li := n - m
  end;

begin
  s := 0;
  for j := 1 to n do s := s + Li(j * 3);
  WriteLn(s)
end;

begin
  for i := 1 to 8 do a[i] := i * i;
  WriteLn(Lookup(25));
  WriteLn(Lookup(7));
  t := List(10);
  WriteLn(t);
  Loop1(6)
end.
