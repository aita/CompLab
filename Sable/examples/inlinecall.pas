program InlineCall;
{ -O inlines routines that call others (doc/21-backopt.md §5): small ones that
  are not on a cycle of calls. Recursive routines, directly or through others,
  stay calls. The calls inside an inlined body are calls of the caller. }
var
  hits, total: Integer;

{ Recursive (not in tail position): never inlined. }
function Depth(n: Integer): Integer;
begin
  hits := hits + 1;
  if n <= 0 then Depth := 0 else Depth := Depth(n - 1) + 1
end;

{ Calls Depth: inlined into its callers. }
function Twice(n: Integer): Integer;
begin
  Twice := Depth(n) + Depth(n + 1)
end;

{ Calls Twice, which calls Depth: inlined after Twice is, the next round. }
procedure Count(n: Integer);
begin
  total := total + Twice(n);
  if n > 2 then total := total + 1
end;

{ Odd and Even call each other: neither is inlined. }
function Odd(n: Integer): Boolean; forward;

function Even(n: Integer): Boolean;
begin
  if n = 0 then Even := True else Even := Odd(n - 1)
end;

function Odd(n: Integer): Boolean;
begin
  if n = 0 then Odd := False else Odd := Even(n - 1)
end;

{ Calls a routine of the cycle without being on it: inlined. }
function Parity(n: Integer): Integer;
begin
  if Even(n) then Parity := 0 else Parity := 1
end;

{ Divides: a zero divisor stops the program inside the inlined body. }
function Ratio(a, b: Integer): Integer;
begin
  Ratio := Depth(a) div b
end;

procedure Outer(n: Integer);
var acc: Integer;

  { Nested, calls a top-level routine and reads its parent's variable. }
  procedure Add(k: Integer);
  begin
    acc := acc + Twice(k)
  end;

  { Nested, calls its sibling through the static link: stays a call. }
  procedure AddBoth(k: Integer);
  begin
    Add(k);
    Add(k + 1)
  end;

begin
  acc := 0;
  Add(n);
  AddBoth(n);
  WriteLn('outer ', n, ' ', acc)
end;

procedure Deep(n: Integer);
var v: Integer;

  { Recursive: stays a call. }
  function Rec(k: Integer): Integer;
  begin if k > 0 then Rec := Rec(k - 1) + v else Rec := 1 end;

  procedure Mid(m: Integer);
  var w: Integer;

    { Calls Rec with Deep's frame, read from Mid's link slot: inlined into Mid,
      where that link is Mid's own static link. }
    procedure Inner(j: Integer);
    begin w := w + Rec(j) end;

  begin
    w := m;
    Inner(2);
    Inner(3);
    WriteLn('mid ', m, ' ', w)
  end;

begin
  v := n;
  Mid(5);
  Mid(6)
end;

var i, p: Integer;
begin
  hits := 0;
  total := 0;
  for i := 0 to 5 do Count(i);
  WriteLn('total ', total, ' hits ', hits);
  p := 0;
  for i := 0 to 9 do p := p * 2 + Parity(i);
  WriteLn('parity ', p);
  Outer(3);
  Deep(10);
  WriteLn('ratio ', Ratio(7, 2));
  WriteLn('ratio ', Ratio(7, 0))
end.
