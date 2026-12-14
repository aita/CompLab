program NilDeref;
{$R+}
type PR = ^R; R = record a, b: Integer end;
var p: PR; s: 1..10; c: (Ka, Kb, Kc); i: Integer;
begin
  i := 5; s := i; WriteLn(s);
  c := Kb; WriteLn(Ord(c));
  i := 10; s := i; WriteLn(s);
  p := nil;
  WriteLn('before');
  p^.b := 1;
  WriteLn('not reached')
end.
