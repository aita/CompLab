program Subrange;
{$R+}
var s: 1..10; i: Integer; a: array['a'..'e'] of Integer; ch: Char;
begin
  for ch := 'a' to 'e' do a[ch] := Ord(ch);
  WriteLn(a['c']);
  i := 11;
  s := i
end.
