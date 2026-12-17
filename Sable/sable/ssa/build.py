"""SSA construction: pruned φ placement and renaming (Cytron et al., 1991) (doc/04-ssa.md).

Entry points: ``build(f)`` (with its certificate, ``ssa_cert``) and
``check_ssa``. Cytron, Ferrante, Rosen, Wegman and Zadeck, "Efficiently
Computing Static Single Assignment Form and the Control Dependence Graph";
Appel, Modern Compiler Implementation, ch. 19.1.

1. Liveness on blocks tells, for every temp, where it is live on entry.
2. φ placement: for a temp ``v`` defined in the blocks ``D``, the iterated
   dominance frontier DF⁺(D) is where definitions meet. A φ goes in each
   such block where ``v`` is live on entry; elsewhere it would be dead
   (pruned SSA).
3. Renaming walks the dominator tree with a stack of current names per
   temp. Every definition gets a fresh name and pushes it; every use reads
   the top; at the end of a block the φs of its successors get their
   argument for this edge; leaving the block pops what it pushed.

Lowering initialises every variable, but a temp may still be read on a path
where nothing defined it (a ``for`` limit read after an empty loop, say). Such
a temp is live on entry to the function, and gets ``v := 0`` there, so that
the result is *strict*: every use is dominated by its definition.
"""

from __future__ import annotations

from typing import Any

from .. import quad as Q
from ..cfg import remove_unreachable
from .dom import DomInfo, dom_cert, dominators

# An index past every instruction of a block, for check_ssa.
END_OF_BLOCK = 1 << 30


def block_liveness(f: Q.Function) -> dict[int, set[int]]:
    """live-in of each block (φs are treated as defining at the block entry
    and using on the incoming edge)."""
    use: dict[int, set[int]] = {}
    dfn: dict[int, set[int]] = {}
    for b in f.blocks.values():
        u: set[int] = set()
        d: set[int] = {p.dst for p in b.phis}
        for q in [*b.body, b.term]:
            for t in Q.uses(q):
                if t not in d:
                    u.add(t)
            d |= set(Q.defs(q))
        use[b.id], dfn[b.id] = u, d

    # Iterate to a fixed point, visiting blocks backwards (liveness flows against the edges).
    live_in: dict[int, set[int]] = {b: set() for b in f.blocks}
    changed = True
    while changed:
        changed = False
        for b in reversed(list(f.blocks)):
            blk = f.blocks[b]
            out: set[int] = set()
            for s in Q.successors(blk.term):
                out |= live_in[s] - {p.dst for p in f.blocks[s].phis}
                for p in f.blocks[s].phis:
                    a = p.args.get(b)
                    if isinstance(a, int):
                        out.add(a)
            new = use[b] | (out - dfn[b])
            if new != live_in[b]:
                live_in[b] = new
                changed = True
    return live_in


def ensure_entry_has_no_preds(f: Q.Function) -> None:
    """If a jump enters the entry block, put a new entry block before it.
    (The entry must have no predecessors, so that a φ never goes there.)"""
    if any(f.entry in Q.successors(b.term) for b in f.blocks.values()):
        e = f.new_block()
        e.term = Q.Jump(f.entry)
        f.entry = e.id


def build(f: Q.Function) -> DomInfo:
    """Put f into strict SSA form, in place; return its dominator information."""
    remove_unreachable(f)
    ensure_entry_has_no_preds(f)
    d = dominators(f)
    live = block_liveness(f)
    params = set(f.params) | ({f.link} if f.link is not None else set())

    # Strictness: what is live on entry and is not a parameter starts at 0.
    undefined = sorted(live[f.entry] - params)
    f.blocks[f.entry].body[:0] = [Q.Copy(t, Q.Imm(0)) for t in undefined]

    place_phis(f, d, live, params)
    rename(f, d, params)
    return d


def place_phis(f: Q.Function, d: DomInfo, live: dict[int, set[int]], params: set[int]) -> None:
    """A φ for each temp in each block of the iterated dominance frontier of
    its definitions where it is live on entry."""
    defsites: dict[int, set[int]] = {}      # temp -> the blocks that define it
    for b in f.blocks.values():
        for q in b.body:
            for t in Q.defs(q):
                defsites.setdefault(t, set()).add(b.id)
    for t in params:
        defsites.setdefault(t, set()).add(f.entry)
    for v, sites in defsites.items():
        has_phi: set[int] = set()
        pending = list(sites)
        while pending:
            x = pending.pop()
            for y in d.frontier[x]:
                if y not in has_phi and v in live[y]:
                    has_phi.add(y)
                    f.blocks[y].phis.append(Q.Phi(v, {}))
                    if y not in sites:
                        pending.append(y)    # the φ is a new definition of v


def rename(f: Q.Function, d: DomInfo, params: set[int]) -> None:
    """Give every definition a fresh temp and every use the name that reaches it,
    walking the dominator tree."""
    stacks: dict[int, list[int]] = {t: [t] for t in params}
    phi_var: dict[int, int] = {}           # φ (by id) -> the temp it was placed for
    for b in f.blocks.values():
        for p in b.phis:
            phi_var[id(p)] = p.dst

    def top(t: int) -> int:
        """The name of t that reaches this point."""
        s = stacks.get(t)
        if not s:
            raise AssertionError(f"%{t} used before any definition in {f.name}")
        return s[-1]

    def rename_use(o: Q.Operand) -> Q.Operand:
        return top(o) if isinstance(o, int) else o

    def fresh(t: int, pushed: list[int]) -> int:
        """A new name for t, pushed (and recorded in pushed, to pop on leaving)."""
        n = f.new_temp()
        stacks.setdefault(t, []).append(n)
        pushed.append(t)
        return n

    # An explicit stack instead of recursion: (block, leaving it?, what it pushed).
    work: list[tuple[int, bool, list[int]]] = [(f.entry, False, [])]
    while work:
        b, leaving, pushed = work.pop()
        if leaving:
            for t in pushed:
                stacks[t].pop()
            continue

        blk = f.blocks[b]
        for p in blk.phis:
            p.dst = fresh(phi_var[id(p)], pushed)
        for q in blk.body:
            Q.map_operands(q, rename_use)
            match q:
                case Q.Bin() | Q.Copy() | Q.Load() | Q.FrameAddr() | Q.Addr():
                    q.dst = fresh(q.dst, pushed)
                case Q.Call() if q.dst is not None:
                    q.dst = fresh(q.dst, pushed)
        Q.map_operands(blk.term, rename_use)

        # The successors' φs get their argument for the edge from b.
        for s in Q.successors(blk.term):
            for p in f.blocks[s].phis:
                p.args[b] = top(phi_var[id(p)])
        work.append((b, True, pushed))
        for c in reversed(d.children[b]):
            work.append((c, False, []))


def ssa_cert(f: Q.Function, d: DomInfo) -> dict[str, Any]:
    """The SSA form of f as the Lean checker reads it: each block's φs, the
    temps each instruction defines and uses, successors, and immediate dominators."""
    blocks = []
    for b in d.rpo:
        blk = f.blocks[b]
        blocks.append({
            "id": b,
            "phis": [{"dst": p.dst, "args": [[k, v] for k, v in sorted(p.args.items()) if isinstance(v, int)]}
                     for p in blk.phis],
            "body": [{"defs": Q.defs(q), "uses": Q.uses(q)} for q in blk.body],
            "term": {"uses": Q.uses(blk.term), "succ": Q.successors(blk.term)},
        })
    params = list(f.params) + ([f.link] if f.link is not None else [])
    return {"entry": f.entry, "params": params, "blocks": blocks, "idom": dom_cert(f, d)["idom"]}


def check_ssa(f: Q.Function) -> None:
    """The same conditions the Lean checker decides, in Python, for tests."""
    d = dominators(f)
    where: dict[int, tuple[int, int]] = {}            # temp -> (block, index); φ index -1
    params = list(f.params) + ([f.link] if f.link is not None else [])
    for t in params:
        where[t] = (f.entry, -2)
    for b in d.rpo:
        blk = f.blocks[b]
        for p in blk.phis:
            assert p.dst not in where, f"%{p.dst} defined twice"
            where[p.dst] = (b, -1)
            assert set(p.args) == set(d.preds[b]), f"φ %{p.dst} in B{b}: args {set(p.args)} preds {d.preds[b]}"
        for k, q in enumerate(blk.body):
            for t in Q.defs(q):
                assert t not in where, f"%{t} defined twice"
                where[t] = (b, k)

    def avail(t: int, b: int, k: int) -> bool:
        db, dk = where[t]
        return d.strictly_dominates(db, b) or (db == b and dk < k)

    for b in d.rpo:
        blk = f.blocks[b]
        for p in blk.phis:
            for pred, a in p.args.items():
                if isinstance(a, int):
                    # a φ argument is read at the very end of the predecessor
                    assert a in where and avail(a, pred, END_OF_BLOCK), f"φ arg %{a} from B{pred}"
        for k, q in enumerate([*blk.body, blk.term]):
            for t in Q.uses(q):
                assert t in where and avail(t, b, k), f"%{t} used in B{b} not dominated by its definition"
