{ A queue of integers, a linked list on the heap. The queue's state is the
  unit's own: one queue, hidden in the implementation, and a count that
  the interface exports. }
unit IntQueue;

interface

var Count: Integer;
procedure Enqueue(x: Integer);
function  Dequeue: Integer;

implementation

type
  Link = ^Node;
  Node = record
    value: Integer;
    next: Link
  end;

var head, tail: Link;

procedure Enqueue(x: Integer);
var n: Link;
begin
  New(n);
  n^.value := x;
  n^.next := nil;
  if tail = nil then head := n else tail^.next := n;
  tail := n;
  Count := Count + 1
end;

function Dequeue: Integer;
begin
  Dequeue := head^.value;
  head := head^.next;
  if head = nil then tail := nil;
  Count := Count - 1
end;

begin
  head := nil;
  tail := nil;
  Count := 0
end.
