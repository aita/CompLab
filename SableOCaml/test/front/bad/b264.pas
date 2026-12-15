program p; type S = 'ab'..'cd'; var c: Char; a: array[1..3] of Integer;
begin case c of 'ab': ; 'x': end; a['ab'] := 1; a[''] := 2 end.
