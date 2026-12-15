program p; type R = record a: Integer end; P = ^R;
procedure Q(const r: R; const p: P); begin r.a := 1; p^.a := 2 end;
begin end.
