"""Loop optimisations on SSA: invariant code motion, range-check elimination
and strength reduction of induction variables.

**LICM.** An instruction in a loop is invariant if it is pure and each of
its operands is an immediate, is defined outside the loop, or is defined by
an invariant instruction. In SSA a definition outside the loop that reaches
a use inside dominates the header, hence the preheader, so an invariant
instruction can move to the end of the preheader as it is. Pure
instructions cannot trap (division is total in RV64), so it does not matter
that the loop might run zero times.

**Basic induction variables.** A header φ ``i = φ(pre: c₀, latch: i')`` with
``i' = i ± 1`` and a test that leaves the loop when ``i`` reaches a constant
bound — ``if i = hi`` (the ``for`` statement) or ``if i < n`` (a ``while``) —
taken before the increment. Then ``i`` stays in ``[c₀, hi]`` everywhere in
the loop (in ``[c₀, hi−1]`` after the test), provided ``c₀ ≤ hi``.

**Range-check elimination.** ``check 0 ≤u i − lo ≤u hi − lo`` inside the
loop is removed when the range of ``i − lo`` lies within it.

**Strength reduction.** ``j = i × c`` (or ``i shl k``) where ``i`` is a basic
induction variable with step ``s`` becomes a new induction variable
``p = φ(pre: c₀ × c, latch: p + c·s)``: a multiplication per iteration is
replaced by an addition.
"""

from __future__ import annotations

from dataclasses import dataclass

from .. import quad as Q
from ..quad import Imm, Op, Operand
from ..ssa.dom import DomInfo
from .forest import Loop


def defsite(f: Q.Function) -> dict[int, tuple[int, Q.Quad]]:
    out: dict[int, tuple[int, Q.Quad]] = {}
    for b in f.blocks.values():
        for q in [*b.phis, *b.body]:
            for t in Q.defs(q):
                out[t] = (b.id, q)
    return out


# --------------------------------------------------------------------- LICM

def licm(f: Q.Function, loops: list[Loop]) -> int:
    moved = 0
    for l in loops:                                   # innermost first
        assert l.preheader is not None
        pre = f.blocks[l.preheader]
        inside: set[int] = set()
        for b in l.blocks:
            blk = f.blocks[b]
            for q in [*blk.phis, *blk.body]:
                inside.update(Q.defs(q))

        def invariant(o: Operand) -> bool:
            return isinstance(o, Imm) or o not in inside

        changed = True
        while changed:
            changed = False
            for b in sorted(l.blocks):
                blk = f.blocks[b]
                keep: list[Q.Quad] = []
                for q in blk.body:
                    if isinstance(q, (Q.Bin, Q.Addr, Q.FrameAddr)) and all(invariant(o) for o in Q.operands(q)):
                        pre.body.append(q)
                        inside.discard(Q.defs(q)[0])
                        moved += 1
                        changed = True
                    else:
                        keep.append(q)
                blk.body = keep
    return moved


# ------------------------------------------------------- induction variables

@dataclass(slots=True)
class BasicIV:
    phi: Q.Phi
    init: Operand
    step: int
    inc: int                  # the temp i'
    inc_block: int
    loop: Loop
    whole: tuple[int, int] | None = None     # range everywhere in the loop
    after: tuple[int, int] | None = None     # range where the test was passed
    test_ok: int | None = None               # the block entered when the test passes


def basic_ivs(f: Q.Function, l: Loop, d: DomInfo) -> list[BasicIV]:
    if len(l.latches) != 1 or l.preheader is None:
        return []
    latch, pre = l.latches[0], l.preheader
    where = defsite(f)
    out: list[BasicIV] = []
    for phi in f.blocks[l.header].phis:
        if set(phi.args) != {pre, latch}:
            continue
        inc = phi.args[latch]
        if not isinstance(inc, int) or inc not in where:
            continue
        ib, q = where[inc]
        if not (isinstance(q, Q.Bin) and ib in l.blocks):
            continue
        step: int | None = None
        if q.op == Op.ADD and q.a == phi.dst and isinstance(q.b, Imm):
            step = q.b.value
        elif q.op == Op.ADD and q.b == phi.dst and isinstance(q.a, Imm):
            step = q.a.value
        elif q.op == Op.SUB and q.a == phi.dst and isinstance(q.b, Imm):
            step = -q.b.value
        if step is None:
            continue
        iv = BasicIV(phi, phi.args[pre], step, inc, ib, l)
        bound_iv(f, iv, d)
        out.append(iv)
    return out


def bound_iv(f: Q.Function, iv: BasicIV, d: DomInfo) -> None:
    """Find the exit test that bounds a ±1 induction variable."""
    if abs(iv.step) != 1 or not isinstance(iv.init, Imm):
        return
    c0, i = iv.init.value, iv.phi.dst
    for b in iv.loop.blocks:
        t = f.blocks[b].term
        if not isinstance(t, Q.Branch) or t.a != i or not isinstance(t.b, Imm):
            continue
        n = t.b.value
        # The successor that stays in the loop, and the relation that holds there.
        for rel, stay in ((t.rel, t.then), (Q.NEGATE[t.rel], t.else_)):
            if stay not in iv.loop.blocks or len(d.preds[stay]) != 1:
                continue
            if not d.dominates(stay, iv.inc_block):
                continue
            if iv.step == 1 and rel == Op.NE and c0 <= n:
                iv.whole, iv.after = (c0, n), (c0, n - 1)
            elif iv.step == 1 and rel == Op.LT and c0 <= n:
                iv.whole, iv.after = (c0, n), (c0, n - 1)
            elif iv.step == -1 and rel == Op.NE and c0 >= n:
                iv.whole, iv.after = (n, c0), (n + 1, c0)
            elif iv.step == -1 and rel == Op.GT and c0 >= n:
                iv.whole, iv.after = (n, c0), (n + 1, c0)
            else:
                continue
            iv.test_ok = stay
            return


def checkelim(f: Q.Function, loops: list[Loop], d: DomInfo) -> int:
    removed = 0
    for l in loops:
        ivs = {iv.phi.dst: iv for iv in basic_ivs(f, l, d) if iv.whole is not None}
        if not ivs:
            continue
        where = defsite(f)

        def rng(o: Operand, b: int) -> tuple[int, int] | None:
            if isinstance(o, Imm):
                return (o.value, o.value)
            if o in ivs:
                iv = ivs[o]
                assert iv.whole is not None and iv.after is not None and iv.test_ok is not None
                return iv.after if d.dominates(iv.test_ok, b) else iv.whole
            if o in where:
                _, q = where[o]
                if isinstance(q, Q.Bin) and q.op in (Op.ADD, Op.SUB) and isinstance(q.b, Imm):
                    r = rng(q.a, b)
                    if r is not None:
                        k = q.b.value if q.op == Op.ADD else -q.b.value
                        return (r[0] + k, r[1] + k)
                if isinstance(q, Q.Bin) and q.op == Op.SUB and isinstance(q.a, Imm):
                    r = rng(q.b, b)
                    if r is not None:
                        return (q.a.value - r[1], q.a.value - r[0])
            return None

        for b in l.blocks:
            blk = f.blocks[b]
            keep: list[Q.Quad] = []
            for q in blk.body:
                if isinstance(q, Q.Check) and q.rel == Op.LEU and isinstance(q.b, Imm):
                    r = rng(q.a, b)
                    if r is not None and 0 <= r[0] and r[1] <= q.b.value:
                        removed += 1
                        continue
                keep.append(q)
            blk.body = keep
    return removed


# --------------------------------------------------------- strength reduction

def strength_reduce(f: Q.Function, loops: list[Loop], d: DomInfo) -> int:
    count = 0
    for l in loops:
        ivs = {iv.phi.dst: iv for iv in basic_ivs(f, l, d)}
        if not ivs:
            continue
        assert l.preheader is not None
        pre = f.blocks[l.preheader]
        latch = l.latches[0]
        for b in sorted(l.blocks):
            blk = f.blocks[b]
            for k, q in enumerate(blk.body):
                if not (isinstance(q, Q.Bin) and isinstance(q.a, int) and q.a in ivs and isinstance(q.b, Imm)):
                    continue
                if q.op == Op.MUL:
                    c = q.b.value
                elif q.op == Op.SHL:
                    c = 1 << (q.b.value & 63)
                else:
                    continue
                iv = ivs[q.a]
                start = f.new_temp()
                pre.body.append(Q.Bin(start, Op.MUL, iv.init, Imm(c)))
                p, nxt = f.new_temp(), f.new_temp()
                f.blocks[l.header].phis.append(Q.Phi(p, {l.preheader: start, latch: nxt}))
                ib = f.blocks[iv.inc_block]
                at = next(j for j, x in enumerate(ib.body) if iv.inc in Q.defs(x))
                # Replace q first: if the increment comes earlier in the same block, the
                # insertion shifts q to k + 1, and replacing afterwards would hit the wrong
                # instruction (and meet q again forever).
                blk.body[k] = Q.Copy(q.dst, p)
                ib.body.insert(at + 1, Q.Bin(nxt, Op.ADD, p, Imm(Q.signed(c * iv.step))))
                count += 1
    return count
