program Remat;
{ Rematerialisation (doc/08-regalloc.md §12): values the allocator builds again
  where they are used instead of keeping them in a register across a call or
  in a frame slot. Walk's string addresses, the address of the global total and
  of its local array, and the constants 1000003 and 7, all live across the
  recursive calls. }
var total: Integer;
    hits: array[0..7] of Integer;

procedure Walk(n, depth: Integer);
var buf: array[1..4] of Integer;
    i: Integer;
begin
  if n <= 0 then Exit;
  for i := 1 to 4 do buf[i] := n * i + depth;
  Walk(n - 1, depth + 1);
  total := (total * 7 + buf[1] + buf[4]) mod 1000003;
  hits[depth mod 8] := hits[depth mod 8] + 1;
  if n >= 8 then WriteLn('n = ', n, ', depth ', depth, ', total ', total);
  Walk(n - 2, depth + 1)
end;

var k: Integer;
begin
  total := 0;
  for k := 0 to 7 do hits[k] := 0;
  Walk(12, 0);
  for k := 0 to 7 do Write(hits[k], ' ');
  WriteLn;
  WriteLn('total = ', total)
end.
