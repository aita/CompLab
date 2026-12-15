{ An uncalled nested routine with routines nested in it. Once Twice is inlined,
  -O deletes the nested routines no call names any more; Mid is one, and Inner
  (not inlinable: it calls WriteLn) and Deep live in Mid's frame, so they go with it. }
program N;
var g: Integer;
function Twice(x: Integer): Integer;
begin
  Twice := x * 2
end;
procedure Outer(a: Integer);
  procedure Mid(b: Integer);
    function Inner(c: Integer): Integer;
      procedure Deep;
      begin
        WriteLn(b + c)
      end;
    begin
      WriteLn(c);
      Deep;
      Inner := b + c
    end;
  begin
    g := Inner(b)
  end;
begin
  g := a + 1
end;
begin
  Outer(Twice(3));
  WriteLn(g)
end.
