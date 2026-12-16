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
"""

from __future__ import annotations

from .assem import Instr, LabelI, MoveI, Oper, defs, uses
from .target import Target

LOAD, MUL, DIV = 3, 3, 12

RISCV_LOADS = frozenset({"ld", "lw", "lwu", "lh", "lhu", "lb", "lbu", "fld"})
RISCV_STORES = frozenset({"sd", "sw", "sh", "sb", "fsd"})
MULS = frozenset({"mul", "mulh", "mulhu", "mulhsu", "mulw", "madd", "msub", "smulh", "umulh"})
DIVS = frozenset({"div", "divu", "rem", "remu", "divw", "remw", "sdiv", "udiv"})
STOPS = frozenset({"call", "jal", "jalr", "bl", "blr", "ret", "ecall", "syscall"})


def lines(asm: str) -> list[list[str]]:
    """The words of each line of an instruction."""
    return [line.split() for line in asm.split("\n") if line.split()]


def barrier(i: Instr) -> bool:
    if isinstance(i, LabelI):
        return True
    if isinstance(i, MoveI):
        return False
    return (i.jumps is not None or "__rt_" in i.asm
            or any(w[0] in STOPS or w[0].endswith(":") for w in lines(i.asm)))


def memory(tg: Target, i: Instr) -> str:
    """"store", "load" or "" (no memory)."""
    if not isinstance(i, Oper):
        return ""
    ops = [w[0] for w in lines(i.asm)]
    if tg.name == "riscv64":
        load, store = any(op in RISCV_LOADS for op in ops), any(op in RISCV_STORES for op in ops)
    else:
        load, store = any(op.startswith("ld") for op in ops), any(op.startswith("st") for op in ops)
    return "store" if store else "load" if load else ""


def latency(tg: Target, i: Instr) -> int:
    if not isinstance(i, Oper):
        return 1
    n = LOAD if memory(tg, i) == "load" else 1
    for w in lines(i.asm):
        n = max(n, MUL if w[0] in MULS else DIV if w[0] in DIVS else 1)
    return n


def schedule_run(run: list[Instr], tg: Target, colour: dict[int, int]) -> tuple[list[Instr], int]:
    """The run in its new order, and how many instructions left their places."""
    n = len(run)
    if n < 2:
        return run, 0
    reg = [({colour.get(t, t) for t in defs(i)}, {colour.get(t, t) for t in uses(i)}) for i in run]
    mem = [memory(tg, i) for i in run]
    slot = [i.slot if isinstance(i, Oper) else None for i in run]
    lat = [latency(tg, i) for i in run]
    succ: list[list[tuple[int, int]]] = [[] for _ in run]
    pred: list[list[tuple[int, int]]] = [[] for _ in run]
    for j in range(n):
        for k in range(j):
            (dk, uk), (dj, uj) = reg[k], reg[j]
            if dk & uj:
                e = lat[k]
            elif (dk & dj or uk & dj
                  or (mem[k] and mem[j] and "store" in (mem[k], mem[j])
                      and not (slot[k] is not None and slot[j] is not None and slot[k] != slot[j]))):
                e = 1
            else:
                continue
            succ[k].append((j, e))
            pred[j].append((k, e))
    prio = [0] * n
    for j in range(n - 1, -1, -1):
        prio[j] = max([lat[j]] + [e + prio[s] for s, e in succ[j]])

    def length(order: list[int]) -> int:
        start = [0] * n
        t = end = 0
        for j in order:
            s = max([t] + [start[p] + e for p, e in pred[j]])
            start[j], t, end = s, s + 1, max(end, s + lat[j])
        return end

    waiting = [len(pred[j]) for j in range(n)]
    earliest = [0] * n
    done = [False] * n
    order: list[int] = []
    cycle = 0
    while len(order) < n:
        free = [j for j in range(n) if not done[j] and waiting[j] == 0]
        ready = [j for j in free if earliest[j] <= cycle]
        if not ready:
            cycle = min(earliest[j] for j in free)
            continue
        pick = ready[0]
        for j in ready[1:]:
            if prio[j] > prio[pick]:
                pick = j
        order.append(pick)
        done[pick] = True
        for s, e in succ[pick]:
            waiting[s] -= 1
            earliest[s] = max(earliest[s], cycle + e)
        cycle += 1
    if length(order) < length(list(range(n))):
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
