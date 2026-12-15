program p; type R = record a: Integer end; PR = ^R;
procedure V(var x: Integer); begin end;
procedure Q(const k: Integer; const cs: string; const r: R; const pr: PR);
begin Inc(k); Dec(k, 2); for k := 1 to 2 do; cs[1] := 'X'; V(k); Read(k); Str(1, cs); r.a := 1; pr^.a := 2 end;
begin end.
