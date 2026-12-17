"""Division by constants and division-by-zero checks (doc/21-backopt.md §11, §12; I and J).

Entry points: ``divconst`` and ``divchecks``; ``magic`` is the reciprocal
the x86-64 selector uses. Advanced: -O only. Textbook: Granlund and
Montgomery, "Division by Invariant Integers using Multiplication" (1994);
Hacker's Delight, ch. 10; interval (range) analysis on SSA.

Both passes ask the same small question — what can this temp hold here? —
of ``Ranges``, a one-pass interval analysis over SSA:

* **Intervals.** Every temp gets a closed interval of signed 64-bit values,
  or none (anything). A constant is itself; a 1-byte load is 0..255; a
  comparison is 0..1; ``+``, ``-`` and ``*`` take the corners when no
  corner leaves 64 bits; ``and`` with a non-negative side is at most that
  side; ``shr`` by k > 0 is non-negative; ``div`` and ``rem`` by a non-zero
  constant shrink the interval. A φ is the union of its arguments when
  every argument is known by the time the blocks are walked in reverse
  postorder (so a φ that a loop feeds back is unknown: there is no
  widening, and no iteration).
* **Edges.** Inside a block that is entered only from a conditional branch
  — and every block it dominates — the branch's condition holds:
  ``if b = 0 then ... else <here>`` makes ``b ≠ 0`` here. ``at(x, block)``
  walks the dominator tree up from the block and narrows x's interval with
  every such condition on x and a constant; ``nonzero(x, block)`` also
  counts ``x ≠ 0`` itself, which an interval cannot hold.

**divconst (I).** With c = 2^k (k ≥ 1):

* ``x * c`` → ``x shl k``.
* ``x div c`` → ``x sar k`` when x ≥ 0 here; otherwise Pascal's division,
  which rounds toward zero, needs a bias of c − 1 for a negative x:
  ``(x + ((x sar 63) shr (64 − k))) sar k`` (``x shr 63`` when k = 1).
* ``x mod c`` → ``x and (c − 1)`` when x ≥ 0 here, or when the remainder
  is only compared with 0 (``x mod 2 = 0``: zero just when the low k bits
  are, whatever the sign); otherwise
  ``x − ((x + bias) and −c)`` with the same bias: the remainder has the
  sign of x.

These are exact for every 64-bit x, -2^63 included, so the pass needs no
check of overflow. A real division by a power of two, ``x / c`` with
c = ±2^k, becomes ``x * (1/c)`` when 1/c is a double too: both are the
same real number, rounded once, so the result is the same bits for every x
(NaN, infinities and -0 included). Any other divisor stays a division
(doc/23-real.md §6). Other constants keep ``div`` and ``rem`` in the Quad IR;
the x86-64 selector divides by them with a multiplication by a reciprocal
(``magic``), where ``idiv`` costs 40 cycles and more. On RISC-V and AArch64
the measure is executed instructions, and there the 5 instructions of the
reciprocal lose to one ``div`` (§11).

**divchecks (J).** ``check200 x ≠ 0`` goes when ``nonzero(x, block)``:
x is a non-zero constant (sccp already folds those), a dominating branch
has tested it, its interval leaves 0 out (``(x and 7) + 1``), or it is
``x or c`` with a constant c ≠ 0. A check dominated by the same check is
dvnt's (simple.py).
"""

from __future__ import annotations

import math

from .. import quad as Q
from ..quad import Imm, Op, Operand
from ..ssa.dom import DomInfo, dominators

LO, HI = -(1 << 63), (1 << 63) - 1

# A closed interval lo..hi of signed 64-bit values. None stands for "anything".
type Interval = tuple[int, int]


def _fits(lo: int, hi: int) -> Interval | None:
    """lo..hi if it stays inside 64 bits, otherwise None."""
    return (lo, hi) if LO <= lo and hi <= HI else None


def _trunc_div(a: int, c: int) -> int:
    """a div c, rounding toward zero as Pascal does."""
    q = abs(a) // abs(c)
    return q if (a < 0) == (c < 0) else -q


def power_of_two(c: int) -> int | None:
    """k if c = 2^k with 1 ≤ k ≤ 62, otherwise None."""
    if c >= 2 and c & (c - 1) == 0 and c.bit_length() - 1 <= 62:
        return c.bit_length() - 1
    return None


def magic(d: int) -> tuple[int, int, int]:
    """The multiplier M, shift s and correction for ``x div d`` by multiplication
    (Hacker's Delight, 2nd ed., §10-4; 2 ≤ |d| < 2^63, d not a power of two):

        q = high 64 bits of x * M  (signed)
        q = q + x if d > 0 and M < 0;  q = q - x if d < 0 and M > 0  (the correction, +1, -1 or 0)
        q = (q sar s) + ((q sar s) shr 63)       -- the second term rounds toward zero

    gives x div d for every 64-bit x. M is returned as a signed 64-bit value.
    Used by the x86-64 selector at -O (doc/21-backopt.md §11).
    """
    two63 = 1 << 63
    ad = abs(d)
    t = two63 + (1 if d < 0 else 0)
    anc = t - 1 - t % ad
    p = 63
    q1, r1 = two63 // anc, two63 % anc
    q2, r2 = two63 // ad, two63 % ad
    while True:
        p += 1
        q1, r1 = 2 * q1, 2 * r1
        if r1 >= anc:
            q1, r1 = q1 + 1, r1 - anc
        q2, r2 = 2 * q2, 2 * r2
        if r2 >= ad:
            q2, r2 = q2 + 1, r2 - ad
        delta = ad - r2
        if not (q1 < delta or (q1 == delta and r1 == 0)):
            break
    m = Q.signed(q2 + 1)
    if d < 0:
        m = Q.signed(-m)

    if d > 0 and m < 0:
        corr = 1
    elif d < 0 and m > 0:
        corr = -1
    else:
        corr = 0
    return m, p - 64, corr


class Ranges:
    """The interval of each temp, and the conditions known in each block."""

    def __init__(self, f: Q.Function, d: DomInfo | None = None) -> None:
        self.f = f
        self.d = d or dominators(f)
        self.iv: dict[int, Interval] = {}
        self.ors: set[int] = set()              # x or c, c ≠ 0: never 0

        # One walk in reverse postorder: a φ is known only if all its arguments are already.
        for b in self.d.rpo:
            blk = f.blocks[b]
            for p in blk.phis:
                parts = [self.of(a) for a in p.args.values()]
                if parts and all(r is not None for r in parts):
                    self.iv[p.dst] = (min(r[0] for r in parts if r is not None),
                                      max(r[1] for r in parts if r is not None))
            for q in blk.body:
                if isinstance(q, Q.Bin) and q.op == Op.OR and any(isinstance(o, Imm) and o.value for o in (q.a, q.b)):
                    self.ors.add(q.dst)
                r = self.transfer(q)
                if r is not None:
                    self.iv[Q.defs(q)[0]] = r

    def of(self, o: Operand) -> Interval | None:
        """The interval of an operand, wherever it is used; None if unknown."""
        if isinstance(o, Imm):
            return (o.value, o.value)
        return self.iv.get(o)

    def transfer(self, q: Q.Quad) -> Interval | None:
        """The interval of the value q defines, from those of its operands."""
        match q:
            case Q.Copy(src=s):
                return self.of(s)
            case Q.Load(width=1):
                return (0, 255)
            case Q.Bin(op=op, a=a, b=b):
                if op in Q.RELS:
                    return (0, 1)
                return self.binop(op, self.of(a), self.of(b))
        return None

    def binop(self, op: Op, x: Interval | None, y: Interval | None) -> Interval | None:
        """The interval of x op y."""
        if op in (Op.ADD, Op.SUB, Op.MUL):
            if x is None or y is None:
                return None
            if op == Op.ADD:
                return _fits(x[0] + y[0], x[1] + y[1])
            if op == Op.SUB:
                return _fits(x[0] - y[1], x[1] - y[0])
            corners = [x[0] * y[0], x[0] * y[1], x[1] * y[0], x[1] * y[1]]
            return _fits(min(corners), max(corners))
        if op == Op.AND:
            his = [r[1] for r in (x, y) if r is not None and r[0] >= 0]
            return (0, min(his)) if his else None
        if op in (Op.OR, Op.XOR):
            if x is not None and y is not None and x[0] >= 0 and y[0] >= 0:
                return (0, (1 << max(x[1], y[1]).bit_length()) - 1)
            return None

        # The remaining operators are understood only with a constant on the right.
        if y is None or y[0] != y[1]:
            return None
        c = y[0]
        if op == Op.SHR and c & 63:
            k = c & 63
            if x is not None and x[0] >= 0:
                return (x[0] >> k, x[1] >> k)
            return (0, (1 << (64 - k)) - 1)
        if op == Op.SAR:
            k = c & 63
            lo, hi = x if x is not None else (LO, HI)
            return (lo >> k, hi >> k)
        if op == Op.DIV and c > 0:
            lo, hi = x if x is not None else (LO, HI)
            return (_trunc_div(lo, c), _trunc_div(hi, c))
        if op == Op.REM and c != 0 and c != LO:
            m = abs(c) - 1
            if x is not None and x[0] >= 0:
                return (0, min(m, x[1]))
            if x is not None and x[1] <= 0:
                return (max(-m, x[0]), 0)
            return (-m, m)
        return None

    # What the branches that lead to a block say about the values there.

    def conditions(self, block: int) -> list[tuple[Op, Operand, Operand]]:
        """The conditions that hold in ``block``: one for each block on its way up
        the dominator tree that is entered only by one side of a branch."""
        out: list[tuple[Op, Operand, Operand]] = []
        b = block
        while True:
            ps = self.d.preds[b]
            if len(ps) == 1:
                t = self.f.blocks[ps[0]].term
                if isinstance(t, Q.Branch) and t.then != t.else_:
                    out.append((t.rel, t.a, t.b) if b == t.then else (Q.NEGATE[t.rel], t.a, t.b))
            if b == self.d.entry:
                return out
            b = self.d.idom[b]

    def facts(self, x: int, block: int) -> list[tuple[Op, int]]:
        """``x rel c`` for every condition on x and a constant that holds in ``block``."""
        out: list[tuple[Op, int]] = []
        for rel, a, b in self.conditions(block):
            if a == x and isinstance(b, Imm):
                out.append((rel, b.value))
            elif b == x and isinstance(a, Imm):
                out.append((Q.SWAP[rel], a.value))
        return out

    def at(self, o: Operand, block: int) -> Interval | None:
        """o's interval in ``block``, narrowed by the conditions that hold there."""
        if isinstance(o, Imm):
            return (o.value, o.value)
        lo, hi = self.iv.get(o, (LO, HI))
        for rel, c in self.facts(o, block):
            match rel:
                case Op.EQ:
                    lo, hi = max(lo, c), min(hi, c)
                case Op.NE:
                    if lo == c and lo < HI:
                        lo += 1
                    if hi == c and hi > LO:
                        hi -= 1
                case Op.LT if c > LO:
                    hi = min(hi, c - 1)
                case Op.LE:
                    hi = min(hi, c)
                case Op.GT if c < HI:
                    lo = max(lo, c + 1)
                case Op.GE:
                    lo = max(lo, c)
                case Op.LTU if c > 0:
                    lo, hi = max(lo, 0), min(hi, c - 1)
                case Op.LEU if c >= 0:
                    lo, hi = max(lo, 0), min(hi, c)
        if (lo, hi) == (LO, HI):
            return None
        return (lo, hi)

    def nonneg(self, o: Operand, block: int) -> bool:
        """Is o ≥ 0 in this block?"""
        r = self.at(o, block)
        return r is not None and r[0] >= 0

    def nonzero(self, o: Operand, block: int) -> bool:
        """Is o ≠ 0 in this block?"""
        if isinstance(o, Imm):
            return o.value != 0
        if o in self.ors or (Op.NE, 0) in self.facts(o, block):
            return True
        r = self.at(o, block)
        return r is not None and (r[0] > 0 or r[1] < 0)


# The two passes.

def real_reciprocal(v: int) -> int | None:
    """The bits of 1/c when c (bits v) is ±2^k and 1/c is a double: else None."""
    c = Q.to_real(v)
    if not math.isfinite(c) or c == 0 or abs(math.frexp(c)[0]) != 0.5:
        return None
    r = 1.0 / c
    return Q.real_bits(r) if math.isfinite(r) and r * c == 1.0 else None


def divconst(f: Q.Function) -> bool:
    """I: multiplication, division and remainder by a power of two."""
    rg: Ranges | None = None
    changed = False
    for blk in f.blocks.values():
        for k, q in enumerate(blk.body):
            if isinstance(q, Q.Bin) and q.op == Op.FDIV and isinstance(q.b, Imm):
                r = real_reciprocal(q.b.value)
                if r is not None:
                    blk.body[k] = Q.Bin(q.dst, Op.FMUL, q.a, Imm(r))
                    changed = True
    tested = _tested_against_zero(f)
    for b in list(f.blocks):
        blk = f.blocks[b]
        if not any(_candidate(q) for q in blk.body):
            continue
        if rg is None:
            rg = Ranges(f)
        if b not in rg.d.pre:
            continue                            # unreachable
        body: list[Q.Quad] = []
        for q in blk.body:
            c = _candidate(q)
            if c is None:
                body.append(q)
                continue
            assert isinstance(q, Q.Bin)
            changed = True
            k, x = c
            if q.op == Op.MUL:
                body.append(Q.Bin(q.dst, Op.SHL, x, Imm(k)))
            elif q.op == Op.REM and q.dst in tested:     # x mod c = 0 just when the low k bits are
                body.append(Q.Bin(q.dst, Op.AND, x, Imm((1 << k) - 1)))
            elif rg.nonneg(x, b):
                if q.op == Op.DIV:
                    body.append(Q.Bin(q.dst, Op.SAR, x, Imm(k)))
                else:
                    body.append(Q.Bin(q.dst, Op.AND, x, Imm((1 << k) - 1)))
            else:
                body += _signed_div_rem(f, q, k, x)
        blk.body = body
    return changed


def _signed_div_rem(f: Q.Function, q: Q.Bin, k: int, x: int) -> list[Q.Quad]:
    """x div 2^k or x mod 2^k for an x that may be negative: add the bias
    2^k - 1 to a negative x, so that the shift rounds toward zero."""
    out: list[Q.Quad] = []
    bias = f.new_temp()
    if k == 1:
        out.append(Q.Bin(bias, Op.SHR, x, Imm(63)))
    else:
        sign = f.new_temp()
        out.append(Q.Bin(sign, Op.SAR, x, Imm(63)))
        out.append(Q.Bin(bias, Op.SHR, sign, Imm(64 - k)))
    t = f.new_temp()
    out.append(Q.Bin(t, Op.ADD, x, bias))

    if q.op == Op.DIV:
        out.append(Q.Bin(q.dst, Op.SAR, t, Imm(k)))
    else:
        u = f.new_temp()
        out.append(Q.Bin(u, Op.AND, t, Imm(-(1 << k))))
        out.append(Q.Bin(q.dst, Op.SUB, x, u))
    return out


def _tested_against_zero(f: Q.Function) -> set[int]:
    """The temps whose every use compares them with 0 for (in)equality."""
    ok: set[int] = set()
    bad: set[int] = set()
    for blk in f.blocks.values():
        for q in [*blk.phis, *blk.body, blk.term]:
            pair: tuple[Operand, Operand] | None = None
            if isinstance(q, Q.Bin) and q.op in (Op.EQ, Op.NE):
                pair = (q.a, q.b)
            elif isinstance(q, Q.Branch) and q.rel in (Op.EQ, Op.NE):
                pair = (q.a, q.b)
            if pair is not None:
                a, b = pair
                if isinstance(a, int) and b == Imm(0):
                    ok.add(a)
                    continue
                if isinstance(b, int) and a == Imm(0):
                    ok.add(b)
                    continue
            bad.update(Q.uses(q))
    return ok - bad


def _candidate(q: Q.Quad) -> tuple[int, int] | None:
    """(k, x) for ``x * 2^k``, ``2^k * x``, ``x div 2^k`` and ``x mod 2^k``."""
    if not (isinstance(q, Q.Bin) and q.op in (Op.MUL, Op.DIV, Op.REM)):
        return None
    if isinstance(q.a, int) and isinstance(q.b, Imm):
        x, c = q.a, q.b.value
    elif q.op == Op.MUL and isinstance(q.a, Imm) and isinstance(q.b, int):
        x, c = q.b, q.a.value
    else:
        return None
    k = power_of_two(c)
    return None if k is None else (k, x)


def divchecks(f: Q.Function) -> bool:
    """J: division-by-zero checks whose divisor cannot be zero."""
    rg: Ranges | None = None
    changed = False
    for b in list(f.blocks):
        blk = f.blocks[b]
        if not any(_zero_check(q) for q in blk.body):
            continue
        if rg is None:
            rg = Ranges(f)
        if b not in rg.d.pre:
            continue
        keep = [q for q in blk.body if not (isinstance(q, Q.Check) and _zero_check(q) and rg.nonzero(q.a, b))]
        if len(keep) != len(blk.body):
            changed = True
            blk.body = keep
    return changed


def _zero_check(q: Q.Quad) -> bool:
    """Is q a division-by-zero check, check200 x ≠ 0?"""
    return isinstance(q, Q.Check) and q.code == 200 and q.rel == Op.NE and q.b == Imm(0)
