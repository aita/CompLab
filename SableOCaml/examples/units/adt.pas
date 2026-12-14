{ A stack and a queue from two units: check the brackets of each input line
  with the stack, keep the depth of each opening bracket in the queue, and
  at the end pop an empty stack, which the stack's range check catches. }
program Adt;
uses IntStack, IntQueue;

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
  while IntQueue.Count > 0 do
    Write(' ', Dequeue);
  WriteLn;
  Clear(s);
  Push(s, 7);
  WriteLn(Pop(s));
  WriteLn(Pop(s))
end.
