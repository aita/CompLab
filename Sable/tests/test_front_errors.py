"""Front-end diagnostics for the bugs the reviews found: each source with
the exact messages (the Lean and OCaml front ends give the same)."""

from __future__ import annotations

import pytest

from sable.driver import front
from sable.source import CompileError


CASES = {
 "caserange": ("program p; var x: Integer; begin x := 7; case x of 5..3: ; 7: end end.",
     '1:52: empty range in a case label'),
 "strindex": ("program p; var s: string[10]; c: Char; begin s[11] := 'x'; c := s[0]; c := s[10]; c := s[-1] end.",
     '1:48: constant index out of range\n1:90: constant index out of range'),
 "constindex": ("program p; const Msg = 'hello'; begin Msg[1] := 'j' end.",
     '1:42: cannot assign to this expression'),
 "constaddr": ("program p; const Msg = 'hello'; var p: ^Char; begin p := @Msg[1] end.",
     "1:58: '@' needs a variable"),
 "constvar": ("program p; const Msg = 'hello';\nprocedure Q(var c: Char); begin end;\nbegin Q(Msg[1]); Read(Msg[2]); Inc(Msg[1]) end.",
     '3:9: a var argument must be a variable\n3:23: Read needs variables\n3:36: inc needs an ordinal variable'),
 "fnindex": ("program p; var s: string;\nfunction F: string; begin F := 'a' end;\nbegin F[1] := 'x'; Copy(s, 1, 2)[1] := 'y' end.",
     '3:8: cannot assign to this expression\n3:33: cannot assign to this expression'),
 "strsubrange": ("program p; type S = 'ab'..'cd'; begin end.",
     '1:21: subrange bounds must be ordinal'),
 "strcase": ("program p; var c: Char; begin case c of 'ab': ; 'x': end end.",
     '1:41: case label of type string[2] for a Char selector'),
 "strarrayindex": ("program p; var a: array[1..3] of Integer; begin a['ab'] := 1; a[''] := 2 end.",
     '1:51: index of type string[2] for 1..3\n1:65: index of type string[1] for 1..3'),
 "duproutine": ("program p;\nprocedure P; begin WriteLn('one') end;\nprocedure P; begin WriteLn('two') end;\nbegin P end.",
     "3:11: 'P' is already declared in this scope"),
 "fwdmismatch": ("program p;\nprocedure Q(x: Integer); forward;\nprocedure Q(x: string; y: Integer); begin end;\nfunction F(n: Integer): Integer; forward;\nprocedure F; begin end;\nfunction G(n: Integer): Integer; forward;\nfunction G: Char; begin end;\nbegin end.",
     "3:11: 'Q' does not match its forward declaration\n5:11: 'F' does not match its forward declaration\n7:10: 'G' does not match its forward declaration"),
 "constparam": ("program p; var s: string; i: Integer; r: record a: Integer end;\nprocedure V(var x: Integer); begin end;\nprocedure Q(const k: Integer; const cs: string; const cr: Integer);\nbegin Inc(k); Dec(k, 2); for k := 1 to 2 do; cs[1] := 'X'; V(k); Read(k); Str(1, cs) end;\nbegin end.",
     "4:11: cannot modify the const parameter 'k'\n4:19: cannot modify the const parameter 'k'\n4:30: cannot modify the const parameter 'k'\n4:46: cannot assign to the const parameter 'cs'\n4:62: cannot modify the const parameter 'k'\n4:71: cannot modify the const parameter 'k'\n4:82: cannot modify the const parameter 'cs'"),
 "constrec": ("program p; type R = record a: Integer end; P = ^R;\nprocedure Q(const r: R; const p: P); begin r.a := 1; p^.a := 2 end;\nbegin end.",
     "2:44: cannot assign to the const parameter 'r'"),
 "typedconst": ("program p; type Sub = 1..5;\nconst b: Byte = 300; s: Sub = 9; ok: Sub = 5; c: 'a'..'z' = 'A'; a: array[1..2] of Byte = (1, 256);\nbegin end.",
     '2:17: constant out of range\n2:31: constant out of range\n2:61: constant out of range\n2:95: constant out of range'),
 "varstring": ("program p; var a: string[3]; b: string[200]; c: string;\nprocedure P(var s: string); begin s := 'overflow' end;\nbegin P(a); P(b); P(c) end.",
     '3:9: var argument of type string[3] for string\n3:15: var argument of type string[200] for string'),
 "setconst": ("program p; var s: set of 0..63; g: set of Byte; x: Integer;\nbegin s := [100]; s := [1, 64..70]; g := [300]; if x in s + [64] then; s := [x, 63] end.",
     '2:13: constant set element out of range\n2:28: constant set element out of range\n2:32: constant set element out of range\n2:43: constant set element out of range\n2:62: constant set element out of range'),
 "longstr": ("program p; begin WriteLn('" + "y" * 256 + "') end.",
     '1:26: string constant longer than 255 characters'),
 "longconcat": ("program p; const A = '" + "a" * 200 + "'; B = A + A; begin WriteLn(B) end.",
     '1:232: string constant longer than 255 characters'),
 "widechar": ("program p; begin WriteLn('café €') end.",
     '1:26: character U+20AC cannot be in a string (codes 0..255 only)'),
 "unexpected": ("program p; begin x := ² end.",
     "1:23: unexpected character '²'"),
 "unexpected2": ("program p; begin x := € end.",
     '1:23: unexpected character U+20AC'),
 "unexpected3": ("\ufeffprogram p; begin end.",
     '1:1: unexpected character U+FEFF'),
 "nonascii": ("program p; var é: Integer; begin end.",
     "1:16: unexpected character 'é'"),
 "trailing": ("program p; begin end. x",
     "1:23: end of file expected but 'x' found"),
 "trailing2": ("program p; begin end. end.",
     "1:23: end of file expected but 'end' found"),
 "casesemi": ("program p; var x: Integer; begin case x of 1: ; ; 2: end end.",
     "1:49: expression expected but ';' found"),
 "deep": ("program p; var x: Integer; begin x := " + "(" * 300 + "1" + ")" * 300 + " end.",
     '1:294: too deeply nested'),
 "deepstmt": ("program p; begin " + "begin " * 300 + "end " * 300 + "end.",
     '1:1554: too deeply nested'),
 "complex": ("program p; var x: Integer; begin x := 1" + " + x" * 1200 + " end.",
     '1:4037: expression too complex'),
 "complex2": ("program p; var x: Integer; begin x := x" + "^" * 1200 + " end.",
     '1:1039: expression too complex'),
 "crlines": ("program p;\rvar x: Integer;\r\nbegin\r  x := 'a'\rend.",
     '4:3: cannot assign Char to Integer'),
 "crstring": ("program p; begin WriteLn('a\rb') end.",
     '1:26: unterminated string'),
 "reprbackslash": ("program p; begin WriteLn(1) 'a\\b' end.",
     '1:29: \'end\' expected but "\'a\\\\b\'" found'),
 "bigrecord": ("program p; type A = array[1..8000000] of Integer;\n  R1 = record a, b, c, d, e, f, g, h, i: A end;\n"
              "  R2 = record a: array[1..60000000] of Byte; b: array[1..7108865] of Byte end;\n"
              "  R3 = record a: array[1..60000000] of Byte; b: array[1..7108864] of Byte end;\n"
              "  R4 = record r: R1; s: R3 end;\nbegin end.",
     '2:8: record is too large\n3:8: record is too large'),
 "reprctl": ("program p; begin WriteLn(1) 'a\tb\xa0cé' end.",
     '1:29: \'end\' expected but "\'a\\tb\\xa0cé\'" found'),
 'realtoint': ('program p; var i: Integer; x: Real; begin x := 1; i := x; i := 2.5 end.',
     '1:51: cannot assign Real to Integer: use Trunc or Round\n1:59: cannot assign Real to Integer: use Trunc or Round'),
 'realarg': ('program p; var x: Real;\nprocedure Q(n: Integer); begin end;\nprocedure V(var r: Real); begin end;\nvar i: Integer;\nbegin Q(x); V(i) end.',
     '5:9: argument of type Real for Integer: use Trunc or Round\n5:15: var argument of type Integer for Real'),
 'realhalt': ("program p; var x: Real; begin Halt(x); Halt(2.5); Halt(Trunc(x)) end.",
     '1:36: argument of type Real for Integer: use Trunc or Round\n1:45: argument of type Real for Integer: use Trunc or Round'),
 'realdiv': ('program p; var x: Real; i: Integer; begin i := 7 div 2.0; i := x mod 2 end.',
     "1:50: 'div' is integer division; '/' divides reals\n1:66: 'mod' is integer division; '/' divides reals"),
 'realconst': ('program p; const A = 1e308 * 10; B = 1 / 0.0; begin end.',
     '1:28: real constant out of range\n1:28: constant expression expected\n1:40: division by zero in a constant expression\n1:40: constant expression expected'),
 'reallex': ('program p; var x: Real; begin x := 1e400 end.',
     '1:36: real constant out of range'),
 'realfmt': ('program p; var x: Real; i: Integer; s: string; c: Char; begin WriteLn(i:3:2); Str(i:2:1, s); WriteLn(x:1.5, c:1:1); Str(c, s) end.',
     '1:75: decimals are allowed only for a real\n1:87: decimals are allowed only for a real\n1:104: width must be an integer\n1:113: decimals are allowed only for a real\n1:121: Str converts an integer or a real'),
 'realfunc': ("program p; var x: Real; b: Boolean; begin x := Sqrt('a'); x := Sin(b) end.",
     '1:52: sqrt needs a real\n1:67: sin needs a real'),
 'realround': ('program p; var i: Integer; begin i := Round(1e19); i := Trunc(-1e30) end.',
     '1:44: integer constant out of range\n1:62: integer constant out of range'),
 'realord': ('program p; var x: Real; a: array[1..2] of Integer; begin x := 1; case x of 1: end; a[x] := 1; Inc(x) end.',
     '1:71: case selector must be ordinal\n1:76: case label of type Integer for a Real selector\n1:86: index of type Real for 1..2\n1:99: inc needs an ordinal variable'),
 'realread': ('program p; var x: Real; begin Read(x) end.',
     '1:36: cannot read a Real'),
 'realsucc': ('program p; type T = 1.5..2.5; var x: Real; begin x := Succ(x); x := Ord(x) end.',
     '1:21: subrange bounds must be ordinal\n1:59: succ needs an ordinal\n1:72: Ord needs an ordinal'),
 'realprivate': ('program p; var x: Real; i: Integer; begin i := RealBits(x) end.',
     "1:56: 'RealBits' is not declared"),
 'realfor': ('program p; var x: Real; begin for x := 1 to 2 do end.',
     '1:35: the control variable must be of an ordinal type'),
 'constwith': ("program p; type TI = record x: Integer end; TR = record a: Integer; s: string; i: TI end;\n"
               "procedure V(var x: Integer); begin end;\n"
               "procedure Q(const r: TR); var w: TR;\n"
               "begin with r do a := 1; with r do V(a); with r do Inc(a); with r do Read(a); with r do Str(1, s);\n"
               "with r.i do x := 2; with r, i do x := 3; with w do with r do a := 4; with w do a := 5 end;\n"
               "begin end.",
     "4:17: cannot assign to the const parameter 'r'\n4:37: cannot modify the const parameter 'r'\n"
     "4:55: cannot modify the const parameter 'r'\n4:74: cannot modify the const parameter 'r'\n"
     "4:95: cannot modify the const parameter 'r'\n5:13: cannot assign to the const parameter 'r'\n"
     "5:34: cannot assign to the const parameter 'r'\n5:62: cannot assign to the const parameter 'r'"),
 'fwdresult': ('program p;\nfunction F; begin end;\nfunction G(n: Integer): Integer; forward;\nprocedure P; forward;\nfunction P; begin end;\nfunction K; forward;\nfunction G; begin G := n end;\nbegin end.',
     "2:10: the function 'F' needs a result type\n5:10: 'P' does not match its forward declaration\n6:10: the function 'K' needs a result type\n6:10: forward routine 'K' is never defined"),
 'charconcat': ("program p; var c: Char; i: Integer; const A = 'a'; B = A + 1; begin i := c + c; i := c - c end.",
     "1:58: operator '+' on Char and Integer\n1:58: constant expression expected\n1:69: cannot assign string to Integer\n1:88: operator '-' on Char and Char"),
 'stringtype': ('program p; var i: Integer; s: string;\nbegin i := string; s := String(65); i := SizeOf(string[300]); i := High(string[0]); s := string[3] end.',
     "2:12: type 'string' used as a value\n2:31: 'String' is not a routine\n2:55: string length must be a constant in 1..255\n2:79: string length must be a constant in 1..255\n2:90: type 'string' used as a value"),
 'setconstexpr': ("program p; type CS = set of Char; Small = set of 0..63; PI = ^Integer;\nvar c: Char; g: CS; i: Integer;\nconst L = ['a'..'z']; M = L - [c]; K = g + L; x: CS = [c]; y: Small = L;\n  z: CS = g; p: PI = @i; q: Integer = nil; r: PI = 0; t: Small = [1, 70];\nbegin end.",
     '3:29: constant expression expected\n3:42: constant expression expected\n3:55: constant expression expected\n3:71: cannot initialise Small with set of Char\n4:11: constant expression expected\n4:22: constant expression expected\n4:39: constant expression expected\n4:52: cannot initialise PI with Integer\n4:70: constant set element out of range'),
 'caseconst': ('program p; type E = (ea, eb, ec); TS = eb..ec; var b: Byte; s: 1..10; c: Char; x: TS;\nbegin case b of 1: ; 300: ; 255: end; case s of 0..5: ; 11: ; 7..12: end;\ncase c of #0..#255: end; case x of ea: ; ec: end; case b of -1: end end.',
     '2:22: constant out of range\n2:49: constant out of range\n2:57: constant out of range\n2:66: constant out of range\n3:36: constant out of range\n3:61: constant out of range'),
 'funcname': ('program p;\nfunction f(f: Integer): Integer; begin f := 1 end;\nfunction g: Integer; var g: Integer; begin g := 1 end;\nfunction h: Integer; const h = 3; procedure h; begin end; begin end;\nfunction k(a: Integer): Integer; procedure n; var k: Integer; begin k := 2 end; begin k := a end;\nprocedure q(q: Integer); begin end;\nprocedure d(a: Integer; var b, a: Char); begin end;\nbegin end.',
     "2:12: 'f' is already declared in this scope\n3:26: 'g' is already declared in this scope\n4:28: 'h' is already declared in this scope\n4:45: 'h' is already declared in this scope\n7:32: 'a' is already declared in this scope"),
 'setmix': ("program p; type Small = set of 0..63; CS = set of Char;\nvar v: Small; w: CS; b: Boolean; c: Char;\nconst JJ = ['a'] + [1]; K: CS = [1]; L: Small = ['a'..'c'];\nbegin v := ['a']; w := [1, 2]; v := v + ['x']; w := [65] * w; b := v = w; b := w <= [c, 'q']; w := ['a'] + [c]; v := [] end.",
     "3:18: operator '+' on set of Char and set of 0..255\n3:18: constant expression expected\n3:33: cannot initialise CS with set of 0..255\n3:49: cannot initialise Small with set of Char\n4:7: cannot assign set of Char to Small\n4:19: cannot assign set of 0..255 to CS\n4:39: operator '+' on Small and set of Char\n4:58: operator '*' on set of 0..255 and CS\n4:70: cannot compare Small with CS"),
 'procname': ("program p; type R = record Count: Integer end;\nprocedure MyProc(K: Integer); forward;\nfunction Twice(N: Integer): Integer; begin Twice := 2 * N end;\nprocedure myproc(K: Integer); var r: R; begin r.Total := Twice; myproc; K := MYPROC(1) end;\nbegin end.",
     "4:48: no field 'Total'\n4:58: 'Twice' takes 1 arguments, 0 given\n4:65: 'MyProc' takes 1 arguments, 0 given\n4:84: procedure 'MyProc' used as a value"),
 'forward2': ('program p; procedure r; forward; procedure r; forward;\nfunction s(x: Integer): Integer; forward; function s(x: Integer): Integer; forward;\nprocedure r; begin end; function s(x: Integer): Integer; begin s := x end; begin end.',
     "1:44: 'r' is already declared in this scope\n2:52: 's' is already declared in this scope"),
}


@pytest.mark.parametrize("name", sorted(CASES))
def test_front_error(name: str) -> None:
    src, want = CASES[name]
    with pytest.raises(CompileError) as e:
        front(src)
    assert str(e.value) == want
