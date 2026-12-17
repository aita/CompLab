"""Rematerialisation (advanced: -O only; doc/08-regalloc.md §12).

A spilled temp that holds a constant or an address need not go to a frame
slot: the instruction that made it can be done again before each use, and
its definition removed (Chaitin 1982; Briggs, Cooper and Torczon,
"Rematerialization", PLDI 1992). The allocator does that for a temp when it
costs no more than the store and the loads of a spill.

Entry points:

* ``remat_values``: which temps can be built again, and by which instruction;
* ``remat_spill_costs``: the lower spill cost of those that are cheap to build
  again (used by Build, irc.py);
* ``dead_defs``: the definitions that a rematerialised spill removes (used by
  RewriteProgram, spill.py).
"""

from __future__ import annotations

from .. import assem as R
from ..assem import Instr, MoveI, Oper
from ..target import Target


def remat_values(code: list[Instr], target: Target, phys: int = 32) -> dict[int, Oper]:
    """The virtual temps whose value an instruction can compute again anywhere:
    a temp with one definition that is ``target.remat`` (a constant, a
    symbol's address, a frame address), or a move from such a temp, which
    holds the same value. Each maps to that instruction."""
    count: dict[int, int] = {}
    where: dict[int, Instr] = {}
    for i in code:
        for t in R.defs(i):
            count[t] = count.get(t, 0) + 1
            where[t] = i

    val: dict[int, Oper] = {}
    for t, i in where.items():
        if count[t] == 1 and isinstance(i, Oper) and (target.remat(i) if phys == 32 else target.remat(i, phys)):
            val[t] = i

    changed = True
    while changed:
        changed = False
        for i in code:
            if isinstance(i, MoveI) and i.dst >= phys and count[i.dst] == 1 and i.dst not in val \
                    and i.src in val:
                val[i.dst] = val[i.src]
                changed = True
    return val


def remat_spill_costs(sizes: dict[int, int], used: dict[int, float], count: dict[int, int],
                      made: dict[int, tuple[Instr, float]], cost: dict[int, float],
                      member: set[int] | None) -> set[int]:
    """Lower the spill cost of each temp of ``sizes`` (rematerialisable temp ->
    instructions it takes) that is cheaper to compute again at each use than to
    spill, in ``cost``, and return those temps (IRC's ``cheap``).

    Spilled, such a temp costs its instruction before each use (``used``, the
    weighted uses), no store, and its definition goes (``made``, its definition
    and weight; ``count``, the number of uses of every temp). When that is no
    more than a store and the loads, it is the temp's cost. ``member``: the
    temps of the register class being coloured (None: all)."""
    def saved(n: int) -> float:
        """What goes with n's definition: the instruction, and for a move from a
        temp used nowhere else, what goes with that temp's (dead_defs). Along a
        chain of moves w1 + (w2 + (... + w * size)), summed from the far end as
        the recursive definition would (a loop: a long chain needs no stack)."""
        ws: list[float] = []
        while True:
            i, w = made[n]
            if not isinstance(i, MoveI):
                total = w * sizes[n]
                break
            ws.append(w)
            if count[i.src] != 1:
                total = 0.0
                break
            n = i.src
        for w in reversed(ws):
            total = w + total
        return total

    cheap: set[int] = set()
    for n, size in sizes.items():
        if member is not None and n not in member:
            continue
        again = max(used.get(n, 0.0) * size - saved(n), 0.0)
        if again <= cost[n]:
            cost[n] = again
            cheap.add(n)
    return cheap


def dead_defs(code: list[Instr], spilled: list[int], remat: dict[int, Oper]) -> set[int]:
    """The positions of the definitions that a rematerialised spill removes: the
    one definition of each spilled temp in ``remat``, and then, for a move, the
    definition of its source if nothing else uses that (a chain of moves from a
    constant, as SSA destruction and hoisting leave it)."""
    uses: dict[int, int] = {}
    where: dict[int, int] = {}
    for k, i in enumerate(code):
        for t in R.uses(i):
            uses[t] = uses.get(t, 0) + 1
        for t in R.defs(i):
            where[t] = k

    gone: set[int] = set()
    todo = [t for t in spilled if t in remat]
    while todo:
        t = todo.pop()
        k = where[t]
        if k in gone:
            continue
        gone.add(k)
        i = code[k]
        if isinstance(i, MoveI) and i.src in remat:
            uses[i.src] -= 1
            if uses[i.src] == 0:
                todo.append(i.src)
    return gone
