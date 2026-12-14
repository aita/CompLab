"""Write test/front/bad/*.pas: programs for comparing diagnostics with Python.

The programs are the string literals that begin with 'program' or 'unit' in
Sable's tests (tests/test_*.py, lean/tests/front.sh), and the list below,
which reaches every message of the lexer, the parser and the semantic
analysis. Run from anywhere; the files are rewritten each time."""
import ast
import re
import sys
from pathlib import Path

here = Path(__file__).resolve().parent
sable = here.parent.parent.parent / "Sable"
out = here / "bad"

OURS = r"""
program p; begin x := 1 end.
program p; var a: Integer; begin a := $ end.
program p; { never closed
program p; (* never closed
program p; begin writeln('abc) end.
program p; begin writeln(#) end.
program p; begin writeln(#300) end.
program p; begin writeln(#99999999999999999999999) end.
program p; begin writeln(#$1FFFFFFFFFFFFFFFFFFFF) end.
program p; begin writeln(#$) end.
program p; begin a := 1 ! 2 end.
program p; begin a := 1 ~ 2 end.
program p; begin writeln("x") end.
program p; begin writeln('é') end.
program p; begin € end.
program p; begin writeln(1) writeln(2) end.
program p; var a: packed record end; begin end.
program p; var a: 1 + 2; begin end.
program p; var i: Integer; begin for i := 1 downtoo 2 do end.
program p; var a: Integer; begin a := / 2 end.
program p; var a: Integer; begin a := 1 / 2 end.
program p; var a: Integer; begin a := 2 * / 2 end.
program p; begin a := end.
program p begin end.
program; begin end.
program p; begin end
program p; var : Integer; begin end.
program p; var a: Integer; begin a := 9223372036854775808 end.
program p; var a: Integer; begin a := $8000000000000000 end.
program p; var a: Integer; begin a := 9223372036854775807; a := -9223372036854775807 - 1 end.
program p; var a: Integer; begin a := 'x' end.
program p; var a: Integer; begin a := (1, 2) + 3 end.
program p; const c = 1; begin c := 2 end.
program p; begin if 1 then end.
program p; begin while 'a' do end.
program p; begin repeat until 3 end.
program p; const a: array[1..3] of Integer = (1, 2); begin end.
program p; const a: Integer = (1, 2); begin end.
program p; var x: Integer; const a: Integer = x; begin end.
program p; const a: Char = 300; begin end.
program a; const P = (1, 2); begin end.
program p; var x: Integer; const c = x; begin end.
program p; var x: Integer; const s = [1, x]; begin end.
program p; type t = Foo; begin end.
program p; type s = string[0]; begin end.
program p; type s = string[256]; begin end.
program p; var n: Integer; type s = string[n]; begin end.
program p; var n: Integer; type r = 1..n; begin end.
program p; type r = 1..'a'; begin end.
program p; type r = 5..1; begin end.
program p; type a = array[Integer] of Char; begin end.
program p; type a = array[string] of Char; begin end.
program p; type a = array[-9223372036854775807..9223372036854775807] of Char; begin end.
program p; type a = array[0..10000000] of Integer; begin end.
program p; type a = array[0..67108863] of Char; b = array[0..67108864] of Char; begin end.
program p; type R = record a, a: Integer; b: Foo; c: Char end; begin end.
program p; type S = set of Integer; begin end.
program p; type S = set of string; begin end.
program p; type S = set of 0..300; T = set of -1..3; begin end.
program p; type P = ^Q; begin end.
program p; type P = ^Q; procedure x; begin end; type Q = Integer; begin end.
program p; var c: Integer; begin case c of 1: ; 1..2: ; 'a': end end.
program p; var c: Integer; begin case c of c: end end.
program p; var s: string; begin case s of 'a': end end.
program p; var i: Integer; begin for i := 'a' to 'b' do end.
program p; var s: string; begin for s := 1 to 2 do end.
program p; const k = 1; begin for k := 1 to 2 do end.
program p; begin for q := 1 to 2 do end.
program p; var i: Integer; begin with i do end.
program p; type R = record a: Integer end; var r: R; begin with r, i do a := 1 end.
program p; var r: Integer; begin r.x := 1 end.
program p; type R = record a: Integer end; var r: R; begin r.b := 1 end.
program p; var r: Integer; begin r[1] := 1 end.
program p; var a: array[1..3] of Integer; begin a[4] := 1; a['x'] := 2 end.
program p; var s: string; begin s['x'] := 'a' end.
program p; var r: Integer; begin r^ := 1 end.
program p; var a: Integer; begin a := not 'x'; a := -'x'; a := +true end.
program p; var a: Boolean; begin a := not 3 end.
program p; var a: Integer; begin a := 1 div 0 end.
program p; var a: Integer; begin a := 1 mod (2 - 2) end.
program p; var a: Integer; begin a := 1 + 'x' end.
program p; var a: Boolean; begin a := 1 = 'x'; a := 1 in 2; a := 'x' in [1, 2] end.
program p; type C = (Red, Green); var c: C; begin c := 1; c := Red + Green end.
program p; type C = (Red, Green); D = (Blue); var b: Boolean; begin b := Red = Blue end.
program p; var b: Boolean; s: set of 0..10; t: set of Char; begin b := s = t; b := s < s end.
program p; var b: Boolean; p: ^Integer; begin b := p < nil end.
program p; var s: set of 0..10; begin s := [1, 'a']; s := [1..'b']; s := ['x'..2] end.
program p; var s: set of 0..10; begin s := [true, 1]; s := ['abc'] end.
program p; var a: Integer; begin a := @3 end.
program p; begin p := 1 end.
program p; procedure q; begin end; begin q := 1 end.
program p; procedure q(const c: Integer); begin c := 1 end; begin q(2) end.
program p; var a: Integer; begin a + 1 := 2 end.
program p; var a: Integer; begin 3 end.
program p; var a: Integer; begin a end.
program p; type T = Integer; var a: Integer; begin a := T end.
program p; var a: Integer; begin a := a(1) end.
program p; var a: Integer; begin a := q(1) end.
program p; var a: Integer; begin a := Integer(1, 2) end.
program p; type R = record a: Integer end; var a: Integer; begin a := R(1) end.
program p; var a: Integer; begin a := a.b(1) end.
program p; procedure q(var x: Integer); begin end; begin q(1) end.
program p; procedure q(var x: Integer); var c: Char; begin q(c) end; begin end.
program p; procedure q(x: Integer); begin end; begin q('a'); q(1:3); q end.
program p; procedure q; begin end; var a: Integer; begin a := q end.
program p; function f(a: Integer): Integer; begin f := a end; begin f(1); writeln(f(1, 2)) end.
program p; function f: Integer; begin end; begin f end.
program p; begin break; continue end.
program p; begin exit(1); while true do break(2) end.
program p; var a: Integer; begin a := writeln end.
program p; var a: Integer; begin ord(1); a := abs end.
program p; type C = (Red, Green); begin writeln(Red); writeln(1:'a') end.
program p; var a: array[1..2] of Integer; begin writeln(a) end.
program p; var b: Boolean; begin read(1); read(b) end.
program p; begin inc(3); dec(1, 2, 3); inc end.
program p; var s: string; begin inc(s) end.
program p; var i: Integer; begin inc(i, 'a') end.
program p; begin halt(1, 2) end.
program p; var i: Integer; begin new(i); dispose(3); new end.
program p; var s: string; i: Integer; begin Str(s, i); Str(1, 2); Str(1) end.
program p; var i: Integer; begin i := sizeof(1, 2); i := sizeof(Foo) end.
program p; var i: Integer; begin i := low(string); i := high(i); i := low(1, 2) end.
program p; var r: record a: Integer end; i: Integer; begin i := low(r) end.
program p; var i: Integer; s: string; c: Char; begin i := ord(s); c := chr(c); i := succ(s); i := pred(s) end.
program p; var i: Integer; begin i := abs('x'); i := sqr('x'); i := odd('x') end.
program p; var c: Char; begin c := upcase(1); c := upcase('a', 'b') end.
program p; var i: Integer; begin i := length(1); i := length('a', 'b') end.
program p; var s: string; begin s := copy('abc', 1); s := copy(1, 2, 3); s := copy('a', 'b', 'c') end.
program p; var i: Integer; begin i := pos('a'); i := pos(1, 2) end.
program p; var i: Integer; begin i := ord(i:3) end.
program p; var a: Integer; a: Char; procedure a; begin end; begin end.
program p; procedure q; forward; begin end.
program p; procedure q; begin end; procedure q; begin end; begin end.
program p; function f: array of Integer; begin end; begin end.
program p; type R = record a: Integer end; function f: R; begin end; begin end.
program p; procedure q(a, b, c, d, e, f, g, h, i: Integer); begin end; begin end.
program p; function f(a, b, c, d, e, f, g, h: Integer): string; begin end; begin end.
program p; var x: Integer; begin x := unknown; y := 2; z := 3 end.
program p;
var a: Integer;
begin x := 1; y := 2;
  z := 3; a := true; WriteLn(a div 0) end.
program p;
type C = (Red, Green); R = record a, a: Integer end; P = ^Q;
var c: C; s: set of 0..300; r: R; arr: array[1..3] of Integer;
begin c := 1; arr[5] := 0; r.b := 1; c := Red + Green end.
program p;
procedure q(var x: Integer); begin end;
function f(a: Integer): Integer; begin f := a end;
begin q(1); q; f(1); x := f; break; Inc(3); WriteLn(f(1, 2)) end.
program p;
var s: string; i: Integer; c: Char;
begin Str(s, i); i := Length(i); c := Chr(c); i := Ord(s); Read(1); New(i);
  case i of 1: ; 1..2: ; 'a': end; for c := 1 to 2 do; with i do end.
program p; var a: Integer; begin a := 'ab' + 'cd'; a := 1 + 2 * 'x' end.
program p; uses Nowhere; begin end.
program p; uses A, A; begin end.
program p; type T = U.T; begin end.
program p; type P = ^U.T; begin end.
program p; var a: Integer; begin a := a.b end.
unit u; interface implementation end.
"""

texts: list[str] = []
for chunk in re.split(r"\n(?=program|unit )", OURS.strip()):
    texts.append(chunk.strip() + "\n")

def literals(path: Path) -> list[str]:
    try:
        tree = ast.parse(path.read_text())
    except SyntaxError:
        return []
    found = []
    for node in ast.walk(tree):
        if isinstance(node, ast.Constant) and isinstance(node.value, str):
            s = node.value.lstrip()
            if re.match(r"(?i)(program|unit)\s+\w+\s*;", s):
                found.append(node.value if node.value.endswith("\n") else node.value + "\n")
    return found

for f in sorted((sable / "tests").glob("test_*.py")):
    texts += literals(f)
sh = (sable / "lean/tests/front.sh").read_text()
for m in re.finditer(r"^check_error \S+ (\$?)(['\"])(.*)\2\s*$", sh, re.M):
    s = m.group(3)
    if m.group(1):
        s = s.encode().decode("unicode_escape").replace("\\'", "'")
    texts.append(s.replace("\\$", "$") + "\n")

seen = set()
out.mkdir(exist_ok=True)
for old in out.glob("*.pas"):
    old.unlink()
n = 0
for t in texts:
    if t in seen:
        continue
    seen.add(t)
    n += 1
    (out / f"b{n:03d}.pas").write_text(t)
print(f"{n} programs in {out}", file=sys.stderr)
