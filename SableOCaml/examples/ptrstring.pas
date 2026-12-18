{ Bug 26 (doc/16-props.md): a pointer to a string, ^String, was rejected
  ("identifier expected but 'string' found"): the parser took only a name
  after '^'. Now ^string is a pointer type, as in Turbo Pascal. }
program PtrString;
type PS = ^String;
     PNode = ^Node;
     Node = record name: PS; next: PNode end;
var p, q: PS; r: ^string; head, n: PNode; i: Integer;
begin
  New(p); p^ := 'hello'; q := p; q^[1] := 'j';
  WriteLn(p^, ' ', Length(q^), ' ', SizeOf(p^), ' ', SizeOf(q));
  r := p; r^ := r^ + ', world'; WriteLn(p^);
  Dispose(p);
  head := nil;
  for i := 1 to 3 do begin
    New(n); New(n^.name); Str(i * 11, n^.name^); n^.next := head; head := n
  end;
  n := head;
  while n <> nil do begin Write(n^.name^, ' '); n := n^.next end;
  WriteLn
end.
