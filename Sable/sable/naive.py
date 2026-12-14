"""The allocator that does not allocate: every temp lives in the frame.

Before each instruction its virtual sources are loaded into t0, t1, t2;
after it, its virtual destination is stored back from t0. Nothing is ever
kept in a register across instructions, so nothing can be wrong in the way
an allocator is wrong. It is the first back end that runs and the yardstick
the real allocator is measured against.
"""

from __future__ import annotations

import itertools

from . import assem as R
from . import quad as Q
from .assem import Instr, LabelI, MoveI, Oper

_spill_ids = itertools.count(1_000_000)


def new_spill_slot(f: Q.Function) -> int:
    s = next(_spill_ids)
    f.slots[s] = Q.Slot(8, 8, "spill")
    return s


def allocate(f: Q.Function, code: list[Instr]) -> list[Instr]:
    slots: dict[int, int] = {}

    def slot(t: int) -> int:
        if t not in slots:
            slots[t] = new_spill_slot(f)
        return slots[t]

    scratch = [R.NUM["t0"], R.NUM["t1"], R.NUM["t2"]]
    out: list[Instr] = []
    for i in code:
        if isinstance(i, LabelI):
            out.append(i)
            continue
        src = R.uses(i)
        dst = R.defs(i)
        new_src: list[int] = []
        k = 0
        for t in src:
            if t < 32:
                new_src.append(t)
            else:
                r = scratch[k]
                k += 1
                out.append(Oper("ld `d0, {off}(`s0)", [r], [R.FP], slot=slot(t)))
                new_src.append(r)
        new_dst = [d if d < 32 else scratch[0] for d in dst]
        if isinstance(i, MoveI):
            out.append(MoveI(i.asm, new_dst[0], new_src[0]))
        else:
            out.append(Oper(i.asm, new_dst, new_src, i.jumps, i.slot))
        for d in dst:
            if d >= 32:
                out.append(Oper("sd `s0, {off}(`s1)", [], [scratch[0], R.FP], slot=slot(d)))
    return out
