"""Generators of hostile inputs for the front end.

Every generator takes a ``Chooser``: the same code draws from a seeded
``random.Random`` in the campaign (``cross``) and from Hypothesis in the
tests, where the draws shrink. There are four families:

* ``random_bytes``: bytes, from uniform noise to a source with invalid UTF-8
  (truncated sequences, surrogates, overlong forms, NUL, a BOM) put in;
* ``token_mutant``: a corpus program with tokens deleted, duplicated,
  swapped, replaced, a character inserted, a slice of another program
  spliced in, or the text truncated;
* ``grammar_mutant``: changes that know the grammar: balanced subtrees
  (``begin``..``end``, parentheses, brackets) swapped or copied, names made
  undeclared, declarations and routines duplicated, values of the wrong type,
  ranges reversed, huge literals, deep nesting of expressions, statements,
  types and routines, and very long names, strings, comments, statement
  lists and expressions;
* ``random_program``: a program that parses, mostly, with names and types
  chosen at random among those declared (deep in the type checker);
* ``unit_tree``: a program and units written to a directory: random ``uses``
  graphs (cycles, a unit using itself, missing units, duplicates), a file
  that declares another unit or is a program, interfaces without bodies,
  qualified names, units in an include directory, and any file mutated.
"""

from __future__ import annotations

import random
import re
from dataclasses import dataclass, field
from pathlib import Path
from typing import Protocol, Sequence, TypeVar

T = TypeVar("T")

SABLE = Path(__file__).resolve().parent.parent.parent      # Sable/


class Chooser(Protocol):
    def below(self, n: int) -> int:
        """A number in 0 .. n - 1 (n >= 1)."""
        ...


class RandomChooser:
    def __init__(self, rng: random.Random) -> None:
        self.rng = rng

    def below(self, n: int) -> int:
        return self.rng.randrange(n)


def pick(c: Chooser, xs: Sequence[T]) -> T:
    return xs[c.below(len(xs))]


def chance(c: Chooser, k: int) -> bool:
    """True one time in k."""
    return c.below(k) == 0


# ------------------------------------------------------------------ corpus

def corpus() -> list[str]:
    """The programs to mutate: the examples, the units, the Lean front end's
    own tests, and the regression cases of the fuzzer (tests/fuzz/cases)."""
    paths = sorted(SABLE.glob("examples/*.pas")) + sorted(SABLE.glob("examples/units/*.pas"))
    paths += sorted(SABLE.glob("lean/tests/front/*.pas"))
    paths += sorted((SABLE / "tests/fuzz/cases").glob("*.pas"))
    return [p.read_text() for p in paths]


# --------------------------------------------------------------- tokens

# A split of any text into pieces that join back to it: blanks, comments,
# strings, numbers, names, two-character symbols, and single characters.
_PIECE = re.compile(r"""\s+|\{[^}]*\}?|\(\*.*?(?:\*\)|\Z)|'[^'\n\r]*'?|\#\$?[0-9A-Fa-f]*|\$[0-9A-Fa-f]*
                       |[A-Za-z_][A-Za-z0-9_]*|[0-9]+|:=|<=|>=|<>|\.\.|.""", re.S | re.X)


def split(text: str) -> list[str]:
    out = _PIECE.findall(text)
    assert "".join(out) == text
    return out


def is_blank(t: str) -> bool:
    return t.isspace() or t.startswith("{") or t.startswith("(*")


def is_name(t: str) -> bool:
    return bool(t) and (t[0].isalpha() or t[0] == "_") and t.isascii()


def is_int(t: str) -> bool:
    return t.isdigit() or (t.startswith("$") and len(t) > 1)


KEYWORDS = """and array begin case const div do downto else end for forward function if
implementation in interface mod nil not of or packed procedure program record repeat set
shl shr string then to type unit until uses var while with xor""".split()
SYMBOLS = ":= <= >= <> .. + - * / = < > ( ) [ ] , ; : . ^ @".split()
NAMES = """Integer Byte Char Boolean True False WriteLn Write Read ReadLn Length Copy Chr Ord
Inc Dec New Dispose Str Exit Halt Break Continue Succ Pred High Low SizeOf Abs Odd Pos
Concat Insert Delete Val Include Exclude maxint Text""".split()
ODD_TEXT = ["\x00", "\t", "\r", "\r\n", "\f", "\x0b", "\x1b", "\x7f", "\x85", "\xa0", "é",
            " ", "€", "﻿", "\U0001F600", "{", "}", "(*", "*)", "'", "''", "#",
            "#$", "$", "{$R+}", "{$", "_", "__", "1e5", "1.5", "0x10", "&", "%", '"', "\\",
            "!", "?", "~", "`", "|", "{$R+\x0b}", "{$R+\x1c}", "{$\xa0R+}", "{$R+\f}", "{$ r- , R+ }",
            "(*$R+*)", "{$R+,R-}", "{$I foo}", "{$}"]
HUGE = ["9223372036854775807", "9223372036854775808", "18446744073709551615",
        "18446744073709551616", "2147483648", "4294967296", "255", "256", "-1", "0",
        "-9223372036854775808", "$7FFFFFFFFFFFFFFF", "$8000000000000000",
        "$FFFFFFFFFFFFFFFF", "$10000000000000000", "1" + "0" * 40, "9" * 4300,
        "9" * 4301, "0" * 5000 + "1", "$" + "F" * 300, "#255", "#256", "#$FF", "#$100",
        "#" + "9" * 30, "#$" + "F" * 40, "maxint", "-maxint", "maxint + 1",
        "-maxint - 2", "1 shl 63", "1 shl 64", "1 shl -1", "1 div 0", "1 mod 0",
        "-9223372036854775807 - 1", "(-9223372036854775807 - 1) div -1"]
WRONG = ["'x'", "'abc'", "''", "True", "False", "nil", "[1, 2]", "[]", "@Main", "(1, 2)",
         "#65", "'a' + 1", "1 + 'a'", "not 1", "-'a'", "Chr(1)", "Ord", "WriteLn",
         "Length", "x^", "1^", "1[2]", "1.a", "Integer", "Byte(300)", "Char(65)", "[1..300]",
         "[0..255]", "1 in 2", "'a' < 1", "nil = 0", "True + 1", "Main", "string",
         "Copy('abc', 1, 2)", "Length(1)", "High(Integer)", "SizeOf(Integer)"]
RANGES = ["5..3", "1..1", "0..0", "-5..-10", "'z'..'a'", "'a'..1", "1..'a'", "True..False",
          "0..9223372036854775807", "-9223372036854775808..9223372036854775807",
          "0..18446744073709551616", "1..2..3", "1..", "..1", "x..y", "1..256", "0..255",
          "0..300", "'ab'..'cd'", "nil..nil", "maxint..maxint", "-maxint..maxint"]
DEPTHS = [10, 100, 250, 255, 256, 257, 258, 300, 999, 1000, 1001, 1500, 5000, 30000]


def fresh_name(c: Chooser) -> str:
    return pick(c, ["Zq", "undeclared", "Main", "Self", "Result", "a1", "_", "x_y"]) + str(c.below(100))


def _token_pool(toks: Sequence[str]) -> list[str]:
    return KEYWORDS + SYMBOLS + NAMES + [t for t in toks if not t.isspace()][:200]


# ------------------------------------------------------------- generators

def random_bytes(c: Chooser, text: str | None = None) -> bytes:
    """Noise, or (with a text) the text with bytes replaced or put in."""
    if text is None or chance(c, 4):
        n = pick(c, [0, 1, 2, 5, 20, 100, 1000])
        return bytes(c.below(256) for _ in range(n))
    data = bytearray(text.encode())
    bad = [b"\xc3", b"\xed\xa0\x80", b"\xed\xbf\xbf", b"\xf4\x90\x80\x80", b"\xc0\xaf", b"\xe0\x80\xaf",
           b"\xff", b"\xfe", b"\x80", b"\x00", b"\xef\xbb\xbf", b"\xc2\x85", b"\xe2\x80\xa8",
           b"\xf0\x9f\x98", b"\r", b"\x1a"]
    for _ in range(1 + c.below(4)):
        i = c.below(len(data) + 1)
        if chance(c, 2):
            data[i:i] = pick(c, bad)
        elif data:
            data[min(i, len(data) - 1)] = c.below(256)
    return bytes(data)


def token_mutant(c: Chooser, text: str, other: str = "") -> str:
    toks = split(text)
    for _ in range(1 + c.below(3)):
        toks = _token_op(c, toks, other)
    return "".join(toks)


def _solid(toks: Sequence[str]) -> list[int]:
    return [i for i, t in enumerate(toks) if not is_blank(t)] or [0]


def _token_op(c: Chooser, toks: list[str], other: str) -> list[str]:
    if not toks:
        return [pick(c, KEYWORDS + SYMBOLS)]
    solid = _solid(toks)
    op = c.below(8)
    i = pick(c, solid)
    if op == 0:                                     # delete
        return toks[:i] + toks[i + 1:]
    if op == 1:                                     # duplicate
        return toks[:i] + [toks[i], " "] + toks[i:]
    if op == 2:                                     # swap
        j = pick(c, solid)
        out = list(toks)
        out[i], out[j] = out[j], out[i]
        return out
    if op == 3:                                     # replace
        return toks[:i] + [pick(c, _token_pool(toks))] + toks[i + 1:]
    if op == 4:                                     # truncate
        s = "".join(toks)
        return split(s[:c.below(len(s) + 1)])
    if op == 5:                                     # an odd character
        s = "".join(toks)
        k = c.below(len(s) + 1)
        return split(s[:k] + pick(c, ODD_TEXT) + s[k:])
    if op == 6 and other:                           # splice a slice of another program
        o = split(other)
        a = c.below(len(o))
        b = min(len(o), a + 1 + c.below(30))
        return toks[:i] + o[a:b] + toks[i:]
    # insert a keyword or a symbol
    return toks[:i] + [" ", pick(c, KEYWORDS + SYMBOLS), " "] + toks[i:]


# Balanced spans: begin/case/record/try .. end, ( .. ), [ .. ]
_OPEN = {"begin": "end", "case": "end", "record": "end", "(": ")", "[": "]"}


def spans(toks: Sequence[str]) -> list[tuple[int, int]]:
    """(i, j): toks[i] opens and toks[j] closes it (both included)."""
    out: list[tuple[int, int]] = []
    stack: list[tuple[str, int]] = []
    for i, t in enumerate(toks):
        low = t.lower()
        if low in _OPEN:
            stack.append((_OPEN[low], i))
        elif stack and low == stack[-1][0]:
            out.append((stack.pop()[1], i))
    return out


MAX_TEXT = 1 << 21          # a mutant bigger than 2 MiB is dropped for the text before it


def grammar_mutant(c: Chooser, text: str) -> str:
    toks = split(text)
    for _ in range(1 + (c.below(2) if chance(c, 3) else 0)):
        new = _grammar_op(c, toks)
        if sum(map(len, new)) <= MAX_TEXT:
            toks = new
    return "".join(toks)


def _at_kind(c: Chooser, toks: Sequence[str], test: object) -> int | None:
    assert callable(test)
    idx = [i for i, t in enumerate(toks) if test(t)]
    return pick(c, idx) if idx else None


def _expr_site(c: Chooser, toks: Sequence[str]) -> int | None:
    """A literal or a name that is not a keyword: a likely expression."""
    return _at_kind(c, toks, lambda t: is_int(t) or t.startswith("'")
                    or (is_name(t) and t.lower() not in KEYWORDS))


def _grammar_op(c: Chooser, toks: list[str]) -> list[str]:
    op = c.below(12)
    if op == 0:                                     # swap or copy two subtrees
        sp = spans(toks)
        if len(sp) >= 2:
            (a, b), (x, y) = sorted([pick(c, sp), pick(c, sp)])
            if b < x:
                left, right = toks[a:b + 1], toks[x:y + 1]
                if chance(c, 2):
                    return toks[:a] + right + toks[b + 1:x] + left + toks[y + 1:]
                return toks[:x] + left + toks[y + 1:]
            if (a, b) != (x, y) and chance(c, 2):   # nested: the inner replaces the outer
                return toks[:a] + toks[x:y + 1] + toks[b + 1:]
    if op == 1:                                     # an undeclared name, or a keyword for a name
        i = _at_kind(c, toks, lambda t: is_name(t) and t.lower() not in KEYWORDS)
        if i is not None:
            if chance(c, 2):
                return toks[:i] + [fresh_name(c)] + toks[i + 1:]
            name = toks[i]
            new = pick(c, KEYWORDS + NAMES + [fresh_name(c)])
            return [new if t == name else t for t in toks]
    if op == 2:                                     # duplicate a declaration
        i = _at_kind(c, toks, lambda t: t.lower() in ("var", "const", "type"))
        if i is not None:
            semis = [j for j in range(i + 1, min(len(toks), i + 60)) if toks[j] == ";"]
            if semis:
                j = semis[0]
                return toks[:j + 1] + [" "] + toks[i + 1:j + 1] + toks[j + 1:]
    if op == 3:                                     # duplicate a routine
        i = _at_kind(c, toks, lambda t: t.lower() in ("procedure", "function"))
        if i is not None:
            for a, b in sorted(spans(toks)):
                if a > i and toks[a].lower() == "begin":
                    end = b + 2 if b + 1 < len(toks) and toks[b + 1] == ";" else b + 1
                    return toks[:end] + ["\n"] + toks[i:end] + toks[end:]
    if op == 4:                                     # a value of the wrong type
        i = _expr_site(c, toks)
        if i is not None:
            return toks[:i] + [pick(c, WRONG)] + toks[i + 1:]
    if op == 5:                                     # a bad range
        i = _at_kind(c, toks, lambda t: t == "..")
        if i is not None and 0 < i < len(toks) - 1:
            return toks[:i - 1] + [pick(c, RANGES)] + toks[i + 2:]
        i = _expr_site(c, toks)
        if i is not None:
            return toks[:i] + [pick(c, RANGES)] + toks[i + 1:]
    if op == 6:                                     # a huge literal
        i = _at_kind(c, toks, is_int) or _expr_site(c, toks)
        if i is not None:
            return toks[:i] + [pick(c, HUGE)] + toks[i + 1:]
    if op in (7, 8):                                # deep nesting
        return split(deep(c, "".join(toks), toks))
    if op in (9, 10):                               # long things
        return split(long_thing(c, toks))
    # statements and declarations moved: a random token to a random place
    solid = _solid(toks)
    i, j = pick(c, solid), pick(c, solid)
    t = toks[i]
    rest = toks[:i] + toks[i + 1:]
    j = min(j, len(rest))
    return rest[:j] + [" ", t, " "] + rest[j:]


def _after_begin(c: Chooser, toks: Sequence[str]) -> int:
    i = _at_kind(c, toks, lambda t: t.lower() in ("begin", "then", "do", "else", "repeat"))
    return (i + 1) if i is not None else len(toks)


def deep(c: Chooser, text: str, toks: list[str] | None = None) -> str:
    """Something nested n deep put into the program."""
    toks = toks if toks is not None else split(text)
    n = pick(c, DEPTHS)
    kind = c.below(17)
    if kind <= 7:                                    # an expression
        i = _expr_site(c, toks)
        if i is None:
            return text
        e = toks[i]
        wrap = [("(" * n + e + ")" * n), ("-" * n + e), ("not " * n + e), ("@" * n + e),
                (e + "^" * n), ("Abs(" * n + e + ")" * n), (e + "[1]" * n),
                ("[" * n + e + "]" * n)][kind]
        return "".join(toks[:i] + [wrap] + toks[i + 1:])
    j = _after_begin(c, toks)
    head, tail = "".join(toks[:j]), "".join(toks[j:])
    if kind == 8:
        return head + " " + "begin " * n + "end " * n + "; " + tail
    if kind == 9:
        return head + " " + "if True then " * n + "WriteLn; " + tail
    if kind == 10:
        return head + " " + "while False do " * n + "; " + tail
    if kind == 11:
        return head + " " + "repeat " * n + "until True; " * n + tail
    if kind == 12:
        return head + " " + "case 1 of 1: " * n + "; " + "end; " * n + tail
    # declarations: before the first begin of the program text
    k = text.lower().find("begin")
    k = len(text) if k < 0 else k
    pre, post = text[:k], text[k:]
    if kind == 13:
        decl = "type Deep = " + "record a: " * n + "Integer" + "; end" * n + ";\n"
    elif kind == 16:                                # records of records: wide and deep
        fan, levels = pick(c, [(2, 40), (8, 8), (64, 4), (64, 7), (300, 3)])
        base = pick(c, ["Integer", "Char", "array[1..8000000] of Integer", "string"])
        decl = f"type W0 = {base};\n" + "".join(
            f"W{i} = record " + "; ".join(f"f{j}: W{i - 1}" for j in range(fan)) + " end;\n"
            for i in range(1, levels + 1)) + f"var wide: W{levels};\n"
    elif kind == 14:
        decl = "var deeparr: " + "array[1..2] of " * n + "Byte;\n"
    else:
        decl = "procedure P; " * n + "begin end; " * n + "\n"
    return pre + decl + post


def long_thing(c: Chooser, toks: list[str]) -> str:
    n = pick(c, [255, 256, 1000, 4096, 70000, 300000])
    kind = c.below(8)
    text = "".join(toks)
    if kind == 0:                                   # a long name
        i = _at_kind(c, toks, lambda t: is_name(t) and t.lower() not in KEYWORDS)
        if i is not None:
            name = toks[i]
            long = name + "x" * n
            return "".join(long if t == name else t for t in toks)
    if kind == 1:                                   # a long string
        i = _at_kind(c, toks, lambda t: t.startswith("'"))
        s = "'" + pick(c, ["a", "''", "é", "\xff"]) * n + "'"
        if i is not None:
            return "".join(toks[:i] + [s] + toks[i + 1:])
        n = min(n, 300)
        s = pick(c, ["#65", "'a'#66", "#$41"]) * n
        j = _after_begin(c, toks)
        return "".join(toks[:j]) + " WriteLn(" + s + "); " + "".join(toks[j:])
    if kind == 2:                                   # a long comment
        k = c.below(len(text) + 1)
        return text[:k] + "{" + "c" * n + "}" + text[k:]
    j = _after_begin(c, toks)
    head, tail = "".join(toks[:j]), "".join(toks[j:])
    m = min(n, 5000)
    if kind == 3:                                   # many statements
        return head + " " + "WriteLn(1); " * m + tail
    if kind == 4:                                   # a long expression
        return head + " WriteLn(1" + pick(c, [" + 1", " * 2", " - x", " or True", " + 'a'",
                                              " shl 1", " div 1"]) * m + "); " + tail
    if kind == 5:                                   # a long concatenation of strings
        return head + " WriteLn('ab'" + " + 'cd'" * m + "); " + tail
    if kind == 6:                                   # many declarations
        k = text.lower().find("begin")
        k = len(text) if k < 0 else k
        decls = "var " + "".join(f"v{i}: Integer; " for i in range(m))
        return text[:k] + decls + "\n" + text[k:]
    # many case labels, some duplicated
    labels = "; ".join(f"{i % (m // 2 + 1)}: WriteLn" for i in range(min(m, 5000)))
    return head + " case 1 of " + labels + " end; " + tail


# ------------------------------------------------- random (ill-typed) programs

BUILTIN_CALLS = ["Ord", "Chr", "Succ", "Pred", "Low", "High", "Length", "Copy", "Pos", "UpCase",
                 "Abs", "Sqr", "Odd", "SizeOf", "Integer", "Byte", "Char", "Boolean"]
BUILTIN_PROCS = ["Write", "WriteLn", "Read", "ReadLn", "Inc", "Dec", "Str", "Halt", "New",
                 "Dispose", "Break", "Continue", "Exit"]
BINOPS = ["+", "-", "*", "div", "mod", "and", "or", "xor", "shl", "shr", "=", "<>", "<",
          ">", "<=", ">=", "in"]


class ProgramGen:
    """A random program that parses, mostly, and whose names and types are
    chosen at random among those declared: the type checker sees right and
    wrong uses of every construct. Not a well-typed generator (that is
    tests/props/gen.py): most of these are rejected, for a reason deep in
    the checker rather than by the parser."""

    def __init__(self, c: Chooser) -> None:
        self.c = c
        self.names: list[str] = ["x"]            # values: variables, constants, parameters
        self.types: list[str] = ["Integer", "Byte", "Char", "Boolean", "string"]
        self.routines: list[tuple[str, int, bool]] = []   # name, arity, function
        self.fields: list[str] = ["a"]
        self.n = 0

    def fresh(self, p: str) -> str:
        self.n += 1
        return f"{p}{self.n}"

    def name(self) -> str:
        c = self.c
        if chance(c, 25):
            return pick(c, [fresh_name(c), "Integer", "True", "maxint", "nil"])
        return pick(c, self.names)

    def ordinal(self) -> str:
        c = self.c
        return pick(c, [str(c.below(10)), str(c.below(300) - 20), f"'{chr(97 + c.below(26))}'",
                        "True", "False", pick(c, HUGE[:12])])

    def type_(self, d: int) -> str:
        c = self.c
        k = c.below(12 if d < 3 else 3)
        if k <= 2:
            return pick(c, self.types)
        if k == 3:
            return f"{self.ordinal()}..{self.ordinal()}"
        if k == 4:
            return "(" + ", ".join(self.fresh("e") for _ in range(1 + c.below(4))) + ")"
        if k == 5:
            return f"array[{self.ordinal()}..{self.ordinal()}] of {self.type_(d + 1)}"
        if k == 6:
            return f"array[{pick(c, ['Char', 'Boolean', 'Byte', pick(c, self.types)])}] of {self.type_(d + 1)}"
        if k == 7:
            fs = []
            for _ in range(1 + c.below(3)):
                f = pick(c, self.fields) if chance(c, 3) else self.fresh("f")
                self.fields.append(f)
                fs.append(f"{f}: {self.type_(d + 1)}")
            return "record " + "; ".join(fs) + " end"
        if k == 8:
            return "^" + pick(c, self.types)
        if k == 9:
            return "set of " + pick(c, ["Byte", "Char", "Boolean", "0..63", "1..300", self.type_(d + 1)])
        if k == 10:
            return f"string[{pick(c, ['1', '10', '255', '256', '0', '-1', 'x'])}]"
        return pick(c, self.types)

    def lvalue(self, d: int) -> str:
        c = self.c
        v = self.name()
        for _ in range(c.below(3) if d < 4 else 0):
            k = c.below(3)
            v += (f"[{self.expr(d + 1)}]" if k == 0 else f".{pick(c, self.fields)}" if k == 1 else "^")
        return v

    def expr(self, d: int = 0) -> str:
        c = self.c
        k = c.below(14 if d < 4 else 3)
        if k == 0:
            o = self.ordinal()
            return f"({o})" if o.startswith("-") else o
        if k == 1:
            return self.lvalue(d)
        if k == 2:
            return pick(c, ["'abc'", "''", "'x'#10", "nil", "[]", f"[{self.ordinal()}]", "True"])
        if k <= 6:
            op = pick(c, BINOPS) if not chance(c, 500) else "/"
            e = f"{self.expr(d + 1)} {op} {self.expr(d + 1)}"
            return f"({e})" if d > 0 and not chance(c, 8) else e
        if k == 7:
            u = pick(c, ['-', '+', 'not ', '@'])
            e = u + (self.lvalue(d + 1) if u == "@" else self.expr(d + 1))
            return f"({e})" if not chance(c, 8) else e
        if k == 8:
            return f"({self.expr(d + 1)})"
        if k == 9:
            return pick(c, BUILTIN_CALLS) + "(" + self.args(d) + ")"
        if k == 10 and self.routines:
            r, n, _ = pick(c, self.routines)
            return r + ("(" + self.args(d, n) + ")" if n or chance(c, 30) else "")
        if k == 11:
            return "[" + ", ".join(self.expr(d + 1) + (f"..{self.expr(d + 1)}" if chance(c, 3) else "")
                                   for _ in range(c.below(3))) + "]"
        return self.lvalue(d)

    def args(self, d: int, n: int | None = None) -> str:
        c = self.c
        n = (1 + c.below(2)) if n is None else n
        if chance(c, 6):
            n = max(1, n + pick(c, [-1, 1])) if n else 1
        return ", ".join(self.expr(d + 1) for _ in range(n))

    def stmt(self, d: int = 0) -> str:
        c = self.c
        k = c.below(14 if d < 4 else 3)
        if k <= 1:
            return f"{self.lvalue(d)} := {self.expr(d)}"
        if k == 2:
            p = pick(c, BUILTIN_PROCS)
            if p in ("Write", "WriteLn") and chance(c, 2):
                return f"{p}({self.expr(d)}:{self.expr(d)}{':2' if chance(c, 30) else ''})"
            return p + ("(" + self.args(d) + ")" if chance(c, 4) or p not in ("Break", "Continue", "Exit") else "")
        if k == 3 and self.routines:
            r, n, _ = pick(c, self.routines)
            return r + ("(" + self.args(d, n) + ")" if n else "")
        if k == 4:
            return f"if {self.expr(d)} then {self.stmt(d + 1)}" + (f" else {self.stmt(d + 1)}" if chance(c, 2) else "")
        if k == 5:
            return f"while {self.expr(d)} do {self.stmt(d + 1)}"
        if k == 6:
            return f"repeat {self.stmts(d + 1)} until {self.expr(d)}"
        if k == 7:
            return (f"for {self.name()} := {self.expr(d)} {pick(c, ['to', 'downto'])} {self.expr(d)} "
                    f"do {self.stmt(d + 1)}")
        if k == 8:
            labels = "; ".join(f"{self.ordinal()}{'..' + self.ordinal() if chance(c, 4) else ''}"
                               f"{', ' + self.ordinal() if chance(c, 4) else ''}: {self.stmt(d + 1)}"
                               for _ in range(1 + c.below(3)))
            return f"case {self.expr(d)} of {labels}" + (f" else {self.stmts(d + 1)}" if chance(c, 3) else "") + " end"
        if k == 9:
            return f"with {self.lvalue(d)} do {self.stmt(d + 1)}"
        if k == 10:
            return f"begin {self.stmts(d + 1)} end"
        return f"{self.lvalue(d)} := {self.expr(d)}"

    def stmts(self, d: int) -> str:
        return "; ".join(self.stmt(d) for _ in range(1 + self.c.below(3)))

    def decls(self, d: int) -> str:
        c = self.c
        out = []
        for _ in range(c.below(5)):
            k = c.below(6 if d < 2 else 4)
            if k == 0:
                n = self.fresh("k")
                out.append(f"const {n} = {self.expr(2)};")
                self.names.append(n)
            elif k == 1:
                n = self.fresh("t")
                out.append(f"type {n} = {self.type_(0)};")
                self.types.append(n)
            elif k == 2:
                n = self.fresh("v") if not chance(c, 8) else pick(c, self.names)
                out.append(f"var {n}: {self.type_(0)};")
                self.names.append(n)
            elif k == 3:
                n = self.fresh("c")
                val = self.expr(2) if chance(c, 2) else "(" + ", ".join(self.expr(3) for _ in range(1 + c.below(3))) + ")"
                out.append(f"const {n}: {self.type_(1)} = {val};")
                self.names.append(n)
            else:
                out.append(self.routine(d))
        return "\n".join(out)

    def routine(self, d: int) -> str:
        c = self.c
        fn = chance(c, 2)
        n = self.fresh("F" if fn else "P")
        ps = []
        saved = list(self.names)
        for _ in range(c.below(3)):
            p = self.fresh("a")
            ps.append(f"{pick(c, ['', '', 'var ', 'const '])}{p}: {pick(c, self.types)}")
            self.names.append(p)
        head = (f"function {n}" if fn else f"procedure {n}") + (f"({'; '.join(ps)})" if ps else "")
        head += f": {pick(c, self.types)};" if fn else ";"
        self.routines.append((n, len(ps), fn))
        if fn:
            self.names.append(n)
        fwd = f"{head} forward;\n" if chance(c, 6) else ""
        body = f"{head}\n{self.decls(d + 1)}\nbegin {self.stmts(1)} end;"
        self.names = saved + ([n] if fn and chance(c, 2) else [])
        return fwd + body

    def program(self) -> str:
        c = self.c
        uses = "uses Nowhere;\n" if chance(c, 30) else ""
        return f"program {self.fresh('Prog')};\n{uses}var x: Integer;\n{self.decls(0)}\nbegin\n  {self.stmts(0)}\nend.\n"


def random_program(c: Chooser) -> str:
    return ProgramGen(c).program()


# ------------------------------------------------------------------- units

@dataclass
class Tree:
    """Files to write in a fresh directory, then compile ``main.pas`` there
    with ``-I`` for each of ``include`` (relative to the directory)."""
    files: dict[str, bytes] = field(default_factory=dict)
    include: list[str] = field(default_factory=list)


UNIT_NAMES = ["A", "B", "C", "D", "Geo", "u_1"]


def _unit_text(c: Chooser, name: str, uses: list[str], others: list[str]) -> str:
    decl_name = name if not chance(c, 12) else pick(c, UNIT_NAMES + ["Other"])
    if chance(c, 4):
        decl_name = decl_name.lower() if chance(c, 2) else decl_name.upper()
    iface_uses = f"uses {', '.join(uses)};\n" if uses else ""
    ref = pick(c, others) if others else name
    iface = [f"const C{name} = {c.below(10)};",
             f"type T{name} = record a: Integer; b: {ref}.T{ref} end;" if chance(c, 3)
             else f"type T{name} = record a: Integer end;",
             f"var V{name}: Integer;",
             f"function F{name}(x: Integer): Integer;",
             f"procedure P{name}(var t: T{name});"]
    body = [f"function F{name}(x: Integer): Integer; begin F{name} := x + C{name} end;",
            f"procedure P{name}(var t: T{name}); begin t.a := V{name} end;"]
    if chance(c, 5):
        body = body[:1]                             # an interface routine without a body
    if chance(c, 6):
        body.append(f"function F{name}(x: Integer): Integer; begin end;")   # twice
    impl_uses = f"uses {pick(c, others)};\n" if others and chance(c, 4) else ""
    init = f"begin V{name} := {ref}.C{ref} end." if chance(c, 2) else "end."
    if chance(c, 15):
        return f"program {decl_name}; begin end.\n"
    return (f"unit {decl_name};\ninterface\n{iface_uses}" + "\n".join(iface) +
            f"\nimplementation\n{impl_uses}" + "\n".join(body) + "\n" + init + "\n")


def unit_tree(c: Chooser, mutate: bool = True) -> Tree:
    k = 1 + c.below(4)
    names = UNIT_NAMES[:k]
    if chance(c, 10):                               # a unit named like a builtin or the program
        names[0] = pick(c, ["Integer", "WriteLn", "Main", "System", "Ord", "maxint"])
    if chance(c, 15):                               # a name too long for a file
        names[-1] = "L" * pick(c, [200, 251, 252, 300, 5000])
    tree = Tree()
    in_inc = chance(c, 4)
    if in_inc:
        tree.include.append("inc")
    for i, name in enumerate(names):
        others = [n for n in names if n != name]
        uses: list[str] = []
        if chance(c, 2):
            # mostly later units (no cycle), sometimes earlier ones or itself
            pool = names[i + 1:] if not chance(c, 4) else names
            uses = [pick(c, pool) for _ in range(c.below(3))] if pool else []
        if chance(c, 10):
            uses.append("Missing")
        if chance(c, 12):
            uses.append(name)
        if chance(c, 15):
            uses = [uses[0], uses[0]] if uses else []
        if chance(c, 15):
            continue                                # the file is missing
        text = _unit_text(c, name, uses, others)
        fname = name.lower() + ".pas"
        if chance(c, 15):
            fname = name + ".pas"                   # wrong case: not found on Linux
        d = "inc/" if in_inc and chance(c, 2) else ""
        tree.files[d + fname] = text.encode()
    used = [pick(c, names) for _ in range(1 + c.below(3))]
    if chance(c, 10):
        used.append("Missing")
    stmts = []
    for u in used:
        stmts += [f"WriteLn({u}.F{u}(1));", f"WriteLn(F{u}({u}.C{u}));", f"V{u} := 2;",
                  f"WriteLn({u}.Nothing);", f"{u}.P{u}(t{u});"][:3 + c.below(3)]
    vars_ = " ".join(f"t{u}: {u}.T{u};" for u in sorted(set(used)))
    if chance(c, 8):                                # a variable that hides a unit's name
        vars_ += f" {pick(c, names)}: Integer;"
    prog = "Main" if not chance(c, 8) else pick(c, names)
    main = (f"program {prog};\nuses {', '.join(used)};\nvar {vars_}\nbegin\n  " +
            "\n  ".join(stmts) + "\nend.\n")
    if chance(c, 12):
        main = "unit Main; interface implementation end.\n"
    tree.files["main.pas"] = main.encode()
    if mutate and chance(c, 2):
        f = pick(c, sorted(tree.files))
        text = tree.files[f].decode()
        r = c.below(3)
        new: str | bytes = (token_mutant(c, text) if r == 0 else grammar_mutant(c, text) if r == 1
                            else random_bytes(c, text))
        tree.files[f] = new if isinstance(new, bytes) else new.encode()
    return tree


# --------------------------------------------------------------- one input

def any_input(c: Chooser, texts: Sequence[str]) -> Tree:
    """One input of any family, as a directory: main.pas (and units)."""
    kind = c.below(12)
    if kind == 0:
        return Tree({"main.pas": random_bytes(c, pick(c, texts) if chance(c, 2) else None)})
    if kind <= 2:
        return Tree({"main.pas": token_mutant(c, pick(c, texts), pick(c, texts)).encode()})
    if kind <= 5:
        return Tree({"main.pas": grammar_mutant(c, pick(c, texts)).encode()})
    if kind <= 8:
        text = random_program(c)
        if chance(c, 3):
            text = grammar_mutant(c, text)
        return Tree({"main.pas": text.encode()})
    return unit_tree(c)


def write_tree(tree: Tree, d: Path) -> None:
    for name, data in tree.files.items():
        if any(len(part.encode()) > 255 for part in name.split("/")):
            continue                                # cannot be a file: as if missing
        p = d / name
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(data)
    for inc in tree.include:
        (d / inc).mkdir(parents=True, exist_ok=True)
