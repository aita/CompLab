"""Liveness over machine instructions, and the interference graph built from it.

The flow graph has one node per instruction. Its successors are the next
instruction when ``jumps`` is None, and otherwise the labels it lists — a
conditional branch lists its fall-through label too, so the graph is
explicit and the checker in Lean can rebuild it the same way.

The equations, solved backwards to a fixed point::

    in[n]  = use[n] ∪ (out[n] − def[n])
    out[n] = ∪ { in[s] | s ∈ succ[n] }

Interference follows Appel's rule: at a non-move instruction every
definition interferes with everything live out; at a move ``d ← s`` the
definition does not interfere with ``s``, which is what makes coalescing
possible.
"""

from __future__ import annotations

from dataclasses import dataclass

from . import assem as R
from .assem import Instr, LabelI, MoveI


def successors(code: list[Instr]) -> list[list[int]]:
    where = {i.label: k for k, i in enumerate(code) if isinstance(i, LabelI)}
    succ: list[list[int]] = []
    for k, i in enumerate(code):
        jumps = None if isinstance(i, (LabelI, MoveI)) else i.jumps
        if jumps is None:
            succ.append([k + 1] if k + 1 < len(code) else [])
        else:
            succ.append([where[j] for j in jumps if j in where])
    return succ


def liveness(code: list[Instr]) -> list[set[int]]:
    """live-out of every instruction."""
    succ = successors(code)
    use = [set(R.uses(i)) for i in code]
    dfn = [set(R.defs(i)) for i in code]
    live_in: list[set[int]] = [set() for _ in code]
    live_out: list[set[int]] = [set() for _ in code]
    changed = True
    while changed:                       # backwards order converges in a few rounds
        changed = False
        for n in range(len(code) - 1, -1, -1):
            out: set[int] = set()
            for s in succ[n]:
                out |= live_in[s]
            inn = use[n] | (out - dfn[n])
            if out != live_out[n] or inn != live_in[n]:
                live_out[n], live_in[n] = out, inn
                changed = True
    return live_out


@dataclass(slots=True)
class Graph:
    nodes: set[int]
    adj: set[tuple[int, int]]            # both directions
    moves: list[MoveI]


def interference(code: list[Instr], live_out: list[set[int]]) -> Graph:
    nodes: set[int] = set()
    adj: set[tuple[int, int]] = set()
    moves: list[MoveI] = []
    for i, out in zip(code, live_out):
        nodes |= set(R.defs(i)) | set(R.uses(i))
        live = out
        if isinstance(i, MoveI):
            live = out - {i.src}
            moves.append(i)
        for d in R.defs(i):
            for x in live:
                if x != d:
                    adj.add((d, x))
                    adj.add((x, d))
    return Graph(nodes, adj, moves)
