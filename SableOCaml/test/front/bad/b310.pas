program p; type Small = set of 0..63; CS = set of Char;
var v: Small; w: CS; b: Boolean; c: Char;
const JJ = ['a'] + [1]; K: CS = [1]; L: Small = ['a'..'c'];
begin v := ['a']; w := [1, 2]; v := v + ['x']; w := [65] * w; b := v = w; b := w <= [c, 'q']; w := ['a'] + [c]; v := [] end.
