{ Bug 13 (doc/16-props.md): Str(i:w, s) ignored the width of an integer:
  Str(12:10, s) gave '12', not '        12' as Write(12:10) prints.
  __rt_int_str now takes the width (a3 / x3 / rcx) and pads like Write,
  then cuts the result to the string's maximum length. }
program StrWidth;
type
  S5 = string[5];
var
  a: string;
  b: S5;
  n: Integer;

function Width: Integer;
begin
  Write('w');
  Width := 4
end;

function Value: Integer;
begin
  Write('v');
  Value := 9
end;

begin
  Str(12:10, a); WriteLn('[', a, '] [', 12:10, ']');
  Str(-7:3, a); WriteLn('[', a, ']');
  Str(-7:-3, a); WriteLn('[', a, ']');
  Str(12345:2, a); WriteLn('[', a, ']');
  Str(42, a); WriteLn('[', a, ']');
  n := 6; Str(n:n, a); WriteLn('[', a, ']');
  Str(Value:Width, a); WriteLn(' [', a, ']');     { the width first, as in Write }
  Str(-9223372036854775807 - 1:22, a); WriteLn('[', a, ']');
  Str(12:10, b); WriteLn('[', b, ']');            { cut to string[5] }
  Str(123:4, b); WriteLn('[', b, ']');
  Str(7:maxint, b); WriteLn('[', b, ']');
  Str(7:-maxint - 1, b); WriteLn('[', b, ']');
  Str(7:300, a); WriteLn(Length(a), ' [', a[254], a[255], ']');
  Str(1.5:10:2, a); WriteLn('[', a, ']')
end.
