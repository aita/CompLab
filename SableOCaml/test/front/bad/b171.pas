program p; var a: string[3]; b: string[200]; c: string;
procedure P(var s: string); begin s := 'overflow' end;
begin P(a); P(b); P(c) end.
