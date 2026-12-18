{ Bug 12 (doc/16-props.md): a const parameter could be changed through
  with: in 'procedure P(const r: TR); begin with r do a := 5 end' the field
  a was not traced back to r, so the assignment (and V(a) with a var
  parameter, Inc(a), Read(a), Str(1, s)) was accepted and changed the
  caller's variable. Now each is the error "cannot assign to (modify) the
  const parameter 'r'" (tests/test_front_errors.py, constwith). Reading
  through with stays allowed; a value or var parameter may change. }
program ConstWith;
type
  TInner = record x: Integer end;
  TR = record
    a: Integer;
    s: string[5];
    i: TInner
  end;
var
  g: TR;

procedure Show(const r: TR);
begin
  with r do WriteLn(a, ' ', s, ' ', i.x);
  with r, i do WriteLn(a + x)
end;

procedure ByValue(r: TR);
begin
  with r do begin a := 5; s := 'copy' end;
  Show(r)
end;

procedure ByVar(var r: TR);
begin
  with r do begin Inc(a); Str(a, s); with i do x := a * 10 end
end;

begin
  g.a := 1; g.s := 'ok'; g.i.x := 7;
  Show(g);
  ByValue(g);
  Show(g);
  ByVar(g);
  Show(g)
end.
