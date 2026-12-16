"""Machine instructions over temps, in the form of Appel's Assem module.

An instruction is a format string and the temps it reads and writes. In the
format, ```d0`` names the first destination and ```s1`` the second source;
the allocator never looks at the text, only at ``dst``, ``src`` and
``jumps``, and ``emit`` substitutes register names at the very end.

Temps 0..31 are the physical registers x0..x31, numbered as the hardware
numbers them. Virtual temps start at 32.
"""

from __future__ import annotations

import re
from dataclasses import dataclass

NAMES = ["zero", "ra", "sp", "gp", "tp", "t0", "t1", "t2", "s0", "s1",
         "a0", "a1", "a2", "a3", "a4", "a5", "a6", "a7",
         "s2", "s3", "s4", "s5", "s6", "s7", "s8", "s9", "s10", "s11",
         "t3", "t4", "t5", "t6"]
NUM = {n: i for i, n in enumerate(NAMES)}
# The D extension's registers are temps 32..63 in a routine of a module that
# uses reals (Function.fregs): f0..f31, by their ABI names.
FNAMES = ["ft0", "ft1", "ft2", "ft3", "ft4", "ft5", "ft6", "ft7", "fs0", "fs1",
          "fa0", "fa1", "fa2", "fa3", "fa4", "fa5", "fa6", "fa7",
          "fs2", "fs3", "fs4", "fs5", "fs6", "fs7", "fs8", "fs9", "fs10", "fs11",
          "ft8", "ft9", "ft10", "ft11"]
FNUM = {n: 32 + i for i, n in enumerate(FNAMES)}
FARGS = [FNUM[f"fa{i}"] for i in range(8)]
FTEMPS = [FNUM[f"ft{i}"] for i in range(12)]
FCALLEE = [FNUM[f"fs{i}"] for i in range(12)]

ZERO, RA, SP, FP, T2, T6 = 0, 1, 2, 8, 7, 31
ARGS = [NUM[f"a{i}"] for i in range(8)]
TEMPS = [NUM[f"t{i}"] for i in range(6)]                    # t0..t5 (t6 is reserved)
CALLEE = [NUM["s1"]] + [NUM[f"s{i}"] for i in range(2, 12)]  # s1..s11 (s0 is fp)
CALLER = TEMPS + ARGS                                       # clobbered by a call
# The order in which the allocator tries colours: caller-saved first, so that
# a callee-saved register, which costs a save and a restore, is the last resort.
ALLOCATABLE = TEMPS + list(reversed(ARGS)) + CALLEE


def colours(k: int) -> list[int]:
    """The first ``k`` colours: a0..a7 always, then t0.., then s1.."""
    if k >= len(ALLOCATABLE):
        return list(ALLOCATABLE)
    if k < 9:
        raise ValueError("K must be at least 9: a0..a7 are needed for every call")
    rest = (TEMPS + CALLEE)[:k - 8]
    return [r for r in ALLOCATABLE if r in ARGS or r in rest]


@dataclass(eq=False, slots=True)
class Oper:
    asm: str
    dst: list[int]
    src: list[int]
    jumps: list[str] | None = None   # None: falls through. A conditional branch lists both targets.
    slot: int | None = None          # a frame slot whose offset replaces {off}


@dataclass(eq=False, slots=True)
class MoveI:
    asm: str
    dst: int
    src: int


@dataclass(eq=False, slots=True)
class LabelI:
    asm: str
    label: str


type Instr = Oper | MoveI | LabelI


def defs(i: Instr) -> list[int]:
    match i:
        case Oper(dst=d):
            return d
        case MoveI(dst=d):
            return [d]
    return []


def uses(i: Instr) -> list[int]:
    match i:
        case Oper(src=s):
            return s
        case MoveI(src=s):
            return [s]
    return []


def reg_name(t: int, colour: dict[int, int] | None = None, phys: int = 32) -> str:
    """Temps below ``phys`` are registers (64: the routine has the D extension's too)."""
    if t >= phys:
        if colour is None or t not in colour:
            return f"%{t}"
        t = colour[t]
    return NAMES[t] if t < 32 else FNAMES[t - 32]


_SUB = re.compile(r"`([sd])(\d+)")


def format_instr(i: Instr, colour: dict[int, int] | None = None, phys: int = 32) -> str:
    if isinstance(i, LabelI):
        return f"{i.label}:"
    d, s = defs(i), uses(i)

    def sub(m: re.Match[str]) -> str:
        lst = d if m.group(1) == "d" else s
        return reg_name(lst[int(m.group(2))], colour, phys)

    return "    " + _SUB.sub(sub, i.asm)
