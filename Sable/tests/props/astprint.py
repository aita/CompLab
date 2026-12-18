"""Print a parsed ``sable.ast`` tree back as Pascal, and compare trees without positions.

The printer puts in the fewest parentheses Pascal's precedence needs, so that
``parse(show(tree))`` exercises the parser's precedence and associativity,
not only its handling of parentheses. ``{$R+}``/``{$R-}`` are written just
before the token at which the parser samples them (``:=``, ``[``, ``^``, ``(``),
so that the ``rcheck`` flags come back too.
"""

from __future__ import annotations

import dataclasses
from typing import Any

from sable import ast as A

REL = ("=", "<>", "<", "<=", ">", ">=", "in")
ADD = ("+", "-", "or", "xor")
MUL = ("*", "div", "mod", "and", "shl", "shr")
FACTOR = 3


def prec(op: str) -> int:
    return 0 if op in REL else 1 if op in ADD else 2


def same(a: Any, b: Any) -> bool:
    """Structural equality that ignores every ``pos``."""
    if dataclasses.is_dataclass(a) and not isinstance(a, type):
        if type(a) is not type(b):
            return False
        return all(same(getattr(a, f.name), getattr(b, f.name))
                   for f in dataclasses.fields(a) if f.name != "pos")
    if isinstance(a, (tuple, list)):
        return isinstance(b, (tuple, list)) and len(a) == len(b) and all(same(x, y) for x, y in zip(a, b))
    if isinstance(a, dict):
        return isinstance(b, dict) and a.keys() == b.keys() and all(same(a[k], b[k]) for k in a)
    return bool(a == b)


def quote(s: str) -> str:
    if s == "":
        return "''"
    out, run = [], ""
    for c in s:
        if 32 <= ord(c) < 127:
            run += "''" if c == "'" else c
        else:
            if run:
                out.append(f"'{run}'")
                run = ""
            out.append(f"#{ord(c)}")
    if run:
        out.append(f"'{run}'")
    return "".join(out)


class Printer:
    def __init__(self) -> None:
        self.rc = False

    def directive(self, rc: bool) -> str:
        if rc == self.rc:
            return ""
        self.rc = rc
        return "{$R+}" if rc else "{$R-}"

    # ------------------------------------------------------------ expressions

    def at(self, e: A.Expr, level: int) -> str:
        s, k = self.expr(e)
        return s if k >= level else f"({s})"

    def expr(self, e: A.Expr) -> tuple[str, int]:
        match e:
            case A.IntLit(value=v):
                return str(v), FACTOR
            case A.RealLit(value=v):
                return repr(v), FACTOR      # 1.5, 1e-05, 1e+20: each reads back as the same double
            case A.StrLit(value=v):
                return quote(v), FACTOR
            case A.NilLit():
                return "nil", FACTOR
            case A.Name(text=t):
                return t, FACTOR
            case A.Field(base=b, name=n):
                text = getattr(e, "text", "") or n
                return f"{self.at(b, FACTOR)}.{text}", FACTOR
            case A.Index(base=b, index=ix, rcheck=rc):
                base = self.at(b, FACTOR)
                d = self.directive(rc)
                return f"{base}{d}[{self.at(ix, 0)}]", FACTOR
            case A.Deref(base=b, rcheck=rc):
                base = self.at(b, FACTOR)
                return f"{base}{self.directive(rc)}^", FACTOR
            case A.Call(fn=f, args=args, rcheck=rc):
                fn = self.at(f, FACTOR)
                return f"{fn}{self.directive(rc)}(" + ", ".join(self.arg(a) for a in args) + ")", FACTOR
            case A.Unary(op="not", operand=x):
                return f"not {self.at(x, FACTOR)}", FACTOR
            case A.Unary(op=op, operand=x):
                # a sign begins a simple expression and covers the first term
                return f"{op}{self.at(x, 2)}", 1
            case A.Binary(op=op, left=l, right=r):
                k = prec(op)
                if k == 0:
                    return f"{self.at(l, 1)} {op} {self.at(r, 1)}", 0
                left = self.at(l, k)
                return f"{left} {op} {self.at(r, k + 1)}", k
            case A.SetCons(elems=elems):
                return "[" + ", ".join(self.range_(a, b) for a, b in elems) + "]", FACTOR
            case A.AddrOf(operand=x):
                return f"@{self.at(x, FACTOR)}", FACTOR
            case A.InitList(items=items):
                return "(" + ", ".join(self.at(i, 0) for i in items) + ")", FACTOR
        raise TypeError(f"cannot print {e!r}")

    def arg(self, a: A.Arg) -> str:
        s = self.at(a.expr, 0)
        if a.width is not None:
            s += f":{self.at(a.width, 0)}"
        return s if a.decimals is None else f"{s}:{self.at(a.decimals, 0)}"

    def range_(self, a: A.Expr, b: A.Expr | None) -> str:
        return self.at(a, 0) + ("" if b is None else ".." + self.at(b, 0))

    # ------------------------------------------------------------- statements

    def stmt(self, s: A.Stmt, ind: str) -> str:
        match s:
            case A.Assign(target=t, value=v, rcheck=rc):
                tgt = self.at(t, FACTOR)
                d = self.directive(rc)
                return f"{ind}{tgt} {d}:= {self.at(v, 0)}"
            case A.CallStmt(call=c):
                return ind + self.at(c, FACTOR)
            case A.Compound(stmts=ss):
                return self.compound(ss, ind)
            case A.If(cond=c, then=t, else_=e):
                out = f"{ind}if {self.at(c, 0)} then\n{self.stmt(t, ind + '  ')}"
                if e is not None:
                    out += f"\n{ind}else\n{self.stmt(e, ind + '  ')}"
                return out
            case A.Case(expr=x, arms=arms, else_=els):
                out = [f"{ind}case {self.at(x, 0)} of"]
                for arm in arms:
                    labels = ", ".join(self.range_(a, b) for a, b in arm.labels)
                    out.append(f"{ind}  {labels}:\n{self.stmt(arm.body, ind + '    ')};")
                if els is not None:
                    out.append(f"{ind}else\n" + ";\n".join(self.stmt(x, ind + "  ") for x in els))
                out.append(ind + "end")
                return "\n".join(out)
            case A.While(cond=c, body=b):
                return f"{ind}while {self.at(c, 0)} do\n{self.stmt(b, ind + '  ')}"
            case A.Repeat(body=b, cond=c):
                body = ";\n".join(self.stmt(x, ind + "  ") for x in b)
                return f"{ind}repeat\n{body}\n{ind}until {self.at(c, 0)}"
            case A.For(var=v, lo=lo, hi=hi, down=down, body=b):
                to = "downto" if down else "to"
                return f"{ind}for {v.text} := {self.at(lo, 0)} {to} {self.at(hi, 0)} do\n{self.stmt(b, ind + '  ')}"
            case A.With(records=rs, body=b):
                return f"{ind}with " + ", ".join(self.at(r, FACTOR) for r in rs) + f" do\n{self.stmt(b, ind + '  ')}"
            case A.Empty():
                return ind
        raise TypeError(f"cannot print {s!r}")

    def compound(self, ss: tuple[A.Stmt, ...], ind: str) -> str:
        if not ss:
            return f"{ind}begin\n{ind}end"
        return f"{ind}begin\n" + ";\n".join(self.stmt(x, ind + "  ") for x in ss) + f"\n{ind}end"

    # ------------------------------------------------------------------ types

    def type_(self, t: A.TypeExpr) -> str:
        match t:
            case A.TName(name=n):
                u = getattr(t, "unit", None)
                return f"{u}.{n}" if u else n
            case A.TString(length=n):
                return "string" if n is None else f"string[{self.at(n, 0)}]"
            case A.TEnum(names=ns):
                return "(" + ", ".join(n.text for n in ns) + ")"
            case A.TSubrange(lo=lo, hi=hi):
                return f"{self.at(lo, 1)}..{self.at(hi, 1)}"
            case A.TArray(index=ix, elem=el):
                return f"array[{self.type_(ix)}] of {self.type_(el)}"
            case A.TRecord(fields=fs):
                return "record " + "; ".join(", ".join(n.text for n in ns) + ": " + self.type_(ft)
                                             for ns, ft in fs) + " end"
            case A.TSet(base=b):
                return f"set of {self.type_(b)}"
            case A.TPointer(target=tg):
                u = getattr(t, "unit", None)
                return f"^{u}.{tg}" if u else f"^{tg}"
        raise TypeError(f"cannot print {t!r}")

    # ----------------------------------------------------------- declarations

    def decl(self, d: A.Decl, ind: str) -> str:
        match d:
            case A.ConstDecl(name=n, type=None, value=v):
                return f"{ind}const {n.text} = {self.at(v, 0)};"
            case A.ConstDecl(name=n, type=t, value=v):
                assert t is not None
                return f"{ind}const {n.text}: {self.type_(t)} = {self.at(v, 0)};"
            case A.TypeDecl(name=n, type=t):
                return f"{ind}type {n.text} = {self.type_(t)};"
            case A.VarDecl(names=ns, type=t):
                return f"{ind}var " + ", ".join(n.text for n in ns) + f": {self.type_(t)};"
            case A.Routine(name=n, params=ps, result=res, body=body, function=fn):
                kw = "function" if fn else "procedure"
                head = f"{ind}{kw} {n.text}"
                if ps:
                    head += "(" + "; ".join(("" if p.mode == "val" else p.mode + " ")
                                            + ", ".join(x.text for x in p.names) + ": " + self.type_(p.type)
                                            for p in ps) + ")"
                if res is not None:
                    head += f": {self.type_(res)}"
                head += ";"
                if body is None:
                    return head + " forward;"
                return head + "\n" + self.block(body, ind) + ";"
        raise TypeError(f"cannot print {d!r}")

    def block(self, b: A.Block, ind: str) -> str:
        parts = [self.decl(d, ind) for d in b.decls]
        return "\n".join(parts + [self.compound(b.body.stmts, ind)])

    def program(self, p: A.Program) -> str:
        head = f"program {p.name};\n"
        uses = getattr(p, "uses", ())
        if uses:
            head += "uses " + ", ".join(n.text for n in uses) + ";\n"
        return head + self.block(p.block, "") + ".\n"


def show(p: A.Program) -> str:
    return Printer().program(p)
