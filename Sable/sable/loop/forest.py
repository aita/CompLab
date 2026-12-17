"""Natural loops, the loop-nesting forest, and preheaders (doc/06-loops.md).

Entry points: ``find_loops`` and ``loops_with_preheaders``. Textbook: Appel,
Modern Compiler Implementation, ch. 18.1 (natural loops, loop-nest tree,
loop preheaders).

A back edge is an edge ``t → h`` whose target dominates its source. Its
natural loop is ``h`` together with every block that reaches ``t`` without
passing through ``h`` (found by walking predecessors backwards from ``t``).
Back edges with the same header are one loop. Loops are either disjoint or
nested, so they form a forest, and a block's loop depth is the number of
loops that contain it — the weight the register allocator gives its uses.

A preheader is a new block on every edge that enters the header from
outside the loop: a single place, executed just before the loop, to put
what is hoisted out of it. The header's φs split accordingly: the
arguments from outside move to a φ in the preheader (or straight across,
when only one edge enters).
"""

from __future__ import annotations

from dataclasses import dataclass, field

from .. import quad as Q
from ..ssa.dom import DomInfo, dominators


@dataclass(eq=False, slots=True)
class Loop:
    """A natural loop: its header, its blocks, and its place in the forest."""
    header: int
    blocks: set[int]
    latches: list[int]
    parent: Loop | None = None
    children: list[Loop] = field(default_factory=list)
    preheader: int | None = None

    @property
    def depth(self) -> int:
        """How many loops contain this one, itself included."""
        d, l = 1, self.parent
        while l is not None:
            d, l = d + 1, l.parent
        return d


def find_loops(f: Q.Function, d: DomInfo) -> list[Loop]:
    """All natural loops, innermost first."""
    by_header: dict[int, Loop] = {}
    for b in d.rpo:
        for s in Q.successors(f.blocks[b].term):
            if d.dominates(s, b):
                lp = by_header.setdefault(s, Loop(s, {s}, []))
                lp.latches.append(b)
                work = [b]
                while work:
                    x = work.pop()
                    if x not in lp.blocks:
                        lp.blocks.add(x)
                        work.extend(d.preds[x])
    # A loop's parent is the smallest larger loop that contains its header.
    loops = sorted(by_header.values(), key=lambda l: len(l.blocks))
    for i, l in enumerate(loops):
        for outer in loops[i + 1:]:
            if l.header in outer.blocks and l is not outer:
                l.parent = outer
                outer.children.append(l)
                break

    for b in f.blocks:
        f.loop_depth[b] = 0
    for l in loops:
        for b in l.blocks:
            f.loop_depth[b] = max(f.loop_depth[b], l.depth)
    return loops


def insert_preheader(f: Q.Function, l: Loop, d: DomInfo) -> int:
    """Give loop l a preheader; returns it. The edges from outside the loop now enter it."""
    h = f.blocks[l.header]
    outside = [p for p in d.preds[l.header] if p not in l.blocks]
    pre = f.new_block()
    pre.term = Q.Jump(h.id)
    for p in outside:
        t = f.blocks[p].term
        if isinstance(t, Q.Jump):
            t.target = pre.id
        elif isinstance(t, Q.Branch):
            if t.then == h.id:
                t.then = pre.id
            if t.else_ == h.id:
                t.else_ = pre.id

    # The header's φ arguments from outside move to the preheader.
    for phi in h.phis:
        args = {p: phi.args.pop(p) for p in outside}
        vals = set(args.values())
        if len(vals) == 1:
            phi.args[pre.id] = next(iter(vals))
        else:
            t = f.new_temp()
            pre.phis.append(Q.Phi(t, args))
            phi.args[pre.id] = t

    # The preheader is inside every loop around l.
    if l.parent is not None:
        l.parent.blocks.add(pre.id)
        p = l.parent.parent
        while p is not None:
            p.blocks.add(pre.id)
            p = p.parent
    l.preheader = pre.id
    return pre.id


def loops_with_preheaders(f: Q.Function) -> tuple[list[Loop], DomInfo]:
    """Find the loops, give each a preheader, and set the loop depths; returns
    the loops (innermost first) and the dominators of the changed function."""
    d = dominators(f)
    loops = find_loops(f, d)
    for l in loops:
        insert_preheader(f, l, d)
        d = dominators(f)
    d = dominators(f)
    for l in loops:
        f.loop_depth[l.preheader or l.header] = l.depth - 1
    return loops, d
