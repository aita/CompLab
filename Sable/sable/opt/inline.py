"""Calls that -O removes before SSA (doc/21-backopt.md §5).

**Tail recursion.** In a routine ``F`` without frame slots, a call of ``F``
itself whose result is at once ``F``'s own (``r := F(a…); return r``, or a
procedure's call followed by its return) becomes a jump back to the start
with the parameters assigned: each argument is first copied to a fresh temp,
then each parameter from it (a parallel assignment), so ``Gcd(b, a mod b)``
reads the old ``a`` and ``b``. The static link of a nested ``F`` is passed
unchanged by such a call, so it stays as it is. The start is a new block
holding what the entry held; the entry jumps to it, so it keeps no
predecessors. Locals that live in temps are zeroed by lowering at the start,
as a new activation would find them; without slots there is no other frame
state.

**Inlining.** A call of a routine ``G`` of this module is replaced by a copy
of ``G``'s body when ``G``:

  * is not exported (a shared library may bind an exported name elsewhere),
  * is not nested and has no frame slots and no ``FrameAddr`` (its body then
    means the same in any frame),
  * calls nothing, itself included (so inlining terminates),
  * has at most ``SMALL`` instructions (terminators included);

and the caller has fewer than ``BIG``. The caller's block is split at the
call: the part before it copies the arguments to fresh copies of ``G``'s
parameters and jumps to the copy of ``G``'s entry; a ``return v`` becomes
``dst := v`` and a jump to the part after. A routine whose calls were all
inlined may then be inlined itself, so this runs in rounds (``ROUNDS`` at
most). ``G`` itself stays, for its other callers.
"""

from __future__ import annotations

import copy

from .. import quad as Q
from ..cfg import tidy

SMALL = 32
BIG = 1000
ROUNDS = 4


def size(f: Q.Function) -> int:
    return sum(len(b.body) + 1 for b in f.blocks.values())


def tail_target(f: Q.Function, blk: Q.Block) -> int | None:
    """The index of a tail call of ``f`` to itself in ``blk``, if there is one."""
    body = blk.term
    ret: Q.Term = body
    if isinstance(ret, Q.Jump):
        e = f.blocks[ret.target]
        if e.body or e.phis:
            return None
        ret = e.term
    if not isinstance(ret, Q.Ret):
        return None
    v = ret.value
    k = len(blk.body) - 1
    if k >= 0 and isinstance(blk.body[k], Q.Copy):
        c = blk.body[k]
        assert isinstance(c, Q.Copy)
        if v is None or c.dst != v:
            return None
        v = c.src
        k -= 1
    if k < 0:
        return None
    call = blk.body[k]
    if not (isinstance(call, Q.Call) and call.fn == f.name and call.link == f.link):
        return None
    if (call.dst is None) != (v is None) or (call.dst is not None and v != call.dst):
        return None
    return k


def tailrec(f: Q.Function) -> int:
    """Turn tail calls of ``f`` to itself into jumps; returns how many."""
    if f.slots or any(isinstance(q, Q.FrameAddr) and q.base is None
                      for b in f.blocks.values() for q in b.body):
        return 0
    sites = [(b.id, k) for b in f.blocks.values() if (k := tail_target(f, b)) is not None]
    if not sites:
        return 0
    entry = f.blocks[f.entry]
    start = f.new_block()
    start.body, start.term = entry.body, entry.term
    entry.body, entry.term = [], Q.Jump(start.id)
    for b, k in sites:
        blk = f.blocks[start.id if b == f.entry else b]
        call = blk.body[k]
        assert isinstance(call, Q.Call)
        fresh = [f.new_temp() for _ in call.args]
        blk.body[k:] = ([Q.Copy(t, a) for t, a in zip(fresh, call.args)]
                        + [Q.Copy(p, t) for p, t in zip(f.params, fresh)])
        blk.term = Q.Jump(start.id)
    tidy(f)
    return len(sites)


def inlinable(m: Q.Module) -> dict[str, Q.Function]:
    out: dict[str, Q.Function] = {}
    for g in m.functions:
        if (g.name in m.exports or g.name == m.main or g.link is not None or g.slots
                or size(g) > SMALL):
            continue
        if any(isinstance(q, (Q.Call, Q.FrameAddr)) for b in g.blocks.values() for q in b.body):
            continue
        out[g.name] = g
    return out


def inline_call(f: Q.Function, blk: Q.Block, k: int, g: Q.Function) -> Q.Block:
    """Replace the call ``blk.body[k]`` by a copy of ``g``; returns the block after it."""
    call = blk.body[k]
    assert isinstance(call, Q.Call)
    after = f.new_block()
    after.body, after.term = blk.body[k + 1:], blk.term
    temps: dict[int, int] = {}

    def temp(o: Q.Operand) -> Q.Operand:
        if isinstance(o, Q.Imm):
            return o
        assert isinstance(o, int)
        if o not in temps:
            temps[o] = f.new_temp()
        return temps[o]

    blocks = {b: f.new_block().id for b in g.blocks}
    for b, gb in g.blocks.items():
        nb = f.blocks[blocks[b]]
        for q in gb.body:
            c = copy.copy(q)
            Q.map_operands(c, temp)
            if isinstance(c, (Q.Bin, Q.Copy, Q.Load, Q.Addr)):
                d = temp(c.dst)
                assert isinstance(d, int)
                c.dst = d
            nb.body.append(c)
        t = gb.term
        match t:
            case Q.Ret(value=v):
                if call.dst is not None and v is not None:
                    nb.body.append(Q.Copy(call.dst, temp(v)))
                nb.term = Q.Jump(after.id)
            case Q.Jump(target=x):
                nb.term = Q.Jump(blocks[x])
            case Q.Branch():
                nb.term = Q.Branch(t.rel, temp(t.a), temp(t.b), blocks[t.then], blocks[t.else_])
    params = [temp(p) for p in g.params]
    blk.body = blk.body[:k] + [Q.Copy(p, a) for p, a in zip(params, call.args) if isinstance(p, int)]
    blk.term = Q.Jump(blocks[g.entry])
    return after


def inline_module(m: Q.Module) -> dict[str, tuple[int, int]]:
    """Tail recursion, then inlining, in every routine of ``m`` (at -O, before
    promotion); returns (tail calls, calls inlined) for each routine."""
    tails = {f.name: tailrec(f) for f in m.functions}
    inlined = {f.name: 0 for f in m.functions}
    for _ in range(ROUNDS):
        small = inlinable(m)
        changed = False
        for f in m.functions:
            if size(f) >= BIG:
                continue
            for b in list(f.blocks):
                blk = f.blocks[b]
                k = 0
                while k < len(blk.body):
                    q = blk.body[k]
                    if (isinstance(q, Q.Call) and q.fn in small and q.fn != f.name
                            and q.link is None and size(f) < BIG):
                        blk = inline_call(f, blk, k, small[q.fn])
                        inlined[f.name] += 1
                        changed = True
                        k = 0
                    else:
                        k += 1
            if inlined[f.name]:
                tidy(f)
        if not changed:
            break
    return {f.name: (tails[f.name], inlined[f.name]) for f in m.functions}
