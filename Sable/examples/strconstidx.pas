{ Bug 11 (doc/16-props.md): indexing a string constant or a parameterless
  string function, C[i] or G[3], crashed the lowering (place() expected a
  variable). Such a name is a value: it is evaluated into a temporary and
  indexed there. Inside its own body, G[3] calls G, as G alone does. }
program StrConstIdx;
const
  C = 'abc';
  E = '';
var
  i, n: Integer;
  s: string;

function G: string;
begin
  G := 'hello'
end;

function H: string;
begin
  n := n + 1;
  if n < 3 then begin
    H := 'outer';
    Write(H[n], ' ')            { a call of H, which counts n up }
  end
  else
    H := 'inner'
end;

begin
  for i := 1 to 3 do Write(C[i]);
  WriteLn;
  WriteLn(C[1], ' ', Ord(C[0]), ' ', Ord(E[0]), ' ', C[2] = 'b');
  i := 3;
  WriteLn(C[i], G[1], G[i], G[Length(G)]);
  s := G;
  s[1] := C[3];
  WriteLn(s, ' ', Ord(G[0]));
  n := 0;
  WriteLn(H[1])
end.
