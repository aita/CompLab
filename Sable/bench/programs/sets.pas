program Sets;
{ 集合：1 語の set of 0..63 で貪欲な彩色、32 バイトの set of Char で文字の集まり。入力は 頂点数、彩色の回数、文字集合の回数 }
const MaxV = 20000;
      Deg = 12;
type Colors = set of 0..63;
     CharSet = set of Char;
var adj: array[1..MaxV, 1..Deg] of Integer;
    color: array[1..MaxV] of Integer;
    seed: Integer;

function NextRand(m: Integer): Integer;
begin
  seed := (seed * 1103515245 + 12345) mod 2147483648;
  NextRand := seed div 65536 mod m
end;

procedure MakeGraph(n: Integer);
var v, k: Integer;
begin
  for v := 1 to n do
    for k := 1 to Deg do adj[v, k] := NextRand(n) + 1
end;

function Greedy(n, start: Integer): Integer;
var v, k, c, u, maxc, i: Integer;
    used: Colors;
begin
  maxc := 0;
  for i := 1 to n do color[i] := -1;
  for i := 0 to n - 1 do
  begin
    v := (start + i) mod n + 1;
    used := [];
    for k := 1 to Deg do
    begin
      u := adj[v, k];
      if color[u] >= 0 then used := used + [color[u]]
    end;
    c := 0;
    while c in used do c := c + 1;
    color[v] := c;
    if c > maxc then maxc := c
  end;
  Greedy := maxc + 1
end;

function CharSets(rounds: Integer): Integer;
var r, k, total: Integer;
    a, b, both, either: CharSet;
    ch: Char;
begin
  total := 0;
  for r := 1 to rounds do
  begin
    a := [];
    b := [];
    for k := 1 to 40 do
    begin
      a := a + [Chr(NextRand(256))];
      b := b + [Chr(NextRand(256))]
    end;
    both := a * b;
    either := a + b - both;
    for ch := #0 to #255 do
      if ch in both then total := total + 3
      else if ch in either then total := total + 1;
    if a <= either + both then total := total + 1
  end;
  CharSets := total
end;

var n, r, m, rep, check: Integer;
begin
  Read(n, r, m);
  seed := 7;
  MakeGraph(n);
  check := 0;
  for rep := 1 to r do check := (check * 3 + Greedy(n, rep * 7919)) mod 1000000007;
  WriteLn('colours ', check, ', charsets ', CharSets(m))
end.
