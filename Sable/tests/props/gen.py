"""Random Sable programs that are well-typed and terminate, for differential testing.

The generator builds a small model of a program (the classes below), and the
model prints itself as Pascal. It never produces a program the compiler should
reject, and every program it produces stops:

* **Types.** Every expression is generated *for* a type: ``expr(INT)`` picks
  among the forms whose result is an Integer and generates their operands for
  the types those forms need. Variables and routines are taken from the scope
  being generated, so every name is declared before it is used.
* **Constants.** Sable folds constant expressions in the semantic analysis and
  rejects a constant division by zero or a constant index out of range. The
  model folds the same way (``Expr.const``) and the generator steers around
  both: a constant divisor that would be 0 becomes 1, a constant index is
  chosen in range.
* **Termination.** ``while`` and ``repeat`` loops count with a counter that
  nothing else assigns and stop after at most 4 rounds; ``for`` loops run over
  a small range on a control variable that nothing else assigns (and that no
  inner loop reuses). Every routine has a first parameter ``d``, the depth it
  may still recurse: its body runs only when ``d > 0``, and every call inside a
  routine passes ``d - 1``. The main program passes 0..2, or up to 39 to a
  tail-recursive routine (whose only call is the one of itself).
* **No undefined behaviour.** Under ``{$R-}`` an index is always in range
  (``lo + Abs(e mod n)``), var arguments have exactly the parameter's type (a
  ``string`` var parameter given a shorter string would overflow it), and a
  string is indexed only where its bytes past the length are known (a
  variable, which starts zeroed, not a value parameter).

**What -O works on.** Routines nest up to four deep and use the locals of
the routines around them (through static links); some are never called, and
-O deletes them with what is nested in them. Small routines on Integers
that call nothing (``L...``) are inlined, and ``T...`` routines end in a call
of themselves (tail recursion, a loop at -O). A var argument is now and then
the same place as an earlier one (aliasing), or a global the routine also
changes by name. There are pointers to Integers, records, sets and strings
(``New`` again, ``p := q``, ``if p <> nil``), ``with`` on a field, an array
element or ``p^``, arrays whose bounds are far from 0, sets of 0..255 and
strings updated from themselves (``S := S + [x]``, ``s := s + c``), loops
that store to and load from Integer array elements (and through two pointers)
whose indices may be the same, ``div``
and ``mod`` by constants (negative, powers of two, ``MinInt``, ``MaxInt``),
``for`` loops left by ``Break`` or ``Exit``, ``case`` with wide ranges far
from 0, blocks of 10 to 22 values live at once across a call (many of them
constants no instruction takes as an immediate), and routines with more than
8 parameters. The program ends by printing every global, aggregates leaf by
leaf and sets element by element.

Run-time errors are allowed and are part of the behaviour compared: a
divisor that is 0 when the program runs gives error 200, and under ``{$R+}``
an index out of range gives error 201.

* **Reals.** A quarter of the programs have Real variables, fields,
  parameters and results (doc/23-real.md), now and then nine to eleven Real
  parameters (real temps past the eighth go on the stack): arithmetic mixed with integers,
  the built-in functions, comparisons, Trunc and Round, and Write with a
  width and decimals. Sable folds a real constant expression too, and rejects
  one that overflows, a constant real division by zero, and a constant Trunc
  or Round out of the Integer range: the model folds reals as IEEE 754 does
  (Python's float) and steers around those (``Gen.steer``: such an operation
  becomes a literal). At run time anything goes: infinities, NaN, and error 207 for Sqrt or Ln
  of a bad argument or a Trunc out of range.

``Program.pascal(hoist=True)`` prints the same program with every literal in
an expression replaced by a variable that the main program sets to it first:
what the semantic analysis folds in one is computed at run time in the other.
"""

from __future__ import annotations

import math
from dataclasses import dataclass, field
from typing import Any, Callable

from hypothesis import strategies as st

# Bugs this generator found and now steers around, so that the properties keep
# looking for new ones. Remove a name once the bug is fixed (doc/16-props.md §5).
KNOWN_BUGS: set[str] = set()

MININT = -(1 << 63)
MAXINT = (1 << 63) - 1


def wrap(v: int) -> int:
    v &= (1 << 64) - 1
    return v - (1 << 64) if v >> 63 else v


# ---------------------------------------------------------------------- types

@dataclass(frozen=True, repr=False)
class Ty:
    kind: str                         # int byte bool char arr rec set str enum sub ptr
    name: str                         # how a declaration or a parameter names it
    elem: "Ty | None" = None          # of an array; what a pointer points to
    lo: int = 0                       # of an array's index; of a subrange
    hi: int = 0
    fields: tuple[tuple[str, "Ty"], ...] = ()
    maxlen: int = 0
    members: tuple[str, ...] = ()     # of an enumeration

    def __repr__(self) -> str:
        return self.name

    @property
    def intlike(self) -> bool:
        """Read as an Integer; assigned from one (checked under {$R+})."""
        return self.kind in ("int", "byte", "sub")

    @property
    def scalar(self) -> bool:
        return self.kind in ("int", "byte", "bool", "char", "set", "real")

    def decl(self) -> str:
        match self.kind:
            case "arr":
                assert self.elem is not None
                return f"array[{self.lo}..{self.hi}] of {self.elem.name}"
            case "rec":
                return "record " + "; ".join(f"{n}: {t.name}" for n, t in self.fields) + " end"
            case "set":
                return f"set of 0..{self.hi}"
            case "str":
                return f"String[{self.maxlen}]"
            case "enum":
                return "(" + ", ".join(self.members) + ")"
            case "sub":
                return f"{self.lo}..{self.hi}"
            case "ptr":
                assert self.elem is not None
                return f"^{self.elem.name}"
        return self.name


INT = Ty("int", "Integer")
BYTE = Ty("byte", "Byte")
BOOL = Ty("bool", "Boolean")
CHAR = Ty("char", "Char")
SET = Ty("set", "TSet", hi=63)         # one word
BSET = Ty("set", "TBig", hi=255)       # 32 bytes in memory: in-place updates (doc/21-backopt.md §6)
STRING = Ty("str", "String", maxlen=255)      # the type of a concatenation or a Copy
REAL = Ty("real", "Real")
SCALARS = (INT, BOOL, CHAR, BYTE)
# what the semantic analysis folds a constant expression to: an integer (also a
# Boolean, an enumeration member), a character or string, or a real
type Const = int | str | float | None


# ---------------------------------------------------------------- expressions

PREC = {"=": 0, "<>": 0, "<": 0, "<=": 0, ">": 0, ">=": 0, "in": 0,
        "+": 1, "-": 1, "or": 1, "xor": 1,
        "*": 2, "/": 2, "div": 2, "mod": 2, "and": 2, "shl": 2, "shr": 2}
FACTOR = 3


def char_lit(c: int) -> str:
    if c == 39:
        return "''''"
    if 32 <= c < 127:
        return f"'{chr(c)}'"
    return f"#{c}"


def str_lit(s: str) -> str:
    return "'" + s.replace("'", "''") + "'"


class Expr:
    ty: Ty

    def show(self, p: "Printer") -> tuple[str, int]:
        raise NotImplementedError

    def const(self) -> Const:
        """The value the semantic analysis folds this to, or None."""
        return None


@dataclass
class Lit(Expr):
    ty: Ty
    value: int                        # an Integer, a Boolean 0/1, or a character code

    def show(self, p: "Printer") -> tuple[str, int]:
        if p.hoist:
            return p.hoisted(self), FACTOR
        return self.text(), FACTOR

    def text(self) -> str:
        if self.ty.kind == "enum":
            return self.ty.members[self.value]
        if self.ty.kind == "bool":
            return "True" if self.value else "False"
        if self.ty.kind == "char":
            return char_lit(self.value)
        if self.value == MININT:
            return f"(-{MAXINT} - 1)"
        return str(self.value) if self.value >= 0 else f"(-{-self.value})"

    def const(self) -> Const:
        return chr(self.value) if self.ty.kind == "char" else self.value


@dataclass
class RLit(Expr):
    value: float                      # a real literal: small, finite
    ty: Ty = REAL

    def show(self, p: "Printer") -> tuple[str, int]:
        if p.hoist:
            return p.hoisted(self), FACTOR
        return self.text(), FACTOR

    def text(self) -> str:
        t = repr(abs(self.value))
        return t if self.value >= 0 and not math.copysign(1, self.value) < 0 else f"(-{t})"

    def const(self) -> Const:
        return self.value


def real_fold(op: str, a: float, b: float) -> Const:
    """A real operation as the semantic analysis folds it: None where it is
    an error (the generator steers around those) or not a constant."""
    match op:
        case "+":
            r = a + b
        case "-":
            r = a - b
        case "*":
            r = a * b
        case "/":
            if b == 0:
                return None
            r = a / b
        case "=":
            return int(a == b)
        case "<>":
            return int(a != b)
        case "<":
            return int(a < b)
        case "<=":
            return int(a <= b)
        case ">":
            return int(a > b)
        case ">=":
            return int(a >= b)
        case _:
            return None
    return r if math.isfinite(r) else None


def as_real(v: Const) -> float | None:
    return float(v) if isinstance(v, (int, float)) else None


@dataclass
class SLit(Expr):
    value: str
    ty: Ty = STRING

    def show(self, p: "Printer") -> tuple[str, int]:
        return str_lit(self.value), FACTOR

    def const(self) -> Const:
        return self.value


@dataclass
class Var(Expr):
    name: str
    ty: Ty

    def show(self, p: "Printer") -> tuple[str, int]:
        return self.name, FACTOR


@dataclass
class Idx(Expr):
    base: Expr
    index: Expr
    ty: Ty

    def show(self, p: "Printer") -> tuple[str, int]:
        return f"{p.at(self.base, FACTOR)}[{p.at(self.index, 0)}]", FACTOR


@dataclass
class Der(Expr):
    base: Expr
    ty: Ty

    def show(self, p: "Printer") -> tuple[str, int]:
        return f"{p.at(self.base, FACTOR)}^", FACTOR


@dataclass
class Nil(Expr):
    ty: Ty

    def show(self, p: "Printer") -> tuple[str, int]:
        return "nil", FACTOR


@dataclass
class Fld(Expr):
    base: Expr
    name: str
    ty: Ty

    def show(self, p: "Printer") -> tuple[str, int]:
        return f"{p.at(self.base, FACTOR)}.{self.name}", FACTOR


@dataclass
class Un(Expr):
    op: str                           # "-" or "not"
    x: Expr
    ty: Ty

    def show(self, p: "Printer") -> tuple[str, int]:
        if self.op == "not":
            return f"not {p.at(self.x, FACTOR)}", FACTOR
        # A unary minus may only begin a simple expression: give it its own parentheses.
        return f"(-{p.at(self.x, 2)})", FACTOR

    def const(self) -> Const:
        v = self.x.const()
        if isinstance(v, float) and self.op == "-":
            return -v
        if not isinstance(v, int) or isinstance(self.x, SLit):
            return None
        if self.op == "not":
            return 1 - v if self.ty.kind == "bool" else ~v
        return wrap(-v)


def fold(op: str, a: int, b: int) -> int | None:
    match op:
        case "+":
            return wrap(a + b)
        case "-":
            return wrap(a - b)
        case "*":
            return wrap(a * b)
        case "div":
            if b == 0:
                return None
            q = abs(a) // abs(b)
            return wrap(q if (a < 0) == (b < 0) else -q)
        case "mod":
            if b == 0:
                return None
            r = abs(a) % abs(b)
            return wrap(r if a >= 0 else -r)
        case "and":
            return a & b
        case "or":
            return a | b
        case "xor":
            return a ^ b
        case "shl":
            return wrap(a << (b & 63))
        case "shr":
            return wrap((a & ((1 << 64) - 1)) >> (b & 63))
        case "=":
            return int(a == b)
        case "<>":
            return int(a != b)
        case "<":
            return int(a < b)
        case "<=":
            return int(a <= b)
        case ">":
            return int(a > b)
        case ">=":
            return int(a >= b)
    return None


def ordinal(v: int | str) -> int:
    return ord(v) if isinstance(v, str) else v


@dataclass
class Bin(Expr):
    op: str
    l: Expr
    r: Expr
    ty: Ty

    def show(self, p: "Printer") -> tuple[str, int]:
        k = PREC[self.op]
        if k == 0:                    # relations do not associate
            return f"{p.at(self.l, 1)} {self.op} {p.at(self.r, 1)}", 0
        return f"{p.at(self.l, k)} {self.op} {p.at(self.r, k + 1)}", k

    def const(self) -> Const:
        if self.op == "in" or self.l.ty.kind in ("set", "str") or self.r.ty.kind in ("set", "str"):
            if self.op == "+" and self.ty.kind == "str":
                a, b = self.l.const(), self.r.const()
                if isinstance(a, str) and isinstance(b, str):
                    return a + b
            return None
        a, b = self.l.const(), self.r.const()
        if a is None or b is None:
            return None
        if self.op == "/" or REAL in (self.l.ty, self.r.ty):
            x, y = as_real(a), as_real(b)
            return None if x is None or y is None else real_fold(self.op, x, y)
        assert not isinstance(a, float) and not isinstance(b, float)
        return fold(self.op, ordinal(a), ordinal(b))


# builtins the semantic analysis folds when the argument is constant
def real_int(x: float) -> float:
    """Int(x), as the semantic analysis folds it: the sign of a zero stays, and
    NaN, the infinities and every x of 2^52 or more are themselves."""
    if not abs(x) < 4503599627370496.0:
        return x
    r = float(math.trunc(x))
    return r if r != 0 else math.copysign(0.0, x)


def real_round(x: float) -> int | None:
    """Round(x): to the nearest, halves away from zero; None outside the Integer range."""
    t = real_int(x)
    if x - t >= 0.5:
        t += 1.0
    elif x - t <= -0.5:
        t -= 1.0
    return real_trunc(t)


def real_trunc(x: float) -> int | None:
    """Trunc(x); None outside the Integer range or for a NaN."""
    if not -9223372036854775808.0 <= x < 9223372036854775808.0:
        return None
    return math.trunc(x)


def _fold_builtin(name: str, args: list[Expr]) -> Const:
    if name == "Pi":
        return math.pi
    if name not in ("Ord", "Chr", "Succ", "Pred", "Abs", "Sqr", "Odd", "UpCase", "Length",
                    "Trunc", "Round", "Int", "Frac"):
        return None
    v = args[0].const()
    if v is None:
        return None
    if isinstance(v, float) or name in ("Trunc", "Round", "Int", "Frac"):
        x = as_real(v)
        assert x is not None
        match name:
            case "Abs":
                return abs(x)
            case "Sqr":
                return x * x if math.isfinite(x * x) else None
            case "Int":
                return real_int(x)
            case "Frac":
                return x - real_int(x)
            case "Trunc" | "Round":
                return real_trunc(x) if name == "Trunc" else real_round(x)
        return None
    match name:
        case "Ord":
            return ordinal(v)
        case "Chr":
            assert isinstance(v, int)
            return chr(v & 255)
        case "Succ" | "Pred":
            nv = ordinal(v) + (1 if name == "Succ" else -1)
            return chr(nv) if isinstance(v, str) and 0 <= nv <= 255 else nv
        case "Abs":
            assert isinstance(v, int)
            return wrap(abs(v))
        case "Sqr":
            assert isinstance(v, int)
            return wrap(v * v)
        case "Odd":
            assert isinstance(v, int)
            return v & 1
        case "UpCase":
            assert isinstance(v, str)
            return v.upper() if "a" <= v <= "z" else v
        case "Length":
            return len(v) if isinstance(v, str) else None
    return None


@dataclass
class Call(Expr):
    name: str
    args: list[Expr]
    ty: Ty

    def show(self, p: "Printer") -> tuple[str, int]:
        if not self.args:
            return self.name, FACTOR
        return f"{self.name}({', '.join(p.at(a, 0) for a in self.args)})", FACTOR

    def const(self) -> Const:
        return _fold_builtin(self.name, self.args)


@dataclass
class SetC(Expr):
    elems: list[tuple[Expr, Expr | None]]
    ty: Ty = SET                      # SET or BSET; an empty [] fits either

    def show(self, p: "Printer") -> tuple[str, int]:
        return "[" + ", ".join(p.at(a, 0) + ("" if b is None else ".." + p.at(b, 0))
                               for a, b in self.elems) + "]", FACTOR


# ----------------------------------------------------------------- statements

class Stmt:
    def lines(self, p: "Printer", ind: str) -> list[str]:
        raise NotImplementedError


def block_lines(stmts: list[Stmt], p: "Printer", ind: str) -> list[str]:
    """``begin s; s; ... end``, one statement per line."""
    out = [ind + "begin"]
    body: list[list[str]] = [s.lines(p, ind + "  ") for s in stmts]
    for k, ls in enumerate(body):
        if k < len(body) - 1:
            ls = ls[:-1] + [ls[-1] + ";"]
        out += ls
    out.append(ind + "end")
    return out


@dataclass
class Assign(Stmt):
    target: Expr
    value: Expr

    def lines(self, p: "Printer", ind: str) -> list[str]:
        return [f"{ind}{p.at(self.target, FACTOR)} := {p.at(self.value, 0)}"]


@dataclass
class Raw(Stmt):
    text: str

    def lines(self, p: "Printer", ind: str) -> list[str]:
        return [ind + self.text]


@dataclass
class CallS(Stmt):
    call: Call

    def lines(self, p: "Printer", ind: str) -> list[str]:
        return [ind + p.at(self.call, 0)]


@dataclass
class Write(Stmt):
    args: list[tuple[Expr, int | str | None]]     # a width, or "w:d" for a real
    ln: bool

    def lines(self, p: "Printer", ind: str) -> list[str]:
        name = "WriteLn" if self.ln else "Write"
        if not self.args:
            return [ind + name]
        return [ind + name + "(" + ", ".join(p.at(e, 0) + ("" if w is None else f":{w}")
                                             for e, w in self.args) + ")"]


@dataclass
class Block(Stmt):
    stmts: list[Stmt]

    def lines(self, p: "Printer", ind: str) -> list[str]:
        return block_lines(self.stmts, p, ind)


@dataclass
class If(Stmt):
    cond: Expr
    then: list[Stmt]
    else_: list[Stmt] | None

    def lines(self, p: "Printer", ind: str) -> list[str]:
        out = [f"{ind}if {p.at(self.cond, 0)} then"] + block_lines(self.then, p, ind + "  ")
        if self.else_ is not None:
            out += [ind + "else"] + block_lines(self.else_, p, ind + "  ")
        return out


@dataclass
class While(Stmt):
    counter: str
    bound: int
    cond: Expr
    body: list[Stmt]

    def lines(self, p: "Printer", ind: str) -> list[str]:
        c = self.counter
        return ([f"{ind}{c} := 0;",
                 f"{ind}while ({c} < {self.bound}) and {p.at(self.cond, FACTOR)} do"]
                + block_lines([Raw(f"{c} := {c} + 1"), *self.body], p, ind + "  "))


@dataclass
class Repeat(Stmt):
    counter: str
    bound: int
    cond: Expr
    body: list[Stmt]

    def lines(self, p: "Printer", ind: str) -> list[str]:
        c = self.counter
        out = [f"{ind}{c} := 0;", f"{ind}repeat", f"{ind}  {c} := {c} + 1;"]
        out += block_lines(self.body, p, ind + "  ")
        out.append(f"{ind}until ({c} >= {self.bound}) or {p.at(self.cond, FACTOR)}")
        return out


@dataclass
class For(Stmt):
    var: str
    lo: Expr
    hi: Expr
    down: bool
    body: list[Stmt]

    def lines(self, p: "Printer", ind: str) -> list[str]:
        to = "downto" if self.down else "to"
        return ([f"{ind}for {self.var} := {p.at(self.lo, 0)} {to} {p.at(self.hi, 0)} do"]
                + block_lines(self.body, p, ind + "  "))


@dataclass
class Case(Stmt):
    sel: Expr
    arms: list[tuple[list[tuple[int, int | None]], list[Stmt]]]
    else_: list[Stmt] | None

    def lines(self, p: "Printer", ind: str) -> list[str]:
        def lab(v: int) -> str:
            if self.sel.ty.kind == "enum":
                return self.sel.ty.members[v]
            if self.sel.ty.kind == "char":
                return char_lit(v)
            return Lit(INT, v).text()
        out = [f"{ind}case {p.at(self.sel, 0)} of"]
        for labels, body in self.arms:
            ls = ", ".join(lab(a) + ("" if b is None else ".." + lab(b)) for a, b in labels)
            out += [f"{ind}  {ls}:"] + block_lines(body, p, ind + "    ")
            out[-1] += ";"
        if self.else_ is not None:
            out += [f"{ind}  else"] + block_lines(self.else_, p, ind + "    ")
        out.append(ind + "end")
        return out


@dataclass
class With(Stmt):
    record: Expr
    body: list[Stmt]

    def lines(self, p: "Printer", ind: str) -> list[str]:
        return [f"{ind}with {p.at(self.record, FACTOR)} do"] + block_lines(self.body, p, ind + "  ")


# --------------------------------------------------------------- declarations

@dataclass
class Param:
    mode: str                         # "", "var", "const"
    name: str
    ty: Ty


@dataclass
class Routine:
    name: str
    params: list[Param]
    result: Ty | None
    locals: list[tuple[str, Ty]] = field(default_factory=list)
    nested: list["Routine"] = field(default_factory=list)
    body: list[Stmt] = field(default_factory=list)
    base: list[Stmt] | None = None    # what runs when d = 0 (a tail routine's result)
    kind: str = "plain"               # "plain", "leaf" (inlinable) or "tail" (tail recursive)
    fuel: int = 3                     # the largest d the main program passes

    def heading(self) -> str:
        kw = "function" if self.result is not None else "procedure"
        ps = "; ".join(f"{(m.mode + ' ') if m.mode else ''}{m.name}: {m.ty.name}" for m in self.params)
        return f"{kw} {self.name}({ps})" + (f": {self.result.name}" if self.result else "") + ";"

    def lines(self, p: "Printer", ind: str) -> list[str]:
        out = [ind + self.heading()]
        if self.locals:
            out.append(ind + "var " + " ".join(f"{n}: {t.name};" for n, t in self.locals))
        for r in self.nested:
            out += r.lines(p, ind + "  ")
        out += block_lines([If(Bin(">", Var("d", INT), Lit(INT, 0), BOOL), self.body, self.base)], p, ind)
        out[-1] += ";"
        return out


@dataclass
class Program:
    rcheck: bool
    types: list[Ty]
    globals: list[tuple[str, Ty]]
    routines: list[Routine]
    body: list[Stmt]

    def __repr__(self) -> str:
        return "\n" + self.pascal()

    def _repr_pretty_(self, p: Any, cycle: bool) -> None:
        # what Hypothesis prints for a falsifying example: the program itself
        p.text(repr(self))

    def pascal(self, hoist: bool = False) -> str:
        p = Printer(hoist)
        # The routines and the body first: printing them collects the hoisted literals.
        routines = [ln for r in self.routines for ln in r.lines(p, "")]
        body = block_lines(self.body, p, "")
        out = ["program Gen;", "{$R+}" if self.rcheck else "{$R-}"]
        if self.types:
            out.append("type")
            out += [f"  {t.name} = {t.decl()};" for t in self.types]
        gl = self.globals + [(n, lit.ty) for n, lit in p.hoisted_vars]
        if gl:
            out.append("var")
            out += [f"  {n}: {t.name};" for n, t in gl]
        out += routines
        if p.hoisted_vars:
            body = ["begin"] + [f"  {n} := {lit.text()};" for n, lit in p.hoisted_vars] + body[1:]
        return "\n".join(out + body) + ".\n"

    def split(self, cuts: list[int]) -> dict[str, str]:
        """The same program in units (appendix B): the types and the global variables
        in unit ``Ub0``, the routines cut into consecutive groups at ``cuts``, a
        unit ``Ub1``, ``Ub2``... each, every unit using all the units before it
        (a routine may call the routines declared before it), and the main
        program using them all. File name -> text; the program is ``main.pas``."""
        p = Printer(False)
        rc = "{$R+}" if self.rcheck else "{$R-}"
        bounds = [0] + sorted(set(c for c in cuts if 0 < c < len(self.routines))) + [len(self.routines)]
        groups = [self.routines[a:b] for a, b in zip(bounds, bounds[1:]) if b > a]
        files: dict[str, str] = {}
        base = [rc, "unit Ub0;", "interface"]
        if self.types:
            base += ["type"] + [f"  {t.name} = {t.decl()};" for t in self.types]
        if self.globals:
            base += ["var"] + [f"  {n}: {t.name};" for n, t in self.globals]
        files["ub0.pas"] = "\n".join(base + ["implementation", "end."]) + "\n"
        names = ["Ub0"]
        for k, g in enumerate(groups, 1):
            text = [rc, f"unit Ub{k};", "interface", "uses " + ", ".join(names) + ";"]
            text += [r.heading() for r in g]
            text.append("implementation")
            text += [ln for r in g for ln in r.lines(p, "")]
            files[f"ub{k}.pas"] = "\n".join(text + ["end."]) + "\n"
            names.append(f"Ub{k}")
        main = ["program Gen;", rc, "uses " + ", ".join(names) + ";"] + block_lines(self.body, p, "")
        files["main.pas"] = "\n".join(main) + ".\n"
        return files


class Printer:
    def __init__(self, hoist: bool) -> None:
        self.hoist = hoist
        self.hoisted_vars: list[tuple[str, Lit | RLit]] = []
        self.names: dict[tuple[str, str], str] = {}

    def at(self, e: Expr, level: int) -> str:
        """``e`` printed where an expression of precedence ``level`` is wanted."""
        s, k = e.show(self)
        return s if k >= level else f"({s})"

    def hoisted(self, lit: Lit | RLit) -> str:
        key = (lit.ty.decl(), lit.text())  # te1m0 and te2m0 are both 0
        if key not in self.names:
            self.names[key] = f"k{len(self.names) + 1}"
            self.hoisted_vars.append((self.names[key], lit))
        return self.names[key]


# ----------------------------------------------------------------- generation

@dataclass
class VarInfo:
    name: str
    ty: Ty
    assignable: bool
    zeroed: bool = True               # bytes past a string's length are known (not a value parameter)


@dataclass
class Frame:
    routine: Routine | None
    vars: list[VarInfo] = field(default_factory=list)
    routines: list[Routine] = field(default_factory=list)
    active_for: set[str] = field(default_factory=set)
    for_vars: list[str] = field(default_factory=list)
    loops: int = 0


INTERESTING = [0, 1, -1, 2, 7, 63, 64, 255, 256, -256, 1 << 31, -(1 << 31), (1 << 31) - 1,
               1 << 32, MAXINT, MININT, MAXINT - 1, MININT + 1, 1 << 62, 10 ** 18]

# Constant divisors (divconst turns them into multiplications and shifts,
# doc/21-backopt.md §11): powers of two, small odd numbers, negatives and extremes.
DIVISORS = [2, 3, 4, 5, 7, 8, 10, 16, 3, 641, 1000, 1 << 20, 1000000007, (1 << 31) - 1, 1 << 32,
            -1, -2, -3, -7, -8, -1000, 1 << 62, -(1 << 62), MAXINT, MININT, MAXINT - 1, MININT + 1]

# Constants no instruction takes as an immediate: built with li/movz+movk/movabs,
# and rematerialised at a small K instead of spilled (doc/08-regalloc.md §12).
WIDE = [1000003, 77777, -77771, 91, -93, 4294967295, 12345678901, 98765432101, -(1 << 40) - 7,
        1311768467463790320, 0x7FFFFFFFFFFFF800, MININT, MAXINT, 1 << 32]


class Gen:
    """One program, drawn piece by piece from ``draw``."""

    def __init__(self, draw: Callable[[st.SearchStrategy[Any]], Any], max_routines: int = 4,
                 reals: bool | None = None) -> None:
        self.draw = draw
        self.n = 0
        self.types: list[Ty] = [SET]
        self.frames: list[Frame] = []
        self.rcheck = False
        self.reals = False                # this program has Real variables
        self.want_reals = reals           # None: a quarter of the programs
        self.max_routines = max_routines
        self.routine_count = 0

    # ---------------------------------------------------------------- helpers

    def int_(self, lo: int, hi: int) -> int:
        v: int = self.draw(st.integers(lo, hi))
        return v

    def chance(self, percent: int) -> bool:
        """True with about this probability; shrinks to False."""
        return self.int_(0, 99) >= 100 - percent

    def pick[T](self, xs: list[T]) -> T:
        return xs[self.int_(0, len(xs) - 1)]

    def fresh(self, prefix: str) -> str:
        self.n += 1
        return f"{prefix}{self.n}"

    @property
    def frame(self) -> Frame:
        return self.frames[-1]

    def visible_vars(self) -> list[VarInfo]:
        return [v for f in self.frames for v in f.vars]

    def visible_routines(self) -> list[Routine]:
        out: list[Routine] = []
        for f in self.frames:
            if f.routine is not None:
                out.append(f.routine)         # a routine is visible in itself (recursion)
            out += f.routines
        return out

    def new_local(self, ty: Ty, prefix: str = "v") -> str:
        name = self.fresh(prefix)
        r = self.frame.routine
        if r is None:
            self.globals.append((name, ty))
        else:
            r.locals.append((name, ty))
        return name

    # ------------------------------------------------------------------ types

    def gen_types(self) -> None:
        if self.chance(30):
            self.types.append(BSET)
        for _ in range(self.int_(0, 5)):
            k = self.int_(0, 6)
            small = [INT, CHAR, BOOL, BYTE] + ([REAL] if self.reals else []) + [t for t in self.types if t.kind in ("enum", "sub")]
            if k <= 1:
                elem = self.pick(small + [t for t in self.types if t.kind in ("rec", "arr", "set")])
                # index bounds far from 0 now and then: the base is folded into addresses
                lo = self.int_(-3, 3) if self.chance(70) else self.pick([-1000, -64, 17, 100, 4096, 1 << 40])
                n = self.int_(1, 6) if self.chance(85) else self.int_(7, 20)
                self.types.append(Ty("arr", self.fresh("TA"), elem=elem, lo=lo, hi=lo + n - 1))
            elif k == 2:
                fields = small + [t for t in self.types if t.kind in ("set", "str", "arr")]
                fs = tuple((self.fresh("f"), self.pick(fields)) for _ in range(self.int_(1, 4)))
                self.types.append(Ty("rec", self.fresh("TR"), fields=fs))
            elif k == 3:
                self.types.append(Ty("str", self.fresh("TS"), maxlen=self.int_(1, 12)))
            elif k == 4:
                name = self.fresh("TE")
                members = tuple(f"{name.lower()}m{i}" for i in range(self.int_(1, 5)))
                self.types.append(Ty("enum", name, members=members))
            elif k == 5:
                lo = self.int_(-5, 5)
                self.types.append(Ty("sub", self.fresh("TU"), lo=lo, hi=lo + self.int_(0, 20)))
            else:
                # to an Integer, or to a record, a set or a string on the heap
                to = [INT] + [t for t in self.types if t.kind in ("rec", "set", "str")]
                self.types.append(Ty("ptr", self.fresh("TP"), elem=self.pick(to)))

    def any_type(self) -> Ty:
        return self.pick(list(SCALARS) + ([REAL] if self.reals else []) + self.types)

    def enums(self) -> list[Ty]:
        return [t for t in self.types if t.kind == "enum"]

    def pointers(self) -> list[Ty]:
        # a pointer expression needs a pointer variable to copy, except nil under {$R+}
        vs = {v.ty for v in self.visible_vars() if v.ty.kind == "ptr"}
        return [t for t in self.types if t.kind == "ptr" and (t in vs or self.rcheck)]

    # ------------------------------------------------------------ expressions

    def lit(self, ty: Ty) -> Lit | RLit:
        if ty.kind == "real":
            return self.rlit()
        if ty.kind == "bool":
            return Lit(BOOL, self.int_(0, 1))
        if ty.kind == "char":
            if self.chance(85):
                return Lit(CHAR, self.int_(97, 122) if self.chance(50) else self.int_(32, 126))
            return Lit(CHAR, self.int_(0, 255))
        if ty.kind == "byte":
            return Lit(INT, self.int_(0, 255))
        if ty.kind == "enum":
            return Lit(ty, self.int_(0, len(ty.members) - 1))
        if ty.kind == "sub":
            return Lit(INT, self.int_(ty.lo, ty.hi))
        k = self.int_(0, 9)
        if k <= 5:
            return Lit(INT, self.int_(-10, 10) if k < 5 else self.int_(-1000, 1000))
        if k <= 7:
            return Lit(INT, self.pick(INTERESTING))
        if k == 8:
            return Lit(INT, self.pick(WIDE))
        return Lit(INT, self.int_(MININT, MAXINT))

    def rlit(self) -> RLit:
        """A small real literal: a short decimal, a power of two or ten, a zero."""
        k = self.int_(0, 9)
        if k <= 3:
            return RLit(self.int_(-400, 400) / self.pick([4, 8, 10, 100]))
        if k <= 6:
            return RLit(self.pick([0.0, -0.0, 0.5, 1.0, -1.0, 2.0, 3.0, 0.1, 0.25, 1e-3, 1e6, 1.5e10,
                                   2.5e-7, 4503599627370496.5, 0.49999999999999994, 1e15 + 0.5]))
        return RLit(self.int_(-(1 << 20), 1 << 20) * 2.0 ** self.int_(-40, 20))

    def designators(self, ty: Ty, assignable: bool, index_strings: bool = True) -> list[tuple[VarInfo, list[Any]]]:
        """Paths from a visible variable to a place of type ``ty``."""
        out: list[tuple[VarInfo, list[Any]]] = []

        def walk(v: VarInfo, t: Ty, path: list[Any], depth: int) -> None:
            if t == ty or (not assignable and ((ty.kind == "int" and t.intlike)
                                               or (ty is STRING and t.kind == "str"))):
                out.append((v, path))
            if depth >= 3:
                return
            if t.kind == "arr":
                assert t.elem is not None
                walk(v, t.elem, path + [("idx", t)], depth + 1)
            elif t.kind == "rec":
                for n, ft in t.fields:
                    walk(v, ft, path + [("fld", n, ft)], depth + 1)
            elif t.kind == "str" and ty.kind == "char" and index_strings and v.zeroed:
                walk(v, CHAR, path + [("sidx", t)], depth + 1)
            elif t.kind == "ptr":
                assert t.elem is not None
                walk(v, t.elem, path + [("deref", t.elem)], depth + 1)

        for v in self.visible_vars():
            if assignable and not v.assignable:
                continue
            walk(v, v.ty, [], 0)
        return out

    def index(self, lo: int, hi: int, d: int, may_fail: bool) -> Expr:
        n = hi - lo + 1
        k = self.int_(0, 9)
        if k <= 3:
            return Lit(INT, self.int_(lo, hi))
        e = self.expr(INT, d)
        if k == 9 and may_fail and self.rcheck and e.const() is None:
            return e                              # may be out of range: error 201
        if e.const() is not None:
            return Lit(INT, self.int_(lo, hi))
        inner = Call("Abs", [Bin("mod", e, Lit(INT, n), INT)], INT)
        return Bin("+", Lit(INT, lo), inner, INT) if lo else inner

    def build_path(self, v: VarInfo, path: list[Any], d: int, target: bool) -> Expr:
        e: Expr = Var(v.name, v.ty)
        for step in path:
            if step[0] == "idx":
                t: Ty = step[1]
                assert t.elem is not None
                e = Idx(e, self.index(t.lo, t.hi, d, True), t.elem)
            elif step[0] == "sidx":
                t = step[1]
                # a string's element 0 is its length: never write it
                e = Idx(e, self.index(1, t.maxlen, d, not target), CHAR)
            elif step[0] == "deref":
                e = Der(e, step[1])
            else:
                e = Fld(e, step[1], step[2])
        return e

    def place(self, ty: Ty, d: int, assignable: bool, need_exact: bool = False) -> Expr | None:
        cands = self.designators(ty, assignable)
        if need_exact:
            cands = [(v, p) for v, p in cands if not p or p[-1][0] != "sidx"]
        if not cands:
            return None
        v, path = self.pick(cands)
        e = self.build_path(v, path, d - 1, assignable)
        return e

    def call_user(self, d: int, result: Ty | None) -> Call | None:
        rs = [r for r in self.visible_routines()
              if result is None or r.result == result
              or (result is STRING and r.result is not None and r.result.kind == "str")]
        if not rs:
            return None
        r = self.pick(rs)
        args: list[Expr] = []
        for prm in r.params:
            if prm.name == "d":
                args.append(self.fuel(r))
            elif prm.mode == "var":
                # the same place for two var parameters now and then: they alias
                same = [a for a, q in zip(args, r.params) if q.mode == "var" and q.ty == prm.ty]
                e = self.pick(same) if same and self.chance(40) else \
                    self.place(prm.ty, d, assignable=True, need_exact=True)
                if e is None:
                    return None
                args.append(e)
            elif prm.ty.kind in ("arr", "rec") or (prm.ty.kind == "ptr" and not self.rcheck):
                e = self.place(prm.ty, d, assignable=False)
                if e is None:
                    return None
                args.append(e)
            else:
                args.append(self.in_range(prm.ty, self.expr(prm.ty, d - 1)))
        return Call(r.name, args, r.result or INT)

    def in_range(self, ty: Ty, v: Expr) -> Expr:
        """A value for a subrange ``ty`` (an assignment's or a value argument's):
        mostly in range, under {$R+} the rest fail with 201."""
        if ty.kind == "sub" and self.chance(70) and v.const() is None:
            n = ty.hi - ty.lo + 1
            v = Bin("+", Lit(INT, ty.lo), Call("Abs", [Bin("mod", v, Lit(INT, n), INT)], INT), INT)
        if ty.kind == "sub" and isinstance(v.const(), int) and not ty.lo <= v.const() <= ty.hi:  # type: ignore[operator]
            v = Lit(INT, ty.lo)                   # a constant out of range is a compile-time error
        return v

    def fuel(self, r: Routine) -> Expr:
        """The ``d`` a call of ``r`` passes: from the main program at most ``r.fuel``
        (more for a tail routine, whose recursion is a loop), else one less."""
        if self.frame.routine is None:
            return Lit(INT, 1 + self.int_(0, r.fuel - 1) if self.chance(90) else 0)
        return Bin("-", Var("d", INT), Lit(INT, 1), INT)

    def expr(self, ty: Ty, d: int) -> Expr:
        """An expression of type ``ty`` with at most ``d`` levels of operators."""
        if ty.intlike:
            ty = INT
        k = self.int_(0, 9) if d > 0 else self.int_(0, 2)
        if ty.kind == "ptr":
            e = self.place(ty, d, assignable=False)
            if e is None or (self.rcheck and self.chance(15)):
                if not self.rcheck:
                    raise AssertionError("a pointer with no variable to copy, under {$R-}")
                return Nil(ty)                    # only under {$R+}: a later p^ fails with 204
            return e
        if ty.kind == "enum":
            if k <= 3:
                e = self.place(ty, d, assignable=False)
                if e is not None:
                    return e
            if k >= 8 and d > 0:
                return Call(self.pick(["Succ", "Pred"]), [self.expr(ty, d - 1)], ty)
            return self.lit(ty)
        if k <= 1 or ty.kind in ("arr", "rec"):
            e = self.place(ty, d, assignable=False)
            if e is not None:
                return e
            if ty.kind in ("arr", "rec"):
                raise AssertionError("aggregate without a variable")
            if ty.kind == "set":
                return SetC([(self.elem(0, ty), None)] if "empty-set-compare" in KNOWN_BUGS else [], ty)
            if ty.kind == "str":
                return SLit(self.str_value())
            return self.lit(ty)
        if k == 2 or d <= 0:
            if ty.kind == "set":
                return SetC([(self.elem(d, ty), None)], ty)
            if ty.kind == "str":
                return SLit(self.str_value())
            return self.lit(ty)
        match ty.kind:
            case "int":
                return self.int_expr(d)
            case "bool":
                return self.bool_expr(d)
            case "char":
                return self.char_expr(d)
            case "set":
                return self.set_expr(d, ty)
            case "str":
                return self.str_expr(d)
            case "real":
                return self.real_expr(d)
        raise AssertionError(ty)

    def rexpr(self, d: int) -> Expr:
        """An expression whose type is Real (not an Integer promoted to one)."""
        e = self.expr(REAL, d)
        if e.ty is not REAL:
            e = Bin("+", e, RLit(0.0), REAL)
        return e

    def steer(self, e: Expr) -> Expr:
        """``e`` unless the semantic analysis would reject it: a constant real
        operation that overflows or divides by zero, a constant Trunc or Round out
        of the Integer range. Those operations fold whenever their operands are
        constants; Sqrt, Sin and the others are never folded."""
        if isinstance(e, Bin):
            parts = [e.l, e.r]
        elif isinstance(e, Un):
            parts = [e.x]
        elif isinstance(e, Call) and e.name in ("Abs", "Sqr", "Int", "Frac", "Trunc", "Round"):
            parts = e.args
        else:
            return e
        if all(p.const() is not None for p in parts) and e.const() is None:
            return self.rlit() if e.ty is REAL else Lit(INT, self.int_(-3, 3))
        return e

    def real_expr(self, d: int) -> Expr:
        k = self.int_(0, 11)
        if k <= 3:
            # mostly real operands, now and then an integer one, which is converted
            a = self.rexpr(d - 1) if self.chance(80) else self.expr(INT, d - 1)
            b = self.rexpr(d - 1) if self.chance(80) or a.ty is not REAL else self.expr(INT, d - 1)
            return self.steer(Bin(self.pick(["+", "-", "*"]), a, b, REAL))
        if k == 4:
            a = self.rexpr(d - 1) if self.chance(70) else self.expr(INT, d - 1)
            b = self.rexpr(d - 1) if self.chance(70) else self.expr(INT, d - 1)
            v = b.const()
            if isinstance(v, (int, float)) and v == 0:
                b = RLit(self.pick([2.0, 0.5, -4.0, 3.0, 10.0]))     # a constant 0 divisor is an error
            return self.steer(Bin("/", a, b, REAL))
        if k == 5:
            return self.steer(Un("-", self.rexpr(d - 1), REAL))
        if k <= 7:
            name = self.pick(["Abs", "Sqr", "Int", "Frac", "Sqrt", "Sin", "Cos", "ArcTan", "Exp", "Ln"])
            x = self.rexpr(d - 1) if name in ("Abs", "Sqr") or self.chance(80) else self.expr(INT, d - 1)
            if name in ("Sqrt", "Ln") and self.chance(70):
                x = self.steer(Call("Abs", [x], x.ty))     # mostly valid: otherwise error 207
            return self.steer(Call(name, [x], REAL))
        if k == 8:
            return Call("Pi", [], REAL)
        if k == 9:
            return self.expr(INT, d - 1)      # converted where a real is wanted
        c = self.call_user(d, REAL)
        return c if c is not None else self.rlit()

    def nonzero(self, e: Expr) -> Expr:
        v = e.const()
        if isinstance(v, int) and v == 0:
            return Lit(INT, 1 + self.int_(0, 5))
        return e

    def int_expr(self, d: int) -> Expr:
        k = self.int_(0, 13)
        if k <= 3:
            op = self.pick(["+", "-", "*", "and", "or", "xor"])
            return Bin(op, self.expr(INT, d - 1), self.expr(INT, d - 1), INT)
        if k == 4:
            op = self.pick(["div", "mod"])
            if self.chance(50):                            # by a constant
                return Bin(op, self.expr(INT, d - 1), Lit(INT, self.pick(DIVISORS)), INT)
            r = self.expr(INT, d - 1)
            if self.chance(50):
                r = Bin("or", r, Lit(INT, 1), INT)           # never 0
            return Bin(op, self.expr(INT, d - 1), self.nonzero(r), INT)
        if k == 5:
            return Bin(self.pick(["shl", "shr"]), self.expr(INT, d - 1), self.expr(INT, d - 1), INT)
        if k == 6:
            return Un(self.pick(["-", "not"]), self.expr(INT, d - 1), INT)
        if k == 7:
            return Call("Ord", [self.expr(self.pick([CHAR, BOOL] + self.enums()), d - 1)], INT)
        if k == 8:
            name, x = self.pick(["Abs", "Sqr", "Succ", "Pred"]), self.expr(INT, d - 1)
            if "succ-pred-fold" in KNOWN_BUGS and name in ("Succ", "Pred") and x.const() in (MININT, MAXINT):
                name = "Abs"
            return Call(name, [x], INT)
        if k == 9:
            s = self.str_operand(d - 1)
            return Call("Length", [s], INT)
        if k == 10:
            return Call("Pos", [self.str_operand(d - 1), self.str_operand(d - 1)], INT)
        if k == 11 and self.reals:
            return self.steer(Call(self.pick(["Trunc", "Round"]), [self.rexpr(d - 1)], INT))
        c = self.call_user(d, INT)
        return c if c is not None else self.lit(INT)

    def bool_expr(self, d: int) -> Expr:
        k = self.int_(0, 11)
        if k <= 3:
            t = self.pick([INT, INT, CHAR, BOOL] + ([REAL, REAL] if self.reals else [])
                          + self.enums() + self.pointers())
            op = self.pick(["=", "<>"] if t.kind == "ptr" else ["=", "<>", "<", "<=", ">", ">="])
            return Bin(op, self.expr(t, d - 1), self.expr(t, d - 1), BOOL)
        if k <= 5:
            return Bin(self.pick(["and", "or", "xor"]), self.expr(BOOL, d - 1), self.expr(BOOL, d - 1), BOOL)
        if k == 6:
            return Un("not", self.expr(BOOL, d - 1), BOOL)
        if k == 7:
            return Call("Odd", [self.expr(INT, d - 1)], BOOL)
        if k == 8:
            t = self.set_type()
            x = self.expr(INT, d - 1) if self.chance(30) else self.elem(d - 1, t)
            return Bin("in", x, self.expr(t, d - 1), BOOL)
        if k == 9:
            op = self.pick(["=", "<>", "<=", ">="])
            t = self.set_type()
            l, r = self.expr(t, d - 1), self.expr(t, d - 1)
            return Bin(op, l, r, BOOL)
        if k == 10:
            op = self.pick(["=", "<>", "<", "<=", ">", ">="])
            return Bin(op, self.str_operand(d - 1), self.str_operand(d - 1), BOOL)
        c = self.call_user(d, BOOL)
        return c if c is not None else self.lit(BOOL)

    def char_expr(self, d: int) -> Expr:
        k = self.int_(0, 5)
        if k <= 1:
            # printable, mostly: 32 + (e and 63)
            return Call("Chr", [Bin("+", Lit(INT, 32), Bin("and", self.expr(INT, d - 1), Lit(INT, 63), INT), INT)], CHAR)
        if k == 2:
            return Call("UpCase", [self.expr(CHAR, d - 1)], CHAR)
        if k == 3:
            return Call("Chr", [self.expr(INT, d - 1)], CHAR)
        if k == 4:
            return Call(self.pick(["Succ", "Pred"]), [self.expr(CHAR, d - 1)], CHAR)
        c = self.call_user(d, CHAR)
        return c if c is not None else self.lit(CHAR)

    def set_type(self) -> Ty:
        return self.pick([t for t in self.types if t.kind == "set"])

    def elem(self, d: int, ty: Ty = SET) -> Expr:
        """A set element in 0..63 (0..255 for a TBig)."""
        e = self.expr(INT, d)
        v = e.const()
        if isinstance(v, int):
            return Lit(INT, v & ty.hi)
        return Bin("and", e, Lit(INT, ty.hi), INT)

    def set_expr(self, d: int, ty: Ty = SET) -> Expr:
        if self.chance(50):
            elems: list[tuple[Expr, Expr | None]] = []
            for _ in range(self.int_(1 if "empty-set-compare" in KNOWN_BUGS else 0, 3)):
                elems.append((self.elem(d - 1, ty), self.elem(d - 1, ty) if self.chance(30) else None))
            return SetC(elems, ty)
        return Bin(self.pick(["+", "-", "*"]), self.expr(ty, d - 1), self.expr(ty, d - 1), ty)

    def str_value(self) -> str:
        n = self.int_(0, 6)
        if n == 1:
            n = 2                            # a one-character literal is a Char
        return "".join(chr(self.int_(97, 101)) for _ in range(n))

    def str_operand(self, d: int) -> Expr:
        """Something string-ish: a string, or a Char."""
        if self.chance(20):
            return self.expr(CHAR, d)
        return self.expr(STRING, d)

    def str_expr(self, d: int) -> Expr:
        k = self.int_(0, 2) if d > 0 else 2
        if k == 0:
            # Char + Char is not a string (only a literal or a String operand makes '+' a concatenation)
            a = self.str_operand(d - 1)
            b = self.str_operand(d - 1) if a.ty.kind == "str" else self.expr(STRING, d - 1)
            return Bin("+", a, b, STRING)
        if k == 1:
            return Call("Copy", [self.str_operand(d - 1), self.expr(INT, d - 1), self.expr(INT, d - 1)], STRING)
        if self.chance(30):
            c = self.call_user(d, STRING)
            if c is not None:
                return c
        s = self.place(STRING, d, False)
        return s if s is not None else SLit(self.str_value())

    def designators_str(self) -> list[VarInfo]:
        return [v for v in self.visible_vars() if v.ty.kind == "str"]

    # ------------------------------------------------------------- statements

    def stmts(self, d: int, lo: int = 1, hi: int = 4) -> list[Stmt]:
        return [self.stmt(d) for _ in range(self.int_(lo, hi))]

    def stmt(self, d: int) -> Stmt:
        k = self.int_(0, 24) if d > 0 else self.int_(0, 7)
        if k <= 3:
            return self.assign(d)
        if k <= 6:
            return self.write()
        if k == 7:
            c = self.call_user(2, None)
            if c is not None:
                return CallS(c)
            return self.assign(d)
        if k <= 9:
            then = self.stmts(d - 1)
            return If(self.expr(BOOL, 2), then, self.stmts(d - 1) if self.chance(50) else None)
        if k == 10:
            return self.loop(d, "while")
        if k == 11:
            return self.loop(d, "repeat")
        if k <= 13:
            return self.for_(d)
        if k == 14:
            return self.case(d)
        if k == 15:
            if self.chance(25):
                s = [t for t in self.types if t.kind == "str"]
                tgt = self.place(self.pick(s), 2, assignable=True) if s else None
                if tgt is not None:
                    return CallS(Call("Str", [self.expr(INT, 2), tgt], INT))
            return self.incdec()
        if k == 16:
            if self.frame.loops > 0:
                return If(self.expr(BOOL, 1), [Raw(self.pick(["Break", "Continue"]))], None)
            return self.assign(d)
        if k == 17:
            if self.chance(20):
                if self.chance(30):
                    return If(self.expr(BOOL, 1), [Raw(f"Halt({self.int_(0, 3)})")], None)
                return If(self.expr(BOOL, 1), [Raw("Exit")], None)
            return self.write()
        if k == 18:
            return self.with_(d)
        if k == 19:
            return self.aggregate_assign()
        if k == 20:
            return self.update()
        if k == 21:
            return self.pressure()
        if k == 22:
            return self.pointer_stmt(d)
        if k == 23:
            return self.search(d)
        return self.shuffle()

    def assign(self, d: int) -> Stmt:
        ty = self.pick([INT, INT, INT, BOOL, CHAR, BYTE, SET] + ([REAL, REAL] if self.reals else [])
                       + [t for t in self.types if t.kind in ("str", "enum", "sub", "ptr") or t is BSET])
        if ty.kind == "ptr" and ty not in self.pointers():
            ty = INT
        tgt = self.place(ty, 2, assignable=True)
        r = self.frame.routine
        if r is not None and r.result is not None and self.chance(25):
            return Assign(Var(r.name, r.result), self.expr(r.result, 3))
        if tgt is None:
            return self.write()
        v = self.expr(ty, 3)
        if ty.kind == "byte" and self.chance(50):
            v = Bin("and", v, Lit(INT, 255), INT)
        return Assign(tgt, self.in_range(ty, v))

    def aggregate_assign(self) -> Stmt:
        aggs = [v for v in self.visible_vars() if v.ty.kind in ("arr", "rec")]
        if not aggs:
            return self.write()
        v = self.pick(aggs)
        tgt = self.place(v.ty, 2, assignable=True)
        if tgt is None:
            return self.write()
        return Assign(tgt, self.expr(v.ty, 2))

    def write(self) -> Stmt:
        args: list[tuple[Expr, int | str | None]] = []
        for _ in range(self.int_(0, 3)):
            t = self.pick([INT, INT, BOOL, CHAR, STRING] + ([REAL, REAL] if self.reals else []))
            if t is REAL:
                e = self.rexpr(3)
                w = self.int_(0, 24)
                args.append((e, f"{w}:{self.int_(0, 12)}" if self.chance(40) else w if self.chance(40) else None))
            else:
                e = self.expr(t, 3) if t.kind != "str" else self.str_operand(2)
                args.append((e, self.int_(0, 12) if self.chance(20) else None))
            if self.chance(70):
                args.append((Lit(CHAR, 32), None))
        return Write(args, self.chance(80))

    def incdec(self) -> Stmt:
        tgt = self.place(self.pick([INT, BYTE, CHAR]), 2, assignable=True)
        if tgt is None:
            return self.write()
        name = self.pick(["Inc", "Dec"])
        if self.chance(50):
            return CallS(Call(name, [tgt], INT))
        return CallS(Call(name, [tgt, self.expr(INT, 1)], INT))

    def loop(self, d: int, kind: str) -> Stmt:
        c = self.new_local(INT, "c")
        bound = self.int_(1, 4)
        self.frame.loops += 1
        body = self.stmts(d - 1, 1, 3)
        self.frame.loops -= 1
        cond = self.expr(BOOL, 2)
        self.frame.vars.append(VarInfo(c, INT, assignable=False))
        if kind == "while":
            return While(c, bound, cond, body)
        return Repeat(c, bound, cond, body)

    def small(self) -> Expr:
        """A small bound: a literal, or an expression mod 4."""
        if self.chance(60):
            return Lit(INT, self.int_(-2, 4))
        e = self.expr(INT, 2)
        if e.const() is not None:
            return Lit(INT, self.int_(-2, 4))
        return Bin("mod", e, Lit(INT, 4), INT)

    def const_loop(self) -> Stmt:
        """A loop with more constants than registers, mostly ones no instruction
        takes as an immediate: -O builds them once before the loop, and at a small
        K spills some and builds them again at each use (doc/08-regalloc.md §12:
        li on RISC-V, mov/movz+movk on AArch64, mov/movabs on x86-64)."""
        vs = [self.new_local(INT, "r") for _ in range(4)]

        def k() -> Lit:
            if self.chance(80):
                return Lit(INT, self.pick([1000003, 77777, -77771, 91, -93, 4294967295, 12345678901,
                                           98765432101, -(1 << 40) - 7, 1311768467463790320]))
            return Lit(INT, self.int_(MININT, MAXINT))
        out: list[Stmt] = [Assign(Var(v, INT), Lit(INT, self.int_(-9, 9))) for v in vs]
        body: list[Stmt] = []
        for n in range(6):
            x, y, z = (Var(vs[(n + j) % len(vs)], INT) for j in range(3))
            body.append(Assign(x, Bin("+", Bin("*", Bin("xor", x, k(), INT), k(), INT),
                                      Bin("-", Bin(self.pick(["and", "or", "*"]), y, k(), INT),
                                          Bin("*", z, k(), INT), INT), INT)))
        i = self.new_local(INT, "i")
        out.append(For(i, Lit(INT, 1), Lit(INT, self.int_(1, 6)), False, body))
        self.frame.vars += [VarInfo(v, INT, assignable=True) for v in vs]
        return Block(out)

    def for_(self, d: int) -> Stmt:
        if self.chance(15):
            return self.const_loop()
        fr = self.frame
        free = [v for v in fr.for_vars if v not in fr.active_for]
        if free and self.chance(70):
            var = self.pick(free)
        else:
            var = self.new_local(INT, "i")
            fr.for_vars.append(var)
            fr.vars.append(VarInfo(var, INT, assignable=False))
        lo, hi = self.small(), self.small()
        down = self.chance(30)
        if down:
            lo, hi = hi, lo
        fr.active_for.add(var)
        fr.loops += 1
        body = self.stmts(d - 1, 1, 3)
        fr.loops -= 1
        fr.active_for.discard(var)
        return For(var, lo, hi, down, body)

    def case(self, d: int) -> Stmt:
        if self.chance(30):
            return self.wide_case(d)
        enums = self.enums()
        en = self.pick(enums) if enums and self.chance(30) else None
        is_char = en is None and self.chance(25)
        pool = (list(range(len(en.members))) if en is not None
                else list(range(97, 105)) if is_char else list(range(-3, 9)))
        arms: list[tuple[list[tuple[int, int | None]], list[Stmt]]] = []
        used: set[int] = set()
        for _ in range(self.int_(1, 4)):
            labels: list[tuple[int, int | None]] = []
            for _ in range(self.int_(1, 2)):
                free = [v for v in pool if v not in used]
                if not free:
                    break
                a = self.pick(free)
                b = a
                while self.chance(30) and b + 1 in pool and b + 1 not in used:
                    b += 1
                used |= set(range(a, b + 1))
                labels.append((a, None if a == b else b))
            if labels:
                arms.append((labels, self.stmts(d - 1, 1, 2)))
        if en is not None:
            sel = self.expr(en, 2)
        elif is_char:
            sel = self.expr(CHAR, 2)
        else:
            e = self.expr(INT, 2)
            # a Byte or subrange selector would make some labels out of its range (an error)
            sel = e if self.chance(30) and e.ty.kind == "int" else Bin("mod", e, Lit(INT, 9), INT)
            if isinstance(sel.const(), int):
                sel = Lit(INT, self.int_(-3, 9))
        else_ = self.stmts(d - 1, 1, 2) if self.chance(50) else None
        return Case(sel, arms, else_)

    def wide_case(self, d: int) -> Stmt:
        """A case on an Integer with ranges wide and narrow, near and far apart,
        some far from 0 (lowered to a chain of comparisons, doc/03-quad.md §9:
        a range is one unsigned comparison of ``x - a`` with ``b - a``)."""
        arms: list[tuple[list[tuple[int, int | None]], list[Stmt]]] = []
        at = self.pick([-3, 0, -1000, 1 << 40, -(1 << 62)])
        for _ in range(self.int_(1, 6)):
            labels: list[tuple[int, int | None]] = []
            for _ in range(self.int_(1, 3)):
                a = at + self.pick([0, 1, 2, 7, 100, 5000, 1 << 33])
                b = a + self.pick([0, 0, 1, 3, 9, 250, 100000])
                labels.append((a, None if a == b else b))
                at = b + 1
            arms.append((labels, self.stmts(d - 1, 1, 2)))
        e = self.expr(INT, 2)
        lo = arms[0][0][0][0]
        sel = e if self.chance(40) and e.ty.kind == "int" else \
            Bin("+", Lit(INT, lo), Bin("mod", e, Lit(INT, at - lo + 3), INT), INT)
        if sel.const() is not None:
            sel = Lit(INT, lo)
        return Case(sel, arms, self.stmts(d - 1, 1, 2) if self.chance(50) else None)

    def with_(self, d: int) -> Stmt:
        """``with r do``, the record a variable, an array element or ``p^``."""
        recs = [t for t in self.types if t.kind == "rec"]
        cands = [(v, path) for t in recs for v, path in self.designators(t, assignable=False)]
        if not cands:
            return self.write()
        v, path = self.pick(cands)
        rec = self.build_path(v, path, 1, False)
        fr = self.frame
        added = [VarInfo(n, t, v.assignable, v.zeroed) for n, t in rec.ty.fields]
        fr.vars += added
        body = self.stmts(d - 1, 1, 3)
        fr.vars = [x for x in fr.vars if not any(x is a for a in added)]
        return With(rec, body)

    def update(self) -> Stmt:
        """A set or a string updated from itself: ``S := S + [x]``, ``s := s + c``
        (opt/inplace.py rewrites them to change the place where it is)."""
        sets = [t for t in self.types if t.kind == "set"]
        strs = [t for t in self.types if t.kind == "str"]
        if self.chance(50) or not strs:
            ty = self.pick(sets)
            tgt = self.place(ty, 2, assignable=True)
            if tgt is None:
                return self.write()
            e = self.expr(INT, 1)                 # may be outside the set's range, unless constant
            if self.chance(70) or e.const() is not None:
                e = self.elem(1, ty)
            rhs = self.pick([
                Bin("+", tgt, SetC([(e, None)], ty), ty),
                Bin("-", tgt, SetC([(e, None)], ty), ty),
                Bin("+", tgt, SetC([(self.elem(1, ty), self.elem(1, ty))], ty), ty),
                Bin("*", tgt, self.expr(ty, 2), ty),
                Bin("+", SetC([(e, None)], ty), tgt, ty),
                Bin("-", Bin("+", tgt, self.expr(ty, 1), ty), SetC([(e, None)], ty), ty)])
            return Assign(tgt, rhs)
        ty = self.pick(strs)
        tgt = self.place(ty, 2, assignable=True)
        if tgt is None:
            return self.write()
        add = self.expr(CHAR, 1) if self.chance(60) else self.expr(STRING, 1)
        rhs = Bin("+", tgt, add, STRING) if self.chance(80) or add.ty.kind == "char" else Bin("+", add, tgt, STRING)
        return Assign(tgt, rhs)

    def pressure(self) -> Stmt:
        """More values live at once than there are registers at a small K, many of
        them constants no instruction takes as an immediate, across a call."""
        vs = [self.new_local(INT, "r") for _ in range(self.int_(10, 22))]
        out: list[Stmt] = []
        for n, v in enumerate(vs):
            if n < 3 or self.chance(50):
                val: Expr = Lit(INT, self.pick(WIDE)) if self.chance(60) else self.expr(INT, 1)
            else:
                val = Bin(self.pick(["+", "-", "xor", "*"]), Var(vs[n - 1], INT), Var(vs[n - 3], INT), INT)
            out.append(Assign(Var(v, INT), val))
        c = self.call_user(2, None)
        out.append(CallS(c) if c is not None else self.write())
        for n in range(0, len(vs), 4):
            out.append(Write([(x, None) for v in vs[n:n + 4] for x in (Var(v, INT), Lit(CHAR, 32))], True))
        self.frame.vars += [VarInfo(v, INT, assignable=True) for v in vs]
        return Block(out)

    def pointer_stmt(self, d: int) -> Stmt:
        """``New(p)`` again, ``p := q``, or ``p^`` changed where ``p <> nil``."""
        ps = self.pointers()
        if not ps:
            return self.assign(d)
        ty = self.pick(ps)
        tgt = self.place(ty, 2, assignable=True)
        if tgt is None:
            return self.assign(d)
        k = self.int_(0, 2)
        if k == 0:
            return CallS(Call("New", [tgt], INT))
        if k == 1:
            return Assign(tgt, self.expr(ty, 1))
        el = ty.elem
        assert el is not None
        at = Der(tgt, el)
        body: list[Stmt] = [self.write()]
        if el.kind == "int":
            body = [Assign(at, self.expr(INT, 2))]
        elif el.kind == "set":
            body = [Assign(at, Bin("+", at, SetC([(self.elem(1, el), None)], el), el))]
        elif el.kind == "str":
            body = [Assign(at, Bin("+", at, self.expr(CHAR, 1), STRING))]
        else:
            ints = [(n, t) for n, t in el.fields if t.kind == "int"]
            if ints:
                n, t = self.pick(ints)
                body = [Assign(Fld(at, n, t), self.expr(INT, 2))]
        return If(Bin("<>", tgt, Nil(ty), BOOL), body, [self.write()] if self.chance(30) else None)

    def shuffle(self) -> Stmt:
        """Loads and stores of Integer array elements whose indices may be equal, in
        a loop: ``j := Abs((j * 5 + i + 3) mod n); a[j] := a[k] + i; s := s + a[..]``
        (the scheduler must keep a store and a load of the same element in order;
        on AArch64 an element read once is ``ldr d, [b, i, lsl #3]``, the
        ``scaled`` rule of sable/peephole.py), and the same through two pointers
        to Integers that may be the same."""
        vs = [v for v in self.visible_vars() if v.assignable and v.ty.kind == "arr" and v.ty.elem is INT]
        out: list[Stmt] = []
        if vs and self.chance(60):
            v = self.pick(vs)
            arr, ty = v.name, v.ty
        else:
            cands = [t for t in self.types if t.kind == "arr" and t.elem is INT]
            if cands and self.chance(50):
                ty = self.pick(cands)
            else:
                lo = self.pick([0, 0, 0, 1, -2])
                ty = Ty("arr", self.fresh("TA"), elem=INT, lo=lo, hi=lo + self.int_(2, 12))
                self.types.append(ty)
            arr = self.new_local(ty, "a")
            i0 = self.new_local(INT, "i")
            out.append(For(i0, Lit(INT, ty.lo), Lit(INT, ty.hi), False,
                           [Assign(Idx(Var(arr, ty), Var(i0, INT), INT), self.expr(INT, 1))]))
            self.frame.vars.append(VarInfo(arr, ty, assignable=True))
        n = ty.hi - ty.lo + 1

        def mod(e: Expr) -> Expr:
            return Call("Abs", [Bin("mod", e, Lit(INT, n), INT)], INT)

        def idx(e: Expr) -> Expr:
            """``arr[lo + e]``, ``e`` in 0..n-1"""
            return Idx(Var(arr, ty), Bin("+", Lit(INT, ty.lo), e, INT) if ty.lo else e, INT)

        def at(e: Expr) -> Expr:
            return idx(mod(e))

        # not "k": the hoisted literals are k1, k2, ... (Printer)
        i, j, k, acc = (self.new_local(INT, x) for x in ("i", "j", "m", "s"))
        I, J, K, S = (Var(x, INT) for x in (i, j, k, acc))
        out += [Assign(J, mod(self.expr(INT, 2))), Assign(S, Lit(INT, 0))]
        body: list[Stmt] = [
            Assign(J, mod(Bin("+", Bin("*", J, Lit(INT, self.pick([3, 5, 7])), INT), Bin("+", I, Lit(INT, 3), INT), INT))),
            Assign(K, mod(Bin("+", Bin("*", J, Lit(INT, self.pick([2, 3])), INT), Lit(INT, 1), INT))),
            Assign(idx(J), Bin(self.pick(["+", "-", "xor"]), idx(K), I, INT)),
            Assign(S, Bin("-", S, idx(K), INT)),         # k may be j
            Assign(S, Bin("+", S, at(Bin("+", K, I, INT)), INT))]
        if self.chance(50):
            body.append(Assign(idx(K), Bin("+", S, idx(J), INT)))
        if self.chance(50):
            body.append(Assign(S, Bin("xor", S, at(Bin("*", S, Lit(INT, 3), INT)), INT)))
        out.append(For(i, Lit(INT, 0), Lit(INT, self.int_(2, 2 * n + 2)), False, body))
        ps = {v.name: v.ty for v in self.visible_vars() if v.ty.kind == "ptr" and v.ty.elem is INT}
        if ps and self.chance(60):
            p = self.pick(sorted(ps))
            same = [q for q in sorted(ps) if ps[q] == ps[p]]
            q = p if self.chance(40) else self.pick(same)
            P, Q = Der(Var(p, ps[p]), INT), Der(Var(q, ps[q]), INT)
            out.append(If(Bin("<>", Var(p, ps[p]), Nil(ps[p]), BOOL),
                          [If(Bin("<>", Var(q, ps[q]), Nil(ps[q]), BOOL),
                              [Assign(P, Bin("+", P, S, INT)), Assign(S, Bin("-", S, Q, INT)),
                               Assign(Q, Bin("xor", Q, S, INT)), Assign(S, Bin("+", S, P, INT))], None)], None))
        out.append(Write([(S, None)], True))
        self.frame.vars += [VarInfo(x, INT, assignable=True) for x in (j, k, acc)]
        return Block(out)

    def search(self, d: int) -> Stmt:
        """A loop that leaves early: ``for i := a to b do if cond then Break``."""
        fr = self.frame
        var = self.new_local(INT, "i")
        fr.for_vars.append(var)
        fr.vars.append(VarInfo(var, INT, assignable=False))
        fr.active_for.add(var)
        fr.loops += 1
        cond = self.expr(BOOL, 2)
        exit_ = Raw("Exit") if fr.routine is not None and self.chance(20) else Raw("Break")
        body = self.stmts(d - 1, 0, 2) + [If(cond, [exit_], None)] + self.stmts(d - 1, 0, 2)
        fr.loops -= 1
        fr.active_for.discard(var)
        return For(var, self.small(), Lit(INT, self.int_(2, 9)), False, body)

    # --------------------------------------------------------------- routines

    def routine(self, depth: int) -> Routine:
        k = self.int_(0, 9)
        if k == 8:
            return self.small_routine("leaf")
        if k == 9:
            return self.small_routine("tail")
        self.routine_count += 1
        is_fn = self.chance(50)
        result = self.pick([INT, INT, BOOL, CHAR] + ([REAL] if self.reals else []) + [t for t in self.types if t.kind in ("str", "enum")]) \
            if is_fn else None
        params = [Param("", "d", INT)]
        # now and then more than 8, so that the ninth and later go on the stack; with
        # reals, now and then 9 to 11 Real values, so that real temps go there too
        many_reals = self.reals and self.chance(5)
        for _ in range(self.int_(9, 11) if many_reals else self.int_(8, 11) if self.chance(10) else self.int_(0, 3)):
            mode = "" if many_reals else self.pick(["", "", "var", "const"])
            ty = REAL if many_reals else self.any_type()
            if ty.kind == "str" and mode == "":
                mode = "const"            # a value string parameter's tail is not known
            params.append(Param(mode, self.fresh("p"), ty))
        r = Routine(self.fresh("F" if is_fn else "P"), params, result)
        fr = Frame(r)
        for p in params:
            fr.vars.append(VarInfo(p.name, p.ty, assignable=p.mode != "const" and p.name != "d"))
        self.frames.append(fr)
        for _ in range(self.int_(0, 2)):
            t = self.any_type()
            r.locals.append((n := self.fresh("l"), t))
            fr.vars.append(VarInfo(n, t, True))
        # Nested routines, up to four levels: they reach the locals of the
        # routines around them through static links. Some are never called
        # (-O deletes them, and what is nested in them, doc/21-backopt.md §5).
        if depth < 3 and self.routine_count < self.max_routines:
            for _ in range(self.int_(0, 2)):
                nr = self.routine(depth + 1)
                r.nested.append(nr)
                if not self.chance(20):
                    fr.routines.append(nr)
        r.body = self.news(r.locals) + self.stmts(2, 1, 4)
        self.frames.pop()
        return r

    def small_routine(self, kind: str) -> Routine:
        """A routine on Integers that -O removes: a ``leaf`` calls nothing, so it is
        inlined (a nested one may change its parent's locals); a ``tail`` routine
        ends in a call of itself, which becomes a loop. Their expressions use only
        their own parameters and the Integers of the scope around them."""
        is_fn = kind == "tail" or self.chance(70)
        params = [Param("", "d", INT)] + [Param("", self.fresh("p"), INT) for _ in range(self.int_(1, 3))]
        r = Routine(self.fresh("L" if kind == "leaf" else "T"), params, INT if is_fn else None, kind=kind)
        own = [VarInfo(p.name, INT, p.name != "d") for p in params]
        outer = [v for v in self.frame.vars if v.ty.kind == "int"]
        if kind == "tail":
            r.fuel = self.int_(3, 40)
            outer = [v for v in outer if not v.assignable]      # read only: the loop runs many times
        names = own + outer
        targets = [v for v in names if v.assignable]
        body: list[Stmt] = []
        for _ in range(self.int_(0, 3)):
            v = self.pick(targets)
            a = Assign(Var(v.name, INT), self.pure_int(names, 2))
            if self.chance(30):
                cond = Bin(self.pick(["<", "=", ">="]), self.pure_int(names, 1), self.pure_int(names, 1), BOOL)
                body.append(If(cond, [a], [Assign(Var(v.name, INT), self.pure_int(names, 1))]
                               if self.chance(50) else None))
            else:
                body.append(a)
        if kind == "tail":
            if self.chance(30):
                body.append(Write([(Var(self.pick(own[1:]).name, INT), None), (Lit(CHAR, 32), None)], False))
            args: list[Expr] = [Bin("-", Var("d", INT), Lit(INT, 1), INT)]
            args += [self.pure_int(names, 2) for _ in params[1:]]
            call = Call(r.name, args, INT)
            body.append(Assign(Var(r.name, INT), call) if is_fn else CallS(call))
            r.base = [Assign(Var(r.name, INT), self.pure_int(names, 1))] if is_fn else None
        elif is_fn:
            body.append(Assign(Var(r.name, INT), self.pure_int(names, 2)))
        r.body = body or [Assign(Var(own[1].name, INT), Lit(INT, 0))]
        return r

    def pure_int(self, vs: list[VarInfo], d: int) -> Expr:
        """An Integer expression over ``vs`` that calls nothing: no routine, no
        run-time check (division only by a constant)."""
        k = self.int_(0, 7) if d > 0 else self.int_(0, 2)
        if k == 0:
            return Var(self.pick(vs).name, INT)
        if k == 1:
            return self.lit(INT)
        if k == 2:
            return Var(self.pick(vs).name, INT) if self.chance(50) else Lit(INT, self.int_(-5, 5))
        if k <= 4:
            op = self.pick(["+", "-", "*", "and", "or", "xor", "shl", "shr"])
            return Bin(op, self.pure_int(vs, d - 1), self.pure_int(vs, d - 1), INT)
        if k == 5:
            return Bin(self.pick(["div", "mod"]), self.pure_int(vs, d - 1), Lit(INT, self.pick(DIVISORS)), INT)
        if k == 6:
            return Call(self.pick(["Abs", "Sqr"]), [self.pure_int(vs, d - 1)], INT)
        return Un("-", self.pure_int(vs, d - 1), INT)

    def shown(self, e: Expr, depth: int) -> list[tuple[Expr, int | None]]:
        """``Write`` arguments that show the value of ``e``: the leaves of an
        aggregate (sets are shown by the loops after them, and not inside one)."""
        t = e.ty
        sp: list[tuple[Expr, int | None]] = [(Lit(CHAR, 32), None)]
        if t.kind in ("int", "byte", "sub", "bool", "char", "str", "real"):
            return [(e, None)] + sp
        if t.kind == "enum":
            return [(Call("Ord", [e], INT), None)] + sp
        if depth >= 2:
            return []
        if t.kind == "ptr":
            assert t.elem is not None
            return self.shown(Der(e, t.elem), depth + 1)
        if t.kind == "rec":
            return [x for n, ft in t.fields for x in self.shown(Fld(e, n, ft), depth + 1)]
        if t.kind == "arr":
            assert t.elem is not None
            return [x for i in range(t.lo, min(t.hi, t.lo + 7) + 1)
                    for x in self.shown(Idx(e, Lit(INT, i), t.elem), depth + 1)]
        return []

    def news(self, vs: list[tuple[str, Ty]]) -> list[Stmt]:
        """Every pointer variable points somewhere before anything reads it."""
        return [CallS(Call("New", [Var(n, t)], INT)) for n, t in vs if t.kind == "ptr"]

    def program(self) -> Program:
        self.rcheck = self.chance(50)
        self.reals = self.chance(25) if self.want_reals is None else self.want_reals
        self.gen_types()
        self.globals: list[tuple[str, Ty]] = []
        main = Frame(None)
        self.frames.append(main)
        for _ in range(self.int_(1, 5)):
            t = self.any_type()
            n = self.fresh("g")
            self.globals.append((n, t))
            main.vars.append(VarInfo(n, t, True))
        routines: list[Routine] = []
        for _ in range(self.int_(0, 4)):
            if self.routine_count >= self.max_routines:
                break
            r = self.routine(0)
            routines.append(r)
            if not self.chance(10):
                main.routines.append(r)
        news = self.news(self.globals)
        body = news + self.stmts(3, 1, 6)
        # Print every global at the end: the final state is part of the output.
        shown = [(n, t) for n, t in self.globals if t.kind != "ptr"] + \
            [(n, t) for n, t in self.globals if t.kind == "ptr"]  # last: p^ may fail with 204
        finals: list[tuple[Expr, int | str | None]] = []
        for n, t in shown:
            finals += self.shown(Var(n, t), 0)
        if finals:
            body.append(Write(finals, True))
        sets = [(n, t) for n, t in self.globals if t.kind == "set"]
        if sets:
            i = self.new_local(INT, "z")
            body += [For(i, Lit(INT, 0), Lit(INT, t.hi), False,
                         [If(Bin("in", Var(i, INT), Var(n, t), BOOL), [Write([(Var(i, INT), None),
                                                                           (Lit(CHAR, 32), None)], False)], None)])
                     for n, t in sets]
            body.append(Write([], True))
        self.frames.pop()
        return Program(self.rcheck, self.types, self.globals, routines, body)


@st.composite
def programs(draw: st.DrawFn, max_routines: int = 6, reals: bool | None = None) -> Program:
    return Gen(draw, max_routines, reals).program()
