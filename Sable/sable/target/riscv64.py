"""RISC-V RV64IM: the first target, and still the one the rest of the
compiler is written around.

Nothing is new here: the registers are ``assem``'s, the selector is
``select.select``, the emitter ``emit.emit_function``, the runtime
``runtime/crt0.s`` and ``rt.s``. This class only says so, so that the code
that takes a ``Target`` gives exactly the output it gave before targets.
"""

from __future__ import annotations

import os
import shutil
from typing import TYPE_CHECKING

from .. import assem as R
from ..assem import Instr, Oper
from . import Target

if TYPE_CHECKING:
    from .. import quad as Q


class RiscV64(Target):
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
    ld_flags = ["--no-relax"]      # the runtime never sets gp, so the linker must not use it

    def k_error(self) -> str:
        return f"--k must be between {self.kmin} and {self.kmax}: {self.k_reason}"

    def format_instr(self, i: Instr, colour: dict[int, int] | None = None) -> str:
        return R.format_instr(i, colour)

    def select(self, f: Q.Function, callee_saved: list[int]) -> list[Instr]:
        from ..select import select
        return select(f, callee_saved)

    def spill_load(self, r: int, slot: int) -> Oper:
        return Oper("ld `d0, {off}(`s0)", [r], [R.FP], slot=slot)

    def spill_store(self, r: int, slot: int) -> Oper:
        return Oper("sd `s0, {off}(`s1)", [], [r, R.FP], slot=slot)

    def emit_function(self, f: Q.Function, code: list[Instr], colour: dict[int, int],
                      offsets: dict[int, int], globl: bool = False) -> list[str]:
        from ..emit import emit_function
        return emit_function(f, code, colour, offsets, globl)

    def runtime_source(self, name: str | None = None) -> str:
        from ..emit import runtime_source
        return runtime_source(name)

    def tools(self) -> tuple[str, str, list[str]]:
        prefix = os.environ.get("SABLE_CROSS", "riscv64-linux-gnu-")
        qemu = os.environ.get("SABLE_QEMU", "qemu-riscv64")
        run = [] if shutil.which(qemu) is None and os.uname().machine == "riscv64" else [qemu]
        return prefix + "as", prefix + "ld", run
