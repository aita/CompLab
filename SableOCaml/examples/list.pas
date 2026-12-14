program LinkedList;
{ 前方参照のポインタ型、New、with }
type PNode = ^Node;
     Node = record
       value: Integer;
       next: PNode
     end;
var head, p: PNode; i, sum: Integer;

procedure Push(var list: PNode; v: Integer);
var n: PNode;
begin
  New(n);
  n^.value := v;
  n^.next := list;
  list := n
end;

function Reverse(list: PNode): PNode;
var prev, next: PNode;
begin
  prev := nil;
  while list <> nil do
  begin
    next := list^.next;
    list^.next := prev;
    prev := list;
    list := next
  end;
  Reverse := prev
end;

begin
  head := nil;
  for i := 1 to 10 do Push(head, i * i);
  head := Reverse(head);
  sum := 0;
  p := head;
  while p <> nil do
  begin
    with p^ do
    begin
      Write(value, ' ');
      sum := sum + value
    end;
    p := p^.next
  end;
  WriteLn;
  WriteLn('sum = ', sum)
end.
