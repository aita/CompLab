program Words;
{ 文字列：乱数で行を作り、単語に分けて数える。文字列の連結、set of Char、Pos、Length。入力は 行数 }
const Letters = ['a'..'z'];
      VowelSet = ['a', 'e', 'i', 'o', 'u'];
      HashSize = 4096;
var counts: array[0..HashSize - 1] of Integer;
    seed: Integer;

function NextRand(m: Integer): Integer;
begin
  seed := (seed * 1103515245 + 12345) mod 2147483648;
  NextRand := seed div 65536 mod m
end;

procedure MakeLine(var s: string);
var len, k: Integer;
begin
  s := '';
  while Length(s) < 200 do
  begin
    len := NextRand(8) + 1;
    for k := 1 to len do s := s + Chr(Ord('a') + NextRand(26));
    s := s + ' '
  end
end;

function Hash(const w: string): Integer;
var k, h: Integer;
begin
  h := 0;
  for k := 1 to Length(w) do h := (h * 31 + Ord(w[k])) mod HashSize;
  Hash := h
end;

procedure Scan(const s: string; var words, vowels, longest: Integer);
var i, h: Integer;
    w: string;
    c: Char;
begin
  w := '';
  for i := 1 to Length(s) do
  begin
    c := s[i];
    if c in Letters then
    begin
      w := w + c;
      if c in VowelSet then vowels := vowels + 1
    end
    else if Length(w) > 0 then
    begin
      words := words + 1;
      if Length(w) > longest then longest := Length(w);
      h := Hash(w);
      counts[h] := counts[h] + 1;
      w := ''
    end
  end
end;

var n, i, words, vowels, longest, qu, best, sum: Integer;
    line: string;
begin
  Read(n);
  seed := 1;
  words := 0; vowels := 0; longest := 0; qu := 0;
  for i := 1 to n do
  begin
    MakeLine(line);
    Scan(line, words, vowels, longest);
    if Pos('qu', line) > 0 then qu := qu + 1
  end;
  best := 0; sum := 0;
  for i := 0 to HashSize - 1 do
  begin
    if counts[i] > counts[best] then best := i;
    sum := (sum * 3 + counts[i]) mod 1000000007
  end;
  WriteLn(words, ' words, ', vowels, ' vowels, longest ', longest, ', qu in ', qu, ' lines');
  WriteLn('busiest bucket ', best, ' (', counts[best], '), checksum ', sum)
end.
