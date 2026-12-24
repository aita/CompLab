"""Leaving SSA: φs become parallel copies on edges, then ordinary moves (doc/04-ssa.md).

Entry points: ``destruct(f)`` (with ``sequentialize``, the parallel-copy
algorithm, and ``copy_cert``, its certificate for the Lean checker) and
``merge_latch_copies`` (advanced: -O only, doc/21-backopt.md §7). Textbook:
Briggs, Cooper, Harvey and Simpson, "Practical Improvements to the
Construction and Destruction of Static Single Assignment Form" (1998);
Appel, Modern Compiler Implementation, ch. 19.6.

After the critical edges are split, every edge into a block with φs
either leaves a block with one successor, and its copies go at the end of
that block, or enters a block with one predecessor, and they go at its
start. All the φs of a block read their arguments at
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

# Each round of merge_latch_copies recomputes liveness; this bounds the rounds.
MAX_LATCH_MERGES = 64
# The certificate names an immediate by a temp number far above every real one.
IMMEDIATE_NAMES_FROM = 1_000_000


def sequentialize(par: list[tuple[int, Q.Operand]], fresh: int) -> list[tuple[int, Q.Operand]]:
    """Moves, in order, that do what the parallel copy ``par`` does; ``fresh``
    is a spare temp for breaking cycles."""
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
    """Take f out of SSA, in place. Returns a certificate for each parallel
    copy: the copy, the spare temp, and the moves that implement it."""
    split_critical_edges(f)

    # The parallel copy of each edge into a block with φs, in the order met.
    copies: dict[tuple[int, int], list[tuple[int, Q.Operand]]] = {}
    for b in f.blocks.values():
        for p in b.phis:
            for pred, a in p.args.items():
                copies.setdefault((pred, b.id), []).append((p.dst, a))
        b.phis = []

    preds = Q.predecessors(f)
    certs: list[dict[str, Any]] = []
    for (pred, to), par in copies.items():
        fresh = f.new_temp()
        seq = sequentialize(par, fresh)
        moves: list[Q.Quad] = [Q.Copy(d, s) for d, s in seq]
        if isinstance(f.blocks[pred].term, Q.Jump):
            f.blocks[pred].body += moves
        elif preds[to] == [pred]:
            # The edge is not critical, so ``to`` has no other way in: a φ
            # with one argument, which copy propagation would have removed
            # (it is still there under --skip copyprop).
            f.blocks[to].body[:0] = moves
        else:
            raise AssertionError(f"B{pred} ends in a branch but feeds φs")
        certs.append(copy_cert(par, fresh, seq))
    return certs


def copy_cert(par: list[tuple[int, Q.Operand]], fresh: int,
              seq: list[tuple[int, Q.Operand]]) -> dict[str, Any]:
    """The certificate of one parallel copy and its sequence of moves."""
    if all(isinstance(s, int) for _, s in par):
        return {"parallel": [[d, s] for d, s in par], "fresh": fresh,
                "seq": [[d, s] for d, s in seq]}

    # Immediates are not temps in the certificate: give each a name of
    # its own that no copy writes, which keeps the meaning.
    names: dict[int, int] = {}
    base = fresh + IMMEDIATE_NAMES_FROM

    def nm(o: Q.Operand) -> int:
        if isinstance(o, int):
            return o
        return names.setdefault(o.value, base + len(names))

    return {"parallel": [[d, nm(s)] for d, s in par], "fresh": fresh,
            "seq": [[d, nm(s)] for d, s in seq]}


def merge_latch_copies(f: Q.Function) -> int:
    """Out of SSA at -O (doc/21-backopt.md §7, G): a copy ``d := v`` at the end
    of a loop's latch, where ``v`` has one definition and the two never
    interfere, is removed by naming ``v`` ``d`` throughout; returns how many.

    They interfere when ``d`` is live just after ``v``'s definition, or ``v``
    is live just after a definition of ``d`` other than a copy ``d := v``.
    Without interference the two live ranges never overlap, so the merged one
    has, at every point, the value the one live there had. The register
    allocator would merge the two too, but its test (Briggs) is conservative
    and gives up in loops crowded by callee-saved registers.

    (advanced: -O only.)"""
    merged = 0
    for _ in range(MAX_LATCH_MERGES):
        found = _find_latch_copy(f)
        if found is None:
            break
        d, v = found
        _rename(f, v, d)
        merged += 1
    return merged


def _find_latch_copy(f: Q.Function) -> tuple[int, int] | None:
    """The first copy ``d := v`` at the end of a latch (a block that jumps
    back to a dominator) that may be merged, as (d, v); None if none."""
    from ..cfg import liveness
    from .dom import dominators
    d_info = dominators(f)
    _, live_out = liveness(f)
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
        """May v be renamed d? (v has one definition, and they do not interfere.)"""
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

    for b in f.blocks.values():
        t = b.term
        if not (isinstance(t, Q.Jump) and t.target in d_info.rpo and b.id in d_info.rpo
                and d_info.dominates(t.target, b.id)):
            continue
        for q in reversed(b.body):
            if not isinstance(q, Q.Copy):
                break
            if isinstance(q.src, int) and q.src != q.dst and mergeable(q.dst, q.src):
                return (q.dst, q.src)
    return None


def _rename(f: Q.Function, v: int, d: int) -> None:
    """v becomes d everywhere; the copy d := d that is left goes."""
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
