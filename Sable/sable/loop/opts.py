"""Loop optimisations on SSA: invariant code motion, range-check elimination
and strength reduction of induction variables (doc/06-loops.md).

Entry points, in the order pipeline.py runs them: ``licm``, ``checkelim``,
``strength_reduce`` (the textbook core, doc/06-loops.md) and ``ivpointers``
(advanced: induction-variable pointers and linear-function test
replacement, doc/21-backopt.md). Textbook: Appel, Modern Compiler
Implementation, ch. 18 (loop-invariant hoisting, induction variables,
strength reduction, array-bounds checks); Allen, Cocke and Kennedy,
"Reduction of Operator Strength" (1981).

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

**Pointers** (doc/21-backopt.md). ``x = p + inv``, where ``p`` is an
induction variable with step ``c`` and ``inv`` is invariant, becomes an
induction variable of its own, ``q = φ(pre: p₀ + inv, latch: q + c)``, if the
block of ``x`` runs on every iteration (it dominates the latch). If every
reader of ``x`` is a load or store at one offset ``o`` from it, ``o`` moves
into the start and the accesses get offset 0. An ``x`` made this way counts
as an induction variable for the next sum, so ``b + 2400·k + 8·j`` becomes one
pointer that steps by 8.

**Linear-function test replacement.** ``if i = n`` (or ``≠``) on a basic
induction variable with step ±1 that nothing else reads but its increment,
with ``n`` invariant, becomes ``if q = q₀ + (n − i₀)·(±c)`` on such a pointer
``q``; then ``i`` and its increment die. In iteration k (from 0), ``i`` is
``i₀ ± k`` and ``q`` is ``q₀ + k·c``, mod 2⁶⁴, so the old test holds when
k ≡ K and the new one when k·c ≡ K·c, where K = (n − i₀)·(±1) mod 2⁶⁴. If
K·|c| < 2⁶⁴, no k < K satisfies the second (0 < (K − k)·|c| < 2⁶⁴), and
the two tests first hold in the same iteration. Otherwise the new test
may hold early, at K mod 2⁶⁴/gcd(c, 2⁶⁴), and a loop that leaves another
way first (``Break``, a second test, a trap) is cut short: ``for i := 0 to
2305843009213693955`` with a ``Break`` after 7 iterations stopped after 4
with ``c = 8``. So the test is replaced only if

* ``c`` is odd (a walk over bytes): k·c ≡ K·c then means k ≡ K; or
* ``n`` and ``i₀`` are constants and K·|c| < 2⁶⁴; or
* the original loop must run all K iterations and then walks the pointer
  over 2⁶⁴ bytes: the test is the loop's only exit, the loop holds no
  call, no check and no inner loop (so every iteration finishes and
  nothing stops the program), and a load or store through ``q`` runs in
  every iteration (its block dominates the latch). Then K·|c| ≥ 2⁶⁴
  would make those accesses sweep the whole address space, so some fall
  outside every variable; Sable promises nothing for such a program.

The number of iterations alone is no argument: ``|c| < 2²⁰`` still lets
2⁴⁴ iterations differ, and a loop can leave long before K.
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import NamedTuple

from .. import quad as Q
from ..quad import Imm, Op, Operand
from ..ssa.dom import DomInfo
from .forest import Loop

# Test replacement needs a pointer step below this (a cheap limit on the
# pointers tried; soundness comes from _lftr_safe, see the module docstring).
MAX_LFTR_STEP = 1 << 20


def defsite(f: Q.Function) -> dict[int, tuple[int, Q.Quad]]:
    """For each temp, the block that defines it and the instruction."""
    out: dict[int, tuple[int, Q.Quad]] = {}
    for b in f.blocks.values():
        for q in [*b.phis, *b.body]:
            for t in Q.defs(q):
                out[t] = (b.id, q)
    return out


# Loop-invariant code motion.

def licm(f: Q.Function, loops: list[Loop]) -> int:
    """Loop-invariant code motion; returns how many instructions moved."""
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
            """An immediate, or a temp defined outside the loop (or hoisted already)."""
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


# Basic induction variables and their ranges.

@dataclass(slots=True)
class BasicIV:
    """A basic induction variable i = φ(pre: init, latch: i ± step), and its range if known."""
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
    """The basic induction variables of loop l (one latch only), with their bounds."""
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


# Range-check elimination.

def checkelim(f: Q.Function, loops: list[Loop], d: DomInfo) -> int:
    """Range-check elimination; returns how many checks were removed."""
    removed = 0
    for l in loops:
        ivs = {iv.phi.dst: iv for iv in basic_ivs(f, l, d) if iv.whole is not None}
        if not ivs:
            continue
        where = defsite(f)

        def rng(o: Operand, b: int) -> tuple[int, int] | None:
            """The range of o in block b: of an induction variable, or of one plus or minus a constant."""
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


# Strength reduction.

def strength_reduce(f: Q.Function, loops: list[Loop], d: DomInfo) -> int:
    """Strength reduction of i × c and i shl k; returns how many."""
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
                    c = Q.signed(1 << (q.b.value & 63))     # 2^63 is an Integer too: -2^63
                else:
                    continue

                # p starts at init × c and steps by c × step.
                iv = ivs[q.a]
                start: Operand
                if isinstance(iv.init, Imm):
                    start = Imm(Q.signed(iv.init.value * c))
                else:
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


# Induction-variable pointers and test replacement (advanced: doc/21-backopt.md).

class IVStep(NamedTuple):
    """An induction variable as the pointer passes see it: its start, its step,
    the temp of its increment and the block of the increment."""
    init: Operand
    step: int
    inc: int
    inc_block: int


def readers(f: Q.Function, t: int) -> list[Q.Quad | Q.Term]:
    """Every instruction (φs and terminators included) that reads ``t``."""
    out: list[Q.Quad | Q.Term] = []
    for b in f.blocks.values():
        for q in [*b.phis, *b.body, b.term]:
            if t in Q.uses(q):
                out.append(q)
    return out


def ivpointers(f: Q.Function, loops: list[Loop], d: DomInfo) -> tuple[int, int]:
    """Addresses that move with an induction variable become induction
    variables themselves, and a loop's exit test moves onto one of them.

    Returns (pointers made, tests replaced). See the module docstring.
    """
    made = tests = 0
    copies: dict[int, int] = {}
    for blk in f.blocks.values():
        for q in blk.body:
            if isinstance(q, Q.Copy) and isinstance(q.src, int):
                copies[q.dst] = q.src

    for l in loops:                                   # innermost first
        basics = basic_ivs(f, l, d)
        if not basics:
            continue
        inside: set[int] = set()                      # the temps defined in the loop
        for b in l.blocks:
            blk = f.blocks[b]
            for q in [*blk.phis, *blk.body]:
                inside.update(Q.defs(q))
        ivs: dict[int, IVStep] = {iv.phi.dst: IVStep(iv.init, iv.step, iv.inc, iv.inc_block) for iv in basics}

        made_here = _make_pointers(f, l, d, copies, inside, ivs)
        made += len(made_here)

        # the pointers something still reads, besides a longer sum
        useful = [p for p, x in made_here if readers(f, x) and 0 < abs(ivs[p].step) < MAX_LFTR_STEP]
        if useful:
            ptr = useful[0]
            x = next(x for p, x in made_here if p == ptr)
            tests += _replace_tests(f, l, d, basics, inside, ivs, ptr, x)
    return made, tests


def _make_pointers(f: Q.Function, l: Loop, d: DomInfo, copies: dict[int, int], inside: set[int],
                   ivs: dict[int, IVStep]) -> list[tuple[int, int]]:
    """Turn each x = p + inv in loop l into an induction variable of its own;
    returns (pointer, x) for each. A new pointer goes into ivs and inside."""
    assert l.preheader is not None
    latch, header = l.latches[0], f.blocks[l.header]

    def root(t: int) -> int:
        """The temp at the start of t's chain of copies."""
        while t in copies:
            t = copies[t]
        return t

    alias: dict[int, int] = {}                    # x -> the pointer that replaced it
    made_here: list[tuple[int, int]] = []         # (pointer, x)
    for b in sorted(l.blocks):
        if not d.dominates(b, latch):
            continue
        blk = f.blocks[b]
        k = 0
        while k < len(blk.body):
            q = blk.body[k]
            k += 1
            if not (isinstance(q, Q.Bin) and q.op == Op.ADD
                    and isinstance(q.a, int) and isinstance(q.b, int)):
                continue
            a, c = root(q.a), root(q.b)
            a, c = alias.get(a, a), alias.get(c, c)
            if a in ivs and c not in inside:
                p, inv = a, c
            elif c in ivs and a not in inside:
                p, inv = c, a
            else:
                continue

            init, step, inc, ib = ivs[p]
            start = _pointer_start(f, l, q.dst, inv, init)
            ptr, nxt = f.new_temp(), f.new_temp()
            header.phis.append(Q.Phi(ptr, {l.preheader: start, latch: nxt}))
            blk.body[k - 1] = Q.Copy(q.dst, ptr)
            ibb = f.blocks[ib]
            at = next(j for j, x in enumerate(ibb.body) if inc in Q.defs(x))
            ibb.body.insert(at + 1, Q.Bin(nxt, Op.ADD, ptr, Imm(Q.signed(step))))
            if ib == b and at + 1 < k:
                k += 1
            inside.update((ptr, nxt))
            ivs[ptr] = IVStep(start, step, nxt, ib)
            alias[q.dst] = ptr
            made_here.append((ptr, q.dst))
    return made_here


def _pointer_start(f: Q.Function, l: Loop, x: int, inv: Operand, init: Operand) -> Operand:
    """The start of the pointer that replaces x = p + inv, computed in the
    preheader: inv + p's start. If every reader of x is a load or store
    through it at one offset o (not 0), o moves into the start and the
    accesses get offset 0."""
    assert l.preheader is not None
    pre = f.blocks[l.preheader]
    us = readers(f, x)
    offs = {u.off for u in us if isinstance(u, (Q.Load, Q.Store)) and u.base == x}
    fold = (len(offs) == 1 and 0 not in offs and all(
        isinstance(u, (Q.Load, Q.Store)) and u.base == x
        and not (isinstance(u, Q.Store) and u.src == x) for u in us))

    start: Operand
    if init == Imm(0):
        start = inv
    else:
        start = f.new_temp()
        pre.body.append(Q.Bin(start, Op.ADD, inv, init))
    if fold:
        o = next(iter(offs))
        moved = f.new_temp()
        pre.body.append(Q.Bin(moved, Op.ADD, start, Imm(o)))
        start = moved
        for u in us:
            assert isinstance(u, (Q.Load, Q.Store))
            u.off = 0
    return start


def _replace_tests(f: Q.Function, l: Loop, d: DomInfo, basics: list[BasicIV], inside: set[int],
                   ivs: dict[int, IVStep], ptr: int, x: int) -> int:
    """Linear-function test replacement onto pointer ptr (which replaced x);
    returns how many tests."""
    assert l.preheader is not None
    pre = f.blocks[l.preheader]
    tests = 0
    for iv in basics:
        i = iv.phi.dst
        if abs(iv.step) != 1:
            continue
        us = readers(f, i)
        br = next((u for u in us if isinstance(u, Q.Branch)), None)
        other = [u for u in us if u is not br]
        if br is None or len(us) != 2 or not (isinstance(other[0], Q.Bin) and other[0].dst == iv.inc):
            continue
        if len(readers(f, iv.inc)) != 1 or readers(f, iv.inc)[0] is not iv.phi:
            continue
        if not any(br is f.blocks[b].term for b in l.blocks):
            continue
        if br.rel not in (Op.EQ, Op.NE) or (br.a == i) == (br.b == i):
            continue
        n = br.b if br.a == i else br.a
        if isinstance(n, int) and n in inside:
            continue
        if not _lftr_safe(f, l, d, br, iv, n, ptr, ivs[ptr].step, x):
            continue

        # The test becomes ptr = start + (n - init) × c × step.
        start, c = ivs[ptr].init, ivs[ptr].step
        delta: Operand = n
        if iv.init != Imm(0):
            delta = f.new_temp()
            pre.body.append(Q.Bin(delta, Op.SUB, n, iv.init))
        scaled = delta
        if Q.signed(c * iv.step) != 1:
            scaled = f.new_temp()
            pre.body.append(Q.Bin(scaled, Op.MUL, delta, Imm(Q.signed(c * iv.step))))
        end = f.new_temp()
        pre.body.append(Q.Bin(end, Op.ADD, start, scaled))
        br.a, br.b = ptr, end
        tests += 1
    return tests


def _lftr_safe(f: Q.Function, l: Loop, d: DomInfo, br: Q.Branch, iv: BasicIV, n: Operand,
               ptr: int, c: int, x: int) -> bool:
    """Whether ``if i = n`` (br, on iv) may become a test on pointer ptr
    with step c (ptr replaced x): the two tests first hold in the same
    iteration (see the module docstring)."""
    if c % 2:
        return True
    if isinstance(n, Imm) and isinstance(iv.init, Imm):
        k = ((n.value - iv.init.value) * iv.step) & Q.MASK
        return k * abs(c) < 1 << 64
    # The pointer test may hold before i = n only in iterations the original
    # loop never runs: it must leave the loop exactly when i = n.
    on_eq, on_ne = (br.then, br.else_) if br.rel == Op.EQ else (br.else_, br.then)
    if on_eq in l.blocks or on_ne not in l.blocks or l.children:
        return False
    for b in l.blocks:
        blk = f.blocks[b]
        if isinstance(blk.term, Q.Ret) or any(isinstance(q, (Q.Call, Q.Check)) for q in blk.body):
            return False
        if blk.term is not br and any(s not in l.blocks for s in Q.successors(blk.term)):
            return False
    latch = l.latches[0]
    return any(isinstance(q, (Q.Load, Q.Store)) and q.base in (x, ptr)
               for b in l.blocks if d.dominates(b, latch) for q in f.blocks[b].body)
