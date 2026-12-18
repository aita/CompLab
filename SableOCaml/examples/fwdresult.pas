{ Bug 23 (doc/16-props.md): the body of a forward-declared function could
  not leave out the result type: 'function F; begin ... end' after
  'function F(n: Integer): Integer; forward' was "':' expected but ';'
  found", though the book (appendix A section 4) and Turbo Pascal allow
  leaving out both the parameter list and the result type. Now the body
  may; a function heading without a result type that is not such a body is
  "the function 'F' needs a result type" (tests/test_front_errors.py,
  fwdresult). }
program FwdResult;
function Even(n: Integer): Boolean; forward;
function Odd2(n: Integer): Boolean; forward;
function Twice(s: string): string; forward;
function Sum(n: Integer): Integer; forward;

function Even;
begin
  if n = 0 then Even := True else Even := Odd2(n - 1)
end;

function Odd2;
begin
  if n = 0 then Odd2 := False else Odd2 := Even(n - 1)
end;

function Twice;
begin
  Twice := s + s
end;

function Sum: Integer;              { the result type alone may be repeated }
begin
  if n = 0 then Sum := 0 else Sum := n + Sum(n - 1)
end;

begin
  WriteLn(Even(10), ' ', Even(7), ' ', Odd2(7));
  WriteLn(Twice('ab'), ' ', Length(Twice('xyz')));
  WriteLn(Sum(100))
end.
