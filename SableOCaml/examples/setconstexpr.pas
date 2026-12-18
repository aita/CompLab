{ Bug 28 (doc/16-props.md): a set constant could only be a constructor:
  'const L = ['a'..'z']; M = L - ['q']' was "constant expression expected",
  and so was 'N = L' and 'const v: CS = L * V'. Now + - * of constructors
  and set constants is a constant expression, folded by the semantic
  analysis into one constructor (so 'c in M' is still a chain of
  comparisons). }
program SetConstExpr;
type CS = set of Char;
     Day = (Mon, Tue, Wed, Thu, Fri, Sat, Sun);
const
  L = ['a'..'z'];
  M = L - ['q'];
  V = ['a', 'e', 'i', 'o', 'u'];
  Cons = M - V;
  W = M * V + ['?'];
  N = M;
  E = L - L;
  Weekend = [Sat, Sun];
  Work = [Mon..Sun] - Weekend;
  Low6 = [0..5] + [60..63];
  Mixed: CS = L * V + ['!'];
var c: Char; d: Day; k: Integer; s: CS;
begin
  for c := 'a' to 'z' do if c in Cons then Write(c); WriteLn;
  for c := 'n' to 's' do if c in M then Write(c); WriteLn;
  WriteLn('?' in W, ' ', 'a' in W, ' ', 'b' in W, ' ', 'q' in N, ' ', 'a' in E, ' ', E = []);
  for d := Mon to Sun do Write(d in Work, ' '); WriteLn;
  for k := 0 to 63 do if k in Low6 then Write(k, ' '); WriteLn;
  for c := '!' to 'z' do if c in Mixed then Write(c); WriteLn;
  s := M - Cons; for c := 'a' to 'z' do if c in s then Write(c); WriteLn;
  WriteLn(V <= L, ' ', L <= V, ' ', M + ['q'] = L)
end.
