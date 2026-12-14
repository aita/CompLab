{ adt.pas with its units IntStack and IntQueue written into the program. }
program Adt;

const Capacity = 16;
type
  Stack = record
    items: array[1..Capacity] of Integer;
    top: 0..Capacity
  end;

{$R+}

procedure Clear(var s: Stack);
begin
  s.top := 0
end;

procedure Push(var s: Stack; x: Integer);
begin
  s.top := s.top + 1;
  s.items[s.top] := x
end;

function Pop(var s: Stack): Integer;
begin
  Pop := s.items[s.top];
  s.top := s.top - 1
end;

function Peek(const s: Stack): Integer;
begin
  Peek := s.items[s.top]
end;

function IsEmpty(const s: Stack): Boolean;
begin
  IsEmpty := s.top = 0
end;

{$R-}

type
  Link = ^Node;
  Node = record
    value: Integer;
    next: Link
  end;

var Count: Integer;
    head, tail: Link;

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

var
  s: Stack;
  line: string;
  i, n: Integer;
  ok: Boolean;

function Closer(c: Char): Char;
begin
  case c of
    '(': Closer := ')';
    '[': Closer := ']';
    '{': Closer := '}'
  else
    Closer := '?'
  end
end;

begin
  head := nil;
  tail := nil;
  Count := 0;
  n := 0;
  while n < 4 do
  begin
    ReadLn(line);
    n := n + 1;
    Clear(s);
    ok := True;
    for i := 1 to Length(line) do
      if line[i] in ['(', '[', '{'] then
      begin
        Push(s, Ord(line[i]));
        Enqueue(s.top)
      end
      else if line[i] in [')', ']', '}'] then
        if IsEmpty(s) then
          ok := False
        else if Closer(Chr(Pop(s))) <> line[i] then
          ok := False;
    if not IsEmpty(s) then
      ok := False;
    Write(line, ': ');
    if ok then WriteLn('balanced') else WriteLn('not balanced')
  end;
  Write('depths:');
  while Count > 0 do
    Write(' ', Dequeue);
  WriteLn;
  Clear(s);
  Push(s, 7);
  WriteLn(Pop(s));
  WriteLn(Pop(s))
end.
