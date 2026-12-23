"""Dominators, the dominator tree and dominance frontiers (doc/04-ssa.md).

Entry points: ``dominators(f)``, which gives a ``DomInfo`` (idom, tree
children, reverse postorder, frontiers), and ``dom_cert`` for the Lean
checker.

Dominators by the iterative algorithm of Cooper, Harvey and Kennedy
("A Simple, Fast Dominance Algorithm", 2001): number the blocks in
reverse postorder, start with idom(entry) = entry, and repeat

    idom(b) = intersect of every processed predecessor of b

until nothing changes, where ``intersect`` walks two fingers up the tree
built so far, always moving the one deeper in reverse postorder, until
they meet.

Dominance frontiers by the same paper's method: for a join point b (two
or more predecessors), walk up from every predecessor to idom(b) and add
b to the frontier of each block passed.
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import Any

from .. import quad as Q
from ..cfg import reachable


@dataclass(slots=True)
class DomInfo:
    """The dominator tree of a function and what is derived from it."""
    rpo: list[int]
    idom: dict[int, int]                 # entry maps to itself
    children: dict[int, list[int]]
    frontier: dict[int, set[int]]
    preds: dict[int, list[int]]
    entry: int
    pre: dict[int, int]                  # preorder number in the dominator tree
    size: dict[int, int]                 # number of blocks in the subtree

    def dominates(self, a: int, b: int) -> bool:
        """Does a dominate b? (b is in a's subtree: its preorder number is in a's range.)"""
        return self.pre[a] <= self.pre[b] < self.pre[a] + self.size[a]

    def strictly_dominates(self, a: int, b: int) -> bool:
        """a dominates b and is not b."""
        return a != b and self.dominates(a, b)

    def preorder(self) -> list[int]:
        """The blocks in a preorder of the dominator tree, children in order."""
        out: list[int] = []
        stack = [self.entry]
        while stack:
            b = stack.pop()
            out.append(b)
            stack.extend(reversed(self.children[b]))
        return out


def dominators(f: Q.Function) -> DomInfo:
    """The dominator tree and dominance frontiers of f's reachable blocks."""
    rpo = reachable(f)
    num = set(rpo)
    preds = {b: [p for p in ps if p in num] for b, ps in Q.predecessors(f).items() if b in num}
    idom = immediate_dominators(rpo, preds, f.entry)

    children: dict[int, list[int]] = {b: [] for b in rpo}
    for b in rpo[1:]:
        children[idom[b]].append(b)

    frontier = dominance_frontiers(rpo, preds, idom, f.entry)
    pre, size = number_tree(f.entry, children)
    return DomInfo(rpo, idom, children, frontier, preds, f.entry, pre, size)


def immediate_dominators(rpo: list[int], preds: dict[int, list[int]], entry: int) -> dict[int, int]:
    """The immediate dominator of each node of a graph, given in reverse
    postorder from ``entry`` with each node's predecessors; the entry maps to
    itself. Any graph will do: the post-dominators are this on the reversed
    CFG (opt/adce.py)."""
    num = {b: i for i, b in enumerate(rpo)}
    idom: dict[int, int] = {entry: entry}

    def intersect(a: int, b: int) -> int:
        """The nearest common dominator of a and b in the tree built so far."""
        while a != b:
            while num[a] > num[b]:
                a = idom[a]
            while num[b] > num[a]:
                b = idom[b]
        return a

    changed = True
    while changed:
        changed = False
        for b in rpo[1:]:
            done = [p for p in preds[b] if p in idom]     # the predecessors processed already
            new = done[0]
            for p in done[1:]:
                new = intersect(p, new)
            if idom.get(b) != new:
                idom[b] = new
                changed = True
    return idom


def dominance_frontiers(rpo: list[int], preds: dict[int, list[int]], idom: dict[int, int],
                        entry: int) -> dict[int, set[int]]:
    """The dominance frontier of each block."""
    frontier: dict[int, set[int]] = {b: set() for b in rpo}
    for b in rpo:
        if b == entry:
            # The entry is a join of the edges into it and the start of the
            # function: it is in the frontier of everything up to the root.
            for p in preds[b]:
                r = p
                while True:
                    frontier[r].add(b)
                    if r == b:
                        break
                    r = idom[r]
        elif len(preds[b]) >= 2:
            for p in preds[b]:
                r = p
                while r != idom[b]:
                    frontier[r].add(b)
                    r = idom[r]
    return frontier


def number_tree(entry: int, children: dict[int, list[int]]) -> tuple[dict[int, int], dict[int, int]]:
    """The preorder number of each block in the dominator tree, and the size of its subtree."""
    pre: dict[int, int] = {}
    size: dict[int, int] = {}
    # Iterative, so that deep trees are fine: (block, leaving it?).
    stack: list[tuple[int, bool]] = [(entry, False)]
    while stack:
        n, done = stack.pop()
        if done:
            size[n] = len(pre) - pre[n]
            continue
        pre[n] = len(pre)
        stack.append((n, True))
        for c in reversed(children[n]):
            stack.append((c, False))
    return pre, size


def dom_cert(f: Q.Function, d: DomInfo) -> dict[str, Any]:
    """The dominator tree as the Lean checker reads it: the edges and each immediate dominator."""
    return {
        "entry": f.entry,
        "succ": [[b, Q.successors(f.blocks[b].term)] for b in d.rpo],
        "idom": [[b, d.idom[b]] for b in d.rpo if b != f.entry],
    }
