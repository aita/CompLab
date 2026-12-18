{ Bug 17 (doc/16-props.md): Read into a subrange variable under (*$R+*) was
  not checked: the input 11 was stored into a 1..10 variable. Now Read
  checks the value as an assignment does (Runtime error 201); under (*$R-*)
  it is stored unchecked. The input is rcheckread.in. }
program RCheckRead;
var
  v: 1..10;
  c: 'a'..'z';
  i: Integer;
begin
{$R-}
  Read(v); WriteLn(v);         { 12, unchecked }
{$R+}
  ReadLn(v, i); WriteLn(v, ' ', i);
  Read(c); WriteLn(c);
  Read(v); WriteLn(v);         { 11: Runtime error 201 }
  WriteLn('not reached')
end.
