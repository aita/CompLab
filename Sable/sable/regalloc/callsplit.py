"""Live-range splitting of reals around calls (advanced: -O only, on a
machine with no callee-saved floating-point register, i.e. x86-64;
doc/08-regalloc.md §13).

A real live across a call can only be in memory there, and a spilled temp
is loaded before every use and stored after every definition, also where no
call is near. So a temp for which that costs more is split around its calls
instead: a move to a new temp just before each call it is live across, and a
move back just after. The new temp lives only across calls, where every
floating-point register is clobbered, so it is spilled (a store before the
call and a load after it) and the temp itself keeps a register everywhere
else. This is the "split around calls" of Cooper and Simpson, "Live Range
Splitting in a Graph Coloring Register Allocator" (CC 1998), in its
simplest form.

Entry point: ``split_around_calls``, run once before the first round.
"""

from __future__ import annotations

from .. import assem as R
from .. import quad as Q
from ..assem import Instr, LabelI, MoveI, Oper
from ..liveness import liveness
from ..target import Target
from .loopdepth import loop_depth, spill_weight
from .remat import remat_values


def split_around_calls(f: Q.Function, code: list[Instr], target: Target) -> list[Instr]:
    """``code`` with each real temp split around the calls it is live across,
    where that costs less than spilling it.

    Calls that follow each other in straight-line code with no use or
    definition of the temp between them share one save and one restore. The
    cost of the split is a store and a load per such group, weighted by 10 to
    the loop depth, as the allocator weighs spill code; the temp is split only
    when that is less than its own spill cost (its uses and definitions,
    weighted the same way). A temp that can be computed again
    (rematerialised) is left alone."""
    if target.fcallee or not f.freal:
        return code
    calls = _calls(code, target)
    if not calls:
        return code
    depth = loop_depth(code, recursion=True)
    cost = _real_spill_costs(f, code, depth)
    across = _live_across_calls(f, code, calls, remat_values(code, target, f.phys))

    before: dict[int, list[Instr]] = {}
    after: dict[int, list[Instr]] = {}
    for t in sorted(across):
        groups = _call_groups(code, across[t], t)
        if sum(2 * spill_weight(depth[g[0]]) for g in groups) >= cost[t]:
            continue
        s = f.new_temp()
        f.freal.add(s)
        for g in groups:
            before.setdefault(g[0], []).append(MoveI(target.fmove_asm, s, t))
            after.setdefault(g[-1], []).append(MoveI(target.fmove_asm, t, s))
    if not before:
        return code

    out: list[Instr] = []
    for k, i in enumerate(code):
        out += before.get(k, [])
        out.append(i)
        out += after.get(k, [])
    return out


def _calls(code: list[Instr], target: Target) -> list[int]:
    """The positions of the calls: the instructions that clobber every
    caller-saved floating-point register."""
    clobbered = set(target.fcaller)
    return [k for k, i in enumerate(code)
            if isinstance(i, Oper) and i.jumps is None and clobbered <= set(i.dst)]


def _real_spill_costs(f: Q.Function, code: list[Instr], depth: list[int]) -> dict[int, float]:
    """Each virtual real temp's spill cost: its uses and definitions, weighted
    by their loop depth."""
    cost: dict[int, float] = {}
    for k, i in enumerate(code):
        for n in (*R.defs(i), *R.uses(i)):
            if n >= f.phys and n in f.freal:
                cost[n] = cost.get(n, 0.0) + spill_weight(depth[k])
    return cost


def _live_across_calls(f: Q.Function, code: list[Instr], calls: list[int],
                       remat: dict[int, Oper]) -> dict[int, list[int]]:
    """Each virtual real temp that is live across a call and cannot be
    rematerialised -> the calls it is live across."""
    live = liveness(code)
    across: dict[int, list[int]] = {}
    for k in calls:
        for t in live[k]:
            if t >= f.phys and t in f.freal and t not in remat and t not in R.defs(code[k]):
                across.setdefault(t, []).append(k)
    return across


def _call_groups(code: list[Instr], calls: list[int], t: int) -> list[list[int]]:
    """``calls`` in groups that share one save and one restore of ``t``."""
    groups: list[list[int]] = []
    for k in calls:
        if groups and _straight(code, groups[-1][-1], k, t):
            groups[-1].append(k)
        else:
            groups.append([k])
    return groups


def _straight(code: list[Instr], a: int, b: int, t: int) -> bool:
    """Whether the code from after ``a`` to ``b`` is straight-line and leaves t alone."""
    for i in code[a + 1:b + 1]:
        if isinstance(i, LabelI) or (isinstance(i, Oper) and i.jumps is not None):
            return False
        if t in R.defs(i) or t in R.uses(i):
            return False
    return True
