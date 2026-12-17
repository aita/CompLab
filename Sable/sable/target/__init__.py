"""Targets: what the back end needs to know about one machine.

The middle of the compiler never sees a machine. From instruction selection
on, everything that depends on one is in a ``Target``:

* the registers: their names, and their numbers below 32 (temps 0..31 are the
  machine's registers, virtual temps start at 32, on every target); in a
  routine of a module that uses reals (``Function.fregs``) temps 32..63 are
  the floating-point registers and virtual temps start at 64;
* the calling convention: argument registers, the result register, the
  static-link register, which registers a call clobbers and which it keeps,
  and the order in which the allocator tries colours, cut to K by ``colours``;
* the instruction selector (Quad IR to ``Oper``/``MoveI`` over temps), and the
  two instructions the allocators add, a spill load and a spill store;
* the emitter: prologue, epilogue, frame offsets that do not fit;
* the run-time library (``runtime/<target>/crt0.s`` and ``rt.s``);
* how to assemble, link and run the result (Sable's own assembler and linker,
  sable/asm, on every machine; GNU as and ld with ``toolchain="gnu"``).

The register allocator, liveness and the certificates know nothing else:
register numbers are just numbers below 32 (64 with the floating-point
registers, a second register class that the allocator colours on its own). Number 0 is never a colour on
any target, because the Lean checker requires the allocatable registers to
be in 1..31 (on RISC-V x0 is ``zero``; on AArch64 temp 0 is ``xzr`` and
temp n is x(n-1); on x86-64 temp 0 is not a register at all).

``get(name)`` returns the one instance of each target.

The book's chapter is doc/18-targets.md. Entry points: ``get`` and
``default``; ``Target`` and ``Tuning``.
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import tempfile
from dataclasses import dataclass
from importlib import resources
from pathlib import Path
from typing import TYPE_CHECKING, Literal

from ..assem import Instr, LabelI, Oper, defs, uses

if TYPE_CHECKING:
    from .. import quad as Q

NAMES = ("riscv64", "aarch64", "x86_64")

# The assembler and linker that make executables: Sable's own (sable/asm), or GNU as and ld.
type Toolchain = Literal["sable", "gnu"]


@dataclass(frozen=True, slots=True)
class Tuning:
    """What -O asks of instruction selection and the emitter (doc/21-backopt.md).
    At -O0 the selectors are given None and do what they always did."""
    rotate: bool = True             # loops rotated in the block order (cfg.rotated_layout)
    hoist: bool = True              # constants a loop builds in a register, built before it
    near: frozenset[str] = frozenset()  # routines a call reaches directly (RISC-V jal)
    saved: int = 0                  # callee-saved registers the allocator may use
    wrap: int | None = None         # the block that sets up the frame (cfg.shrink_wrap), per routine


class Target:
    """The description of one machine. The subclasses fill in the fields and
    the methods; nothing here is specific to a machine."""

    name: str
    regs: list[str]                 # 32 names; regs[t] for temp t < 32
    wide: dict[str, list[str]] = {}  # other widths: e.g. "b" -> byte names (x86), "w" -> 32-bit (AArch64)
    zero: int | None                # a register that reads 0, if the machine has one
    fp: int                         # the frame pointer
    args: list[int]                 # argument registers, in order
    ret: int                        # the result register
    link: int                       # the static link, on a call to a nested routine
    temps: list[int]                # caller-saved registers that are not arguments
    callee: list[int]               # callee-saved registers the allocator may use
    kmin: int = 9
    k_reason: str = ""
    naive_scratch: list[int]        # the naive allocator's three registers
    move_asm: str
    comment: str = "#"
    # -O's rematerialisation (doc/08-regalloc.md §12): the mnemonics of the
    # instructions that build a constant or a symbol's address from nothing, and
    # of the one that builds a frame address from fp alone
    remat_ops: frozenset[str] = frozenset()
    frame_ops: frozenset[str] = frozenset()
    # The floating-point registers, temps 32..63 (doc/23-real.md): their names,
    # the argument registers, the caller-saved ones that are not arguments, the
    # callee-saved ones, the move, and the naive allocator's scratch registers.
    fnames: list[str] = []
    fargs: list[int] = []
    ftemps: list[int] = []
    fcallee: list[int] = []
    fmove_asm: str = ""
    fnaive_scratch: list[int] = []

    @property
    def caller(self) -> list[int]:
        """The registers a call clobbers: what a call instruction defines."""
        return self.temps + self.args

    @property
    def allocatable(self) -> list[int]:
        """The order in which the allocator tries colours: caller-saved first, the
        arguments from the last one down, callee-saved last (they cost a save)."""
        return self.temps + list(reversed(self.args)) + self.callee

    @property
    def kmax(self) -> int:
        """The most colours --k may ask for."""
        return len(self.allocatable)

    @property
    def fret(self) -> int:
        """The register of a real result."""
        return self.fargs[0]

    @property
    def fcaller(self) -> list[int]:
        """The floating-point registers a call clobbers."""
        return self.ftemps + self.fargs

    @property
    def fallocatable(self) -> list[int]:
        """``allocatable`` for the floating-point registers."""
        return self.ftemps + list(reversed(self.fargs)) + self.fcallee

    def colours(self, k: int) -> list[int]:
        """The first ``k`` colours: every argument register always, then the
        temps, then the callee-saved registers, in the allocatable order."""
        alloc = self.allocatable
        if k >= len(alloc):
            return list(alloc)
        if k < self.kmin:
            raise ValueError(f"K must be at least {self.kmin}: {self.k_reason}")
        rest = (self.temps + self.callee)[:k - len(self.args)]
        return [r for r in alloc if r in self.args or r in rest]

    def fcolours(self, k: int) -> list[int]:
        """The floating-point colours for ``--k k``: the same rule as ``colours``,
        with at most as many as there are (doc/23-real.md §5)."""
        alloc = self.fallocatable
        if k >= len(alloc):
            return list(alloc)
        rest = (self.ftemps + self.fcallee)[:k - len(self.fargs)]
        return [r for r in alloc if r in self.fargs or r in rest]

    def k_error(self) -> str:
        """What the command line says when --k is out of range."""
        return f"--k must be between {self.kmin} and {self.kmax} on {self.name}: {self.k_reason}"

    def reg_name(self, t: int, colour: dict[int, int] | None = None, width: str = "",
                 phys: int = 32) -> str:
        """The name of temp ``t`` (through ``colour`` if it is virtual), at
        ``width`` if that is not the full register; ``%t`` if it has no colour."""
        if t >= phys:
            if colour is None or t not in colour:
                return f"%{t}" + (f".{width}" if width else "")
            t = colour[t]
        if t >= 32:
            return self.fnames[t - 32]
        return self.wide[width][t] if width else self.regs[t]

    # a `d0 or `s1 in a template, perhaps with a width suffix such as .w
    _SUB = re.compile(r"`([sd])(\d+)(?:\.([a-z]))?")

    def format_instr(self, i: Instr, colour: dict[int, int] | None = None, phys: int = 32) -> str:
        """An instruction as text: ```d0`` and ```s1`` become register names; a
        suffix ``.b``, ``.w`` names the register at another width."""
        if isinstance(i, LabelI):
            return f"{i.label}:"
        dsts, srcs = defs(i), uses(i)

        def sub(m: re.Match[str]) -> str:
            temps = dsts if m.group(1) == "d" else srcs
            return self.reg_name(temps[int(m.group(2))], colour, m.group(3) or "", phys)

        return "    " + self._SUB.sub(sub, i.asm)

    def select(self, f: Q.Function, callee_saved: list[int], long_branches: bool = False,
               tune: Tuning | None = None, fsig: dict[str, Q.FSig] | None = None) -> list[Instr]:
        """Quad IR to instructions over temps; ``long_branches`` asks for
        conditional branches that reach anywhere (where the machine has a
        short form that does not). ``fsig`` is the module's (``Module.fsig``):
        which arguments and results are reals."""
        raise NotImplementedError

    def out_of_reach(self, f: Q.Function, code: list[Instr], colour: dict[int, int]) -> bool:
        """Whether a short conditional branch in ``code``, allocated, may not
        reach its target: then the function is selected again with long branches.
        AArch64's b.cond reaches ±1 MiB and x86-64's jcc ±2 GiB: never."""
        return False

    def remat(self, i: Instr, phys: int = 32) -> bool:
        """Whether ``i`` computes its one virtual temp from nothing that changes:
        a constant, a symbol's address, or a frame address (fp plus a slot's
        offset). Such an instruction can be done again anywhere, and does
        nothing else (doc/08-regalloc.md §12)."""
        if not isinstance(i, Oper) or i.jumps is not None or len(i.dst) != 1 or i.dst[0] < phys:
            return False
        op = i.asm.split()[0]
        if not i.src:
            return op in self.remat_ops and " ptr [" not in i.asm      # x86-64: not a load
        return i.src == [self.fp] and op in self.frame_ops

    def remat_size(self, i: Oper) -> int:
        """How many machine instructions ``i`` (``remat``) is: one per line."""
        return i.asm.count("\n") + 1

    def spill_load(self, r: int, slot: int, real: bool = False) -> Oper:
        """``r`` from a spill slot; ``real``: ``r`` is a floating-point register."""
        raise NotImplementedError

    def spill_store(self, r: int, slot: int, real: bool = False) -> Oper:
        """``r`` into a spill slot; ``real``: ``r`` is a floating-point register."""
        raise NotImplementedError

    def emit_function(self, f: Q.Function, code: list[Instr], colour: dict[int, int],
                      offsets: dict[int, int], globl: bool = False, light: bool = False) -> list[str]:
        """The assembly lines of one allocated routine, with its prologue and
        epilogues; ``light``: -O's lighter frame, where the machine has one."""
        raise NotImplementedError

    prelude: list[str] = ["    .text"]     # the first lines of every assembly file

    def runtime_source(self, name: str | None = None) -> str:
        """``runtime/<name>/crt0.s`` and ``rt.s`` together, or one of them."""
        if name is None:
            return self.runtime_source("crt0.s") + self.runtime_source("rt.s")
        return resources.files("sable").joinpath("runtime", self.name, name).read_text()

    def tools(self) -> tuple[str, str, list[str]]:
        """The assembler, the linker, and the command that runs an executable
        (empty: run it directly)."""
        raise NotImplementedError

    def available(self, toolchain: Toolchain = "sable") -> bool:
        """Whether executables can be made and run here: with Sable's own assembler
        and linker, only the command that runs them is needed; with GNU's, as and ld too."""
        as_, ld, run = self.tools()
        need = run[:1] if toolchain == "sable" else [as_, ld, *run[:1]]
        return all(shutil.which(c) is not None for c in need)

    def link_exe(self, asms: list[str], exe: Path, toolchain: Toolchain = "sable") -> None:
        """Assemble each file and link the objects into ``exe``; the first file holds
        the runtime. ``toolchain`` "sable": Sable's assembler and linker (sable/asm);
        "gnu": GNU as on each file, ld on the objects."""
        if toolchain == "sable":
            from ..asm import assemble, link
            exe.write_bytes(link([assemble(a, self.name) for a in asms]))
            exe.chmod(0o755)
            return
        as_, ld, _ = self.tools()
        with tempfile.TemporaryDirectory() as tmp:
            objs = []
            for k, asm in enumerate(asms):
                s, o = Path(tmp) / f"m{k}.s", Path(tmp) / f"m{k}.o"
                s.write_text(asm)
                subprocess.run([as_, "-o", str(o), str(s)], check=True)
                objs.append(str(o))
            subprocess.run([ld, *self.ld_flags, "-o", str(exe), *objs], check=True)

    ld_flags: list[str] = []            # extra options for GNU ld

    def run(self, exe: Path, stdin: bytes) -> tuple[bytes, int]:
        """Run ``exe`` with ``stdin``: its output and exit code."""
        _, _, run = self.tools()
        p = subprocess.run([*run, str(exe.resolve())], input=stdin, capture_output=True, timeout=60)
        return p.stdout, p.returncode


def host_runs(machine: str, qemu: str) -> list[str]:
    """Run directly on a ``machine`` host, under ``qemu`` elsewhere."""
    return [] if os.uname().machine == machine else [qemu]


_targets: dict[str, Target] = {}


def get(name: str = "riscv64") -> Target:
    """The one instance of the target called ``name``."""
    if name not in _targets:
        if name == "riscv64":
            from .riscv64 import RiscV64
            _targets[name] = RiscV64()
        elif name == "aarch64":
            from .aarch64 import AArch64
            _targets[name] = AArch64()
        elif name == "x86_64":
            from .x86_64 import X86_64
            _targets[name] = X86_64()
        else:
            raise ValueError(f"unknown target {name!r}: one of {', '.join(NAMES)}")
    return _targets[name]


def default() -> Target:
    """RISC-V, the target when none is named."""
    return get("riscv64")
