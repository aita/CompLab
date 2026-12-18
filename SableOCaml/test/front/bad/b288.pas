program p; type TI = record x: Integer end; TR = record a: Integer; s: string; i: TI end;
procedure V(var x: Integer); begin end;
procedure Q(const r: TR); var w: TR;
begin with r do a := 1; with r do V(a); with r do Inc(a); with r do Read(a); with r do Str(1, s);
with r.i do x := 2; with r, i do x := 3; with w do with r do a := 4; with w do a := 5 end;
begin end.
