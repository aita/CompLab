{ A stack of integers as an abstract data type: the record is in the
  interface so that a user can declare stacks, but is meant to be used
  only through the routines. Range checks are on, so popping an empty
  stack stops the program with run-time error 201. }
unit IntStack;

interface

const Capacity = 16;
type
  Stack = record
    items: array[1..Capacity] of Integer;
    top: 0..Capacity
  end;

procedure Clear(var s: Stack);
procedure Push(var s: Stack; x: Integer);
function  Pop(var s: Stack): Integer;
function  Peek(const s: Stack): Integer;
function  IsEmpty(const s: Stack): Boolean;

implementation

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

end.
