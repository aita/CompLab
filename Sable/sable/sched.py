"""Instruction scheduling (-O, doc/21-backopt.md §18): list scheduling within
the straight-line runs of the allocated code, after the peephole optimiser.

The code is the allocator's, over temps, with its colours; dependences are
between registers (a temp's colour, or the machine register itself), so the
order of the uses and definitions of each register is kept up to the order
of two reads, so the colouring stays valid: liveness and interference through
the colours come out the same (Lean's sablec checks this on the scheduled
code; Python and OCaml do not). The certificate stays the allocator's and does
not cover this pass (doc/21-backopt.md §19).

A run ends at a barrier, which stays where it is: a label, a jump or branch,
a call, a return, anything that may stop the program (a call to ``__rt_``,
a local label). Within a run the dependence graph has an edge ``a → b``
(``a`` before ``b``) when

* ``b`` reads a register ``a`` writes (RAW): the edge waits for ``a``'s latency;
* ``b`` writes a register ``a`` reads (WAR) or writes (WAW): one cycle;
* both touch memory and one of them writes it, unless both name frame slots
  and the slots differ: one cycle.

The latencies are those of a simple in-order core, alike on RISC-V and
AArch64 (x86-64 is not scheduled): a load 3 cycles, a multiplication 3, a division 12, the rest 1.
The priority of an instruction is the length of the longest path from it to
the end of its run (its critical path). The scheduler issues one instruction
a cycle: of those whose predecessors are all issued and whose operands are
ready, the one with the highest priority, the earliest in the code on a tie;
if none is ready, it waits for the first. The new order is kept only if the
model says the run finishes sooner than in the old one.

Entry point: ``schedule``; ``list_schedule`` is the textbook list
scheduler (Muchnick, Advanced Compiler Design and Implementation, ch. 17).
"""

from __future__ import annotations

from enum import Enum

from .assem import Instr, LabelI, MoveI, Oper, defs, uses
from .target import Target

# The latencies, in cycles, of a load, a multiplication and a division.
LOAD, MUL, DIV = 3, 3, 12

RISCV_LOADS = frozenset({"ld", "lw", "lwu", "lh", "lhu", "lb", "lbu", "fld"})
RISCV_STORES = frozenset({"sd", "sw", "sh", "sb", "fsd"})
MULS = frozenset({"mul", "mulh", "mulhu", "mulhsu", "mulw", "madd", "msub", "smulh", "umulh"})
DIVS = frozenset({"div", "divu", "rem", "remu", "divw", "remw", "sdiv", "udiv"})
STOPS = frozenset({"call", "jal", "jalr", "bl", "blr", "ret", "ecall", "syscall"})


class Access(Enum):
    """How an instruction touches memory."""
    NONE = 0
    LOAD = 1
    STORE = 2


def lines(asm: str) -> list[list[str]]:
    """The words of each line of an instruction."""
    return [line.split() for line in asm.split("\n") if line.split()]


def barrier(i: Instr) -> bool:
    """Whether ``i`` ends a run and must stay where it is."""
    if isinstance(i, LabelI):
        return True
    if isinstance(i, MoveI):
        return False
    return (i.jumps is not None or "__rt_" in i.asm
            or any(w[0] in STOPS or w[0].endswith(":") for w in lines(i.asm)))


def memory(tg: Target, i: Instr) -> Access:
    """Whether ``i`` stores, loads (and does not store), or leaves memory alone."""
    if not isinstance(i, Oper):
        return Access.NONE
    ops = [w[0] for w in lines(i.asm)]
    if tg.name == "riscv64":
        load, store = any(op in RISCV_LOADS for op in ops), any(op in RISCV_STORES for op in ops)
    else:
        load, store = any(op.startswith("ld") for op in ops), any(op.startswith("st") for op in ops)
    return Access.STORE if store else Access.LOAD if load else Access.NONE


def latency(tg: Target, i: Instr) -> int:
    """The cycles until ``i``'s result can be read: the slowest of its lines."""
    if not isinstance(i, Oper):
        return 1
    n = LOAD if memory(tg, i) is Access.LOAD else 1
    for w in lines(i.asm):
        n = max(n, MUL if w[0] in MULS else DIV if w[0] in DIVS else 1)
    return n


type Edges = list[list[tuple[int, int]]]     # per instruction: (the other one, the delay)


def dependences(run: list[Instr], tg: Target, colour: dict[int, int], lat: list[int]) -> tuple[Edges, Edges]:
    """The dependence graph of a run: each instruction's successors and
    predecessors, with the cycles the later one must wait."""
    regs = [({colour.get(t, t) for t in defs(i)}, {colour.get(t, t) for t in uses(i)}) for i in run]
    mem = [memory(tg, i) for i in run]
    slot = [i.slot if isinstance(i, Oper) else None for i in run]
    succ: Edges = [[] for _ in run]
    pred: Edges = [[] for _ in run]
    for j in range(len(run)):
        for k in range(j):
            (defs_k, uses_k), (defs_j, uses_j) = regs[k], regs[j]
            both_memory = mem[k] is not Access.NONE and mem[j] is not Access.NONE
            one_stores = Access.STORE in (mem[k], mem[j])
            other_slots = slot[k] is not None and slot[j] is not None and slot[k] != slot[j]
            if defs_k & uses_j:                                     # read after write
                delay = lat[k]
            elif (defs_k & defs_j or uses_k & defs_j                # write after write or read
                  or (both_memory and one_stores and not other_slots)):
                delay = 1
            else:
                continue
            succ[k].append((j, delay))
            pred[j].append((k, delay))
    return succ, pred


def finish_time(order: list[int], pred: Edges, lat: list[int]) -> int:
    """The cycle at which the last instruction of ``order`` has its result,
    one instruction issued per cycle at the earliest."""
    start = [0] * len(lat)
    cycle = end = 0
    for j in order:
        s = max([cycle] + [start[p] + delay for p, delay in pred[j]])
        start[j], cycle, end = s, s + 1, max(end, s + lat[j])
    return end


def list_schedule(succ: Edges, pred: Edges, lat: list[int]) -> list[int]:
    """The order in which the list scheduler issues the instructions."""
    n = len(lat)

    # The priority: the longest path from the instruction to the end of the run.
    prio = [0] * n
    for j in range(n - 1, -1, -1):
        prio[j] = max([lat[j]] + [delay + prio[s] for s, delay in succ[j]])

    waiting = [len(pred[j]) for j in range(n)]      # predecessors not yet issued
    earliest = [0] * n                              # the cycle its operands are ready
    done = [False] * n
    order: list[int] = []
    cycle = 0
    while len(order) < n:
        free = [j for j in range(n) if not done[j] and waiting[j] == 0]
        ready = [j for j in free if earliest[j] <= cycle]
        if not ready:
            cycle = min(earliest[j] for j in free)
            continue
        pick = ready[0]                             # the highest priority, the earliest on a tie
        for j in ready[1:]:
            if prio[j] > prio[pick]:
                pick = j
        order.append(pick)
        done[pick] = True
        for s, delay in succ[pick]:
            waiting[s] -= 1
            earliest[s] = max(earliest[s], cycle + delay)
        cycle += 1
    return order


def schedule_run(run: list[Instr], tg: Target, colour: dict[int, int]) -> tuple[list[Instr], int]:
    """The run in its new order, and how many instructions left their places."""
    n = len(run)
    if n < 2:
        return run, 0
    lat = [latency(tg, i) for i in run]
    succ, pred = dependences(run, tg, colour, lat)
    order = list_schedule(succ, pred, lat)
    if finish_time(order, pred, lat) < finish_time(list(range(n)), pred, lat):
        return [run[j] for j in order], sum(1 for p, j in enumerate(order) if p != j)
    return run, 0


def schedule(code: list[Instr], tg: Target, colour: dict[int, int]) -> tuple[list[Instr], int]:
    """The scheduled code and the number of instructions that moved. Not on
    x86-64: its cores execute out of order, and there the measured time was
    no better (doc/21-backopt.md §18)."""
    if tg.name not in ("riscv64", "aarch64"):
        return code, 0
    out: list[Instr] = []
    run: list[Instr] = []
    moved = 0

    def flush() -> None:
        nonlocal moved
        new, m = schedule_run(run, tg, colour)
        moved += m
        out.extend(new)
        run.clear()

    for i in code:
        if barrier(i):
            flush()
            out.append(i)
        else:
            run.append(i)
    flush()
    return out, moved
