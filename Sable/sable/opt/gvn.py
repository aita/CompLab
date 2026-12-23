"""Optimistic global value numbering (doc/26-gvn.md §2).

Entry point: ``gvn``; pipeline.py runs it in the scalar fixpoint in the
place of ``dvnt`` (simple.py), which it subsumes. Textbook: Simpson's RPO
algorithm (L. T. Simpson, Value-Driven Redundancy Elimination, PhD
thesis, Rice 1996; Briggs, Cooper and Simpson, "Value Numbering",
SPE 1997, §4), which finds the congruences of Alpern, Wegman and Zadeck,
"Detecting Equality of Variables in Programs" (POPL 1988; Muchnick,
§12.4, gives their partitioning algorithm).

``dvnt`` gives a φ a number of its own, so two values that go round a
loop in lock step, ``i := φ(0, i + 1)`` and ``j := φ(0, j + 1)``, stay
apart: to see i = j it would need i + 1 = j + 1 first, which needs i = j.
The way out is to be **optimistic**, as SCCP is about constants
(ch. 5 §1): assume every value equal to every other until shown otherwise.

* **Numbering.** Every temp has a value number: a temp (the *leader*,
  the first temp in reverse postorder found to have that value) or a
  constant. A temp not yet numbered is ⊤. Walk the blocks in reverse
  postorder; for each definition, make a key from its operator and the
  value numbers of its operands, and look it up in a table: found, the
  definition gets the number there; not found, it is a leader. A φ whose
  numbered arguments all have one number gets that number (the others are
  ⊤: back edges not yet seen); otherwise its key is its block and the
  numbers of its arguments. Operators on constants are folded; a copy has
  its source's number; a load or a call is a value of its own. Repeat,
  each time with an empty table, until no number changes. Numbers only
  ever split (from ⊤, each pass refines the last), so this stops.
* **Elimination.** Walk the dominator tree with a scoped table from
  value number to the temp that holds it here, as ``dvnt`` does: a
  definition whose value a dominating definition holds becomes a copy of
  it (a φ: a copy at the start of its block), one whose value is a constant
  becomes a copy of the constant. A check dominated by the same check on
  the same values goes.
"""

from __future__ import annotations

from .. import quad as Q
from ..quad import Imm, Operand
from ..ssa.dom import DomInfo, dominators
from .simple import COMMUTATIVE

# A value number: the leader temp, or a constant.
type Value = int | Imm

# What a definition computes, in value numbers.
type Key = tuple[object, ...]


def gvn(f: Q.Function) -> bool:
    """Global value numbering, then elimination; whether anything changed."""
    d = dominators(f)
    return _eliminate(f, d, number(f, d.rpo))


def number(f: Q.Function, rpo: list[int]) -> dict[int, Value]:
    """The value number of every temp defined in a reachable block (Simpson's RPO algorithm)."""
    vn: dict[int, Value] = {t: t for t in f.params}
    if f.link is not None:
        vn[f.link] = f.link
    reached = set(rpo)
    while True:
        table: dict[Key, Value] = {}
        changed = False
        for b in rpo:
            blk = f.blocks[b]
            for p in blk.phis:
                changed |= _set(vn, p.dst, _phi_value(vn, table, b, p, reached))
            for q in blk.body:
                for t in Q.defs(q):
                    changed |= _set(vn, t, _value(vn, table, q, t))
        if not changed:
            return vn


def _set(vn: dict[int, Value], t: int, v: Value | None) -> bool:
    """Give t the number v (None: still ⊤); whether its number changed."""
    if v is None or vn.get(t) == v:
        return False
    vn[t] = v
    return True


def _of(vn: dict[int, Value], o: Operand) -> Value:
    """The number of an operand (a temp no definition numbers is its own)."""
    return vn.get(o, o) if isinstance(o, int) else o


def _k(v: Value) -> tuple[int, int]:
    """A value number as part of a key, constants kept apart from temps."""
    return (1, v.value) if isinstance(v, Imm) else (0, v)


def _phi_value(vn: dict[int, Value], table: dict[Key, Value], b: int, p: Q.Phi,
               reached: set[int]) -> Value | None:
    """A φ's number: its arguments' one number, or the number of its key; None while all are ⊤."""
    args = sorted((k, vn[a] if isinstance(a, int) and a in vn else a if isinstance(a, Imm) else None)
                  for k, a in p.args.items() if k in reached)
    known = {v for _, v in args if v is not None}
    if not known:
        return None
    if len(known) == 1:
        return next(iter(known))
    key = ("phi", b, *((k, None if v is None else _k(v)) for k, v in args))
    return table.setdefault(key, p.dst)


def _value(vn: dict[int, Value], table: dict[Key, Value], q: Q.Quad, t: int) -> Value:
    """The number of t, which q defines."""
    match q:
        case Q.Copy(src=s):
            return _of(vn, s)
        case Q.Bin(op=op, a=a, b=b):
            x, y = _of(vn, a), _of(vn, b)
            if isinstance(x, Imm) and isinstance(y, Imm):
                return Imm(Q.signed(Q.evaluate(op, x.value, y.value)))
            kx, ky = _k(x), _k(y)
            if op in COMMUTATIVE and ky < kx:
                kx, ky = ky, kx
            return table.setdefault(("bin", op, kx, ky), t)
        case Q.Addr(sym=s):
            return table.setdefault(("addr", s), t)
        case Q.FrameAddr(slot=s, base=base):
            return table.setdefault(("frame", s, None if base is None else _k(_of(vn, base))), t)
    return t                                # a load or a call: a value of its own


def _eliminate(f: Q.Function, d: DomInfo, vn: dict[int, Value]) -> bool:
    """Replace each definition whose value a dominating one holds by a copy; whether anything changed."""
    changed = False
    avail: dict[int, int] = {}              # leader -> the temp that holds its value here
    checks: set[Key] = set()                # the checks made on the way here

    stack: list[tuple[int, list[int], list[Key]] | None] = [(f.entry, [], [])]
    undo: list[tuple[list[int], list[Key]]] = []
    while stack:
        top = stack.pop()
        if top is None:                     # leaving a subtree: forget what its root added
            added, added_checks = undo.pop()
            for v in added:
                del avail[v]
            checks.difference_update(added_checks)
            continue
        b, added, added_checks = top
        changed |= _eliminate_block(f.blocks[b], vn, avail, checks, added, added_checks)
        undo.append((added, added_checks))
        stack.append(None)
        for c in reversed(d.children[b]):
            stack.append((c, [], []))
    return changed


def _eliminate_block(blk: Q.Block, vn: dict[int, Value], avail: dict[int, int], checks: set[Key],
                     added: list[int], added_checks: list[Key]) -> bool:
    """Elimination in one block; what it makes available is noted in added and added_checks."""
    changed = False

    def holder(t: int) -> Operand | None:
        """What t can be a copy of: a constant, or a dominating temp with its value."""
        v = vn.get(t, t)
        if isinstance(v, Imm):
            return v
        if v in avail:
            return avail[v]
        avail[v] = t
        added.append(v)
        return None

    phis: list[Q.Phi] = []
    copies: list[Q.Quad] = []
    for p in blk.phis:
        h = holder(p.dst)
        if h is None:
            phis.append(p)
        else:
            copies.append(Q.Copy(p.dst, h))
            changed = True

    body: list[Q.Quad] = []
    for q in blk.body:
        if isinstance(q, Q.Check):
            key: Key = ("check", q.code, q.rel, _k(_of(vn, q.a)), _k(_of(vn, q.b)))
            if key in checks:
                changed = True
                continue
            checks.add(key)
            added_checks.append(key)
        elif Q.is_pure(q):
            dst = Q.defs(q)[0]
            h = holder(dst)
            if h is not None and not (isinstance(q, Q.Copy) and q.src == h):
                q = Q.Copy(dst, h)
                changed = True
        else:
            for t in Q.defs(q):             # a load or a call: the leader of its own value
                holder(t)
        body.append(q)
    blk.phis = phis
    blk.body = copies + body
    return changed

