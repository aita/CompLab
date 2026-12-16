"""The allocator that does not allocate: every temp lives in the frame.

Before each instruction its virtual sources are loaded into t0, t1, t2
(the target's ``naive_scratch``); after it, its virtual destination is
stored back from t0. Nothing is ever
kept in a register across instructions, so nothing can be wrong in the way
an allocator is wrong. It is the first back end that runs and the yardstick
the real allocator is measured against.
"""

from __future__ import annotations

import itertools

from . import assem as R
from . import quad as Q
from .assem import Instr, LabelI, MoveI, Oper
from .target import Target, default as default_target

_spill_ids = itertools.count(1_000_000)


def new_spill_slot(f: Q.Function) -> int:
    s = next(_spill_ids)
    f.slots[s] = Q.Slot(8, 8, "spill")
    return s


def allocate(f: Q.Function, code: list[Instr], target: Target | None = None) -> list[Instr]:
    t_ = target or default_target()
    slots: dict[int, int] = {}

    def slot(t: int) -> int:
        if t not in slots:
            slots[t] = new_spill_slot(f)
        return slots[t]

    scratch = t_.naive_scratch
    fscratch = t_.fnaive_scratch
    phys = f.phys
    # Scratch registers the caller expects back (x86-64's) are saved at entry
    # and restored before every return; RISC-V's and AArch64's are caller-saved.
    keep = {r: new_spill_slot(f) for r in scratch if r in t_.callee}
    out: list[Instr] = []
    for i in code:
        if isinstance(i, LabelI):
            out.append(i)
            if i.label == f.name:
                out += [t_.spill_store(r, s) for r, s in keep.items()]
            continue
        if keep and isinstance(i, Oper) and i.asm == "ret":
            out += [t_.spill_load(r, s) for r, s in keep.items()]
        src = R.uses(i)
        dst = R.defs(i)
        new_src: list[int] = []
        k = kf = 0
        for t in src:
            if t < phys:
                new_src.append(t)
            elif t in f.freal:          # a real: the floating-point scratch registers
                r = fscratch[kf]
                kf += 1
                out.append(t_.spill_load(r, slot(t), True))
                new_src.append(r)
            else:
                r = scratch[k]
                k += 1
                out.append(t_.spill_load(r, slot(t)))
                new_src.append(r)
        new_dst = [d if d < phys else fscratch[0] if d in f.freal else scratch[0] for d in dst]
        if isinstance(i, MoveI):
            out.append(MoveI(i.asm, new_dst[0], new_src[0]))
        else:
            out.append(Oper(i.asm, new_dst, new_src, i.jumps, i.slot))
        for d in dst:
            if d >= phys:
                real = d in f.freal
                out.append(t_.spill_store(fscratch[0] if real else scratch[0], slot(d), real))
    return out
