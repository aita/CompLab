"""Partial redundancy elimination by lazy code motion (doc/24-pre.md).

Entry point: ``pre``; pipeline.py runs it in the scalar passes, after the
value numberings. Advanced: -O only. Textbook: Knoop, Rüthing and Steffen,
"Lazy Code Motion" (PLDI 1992) and "Optimal Code Motion" (TOPLAS 1994), in
the edge-based form of Drechsler and Stadel (1993) that Cooper and Torczon,
Engineering a Compiler, §10.3 teach; Muchnick, ch. 13.3.

An expression is *partially redundant* at a point when it was computed on
some paths to the point but not on all. Lazy code motion inserts it on the
edges where it is missing, so that the computation at the point becomes
fully redundant and goes, and it places each insertion as late as it can, so
that no value lives longer than it must. Four data-flow problems over
bit vectors, one bit per expression:

* availability (forwards, ∩): computed on every path from the entry;
* anticipability (backwards, ∩): computed on every path from here on,
  before its operands change;
* Earliest(i, j) on each edge: anticipated at j, not available at the end
  of i, and either killed in i or not anticipated at its end;
* Later (forwards, ∩): how far down an insertion can be delayed.

Insert(i, j) = Later(i, j) − LaterIn(j) and Delete(k) = UE(k) − LaterIn(k).

**Expressions in SSA.** Keys are lexical, ``(op, a, b)``, but the operands
are SSA temps, so one key is one value wherever its operands are defined:
an expression is killed only in the block that defines one of its operands
(by a φ or a quad). Inserting a computation of ``a + b`` gives a new temp,
and the value then has several definitions, the original ones that stay
and the inserted ones; a deleted computation reads it through a φ at the
joins where they meet (pruned by liveness, named along the dominator tree,
as in SSA construction). One round moves one level of a chain: ``(a + b) *
c`` names the temp of ``a + b``, which moves in the next round of the
scalar fixpoint.

**What may move.** ``Bin`` is pure and total (division by zero is a
``Check``; doc/06-loops.md §4): computing one where it was not computed
before is wasted work, never a wrong result. ``Check`` traps, so a check
moves only to where it is anticipated, never above a call (which may write
output or stop) or another check (whose error would come first), and those
kill it too. Addresses (``Addr``, ``FrameAddr``) do not move: they are
constants the allocator rematerialises, and moving one only makes it live
longer. Loads do not move (loadvn's work).

**Safety.** Anticipability is the least solution of its equations, not
the greatest as usual: an expression is anticipated only if every path
reaches a computation in a finite number of steps, so nothing is inserted
before a loop that may never end. Lazy code motion never inserts where the
expression is not anticipated, so no path computes more than before.

**Edges.** What is inserted on every edge out of a block goes at the end of
the block, once (the edge-based equations cannot say "after the φ that
kills it, before the branch"); the rest goes on a new block on its edge.
(Nothing goes into a target with one predecessor: there LaterIn equals
Later on the edge.)
"""

from __future__ import annotations

from dataclasses import dataclass

from .. import quad as Q
from ..cfg import reachable
from ..quad import Imm, Op, Operand
from ..ssa.dom import DomInfo, dominators

COMMUTATIVE = {Op.ADD, Op.MUL, Op.AND, Op.OR, Op.XOR, Op.EQ, Op.NE}

type Key = tuple[object, ...]


def key(q: Q.Quad) -> Key | None:
    """What q computes, if lazy code motion may move it; None otherwise."""
    match q:
        case Q.Bin(op=op, a=a, b=b):
            x, y = _operand(a), _operand(b)
            if op in COMMUTATIVE and y < x:
                x, y = y, x
            return ("bin", op.value, x, y)
        case Q.Check(code=c, rel=r, a=a, b=b):
            return ("check", c, r.value, _operand(a), _operand(b))
    return None


def _operand(o: Operand) -> tuple[int, int]:
    """An operand in a key: an immediate is kept apart from a temp of the same number."""
    return (1, o.value) if isinstance(o, Imm) else (0, o)


@dataclass(slots=True)
class Exprs:
    """The expressions of a routine, numbered in the order they first appear."""
    index: dict[Key, int]
    first: list[Q.Quad]         # each one's first computation: what an insertion copies
    checks: int                 # the bits of the checks
    users: dict[Q.Temp, int]    # the bits of the expressions each temp is an operand of


def expressions(f: Q.Function, rpo: list[int]) -> Exprs:
    """Every expression the reachable blocks compute."""
    e = Exprs({}, [], 0, {})
    for b in rpo:
        for q in f.blocks[b].body:
            k = key(q)
            if k is None or k in e.index:
                continue
            n = len(e.first)
            e.index[k] = n
            e.first.append(q)
            if isinstance(q, Q.Check):
                e.checks |= 1 << n
            for t in Q.uses(q):
                e.users[t] = e.users.get(t, 0) | 1 << n
    return e


@dataclass(slots=True)
class Local:
    """What one block does to each expression (a bit vector each)."""
    ue: int = 0       # computed before anything kills it: upwards exposed
    de: int = 0       # computed after the last thing that kills it: downwards exposed
    kill: int = 0     # an operand defined, or (for a check) a call or another check


def local(blk: Q.Block, e: Exprs) -> Local:
    """The local sets of one block."""
    out = Local()
    for p in blk.phis:
        out.kill |= e.users.get(p.dst, 0)
    for q in blk.body:
        k = key(q)
        bit = 0 if k is None else 1 << e.index[k]
        out.ue |= bit & ~out.kill
        out.de |= bit
        kills = 0
        for t in Q.defs(q):
            kills |= e.users.get(t, 0)
        if isinstance(q, Q.Call):
            kills |= e.checks
        elif isinstance(q, Q.Check):
            kills |= e.checks & ~bit
        out.kill |= kills
        out.de &= ~kills
    return out


@dataclass(slots=True)
class Motion:
    """The solution: what to insert on each edge and to delete in each block."""
    insert: dict[tuple[int, int], int]
    delete: dict[int, int]


def lazy_code_motion(rpo: list[int], succs: dict[int, list[int]], preds: dict[int, list[int]],
                     loc: dict[int, Local], every: int) -> Motion:
    """The four data-flow problems, then Insert and Delete."""
    entry = rpo[0]

    # Availability: the greatest solution, from "everything" down.
    avail_out = {b: every for b in rpo}
    avail_out[entry] = loc[entry].de
    changed = True
    while changed:
        changed = False
        for b in rpo[1:]:
            into = every
            for p in preds[b]:
                into &= avail_out[p]
            new = loc[b].de | into & ~loc[b].kill
            if new != avail_out[b]:
                avail_out[b], changed = new, True

    # Anticipability: the least solution, from nothing up (see Safety above).
    ant_in = {b: 0 for b in rpo}
    ant_out = {b: 0 for b in rpo}
    changed = True
    while changed:
        changed = False
        for b in reversed(rpo):
            out = every if succs[b] else 0
            for s in succs[b]:
                out &= ant_in[s]
            new = loc[b].ue | out & ~loc[b].kill
            ant_out[b] = out
            if new != ant_in[b]:
                ant_in[b], changed = new, True

    def earliest(i: int, j: int) -> int:
        return ant_in[j] & ~avail_out[i] & (loc[i].kill | ~ant_out[i])

    # Later: the greatest solution; the entry is entered on an edge from
    # outside, where everything it anticipates is earliest.
    later_in = {b: every for b in rpo}
    later_in[entry] = ant_in[entry]

    def later(i: int, j: int) -> int:
        return earliest(i, j) | later_in[i] & ~loc[i].ue

    changed = True
    while changed:
        changed = False
        for b in rpo[1:]:
            new = every
            for p in preds[b]:
                new &= later(p, b)
            if new != later_in[b]:
                later_in[b], changed = new, True

    insert = {(i, j): later(i, j) & ~later_in[j] for i in rpo for j in succs[i]}
    delete = {b: loc[b].ue & ~later_in[b] for b in rpo}
    return Motion({e: s for e, s in insert.items() if s}, {b: s for b, s in delete.items() if s})


def bits(s: int) -> list[int]:
    """The members of a bit vector, in increasing order."""
    out = []
    n = 0
    while s:
        if s & 1:
            out.append(n)
        s >>= 1
        n += 1
    return out


def pre(f: Q.Function) -> bool:
    """Partial redundancy elimination; returns whether anything moved."""
    rpo = reachable(f)
    preds = Q.predecessors(f)
    if preds[f.entry] or len(rpo) != len(f.blocks):
        return False        # an entry that is a join, or blocks no one reaches: leave it
    e = expressions(f, rpo)
    if not e.first:
        return False
    succs = {b: Q.successors(f.blocks[b].term) for b in rpo}
    loc = {b: local(f.blocks[b], e) for b in rpo}
    m = lazy_code_motion(rpo, succs, preds, loc, (1 << len(e.first)) - 1)
    if not m.insert and not m.delete:
        return False

    ends = place(f, rpo, m.insert)
    values = ~e.checks & (sum_bits(m.delete) | sum_bits(ends))
    defs = {b: (_computed(f.blocks[b], e) & ~m.delete.get(b, 0) | ends.get(b, 0)) & values for b in f.blocks}
    rewrite(f, e, ends, m.delete, defs, values)
    return True


def sum_bits(sets: dict[int, int]) -> int:
    """The union of the bit vectors in ``sets``."""
    out = 0
    for s in sets.values():
        out |= s
    return out


def _computed(blk: Q.Block, e: Exprs) -> int:
    """The expressions a block computes."""
    out = 0
    for q in blk.body:
        k = key(q)
        if k is not None and k in e.index:
            out |= 1 << e.index[k]
    return out


def place(f: Q.Function, rpo: list[int], insert: dict[tuple[int, int], int]) -> dict[int, int]:
    """Where the insertions go: what goes on every edge out of a block goes at
    its end, once, and the rest on a new block on its edge. Splits the
    edges; returns what goes at the end of each block."""
    ends: dict[int, int] = {}
    for i in rpo:
        out = Q.successors(f.blocks[i].term)
        common = -1
        for j in out:
            common &= insert.get((i, j), 0)
        if common > 0:
            ends[i] = common
        for j in out:
            rest = insert.get((i, j), 0) & ~common
            if rest:
                ends[split(f, i, j)] = rest
    return ends


def split(f: Q.Function, i: int, j: int) -> int:
    """A new block on the edge i -> j; j's φs name it in i's place."""
    m = f.new_block()
    m.term = Q.Jump(j)
    t = f.blocks[i].term
    assert isinstance(t, Q.Branch)
    if t.then == j:
        t.then = m.id
    if t.else_ == j:
        t.else_ = m.id
    for p in f.blocks[j].phis:
        p.args[m.id] = p.args.pop(i)
    return m.id


def rewrite(f: Q.Function, e: Exprs, ends: dict[int, int], delete: dict[int, int],
            defs: dict[int, int], values: int) -> None:
    """Insert, delete, and join with φs the values that a deleted computation reads."""
    made: dict[tuple[int, int], int] = {}          # (block, expression) -> the temp inserted there
    for b, s in ends.items():
        blk = f.blocks[b]
        for n in bits(s):
            q = _copy(e.first[n], f)
            blk.body.append(q)
            if values >> n & 1:
                made[(b, n)] = Q.defs(q)[0]

    d = dominators(f)
    phis = place_phis(f, d, defs, delete, values)
    v = Values(f, d, e, made, phis, delete, values)
    for b in d.rpo:
        for n in bits(values):
            if (b, n) in phis:
                f.blocks[b].phis.append(Q.Phi(phis[(b, n)], {p: v.at_end(p, n) for p in d.preds[b]}))
    for b, gone in delete.items():
        blk = f.blocks[b]
        body: list[Q.Quad] = []
        for q in blk.body:
            k = key(q)
            n = -1 if k is None else e.index[k]
            if n >= 0 and gone >> n & 1:
                gone &= ~(1 << n)
                if not isinstance(q, Q.Check):
                    body.append(Q.Copy(Q.defs(q)[0], v.at_start(b, n)))
                continue
            body.append(q)
        blk.body = body


def _copy(q: Q.Quad, f: Q.Function) -> Q.Quad:
    """Another computation of what q computes, into a new temp."""
    match q:
        case Q.Bin(op=op, a=a, b=b):
            return Q.Bin(f.new_temp(), op, a, b)
        case Q.Check(code=c, rel=r, a=a, b=b):
            return Q.Check(c, r, a, b)
    raise AssertionError(q)


def place_phis(f: Q.Function, d: DomInfo, defs: dict[int, int], delete: dict[int, int],
               values: int) -> dict[tuple[int, int], int]:
    """A new temp for each φ the values need: at the iterated dominance
    frontier of their definitions, where the value is live (pruned SSA)."""
    live = live_in(f, d, defs, delete)
    wanted: set[tuple[int, int]] = set()
    for n in bits(values):
        work = [b for b in d.rpo if defs.get(b, 0) >> n & 1]
        seen = set(work)
        while work:
            for y in d.frontier[work.pop()]:
                if (y, n) not in wanted:
                    wanted.add((y, n))
                    if y not in seen:
                        seen.add(y)
                        work.append(y)
    phis: dict[tuple[int, int], int] = {}
    for b in d.rpo:
        for n in bits(values):
            if (b, n) in wanted and live[b] >> n & 1:
                phis[(b, n)] = f.new_temp()
    return phis


def live_in(f: Q.Function, d: DomInfo, defs: dict[int, int], delete: dict[int, int]) -> dict[int, int]:
    """Where each value is live on entry: a deleted computation reads it,
    and a block that defines it ends its life backwards."""
    live = {b: 0 for b in d.rpo}
    changed = True
    while changed:
        changed = False
        for b in reversed(d.rpo):
            out = 0
            for s in Q.successors(f.blocks[b].term):
                out |= live[s]
            new = delete.get(b, 0) | out & ~defs.get(b, 0)
            if new != live[b]:
                live[b], changed = new, True
    return live


class Values:
    """Which temp holds a value at the start and at the end of each block:
    its φ there, or what was computed or inserted in the block, or else what
    the immediate dominator holds (SSA renaming, asked block by block)."""

    def __init__(self, f: Q.Function, d: DomInfo, e: Exprs, made: dict[tuple[int, int], int],
                 phis: dict[tuple[int, int], int], delete: dict[int, int], values: int) -> None:
        self.idom = d.idom
        self.phis = phis
        self.end = dict(made)
        for b in d.rpo:
            gone = delete.get(b, 0)
            for q in f.blocks[b].body:
                k = key(q)
                if k is None or k not in e.index:
                    continue
                n = e.index[k]
                if values >> n & 1 and (b, n) not in self.end and not gone >> n & 1:
                    self.end[(b, n)] = Q.defs(q)[0]
                gone &= ~(1 << n)

    def at_start(self, b: int, n: int) -> int:
        """The temp that holds expression n where block b starts."""
        while (b, n) not in self.phis:
            b = self.idom[b]
            if (b, n) in self.end:
                return self.end[(b, n)]
            assert self.idom[b] != b, "a value used where no definition reaches"
        return self.phis[(b, n)]

    def at_end(self, b: int, n: int) -> int:
        """The temp that holds expression n where block b ends."""
        return self.end[(b, n)] if (b, n) in self.end else self.at_start(b, n)
