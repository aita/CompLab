program WithPtr;
{ with p^ do finds the record once: changing p in the body does not move it }
type PNode = ^Node; Node = record val: Integer; next: PNode end;
var p, q, h: PNode; i: Integer;
begin
  New(p); New(q); h := p;
  p^.val := 1; p^.next := q; q^.val := 2; q^.next := nil;
  with p^ do begin p := next; val := 99 end;
  WriteLn(h^.val, ' ', q^.val);
  p := h;
  for i := 1 to 2 do
    with p^ do begin
      val := val + 10 * i;
      if next <> nil then p := next
    end;
  WriteLn(h^.val, ' ', q^.val)
end.
