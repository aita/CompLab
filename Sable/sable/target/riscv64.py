"""RISC-V RV64IMD: the first target, and still the one the rest of the
compiler is written around.

Nothing is new here: the registers are ``assem``'s, the selector is
``select.select``, the emitter ``emit.emit_function``, the runtime
``runtime/crt0.s`` and ``rt.s``. This class only says so, so that the code
that takes a ``Target`` gives exactly the output it gave before targets.

The book's chapters are doc/07-select.md and doc/18-targets.md §1. Entry
point: ``RiscV64``.
"""

from __future__ import annotations

import os
import shutil
from typing import TYPE_CHECKING

from .. import assem as R
from ..assem import Instr, MoveI, Oper
from . import Target, Tuning

if TYPE_CHECKING:
    from .. import quad as Q


def li_size(v: int) -> int:
    """At most how many instructions ``li`` of ``v`` is."""
    from ..emit import fits12
    if fits12(v):
        return 1
    return 2 if -(1 << 31) <= v < 1 << 31 else 8


def max_size(f: Q.Function, code: list[Instr], colour: dict[int, int]) -> int:
    """At most how many instructions ``emit_function`` writes for ``code``
    (4 bytes each: RV64IM, no compressed instructions)."""
    from ..emit import fits12
    from ..quadinterp import frame_layout
    offsets = frame_layout(f)[0]
    n = 7                                           # the longest prologue
    for i in code:
        if isinstance(i, MoveI):
            n += colour.get(i.dst, i.dst) != colour.get(i.src, i.src)
        elif isinstance(i, Oper):
            if i.asm == "ret":
                n += 5                              # the longest epilogue and the ret
                continue
            for line in i.asm.split("\n"):
                words = line.split()
                if not words or words[0].endswith(":"):
                    continue
                if words[0] == "li":
                    n += li_size(int(words[-1]))
                elif words[0] in ("call", "la"):
                    n += 2                          # auipc and jalr, auipc and addi
                else:
                    n += 1
            if i.slot is not None and not fits12(offsets.get(i.slot, -(1 << 20))):
                n += 3                              # li t6 (2) and add
    return n


class RiscV64(Target):
    """RV64IMD, through assem.py, select.py and emit.py."""

    name = "riscv64"
    regs = list(R.NAMES)
    zero = R.ZERO
    fp = R.FP
    args = list(R.ARGS)
    ret = R.ARGS[0]
    link = R.T2
    temps = list(R.TEMPS)
    callee = list(R.CALLEE)
    k_reason = "a0..a7 are needed for every call"
    naive_scratch = [R.NUM["t0"], R.NUM["t1"], R.NUM["t2"]]
    move_asm = "mv `d0, `s0"
    remat_ops = frozenset({"li", "la"})
    fnames = list(R.FNAMES)
    fargs = list(R.FARGS)
    ftemps = list(R.FTEMPS)
    fcallee = list(R.FCALLEE)
    fmove_asm = "fmv.d `d0, `s0"
    fnaive_scratch = [R.FNUM["ft0"], R.FNUM["ft1"], R.FNUM["ft2"]]
    frame_ops = frozenset({"addi"})
    ld_flags = ["--no-relax"]      # the runtime never sets gp, so the linker must not use it

    def k_error(self) -> str:
        return f"--k must be between {self.kmin} and {self.kmax}: {self.k_reason}"

    def format_instr(self, i: Instr, colour: dict[int, int] | None = None, phys: int = 32) -> str:
        return R.format_instr(i, colour, phys)

    def select(self, f: Q.Function, callee_saved: list[int], long_branches: bool = False,
               tune: Tuning | None = None, fsig: dict[str, Q.FSig] | None = None) -> list[Instr]:
        from ..select import Selector, select
        if long_branches:
            return Selector(f, callee_saved, True, tune, fsig).run()
        return select(f, callee_saved, tune, fsig)      # long branches past 900 instructions, before allocation

    def out_of_reach(self, f: Q.Function, code: list[Instr], colour: dict[int, int]) -> bool:
        """A conditional branch reaches ±4 KiB, 1024 instructions: a function
        that may emit more, and still has a short branch, is out of reach.
        select() guesses from the length before allocation; spills (all of
        them, with the naive allocator) can make it much longer."""
        short = any(isinstance(i, Oper) and i.jumps and i.asm[:1] == "b" and "\n" not in i.asm for i in code)
        return short and max_size(f, code, colour) > 1024

    def remat_size(self, i: Oper) -> int:
        """``la`` is auipc and addi; ``li`` one instruction to 8, as max_size counts them;
        a real constant is ``li t6`` and ``fmv.d.x``, or ``la t6`` and ``fld``."""
        lines = i.asm.split("\n")
        words = lines[0].split()
        if words[0] == "la":
            return 2 + len(lines) - 1
        if words[0] == "li":
            return li_size(int(words[-1])) + len(lines) - 1
        return 1

    def spill_load(self, r: int, slot: int, real: bool = False) -> Oper:
        return Oper(f"{'fld' if real else 'ld'} `d0, {{off}}(`s0)", [r], [R.FP], slot=slot)

    def spill_store(self, r: int, slot: int, real: bool = False) -> Oper:
        return Oper(f"{'fsd' if real else 'sd'} `s0, {{off}}(`s1)", [], [r, R.FP], slot=slot)

    def emit_function(self, f: Q.Function, code: list[Instr], colour: dict[int, int],
                      offsets: dict[int, int], globl: bool = False, light: bool = False) -> list[str]:
        from ..emit import emit_function
        return emit_function(f, code, colour, offsets, globl, light)

    def runtime_source(self, name: str | None = None) -> str:
        from ..emit import runtime_source
        return runtime_source(name)

    def tools(self) -> tuple[str, str, list[str]]:
        """GNU's cross tools (``SABLE_CROSS``) and qemu (``SABLE_QEMU``) unless this is a RISC-V host."""
        prefix = os.environ.get("SABLE_CROSS", "riscv64-linux-gnu-")
        qemu = os.environ.get("SABLE_QEMU", "qemu-riscv64")
        run = [] if shutil.which(qemu) is None and os.uname().machine == "riscv64" else [qemu]
        return prefix + "as", prefix + "ld", run
