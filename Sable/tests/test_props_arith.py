"""Arithmetic: ``quad.evaluate`` against a model of RV64, and SCCP against ``evaluate``.

The model is written from the RISC-V manual's tables, on unsigned 64-bit
words, not from ``evaluate``: division truncates (floor division corrected
towards zero), division by zero gives all ones and the remainder the
dividend, the one overflowing division gives the dividend and remainder 0,
and a shift uses only the low 6 bits of its amount. The operators on reals
follow the D extension (``rv64d``).
"""

from __future__ import annotations

import math
import struct

from hypothesis import given, settings
from hypothesis import strategies as st

from sable import quad as Q
from sable.opt.sccp import sccp
from tests.props import examples

M = 1 << 64
MIN, MAX = -(1 << 63), (1 << 63) - 1


def s64(u: int) -> int:
    u %= M
    return u - M if u >= 1 << 63 else u


def dbl(u: int) -> float:
    return float(struct.unpack("<d", (u % M).to_bytes(8, "little"))[0])


def bits(x: float) -> int:
    """RV64D's result: every NaN that an operation makes is the canonical one."""
    return CANONICAL if math.isnan(x) else s64(int.from_bytes(struct.pack("<d", x), "little"))


CANONICAL = 0x7FF8000000000000


def rv64d(op: Q.Op, a: int, b: int) -> int:
    """The D extension, from the manual: IEEE 754 in round-to-nearest-even. Where the
    hardware keeps a NaN's sign (fneg.d, fabs.d), Quad IR takes the canonical NaN,
    and fcvt.l.d of a value out of range is checked before (doc/22-real.md §3)."""
    x, y = dbl(a), dbl(b)
    match op:
        case Q.Op.FADD:
            return bits(x + y)
        case Q.Op.FSUB:
            return bits(x - y)
        case Q.Op.FMUL:
            return bits(x * y)
        case Q.Op.FDIV:
            if y == 0:
                return CANONICAL if x == 0 or math.isnan(x) else bits(math.copysign(math.inf, x) * math.copysign(1, y))
            return bits(x / y)
        case Q.Op.FEQ:
            return int(x == y)
        case Q.Op.FLT:
            return int(x < y)
        case Q.Op.FLE:
            return int(x <= y)
        case Q.Op.FNEG:
            return bits(-x)
        case Q.Op.FABS:
            return bits(abs(x))
        case Q.Op.FSQRT:
            return CANONICAL if x < 0 or math.isnan(x) else bits(math.sqrt(x))
        case Q.Op.I2F:
            return bits(float(s64(a)))
        case Q.Op.F2I:
            return int(x) if -2.0 ** 63 <= x < 2.0 ** 63 else MIN
        case _:                     # fbits, bitsf: the same 64 bits
            return s64(a)


def rv64(op: Q.Op, a: int, b: int) -> int:
    if op in Q.REAL_RESULT or op in Q.REAL_OPERANDS:
        return rv64d(op, a, b)
    ua, ub = a % M, b % M
    sa, sb = s64(a), s64(b)
    match op:
        case Q.Op.ADD:
            return s64(ua + ub)
        case Q.Op.SUB:
            return s64(ua - ub)
        case Q.Op.MUL:
            return s64(ua * ub)
        case Q.Op.DIV | Q.Op.REM:
            if sb == 0:
                q, r = -1, sa
            elif sa == MIN and sb == -1:
                q, r = MIN, 0
            else:
                q = sa // sb
                if q < 0 and q * sb != sa:
                    q += 1                       # floor to truncation
                r = sa - q * sb
            return s64(q if op is Q.Op.DIV else r)
        case Q.Op.AND:
            return s64(ua & ub)
        case Q.Op.OR:
            return s64(ua | ub)
        case Q.Op.XOR:
            return s64(ua ^ ub)
        case Q.Op.SHL:
            return s64(ua << (ub % 64))
        case Q.Op.SHR:
            return s64(ua >> (ub % 64))
        case Q.Op.SAR:
            return s64(sa >> (ub % 64))
        case Q.Op.EQ:
            return int(ua == ub)
        case Q.Op.NE:
            return int(ua != ub)
        case Q.Op.LT:
            return int(sa < sb)
        case Q.Op.LE:
            return int(sa <= sb)
        case Q.Op.GT:
            return int(sa > sb)
        case Q.Op.GE:
            return int(sa >= sb)
        case Q.Op.LTU:
            return int(ua < ub)
        case Q.Op.LEU:
            return int(ua <= ub)
        case Q.Op.GTU:
            return int(ua > ub)
        case Q.Op.GEU:
            return int(ua >= ub)


EDGES = [0, 1, -1, 2, -2, 63, 64, 65, 127, MIN, MAX, MIN + 1, MAX - 1, 1 << 32, -(1 << 32), 1 << 31, -(1 << 31)]
words = st.one_of(st.sampled_from(EDGES), st.integers(MIN, MAX), st.integers(-300, 300))
ops = st.sampled_from(list(Q.Op))


@settings(max_examples=examples(3000))
@given(ops, words, words)
def test_evaluate_is_rv64(op: Q.Op, a: int, b: int) -> None:
    r = Q.evaluate(op, a, b)
    assert r == rv64(op, a, b)
    assert MIN <= r <= MAX


# -------------------------------------------------------------- SCCP folding

@st.composite
def expression_functions(draw: st.DrawFn) -> tuple[Q.Function, list[int]]:
    """A function of n parameters computing a random tree of Bins, then a branch
    on a random relation of two of its values, returning a different value on each side."""
    n = draw(st.integers(1, 4))
    params = list(range(32, 32 + n))
    args = [draw(words) for _ in params]
    vals: list[Q.Operand] = list(params)
    body: list[Q.Quad] = []
    t = 32 + n
    for _ in range(draw(st.integers(1, 12))):
        a = draw(st.sampled_from(vals)) if draw(st.booleans()) else Q.Imm(draw(words))
        b = draw(st.sampled_from(vals)) if draw(st.booleans()) else Q.Imm(draw(words))
        body.append(Q.Bin(t, draw(st.sampled_from([o for o in Q.Op])), a, b))
        vals.append(t)
        t += 1
    rel = draw(st.sampled_from(list(Q.RELS)))
    x, y = draw(st.sampled_from(vals)), draw(st.sampled_from(vals))
    b0, b1, b2 = Q.Block(0, body=body), Q.Block(1), Q.Block(2)
    b0.term = Q.Branch(rel, x, y, 1, 2)
    b1.term = Q.Ret(draw(st.sampled_from(vals)))
    b2.term = Q.Ret(draw(st.sampled_from(vals)))
    f = Q.Function("e", params, None, 0, {0: b0, 1: b1, 2: b2}, {}, t, 3)
    return f, args


def run_straight(f: Q.Function, args: list[int]) -> int:
    env = dict(zip(f.params, args))

    def val(o: Q.Operand) -> int:
        return o.value if isinstance(o, Q.Imm) else env[o]

    b = f.blocks[f.entry]
    while True:
        for q in b.body:
            match q:
                case Q.Bin(dst=d, op=op, a=x, b=y):
                    env[d] = Q.evaluate(op, val(x), val(y))
                case Q.Copy(dst=d, src=x):
                    env[d] = val(x)
                case _:
                    raise AssertionError(q)
        match b.term:
            case Q.Ret(value=v):
                return 0 if v is None else val(v)
            case Q.Jump(target=tg):
                b = f.blocks[tg]
            case Q.Branch(rel=r, a=x, b=y, then=t, else_=e):
                b = f.blocks[t if Q.evaluate(r, val(x), val(y)) else e]


@settings(max_examples=examples(400))
@given(expression_functions())
def test_sccp_folds_as_evaluate(fa: tuple[Q.Function, list[int]]) -> None:
    f, args = fa
    want = run_straight(f, args)
    # the parameters become constants: SCCP must fold the whole function to `ret want`
    for b in f.blocks.values():
        for q in [*b.body, b.term]:
            Q.map_operands(q, lambda o: Q.Imm(args[f.params.index(o)]) if isinstance(o, int) and o in f.params else o)
    sccp(f)
    b = f.blocks[f.entry]
    while isinstance(b.term, Q.Jump):            # SCCP turns branches into jumps; it does not merge blocks
        b = f.blocks[b.term.target]
    assert isinstance(b.term, Q.Ret) and b.term.value == Q.Imm(want), Q.show_function(f)


@settings(max_examples=examples(400))
@given(expression_functions())
def test_sccp_keeps_meaning_with_unknowns(fa: tuple[Q.Function, list[int]]) -> None:
    """Parameters unknown: what SCCP folds (x*0, x and 0, constant subtrees) must not change the result."""
    f, args = fa
    want = run_straight(f, args)
    sccp(f)
    assert run_straight(f, args) == want, Q.show_function(f)
