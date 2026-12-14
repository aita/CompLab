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


def merge_latch_copies(f: Q.Function) -> int:
    """Out of SSA at -O (doc/21-backopt.md §10, G): a copy ``d := v`` at the end
    of a loop's latch, where ``v`` has one definition and the two never
    interfere, is removed by naming ``v`` ``d`` throughout; returns how many.

    They interfere when ``d`` is live just after ``v``'s definition, or ``v``
    is live just after a definition of ``d`` other than a copy ``d := v``.
    Without interference the two live ranges never overlap, so the merged one
    has, at every point, the value the one live there had. The register
    allocator would merge the two too, but its test (Briggs) is conservative
    and gives up in loops crowded by callee-saved registers."""
    from ..cfg import liveness
    from .dom import dominators
    merged = 0
    for _ in range(64):
        d_info = dominators(f)
        live_in, live_out = liveness(f)
        defs: dict[int, list[tuple[int, int]]] = {}
        for b in f.blocks.values():
            for k, q in enumerate(b.body):
                for t in Q.defs(q):
                    defs.setdefault(t, []).append((b.id, k))

        def after(b: int, k: int) -> set[int]:
            """The temps live just after ``f.blocks[b].body[k]``."""
            blk = f.blocks[b]
            live = set(live_out[b]) | set(Q.uses(blk.term))
            for q in reversed(blk.body[k + 1:]):
                live -= set(Q.defs(q))
                live |= set(Q.uses(q))
            return live

        def mergeable(d: int, v: int) -> bool:
            if v in f.params or v == f.link or len(defs.get(v, [])) != 1:
                return False
            vb, vk = defs[v][0]
            if d in after(vb, vk):
                return False
            for b, k in defs.get(d, []):
                q = f.blocks[b].body[k]
                if isinstance(q, Q.Copy) and q.src == v:
                    continue
                if v in after(b, k):
                    return False
            return True

        found: tuple[int, int] | None = None
        for b in f.blocks.values():
            t = b.term
            if not (isinstance(t, Q.Jump) and t.target in d_info.rpo and b.id in d_info.rpo
                    and d_info.dominates(t.target, b.id)):
                continue
            for q in reversed(b.body):
                if not isinstance(q, Q.Copy):
                    break
                if isinstance(q.src, int) and q.src != q.dst and mergeable(q.dst, q.src):
                    found = (q.dst, q.src)
                    break
            if found:
                break
        if found is None:
            break
        d, v = found

        def ren(o: Q.Operand) -> Q.Operand:
            return d if o == v else o
        for b in f.blocks.values():
            for q in b.body:
                Q.map_operands(q, ren)
                if isinstance(q, (Q.Bin, Q.Copy, Q.Load, Q.FrameAddr, Q.Addr)) and q.dst == v:
                    q.dst = d
                if isinstance(q, Q.Call) and q.dst == v:
                    q.dst = d
            Q.map_operands(b.term, ren)
            b.body = [q for q in b.body if not (isinstance(q, Q.Copy) and q.src == q.dst)]
        merged += 1
    return merged
