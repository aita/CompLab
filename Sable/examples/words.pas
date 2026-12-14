program Words;
{ 文字列と set of Char：単語を数え、最長の単語を大文字にする }
const Letters = ['a'..'z', 'A'..'Z', ''''];
var text, word, longest: string;
    i, count: Integer;
    c: Char;
    vowels: set of Char;
    nv: Integer;

function Upper(s: string): string;
var k: Integer; r: string;
begin
  r := '';
  for k := 1 to Length(s) do r := r + UpCase(s[k]);
  Upper := r
end;

begin
  text := 'the quick brown fox jumps over the lazy dog, isn''t it';
  vowels := ['a', 'e', 'i', 'o', 'u'];
  count := 0; word := ''; longest := ''; nv := 0;
  for i := 1 to Length(text) + 1 do
  begin
    if i <= Length(text) then c := text[i] else c := ' ';
    if c in vowels then Inc(nv);
    if c in Letters then
      word := word + c
    else if word <> '' then
    begin
      Inc(count);
      if Length(word) > Length(longest) then longest := word;
      word := ''
    end
  end;
  WriteLn(count, ' words, ', nv, ' vowels');
  WriteLn('longest: ', Upper(longest), ' (', Length(longest), ')');
  WriteLn('fox at ', Pos('fox', text), ', copy: ', Copy(text, 5, 5));
  Str(count * 1000, word);
  WriteLn('as text: ', word, '!')
end.
