"""Copy propagation, dominator-based value numbering, dead-code elimination
and address folding: the small SSA passes (doc/05-scalar.md).

Entry points: ``copyprop``, ``dvnt``, ``dce`` and ``addrfold``; pipeline.py
runs them to a fixpoint with SCCP (opt/sccp.py). Textbook: Appel, Modern
Compiler Implementation, ch. 19.3 (optimisations on SSA).

All four lean on the SSA property — one definition per temp, dominating
every use — which turns each into a single walk:

* **Copy propagation.** ``x := y`` means x is y everywhere, so every use of
  x becomes y. A φ whose arguments are all the same value (or the φ itself)
  is a copy too.
* **Dominator-based value numbering** (Briggs, Cooper and Simpson, 1997).
  Walk the dominator tree with a scoped hash table from ``(op, vn(a),
  vn(b))`` to the temp that first computed it. A computation found in the
  table is available on every path — its definition dominates — so it
  becomes a copy. Commutative operators sort their operands first. Checks
  are numbered too: a check dominated by the same check cannot fail.
* **Dead-code elimination.** Mark the instructions with effects (stores,
  calls, checks, terminators) and, transitively, the definitions they use;
  delete the unmarked pure instructions.
* **Address folding.** ``t := b + c`` followed by a load or store at
  ``[t + o]`` accesses ``[b + (c + o)]``, which RISC-V encodes in one
  instruction while the sum fits in 12 bits.
"""

from __future__ import annotations

from .. import quad as Q
from ..quad import Imm, Op, Operand
from ..ssa.dom import dominators

COMMUTATIVE = {Op.ADD, Op.MUL, Op.AND, Op.OR, Op.XOR, Op.EQ, Op.NE}

# A RISC-V load or store takes a 12-bit signed offset: -2048..2047.
IMM12_LIMIT = 2048


def copyprop(f: Q.Function) -> bool:
    """Copy propagation; returns whether anything changed."""
    changed = False
    kept: set[int] = set()          # copies of an immediate into a base address
    while True:
        # Each copy, and each φ of a single value, makes its destination an alias.
        alias: dict[int, Operand] = {}
        for b in f.blocks.values():
            for p in b.phis:
                vals = {a for a in p.args.values() if a != p.dst}
                if len(vals) == 1:
                    alias[p.dst] = next(iter(vals))
            for q in b.body:
                if isinstance(q, Q.Copy) and q.dst not in kept:
                    alias[q.dst] = q.src
        if not alias:
            return changed
        changed = True

        def find(o: Operand) -> Operand:
            """The value at the end of o's chain of aliases."""
            n = 0
            while isinstance(o, int) and o in alias:
                o = alias[o]
                n += 1
                if n > len(alias):
                    raise AssertionError("cycle of copies")
            return o

        def find_base(t: int) -> int:
            """Like find, but a base must stay a temp: stop at the last temp of the chain."""
            while t in alias:
                nxt = alias[t]
                if not isinstance(nxt, int):
                    break
                t = nxt
            return t

        for b in f.blocks.values():
            for q in [*b.body, b.term]:
                if isinstance(q, (Q.Load, Q.Store)):
                    q.base = find_base(q.base)
                elif isinstance(q, Q.FrameAddr) and q.base is not None:
                    q.base = find_base(q.base)
                for base in _bases(q):
                    if base in alias:            # its value is an immediate
                        kept.add(base)
        for b in f.blocks.values():
            # A φ of one immediate that is still a base becomes a copy of that immediate.
            pinned = [Q.Copy(p.dst, find(p.dst)) for p in b.phis if p.dst in kept]
            b.phis = [p for p in b.phis if p.dst not in alias]
            b.body[:0] = pinned
            b.body = [q for q in b.body if not (isinstance(q, Q.Copy) and q.dst in alias and q.dst not in kept)]
            for q in [*b.phis, *b.body, b.term]:
                Q.map_operands(q, find)


def _bases(q: Q.Quad | Q.Term) -> list[int]:
    """The base address an instruction reads, if any."""
    match q:
        case Q.Load(base=b) | Q.Store(base=b):
            return [b]
        case Q.FrameAddr(base=b) if b is not None:
            return [b]
    return []


type _Key = tuple[object, ...]


def dvnt(f: Q.Function) -> bool:
    """Dominator-based value numbering; returns whether anything changed."""
    d = dominators(f)
    changed = False
    table: dict[_Key, int] = {}       # computation -> the temp that holds it
    checks: set[_Key] = set()         # the checks that dominate this point

    # Walk the dominator tree; leaving a block removes what it added to the tables.
    stack: list[tuple[int, bool, list[_Key], list[_Key]]] = [(f.entry, False, [], [])]
    while stack:
        b, leaving, added, added_checks = stack.pop()
        if leaving:
            for k in added:
                del table[k]
            for k in added_checks:
                checks.discard(k)
            continue

        changed |= _number_block(f.blocks[b], table, checks, added, added_checks)
        stack.append((b, True, added, added_checks))
        for c in reversed(d.children[b]):
            stack.append((c, False, [], []))
    return changed


def _vn_key(q: Q.Quad) -> _Key | None:
    """What q computes, as a hashable key; None if it is not numbered."""
    match q:
        case Q.Bin(op=op, a=a, b=b):
            x, y = _k(a), _k(b)
            if op in COMMUTATIVE and repr(x) > repr(y):
                x, y = y, x
            return ("bin", op, x, y)
        case Q.Addr(sym=s):
            return ("addr", s)
        case Q.FrameAddr(slot=s, base=b):
            return ("frame", s, b)
    return None


def _number_block(blk: Q.Block, table: dict[_Key, int], checks: set[_Key],
                  added: list[_Key], added_checks: list[_Key]) -> bool:
    """Value-number one block: a computation in the table becomes a copy, a
    check already made goes; what the block adds is noted in added and
    added_checks. Returns whether anything changed."""
    changed = False
    body: list[Q.Quad] = []
    for q in blk.body:
        k = _vn_key(q)
        if k is not None:
            dst = Q.defs(q)[0]
            if k in table:
                body.append(Q.Copy(dst, table[k]))
                changed = True
                continue
            table[k] = dst
            added.append(k)
        elif isinstance(q, Q.Check):
            ck = ("check", q.code, q.rel, _k(q.a), _k(q.b))
            if ck in checks:
                changed = True
                continue
            checks.add(ck)
            added_checks.append(ck)
        body.append(q)
    blk.body = body
    return changed


def _k(o: Operand) -> object:
    """An operand as part of a key: an immediate is kept apart from a temp of the same number."""
    return ("imm", o.value) if isinstance(o, Imm) else o


def dce(f: Q.Function) -> bool:
    """Dead-code elimination; returns whether anything was removed."""
    defs: dict[int, Q.Quad] = {}
    for b in f.blocks.values():
        for q in [*b.phis, *b.body]:
            for t in Q.defs(q):
                defs[t] = q
    live: set[int] = set()
    work: list[int] = []

    def mark(q: Q.Quad | Q.Term) -> None:
        """The temps q uses are live."""
        for t in Q.uses(q):
            if t not in live:
                live.add(t)
                work.append(t)

    for b in f.blocks.values():
        for q in b.body:
            if not removable(q):
                mark(q)
        mark(b.term)
    while work:
        t = work.pop()
        q = defs.get(t)
        if q is not None:
            mark(q)

    changed = False
    for b in f.blocks.values():
        n = len(b.phis) + len(b.body)
        b.phis = [p for p in b.phis if p.dst in live]
        b.body = [q for q in b.body if not removable(q) or any(t in live for t in Q.defs(q))]
        if isinstance(b.term, Q.Branch) and b.term.then == b.term.else_:
            b.term = Q.Jump(b.term.then)
        changed |= n != len(b.phis) + len(b.body)

    # A call whose result is unused keeps the call, not the result.
    for b in f.blocks.values():
        for q in b.body:
            if isinstance(q, Q.Call) and q.dst is not None and q.dst not in live:
                q.dst = None
    return changed


def removable(q: Q.Quad) -> bool:
    """Pure, or a load: neither has an effect if its result is unused."""
    return Q.is_pure(q) or isinstance(q, Q.Load)


def addrfold(f: Q.Function) -> bool:
    """Address folding; returns whether any load or store changed."""
    sums: dict[int, tuple[int, int]] = {}
    for b in f.blocks.values():
        for q in b.body:
            if isinstance(q, Q.Bin) and isinstance(q.a, int) and isinstance(q.b, Imm):
                if q.op == Op.ADD:
                    sums[q.dst] = (q.a, q.b.value)
                elif q.op == Op.SUB:
                    sums[q.dst] = (q.a, -q.b.value)

    changed = False
    for b in f.blocks.values():
        for q in b.body:
            if isinstance(q, (Q.Load, Q.Store)) and q.base in sums:
                base, c = sums[q.base]
                if -IMM12_LIMIT <= q.off + c < IMM12_LIMIT:
                    q.base, q.off = base, q.off + c
                    changed = True
    return changed
