program Extra;
{$R+}
type
  Color = (Red, Green, Blue, Yellow);
  Pt = record x, y: Integer; tag: Char; end;
  PNode = ^Node;
  Node = record v: Integer; next: PNode end;
  Small = set of 0..63;
  Big = set of Char;
  Name = string[10];
  Vec = array[1..5] of Integer;
const
  Primes: Vec = (2, 3, 5, 7, 11);
  Greeting: string[20] = 'hello';
  Vowels = ['a', 'e', 'i', 'o', 'u'];
  K = 3 * (4 + 5) div 2 - 1;
  Letter: Char = 'z';
var
  c: Color; p, q: Pt; head, n: PNode; s: Small; b: Big; i, j, total: Integer;
  nm: Name; st: string; ch: Char; bb: Boolean; arr: array[Color] of Integer;
  grid: array[1..3, 1..4] of Byte;

function Twice(x: Integer): Integer; begin Twice := 2 * x end;

function Shout(const t: string): string;
var k: Integer; r: string;
begin
  r := '';
  for k := 1 to Length(t) do r := r + UpCase(t[k]);
  Shout := r + '!'
end;

procedure Swap(var a, b: Pt);
var t: Pt;
begin t := a; a := b; b := t end;

procedure Outer(depth: Integer);
var acc: Integer;
  procedure Mid;
    procedure Inner;
    begin acc := acc + depth; if depth > 0 then Outer(depth - 1) end;
  begin Inner; acc := acc * 2 end;
begin
  acc := 1; Mid; Write(acc, ' ')
end;

function SumVec(const v: Vec): Integer;
var k, r: Integer;
begin r := 0; for k := Low(v) to High(v) do r := r + v[k]; SumVec := r end;

begin
  WriteLn('K=', K, ' sum=', SumVec(Primes), ' twice=', Twice(21));
  WriteLn(Shout(Greeting), ' ', Shout('abc'), Length(Greeting):4);
  p.x := 1; p.y := 2; p.tag := 'p'; q.x := 10; q.y := 20; q.tag := 'q';
  Swap(p, q);
  WriteLn(p.x, ' ', p.y, ' ', p.tag, ' ', q.tag);
  with p do begin x := x + 100; WriteLn(x, y:5) end;
  head := nil;
  for i := 1 to 5 do begin New(n); n^.v := i * i; n^.next := head; head := n end;
  total := 0; n := head;
  while n <> nil do begin total := total + n^.v; n := n^.next end;
  WriteLn('list ', total);
  s := [1, 3, 5..9]; s := s + [20] - [6];
  for i := 0 to 25 do if i in s then Write(i, ' ');
  WriteLn;
  b := ['a'..'f', 'x'];
  for ch := 'a' to 'z' do if ch in b then Write(ch);
  for ch := 'a' to 'z' do if ch in Vowels then Write(UpCase(ch));
  WriteLn;
  if [1, 3] <= s then WriteLn('subset');
  if s >= [5, 7] then WriteLn('superset');
  if s <> [1] then WriteLn('differ');
  for c := Red to Yellow do arr[c] := Ord(c) * 10;
  c := Succ(Red); WriteLn(arr[c], ' ', arr[Pred(Yellow)], ' ', Ord(High(Color)));
  for i := 1 to 3 do for j := 1 to 4 do grid[i, j] := i * j;
  WriteLn(grid[2, 3], ' ', grid[3, 4], ' ', SizeOf(grid), ' ', SizeOf(Pt));
  Outer(2); WriteLn;
  nm := 'abcdefghijklmnop'; WriteLn(nm, ' ', Length(nm));
  st := Copy('Hello, world', 8, 5); WriteLn(st, ' ', Pos('wor', 'Hello, world'));
  Str(12345, st); WriteLn(st + '!');
  if 'abc' < 'abd' then WriteLn('lt');
  if Letter = 'z' then WriteLn('letter ', Letter);
  i := 0;
  repeat Inc(i); if i = 3 then Continue; if i = 7 then Break; Write(i) until i > 10;
  WriteLn;
  Inc(arr[Blue], 5); Dec(arr[Blue]); WriteLn(arr[Blue]);
  i := -17; WriteLn(i div 5, ' ', i mod 5, ' ', Abs(i), ' ', Sqr(i), ' ', Odd(i), ' ', i shl 2, ' ', i shr 60);
  bb := (i < 0) and not (i > 100) or False; WriteLn(bb, ' ', bb xor True);
  case i of
    -20..-10: WriteLn('neg teen');
    0: WriteLn('zero')
  else WriteLn('other') end;
  case Chr(66) of 'A': WriteLn('A'); 'B', 'C': WriteLn('B or C') end;
  WriteLn(Ord('A'), Chr(72), Integer(Blue), Color(1) = Green);
  Halt(3)
end.
