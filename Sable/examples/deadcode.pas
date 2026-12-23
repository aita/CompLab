program DeadCode;
{ Aggressive dead-code elimination and dead stores (doc/05-scalar.md §8, §9). }
type Pair = record lo, hi: Integer end;
var total, calls: Integer;

{ The loop computes k, which no one uses: the whole loop goes. }
function Squares(n: Integer): Integer;
var i, k: Integer;
begin
  k := 0;
  for i := 1 to n do k := k + i * i;
  Squares := n
end;

{ The if inside the loop only changes odd, which no one uses: the test goes,
  the loop stays. }
function Sum(n: Integer): Integer;
var i, s, odd: Integer;
begin
  s := 0;
  odd := 0;
  for i := 1 to n do
  begin
    s := s + i;
    if i mod 2 = 1 then odd := odd + 1 else odd := odd - 1
  end;
  Sum := s
end;

{ The first store to total is overwritten before anything reads it. }
procedure Reset;
begin
  total := -1;
  calls := calls + 1;
  total := 0
end;

{ p.lo := 0 is overwritten before the loop reads it. }
function Span(n: Integer): Integer;
var p: Pair;
    i: Integer;
begin
  p.lo := 0;
  p.hi := n;
  p.lo := n div 2;
  for i := 1 to 3 do p.lo := p.lo + i;
  Span := p.hi - p.lo
end;

begin
  calls := 0;
  Reset;
  WriteLn(Squares(10));
  WriteLn(Sum(10));
  WriteLn(Span(10));
  WriteLn(total, ' ', calls)
end.
