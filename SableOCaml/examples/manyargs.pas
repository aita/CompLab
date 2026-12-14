{ Routines with more than 8 parameters: the ninth and later go on the stack
  (the caller stores them at its sp, the callee finds them at its fp).
  Mixed value, var and const parameters, Byte and Char on the stack, strings
  and records by value, nested routines that read their outer routine's
  stack parameters, recursion, string results, and calls whose arguments are
  calls with many arguments. }
program ManyArgs;
{$R-}
type
  Pair = record
    a, b: Integer
  end;

var
  x, y, z: Integer;
  s: string;
  p: Pair;
  c: Char;

function Sum9(a1, a2, a3, a4, a5, a6, a7, a8, a9: Integer): Integer;
begin
  Sum9 := a1 + 2 * a2 + 3 * a3 + 4 * a4 + 5 * a5 + 6 * a6 + 7 * a7 + 8 * a8 + 9 * a9
end;

function Sum16(a1, a2, a3, a4, a5, a6, a7, a8,
               a9, a10, a11, a12, a13, a14, a15, a16: Integer): Integer;
begin
  Sum16 := a1 - a2 + a3 - a4 + a5 - a6 + a7 - a8
         + 10 * a9 + 20 * a10 + 30 * a11 + 40 * a12
         + 50 * a13 + 60 * a14 + 70 * a15 + 80 * a16
end;

{ var parameters past the eighth: the address is on the stack }
procedure SetMany(var r1, r2, r3, r4, r5, r6, r7, r8, r9, r10: Integer; v: Integer);
begin
  r1 := v; r2 := v + 1; r3 := v + 2; r4 := v + 3; r5 := v + 4;
  r6 := v + 5; r7 := v + 6; r8 := v + 7; r9 := v + 8; r10 := v + 9
end;

{ Byte and Char on the stack; under R- a Byte holds its value modulo 256 }
procedure Small(a1, a2, a3, a4, a5, a6, a7, a8: Integer; b: Byte; ch: Char; b2: Byte);
begin
  WriteLn('small: ', a1 + a8, ' ', b, ' ', ch, ' ', b2)
end;

{ a string and a record by value past the eighth: copied by the callee }
procedure Aggregates(a1, a2, a3, a4, a5, a6, a7, a8: Integer; t: string; q: Pair;
                     const u: string; var w: string);
begin
  t := t + '!';
  q.a := q.a + 100;
  w := u + t;
  WriteLn('agg: ', t, ' ', q.a, ' ', q.b, ' ', a1 * a8, ' ', w)
end;

{ a string result: its hidden argument too counts towards the eight }
function Join(a1, a2, a3, a4, a5, a6, a7, a8: Char; tail: string; n: Integer): string;
var r: string;
    i: Integer;
begin
  r := a1;
  r := r + a2 + a3 + a4 + a5 + a6 + a7 + a8;
  for i := 1 to n do r := r + tail;
  Join := r
end;

{ recursion with stack parameters that change on every call }
function Rot(n, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10: Integer): Integer;
begin
  if n = 0 then
    Rot := a1 * 1 + a2 * 2 + a3 * 3 + a4 * 4 + a5 * 5 + a6 * 6 + a7 * 7 + a8 * 8 + a9 * 9 + a10 * 10
  else
    Rot := Rot(n - 1, a10, a1, a2, a3, a4, a5, a6, a7, a8, a9) + n
end;

{ a nested routine reads its outer routine's stack parameters, and has many
  parameters of its own; the static link travels in its register as before }
function Outer(a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11: Integer): Integer;
var acc: Integer;

  function Inner(b1, b2, b3, b4, b5, b6, b7, b8, b9, b10: Integer): Integer;

    function Deepest(c1, c2, c3, c4, c5, c6, c7, c8, c9: Integer): Integer;
    begin
      acc := acc + 1;
      Deepest := c9 * 1000 + a11 * 100 + b10 * 10 + c1
    end;

  begin
    Inner := Deepest(b1, b2, b3, b4, b5, b6, b7, b8, b9) + a9 + a10 + b10;
    acc := acc + b9
  end;

begin
  acc := 0;
  Outer := Inner(a1, a2, a3, a4, a5, a6, a7, a8, a9, a10) + Inner(a11, a10, a9, a8, a7, a6, a5, a4, a3, a2) + acc
end;

{ the address of a stack parameter is taken (var argument): it is copied to
  the frame and changed there }
procedure Bump(var v: Integer);
begin
  v := v * 2 + 1
end;

function Escape(a1, a2, a3, a4, a5, a6, a7, a8, a9, a10: Integer): Integer;
begin
  Bump(a9);
  Bump(a10);
  Bump(a1);
  Escape := a1 + a9 + a10
end;

{ more than 16, and constants as arguments }
function Wide(a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15, a16,
              a17, a18, a19, a20: Integer): Integer;
begin
  Wide := (a1 + a2 + a3 + a4 + a5) * 1 + (a6 + a7 + a8 + a9 + a10) * 10
        + (a11 + a12 + a13 + a14 + a15) * 100 + (a16 + a17 + a18 + a19 + a20) * 1000
end;

begin
  WriteLn('sum9: ', Sum9(1, 2, 3, 4, 5, 6, 7, 8, 9));
  WriteLn('sum16: ', Sum16(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16));
  x := 3; y := -4; z := 0;
  { calls with many arguments as arguments of calls with many arguments }
  WriteLn('nested calls: ',
    Sum16(Sum9(x, y, x, y, x, y, x, y, x), 2, 3, 4, 5, 6, 7, 8,
          Sum9(1, 1, 1, 1, 1, 1, 1, 1, y), x, y, x,
          Sum16(x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, Sum9(y, y, y, y, y, y, y, y, y)),
          14, 15, Sum9(9, 8, 7, 6, 5, 4, 3, 2, 1)));
  SetMany(x, y, z, p.a, p.b, x, y, z, p.a, p.b, 40);
  WriteLn('setmany: ', x, ' ', y, ' ', z, ' ', p.a, ' ', p.b);
  x := 300;
  c := 'q';
  Small(1, 2, 3, 4, 5, 6, 7, 8, x, c, 7);
  Small(1, 2, 3, 4, 5, 6, 7, 8, 255, 'Z', x + 1);
  s := 'fox';
  p.a := 5; p.b := 6;
  Aggregates(1, 2, 3, 4, 5, 6, 7, 8, s, p, 'the ', s);
  WriteLn('after: ', s, ' ', p.a);
  WriteLn('join: ', Join('a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', '-', 3));
  WriteLn('rot: ', Rot(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10), ' ', Rot(7, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10),
          ' ', Rot(25, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0));
  WriteLn('outer: ', Outer(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11));
  WriteLn('escape: ', Escape(1, 2, 3, 4, 5, 6, 7, 8, 9, 10));
  WriteLn('wide: ', Wide(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20))
end.
