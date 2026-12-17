"""A Sin and a Cos of the same value become one call (doc/23-real.md §6).

Entry point: ``sincos_module(m)``. Advanced: -O only. A local
common-subexpression elimination of two library calls into one.

``Sin(x)`` and ``Cos(x)`` each reduce x by multiples of pi/2 (SysReal's
``RemPio2``) before the polynomial. SysReal's ``SinCos(x, c)`` reduces
once and returns ``Sin(x)``, with ``Cos(x)`` in ``c``; it is Sin and Cos
written out side by side, so the two results have exactly the bits that the
two calls would have given, for every x (NaN, the infinities and -0
included).

At -O, before inlining (a copied body splits the block between a Sin and a
Cos, doc/21-backopt.md §5), promotion and SSA, this pass looks in each
block for a call ``s := SysReal$Sin(x)`` and a later ``c := SysReal$Cos(x)``
(or the other way round) of the same operand x, where

  * nothing between them (the first call's result included) assigns x, and
  * the later call's result is neither read nor assigned between them.

The first call becomes

    a := frameaddr slot sincos
    s := SysReal$SinCos(x, a)
    c := load8 [a]

and the later one goes. Sin and Cos read no variable, write nothing and
cannot fail, so the later one may be computed where the earlier one was. One
8-byte slot per routine serves every pair.
"""

from __future__ import annotations

from .. import quad as Q
from ..quad import Operand

SIN, COS, SINCOS = "SysReal$Sin", "SysReal$Cos", "SysReal$SinCos"
OTHER = {SIN: COS, COS: SIN}


def sincos_module(m: Q.Module) -> dict[str, int]:
    """Pair the Sin and Cos calls of every routine of m; returns how many
    pairs each routine had."""
    slot = 1 + max((s for f in m.functions for s in f.slots), default=-1)
    out: dict[str, int] = {}
    for f in m.functions:
        n = 0
        for b in f.blocks.values():
            n += pair_block(f, b, slot)
        if n:
            f.slots[slot] = Q.Slot(8, 8, "sincos")
            m.fsig.setdefault(SINCOS, ((True, False), True))
            slot += 1
        out[f.name] = n
    return out


def pair_block(f: Q.Function, b: Q.Block, slot: int) -> int:
    """Rewrite the pairs in block b, with frame slot ``slot``; returns how many."""
    n = 0
    j = 0
    # (routine, argument) -> the index of an earlier unpaired call still valid
    open_: dict[tuple[str, Operand], int] = {}
    while j < len(b.body):
        q = b.body[j]
        if isinstance(q, Q.Call) and q.fn in OTHER and q.dst is not None and len(q.args) == 1:
            x = q.args[0]
            i = open_.get((OTHER[q.fn], x))
            if i is not None and free_between(b.body, i, j, q.dst):
                first = b.body[i]
                assert isinstance(first, Q.Call) and first.dst is not None
                s, c = (first.dst, q.dst) if first.fn == SIN else (q.dst, first.dst)
                a = f.new_temp()
                del b.body[j]
                b.body[i:i + 1] = [Q.FrameAddr(a, slot), Q.Call(s, SINCOS, [x, a]), Q.Load(c, a, 0, 8)]
                del open_[(OTHER[q.fn], x)]
                # the removed call defined q.dst: calls whose argument it is are no longer open
                open_ = {k: v + 2 if v > i else v for k, v in open_.items() if k[1] != q.dst}
                n += 1
                j += 2                  # the quad after the one removed
                continue
        for t in Q.defs(q):
            open_ = {k: v for k, v in open_.items() if k[1] != t and call_dst(b.body[v]) != t}
        if isinstance(q, Q.Call) and q.fn in OTHER and q.dst is not None and len(q.args) == 1 \
                and q.args[0] != q.dst:
            open_.setdefault((q.fn, q.args[0]), j)
        j += 1
    return n


def call_dst(q: Q.Quad) -> int | None:
    """The result of a call (None for anything else)."""
    return q.dst if isinstance(q, Q.Call) else None


def free_between(body: list[Q.Quad], i: int, j: int, d: int) -> bool:
    """Is temp d neither read nor assigned by body[i..j-1]?"""
    return all(d not in Q.uses(q) and d not in Q.defs(q) for q in body[i:j])
