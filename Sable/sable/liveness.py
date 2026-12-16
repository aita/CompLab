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
    """The positions each instruction can go to next. A jump to a label that is
    not in ``code`` (a call, a return) leads nowhere."""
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
    """The temps live out of every instruction."""
    succ = successors(code)
    used = [set(R.uses(i)) for i in code]
    defined = [set(R.defs(i)) for i in code]
    live_in: list[set[int]] = [set() for _ in code]
    live_out: list[set[int]] = [set() for _ in code]

    changed = True
    while changed:                       # backwards order converges in a few rounds
        changed = False
        for n in range(len(code) - 1, -1, -1):
            new_out: set[int] = set()
            for s in succ[n]:
                new_out |= live_in[s]
            new_in = used[n] | (new_out - defined[n])
            if new_out != live_out[n] or new_in != live_in[n]:
                live_out[n], live_in[n] = new_out, new_in
                changed = True
    return live_out


@dataclass(slots=True)
class Graph:
    """An interference graph: its temps, its edges, and the moves between temps."""
    nodes: set[int]
    adj: set[tuple[int, int]]            # both directions
    moves: list[MoveI]


def interference(code: list[Instr], live_out: list[set[int]]) -> Graph:
    """The interference graph of ``code``, by Appel's rule (see the module docstring)."""
    nodes: set[int] = set()
    adj: set[tuple[int, int]] = set()
    moves: list[MoveI] = []
    for i, out in zip(code, live_out):
        nodes |= set(R.defs(i)) | set(R.uses(i))
        live = out
        if isinstance(i, MoveI):
            live = out - {i.src}         # a move's ends may share a register
            moves.append(i)
        for d in R.defs(i):
            for x in live:
                if x != d:
                    adj.add((d, x))
                    adj.add((x, d))
    return Graph(nodes, adj, moves)
