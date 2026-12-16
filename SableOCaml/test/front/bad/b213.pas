program W;
var small: Integer;
begin
  small := -9223372036854775807 - 1;
  WriteLn(5:small, '|', 'ab':small + 1, '|', 'c':small, '|', True:small, '|');
  WriteLn(5:3, '|', 'ab':4, '|', 'c':0, '|', False:-3, '|', 123:2, '|')
end.
