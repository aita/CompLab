program Sort;
{ 同じ乱数列をクイックソート（再帰、Hoare の分割）とヒープソートで並べ、結果を確かめる。入力は n と r }
const MaxN = 1000000;
type Vec = array[1..MaxN] of Integer;
var a, b: Vec;

procedure Fill(n, seed: Integer);
var i, x: Integer;
begin
  x := seed;
  for i := 1 to n do
  begin
    x := (x * 1103515245 + 12345) mod 2147483648;
    a[i] := x mod 1000000;
    b[i] := a[i]
  end
end;

procedure QuickSort(lo, hi: Integer);
var i, j, p, t: Integer;
begin
  while lo < hi do
  begin
    p := a[(lo + hi) div 2];
    i := lo;
    j := hi;
    repeat
      while a[i] < p do i := i + 1;
      while a[j] > p do j := j - 1;
      if i <= j then
      begin
        t := a[i]; a[i] := a[j]; a[j] := t;
        i := i + 1;
        j := j - 1
      end
    until i > j;
    if j - lo < hi - i then
    begin
      QuickSort(lo, j);
      lo := i
    end
    else
    begin
      QuickSort(i, hi);
      hi := j
    end
  end
end;

procedure SiftDown(start, stop: Integer);
var root, child, t: Integer;
begin
  root := start;
  while 2 * root <= stop do
  begin
    child := 2 * root;
    if (child < stop) and (b[child] < b[child + 1]) then child := child + 1;
    if b[root] < b[child] then
    begin
      t := b[root]; b[root] := b[child]; b[child] := t;
      root := child
    end
    else
      Exit
  end
end;

procedure HeapSort(n: Integer);
var i, t: Integer;
begin
  for i := n div 2 downto 1 do SiftDown(i, n);
  for i := n downto 2 do
  begin
    t := b[1]; b[1] := b[i]; b[i] := t;
    SiftDown(1, i - 1)
  end
end;

function Verify(n: Integer): Integer;
var i, h: Integer;
begin
  h := 0;
  for i := 1 to n do
  begin
    if a[i] <> b[i] then h := h + 1000000;
    if (i > 1) and (a[i - 1] > a[i]) then h := h + 1000;
    h := (h * 7 + a[i]) mod 1000000007
  end;
  Verify := h
end;

var n, r, rep, check: Integer;
begin
  Read(n, r);
  check := 0;
  for rep := 1 to r do
  begin
    Fill(n, rep);
    QuickSort(1, n);
    HeapSort(n);
    check := (check + Verify(n)) mod 1000000007
  end;
  WriteLn(check)
end.
