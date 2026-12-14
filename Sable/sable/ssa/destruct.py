"""Leaving SSA: φs become parallel copies on edges, then ordinary moves.

After the critical edges are split, every predecessor of a block with φs
has that block as its only successor, so the copies of an edge can go at
the end of the predecessor. All the φs of a block read their arguments at
the same moment, so the copies of one edge form a *parallel* copy
``(d₁, …, dₙ) := (s₁, …, sₙ)``, and putting them in sequence is a small
problem of its own: a copy may go first only if no other pending copy
still reads its destination; when every pending copy is blocked they form
cycles, and one value is saved in a spare temp to break each (the swap
problem). Copy propagation is what creates such cycles, which is why the
naive "one copy per φ argument" is wrong after optimisation.
"""

from __future__ import annotations

from typing import Any

from .. import quad as Q
from ..cfg import split_critical_edges


def sequentialize(par: list[tuple[int, Q.Operand]], fresh: int) -> list[tuple[int, Q.Operand]]:
    pending = [(d, s) for d, s in par if d != s]
    out: list[tuple[int, Q.Operand]] = []
    while pending:
        reads = {s for _, s in pending if isinstance(s, int)}
        ready = [(d, s) for d, s in pending if d not in reads]
        if ready:
            d, s = ready[0]
            out.append((d, s))
            pending.remove((d, s))
            continue
        d, s = pending[0]                   # every copy is in a cycle: break one
        out.append((fresh, s))
        pending[0] = (d, fresh)
    return out


def destruct(f: Q.Function) -> list[dict[str, Any]]:
    split_critical_edges(f)
    certs: list[dict[str, Any]] = []
    copies: dict[int, list[tuple[int, Q.Operand]]] = {}
    for b in f.blocks.values():
        for p in b.phis:
            for pred, a in p.args.items():
                copies.setdefault(pred, []).append((p.dst, a))
        b.phis = []
    for pred, par in copies.items():
        blk = f.blocks[pred]
        if not isinstance(blk.term, Q.Jump):
            raise AssertionError(f"B{pred} ends in a branch but feeds φs")
        fresh = f.new_temp()
        seq = sequentialize(par, fresh)
        blk.body += [Q.Copy(d, s) for d, s in seq]
        if all(isinstance(s, int) for _, s in par):
            certs.append({"parallel": [[d, s] for d, s in par], "fresh": fresh,
                          "seq": [[d, s] for d, s in seq]})
        else:
            # Immediates are not temps in the certificate: give each a name of
            # its own that no copy writes, which keeps the meaning.
            names: dict[int, int] = {}
            base = fresh + 1_000_000

            def nm(o: Q.Operand) -> int:
                if isinstance(o, int):
                    return o
                return names.setdefault(o.value, base + len(names))
            certs.append({"parallel": [[d, nm(s)] for d, s in par], "fresh": fresh,
                          "seq": [[d, nm(s)] for d, s in seq]})
    return certs
