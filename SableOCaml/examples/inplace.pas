program InPlace;
{ -O が文字列と集合をその場で更新する形（21 章 §6 F）：文字の連結、集合への要素の出し入れ、
  演算の結果を行き先へ直接、構成子を行き先で組み立てる。どれも -O0 と同じ結果になること }
type Letters = set of Char;
     Bytes = set of 0..255;
     Rec = record n: Integer; s: Bytes end;
var s3: string[3];
    line: string;
    a, b, c: Letters;
    bs: Bytes;
    r: Rec;
    p: ^Rec;
    i, k: Integer;
    ch: Char;

procedure Grow(var s: string; c: Char; n: Integer);
var k: Integer;
begin
  for k := 1 to n do s := s + c
end;

function Sneaky: Char;
begin
  a := a + ['z'];
  Sneaky := 'y'
end;

function Count(const x: Letters): Integer;
var c: Char; n: Integer;
begin
  n := 0;
  for c := #0 to #255 do if c in x then n := n + 1;
  Count := n
end;

procedure Show(const x: Letters);
var c: Char;
begin
  for c := #0 to #255 do if c in x then Write(c);
  WriteLn(' (', Count(x), ')')
end;

procedure ShowBig(const x: Bytes);
var k: Integer;
begin
  for k := 0 to 255 do if k in x then Write(k, ' ');
  WriteLn
end;

begin
  { 文字の連結：最大長で切れる }
  s3 := '';
  for i := 1 to 5 do s3 := s3 + Chr(Ord('a') + i);
  WriteLn(s3, ' ', Length(s3));
  line := '';
  Grow(line, '-', 10);
  line := line + '>';
  WriteLn(line, ' ', Length(line));
  line := '';
  for i := 1 to 300 do line := line + 'x';
  WriteLn(Length(line));
  line := 'ab';
  line := line + line[2];
  line := line + line;
  WriteLn(line);
  { 集合への要素の出し入れ（範囲の外の要素は何もしない） }
  a := [];
  for ch := 'a' to 'e' do a := a + [ch];
  a := a - ['c'];
  a := a + ['x'..'z', 'q'];
  Show(a);
  bs := [];
  for k := -3 to 3 do bs := bs + [k * 100];
  ShowBig(bs);
  k := 100; bs := bs - [2 * k, 3 * k, -k];
  ShowBig(bs);
  k := 260; bs := [i + 250 .. k, 1, 7];
  ShowBig(bs);
  { 要素の値を求める間に集合が変わる }
  a := ['a'];
  a := a + [Sneaky];
  Show(a);
  a := ['b'];
  a := a + ['c', Sneaky];
  Show(a);
  { 演算の結果を行き先へ：行き先が演算数でもよい }
  a := ['a'..'m'];
  b := ['h'..'z'];
  c := a * b;
  Show(c);
  a := a - b;
  Show(a);
  b := a + b;
  Show(b);
  b := b * b;
  Show(b);
  c := a + b - c;
  Show(c);
  { レコードの中、ポインタの先 }
  New(p);
  p^.s := [];
  for k := 0 to 9 do p^.s := p^.s + [k * k];
  r.s := p^.s - [0, 81];
  ShowBig(p^.s);
  ShowBig(r.s);
  WriteLn(300 in bs, ' ', -1 in bs, ' ', 7 in bs, ' ', 'q' in a + ['q'])
end.
