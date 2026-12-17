"""An assembler and a linker for the instructions this compiler emits, on its three
machines: RV64IM (assembler.py, isa.py), AArch64 (a64.py) and x86-64 (x64.py), the
last two assembled by twopass.py; one linker (linker.py) for all three, and
dynamic linking (dynamic.py) on RISC-V. The book's chapters are doc/13-asm.md
and doc/15-dynlink.md.

Entry points: ``assemble`` (text to a relocatable ``Object``) and ``link``
(objects to an ELF file).
"""

from __future__ import annotations

from .assembler import AsmError, Object
from .linker import LinkError, link

MACHINES = ("riscv64", "aarch64", "x86_64")


def assemble(text: str, machine: str = "riscv64") -> Object:
    """Assembly text to a relocatable object, for ``machine``."""
    if machine == "riscv64":
        from .assembler import assemble as riscv
        return riscv(text)
    from .twopass import assemble as twopass
    return twopass(text, machine)


__all__ = ["AsmError", "LinkError", "MACHINES", "Object", "assemble", "link"]
