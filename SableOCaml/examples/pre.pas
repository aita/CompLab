program PartialRedundancy;
{ Partial redundancy elimination by lazy code motion (doc/24-pre.md). }
{$R+}
var t: array[0..9] of Integer;

{ a * b after the join was computed on one way in: it moves to the other. }
function Join(a, b: Integer; c: Boolean): Integer;
var x: Integer;
begin
  if c then x := a * b else x := 1;
  Join := x + a * b
end;

{ The body of a repeat loop runs at least once: a * b leaves the loop. }
function Rep(a, b, n: Integer): Integer;
var s, i: Integer;
begin
  s := 0;
  i := 0;
  repeat
    s := s + a * b;
    i := i + 1
  until i >= n;
  Rep := s
end;

{ A for loop tests its count first: after the test, the body runs, and the
  division and its check leave the loop. Sum(7, 0, 0) never divides. }
function Sum(a, b, n: Integer): Integer;
var i, s: Integer;
begin
  s := 0;
  for i := 1 to n do
    s := s + a div b;
  Sum := s
end;

{ The range check of t[i] moves too: to the edge where it was missing. }
function Get(i: Integer; c: Boolean): Integer;
begin
  if c then t[i] := i;
  Get := t[i]
end;

begin
  WriteLn(Join(6, 7, True), ' ', Join(6, 7, False));
  WriteLn(Rep(2, 3, 4), ' ', Rep(2, 3, 0), ' ', Sum(7, 2, 3), ' ', Sum(7, 0, 0));
  WriteLn(Get(3, True), ' ', Get(3, False), ' ', Get(5, False));
  WriteLn(Get(10, False))
end.
