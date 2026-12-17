"""RewriteProgram: spill code for the actual spills of a round (Appel,
Modern Compiler Implementation, §11.3; doc/08-regalloc.md §5).

Each spilled temp gets a frame slot. Before every instruction that reads it,
a load into a fresh temp; after every instruction that writes it, a store
from a fresh temp. The fresh temps live only around one instruction, so the
next round can colour them.

Entry point: ``rewrite``. A spilled temp that is cheap to build again has no
slot (advanced: -O only; remat.py, doc/08-regalloc.md §12).
"""

from __future__ import annotations

from .. import assem as R
from .. import quad as Q
from ..assem import Instr, LabelI, MoveI, Oper
from ..naive import new_spill_slot
from ..target import Target, default as default_target
from .remat import dead_defs


def rewrite(f: Q.Function, code: list[Instr], spilled: list[int], fresh: set[int],
            target: Target | None = None, remat: dict[int, Oper] | None = None,
            cheap: set[int] | None = None,
            rebuilt: dict[int, tuple[Oper, list[int]]] | None = None,
            removed: set[int] | None = None) -> list[Instr]:
    """Spill code: a load before each use and a store after each definition, in
    fresh temps (which are added to ``fresh``). A spilled temp in ``cheap``
    (-O; ``remat`` gives its instruction) has no slot: its definition goes, and
    the instruction that computes it is done again before each use.
    ``rebuilt`` collects, for the certificate, each such temp's instruction and
    the temps of its copies, and ``removed`` the temps (not fresh ones) whose
    definitions go."""
    tg = target or default_target()
    remat = remat or {}
    rebuild = {t: remat[t] for t in spilled if cheap and t in cheap}     # spilled temp -> its instruction
    gone = dead_defs(code, list(rebuild), remat) if rebuild else set()
    if removed is not None:
        removed.update(t for k in gone for t in R.defs(code[k]) if t not in fresh)
    slot = {t: new_spill_slot(f) for t in spilled if t not in rebuild}

    out: list[Instr] = []
    for k, i in enumerate(code):
        if isinstance(i, LabelI):
            out.append(i)
            continue
        if k in gone:
            continue

        # Each spilled temp of this instruction gets a fresh temp, live only around it.
        renamed: dict[int, int] = {}

        def fresh_for(t: int) -> int:
            if t not in renamed:
                renamed[t] = f.new_temp()
                fresh.add(renamed[t])
                if t in f.freal:
                    f.freal.add(renamed[t])
            return renamed[t]

        src = [fresh_for(t) if t in slot or t in rebuild else t for t in R.uses(i)]
        for t in R.uses(i):
            if t in slot:
                out.append(tg.spill_load(renamed[t], slot[t], t in f.freal))
            elif t in rebuild:
                out.append(_rebuild(rebuild[t], renamed[t], t, rebuilt))

        dst = [fresh_for(t) if t in slot else t for t in R.defs(i)]
        if isinstance(i, MoveI):
            out.append(MoveI(i.asm, dst[0], src[0]))
        else:
            out.append(Oper(i.asm, dst, src, i.jumps, i.slot))

        for t in R.defs(i):
            if t in slot:
                out.append(tg.spill_store(renamed[t], slot[t], t in f.freal))
    return out


def _rebuild(c: Oper, copy: int, t: int, rebuilt: dict[int, tuple[Oper, list[int]]] | None) -> Oper:
    """A copy of ``c``, the instruction that computes spilled temp ``t``, into
    ``copy``. The certificate's "remat" (doc/08-regalloc.md §12) shows the copy
    and its original: the checker sees that it depends on nothing that changes."""
    if rebuilt is not None:
        rebuilt.setdefault(t, (c, []))[1].append(copy)
    return Oper(c.asm, [copy], list(c.src), None, c.slot)
