{ Bug 27 (doc/16-props.md): typed constants of a set type ('const v: CS =
  ['a', 'e']') and of a pointer type ('const p: PI = nil') were "constant
  expression expected": only scalars and strings had constant values. Now a
  set typed constant takes a constant set expression and is written into
  .data as its bits (8 bytes for a small set, 32 for one in memory); a
  pointer typed constant takes nil. Like every typed constant, both are
  variables that start with that value. }
program TypedSetConst;
type CS = set of Char;
     Color = (Red, Green, Blue);
     Colors = set of Color;
     Small = set of 0..63;
     PI = ^Integer;
     PNode = ^Node;
     Node = record v: Integer; next: PNode end;
const
  Vowels: CS = ['a', 'e', 'i', 'o', 'u'];
  Warm: Colors = [Red];
  Bits: Small = [0, 3..5, 63];
  Rows: array[1..2] of Small = ([1, 2], [62]);
  Empty: CS = [];
  P: PI = nil;
  Head: PNode = nil;
var c: Char; k: Integer; col: Color;

procedure Count;
const Seen: Small = [];               { keeps its value between calls }
var k: Integer;
begin
  for k := 0 to 63 do
    if not (k in Seen) then begin Seen := Seen + [k]; Write(k, ' '); Break end
end;

begin
  for c := 'a' to 'z' do if c in Vowels then Write(c); WriteLn;
  for col := Red to Blue do Write(col in Warm, ' '); WriteLn;
  for k := 0 to 63 do if k in Bits then Write(k, ' '); WriteLn;
  WriteLn(1 in Rows[1], ' ', 62 in Rows[2], ' ', 62 in Rows[1], ' ', Empty = []);
  WriteLn(P = nil, ' ', Head = nil);
  New(P); P^ := 42; WriteLn(P^);
  Vowels := Vowels + ['y']; WriteLn('y' in Vowels);
  Warm := Warm + [Green]; WriteLn(Green in Warm);
  Count; Count; Count; WriteLn
end.
