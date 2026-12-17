"""Assembly output: frames, prologues and epilogues, data, and the runtime.

Frame layout (the frame pointer s0 is the stack pointer at entry)::

    fp -  8   ra
    fp - 16   the caller's fp
    fp - ...  slots: escaping variables, temporaries, spills
    sp        (16-byte aligned)

A slot's offset is known only now, after allocation has added its spill
slots, which is why selected instructions carry ``{off}`` and a slot id.
An offset that does not fit in 12 bits is built in t6, the one register
reserved for this.

The book's chapter is doc/09-emit.md. Entry points: ``emit_module`` and
``emit_function`` (RISC-V; the other targets have their own
``emit_function``), and ``runtime_source``.
"""

from __future__ import annotations

import re
from importlib import resources
from typing import TYPE_CHECKING

from . import assem as R
from . import quad as Q
from .assem import Instr, LabelI, MoveI, Oper
from .quadinterp import frame_layout

if TYPE_CHECKING:
    from .target import Target

# The two shapes of instruction that name a frame slot: a slot's address, and a load or store.
ADDI = re.compile(r"^addi `d0, `s0, \{off\}$")
MEM = re.compile(r"^(ld|lbu|sd|sb|fld|fsd) `([sd])0, \{off\}\(`s(\d)\)$")


def fits12(v: int) -> bool:
    """Whether ``v`` fits a 12-bit signed immediate."""
    return -2048 <= v < 2048


def needs_frame(f: Q.Function, code: list[Instr]) -> bool:
    """A frame is needed for slots, for a call (it overwrites ra), and wherever fp is used."""
    if f.slots:
        return True
    for i in code:
        if isinstance(i, Oper) and (i.asm.startswith(("call ", "jal ")) or R.FP in i.src or R.FP in i.dst):
            return True
        if isinstance(i, MoveI) and R.FP in (i.src, i.dst):
            return True
    return False


def prologue(size: int, light: bool) -> list[str]:
    """Save ra and the caller's fp, point fp at the frame, and make room for the slots."""
    if light:
        return [f"    addi sp, sp, {-size}", f"    sd ra, {size - 8}(sp)", f"    sd s0, {size - 16}(sp)",
                f"    addi s0, sp, {size}"]
    out = ["    addi sp, sp, -16", "    sd ra, 8(sp)", "    sd s0, 0(sp)", "    addi s0, sp, 16"]
    if size > 16:
        if fits12(16 - size):
            out.append(f"    addi sp, sp, {16 - size}")
        else:
            out += [f"    li t6, {size - 16}", "    sub sp, sp, t6"]
    return out


def epilogue(size: int, light: bool) -> list[str]:
    """Restore ra and the caller's fp and sp (the ``ret`` itself is not included)."""
    if light:
        return [f"    ld ra, {size - 8}(sp)", f"    ld s0, {size - 16}(sp)", f"    addi sp, sp, {size}"]
    return ["    ld ra, -8(s0)", "    mv t6, s0", "    ld s0, -16(s0)", "    mv sp, t6"]


def with_offset(text: str, off: int) -> str:
    """An instruction template with its slot's offset filled in; an offset that
    does not fit in 12 bits is added in t6."""
    if fits12(off):
        return text.replace("{off}", str(off))
    if ADDI.match(text):
        return f"li t6, {off}\n    add `d0, `s0, t6"
    m = MEM.match(text)
    assert m, text
    ins, kind, base = m.group(1), m.group(2), m.group(3)
    return f"li t6, {off}\n    add t6, `s{base}, t6\n    {ins} `{kind}0, 0(t6)"


def emit_function(f: Q.Function, code: list[Instr], colour: dict[int, int],
                  offsets: dict[int, int], globl: bool = False, light: bool = False) -> list[str]:
    """The assembly lines of one routine, allocated with ``colour``.

    ``light`` (-O): a frame smaller than 2 KiB is set up and taken down with
    sp-relative instructions, sp moving once each way (doc/21-backopt.md §3).
    A routine shrink-wrapped by the selector sets up its frame at its frame
    label, and returns without one before it."""
    from .cfg import frame_label
    _, size = frame_layout(f)
    framed = needs_frame(f, code)
    wrap = frame_label(f)
    start = wrap if any(isinstance(i, LabelI) and i.label == wrap for i in code) else f.name
    light = light and size < 2048
    inside = False                  # past the label where the frame is set up
    out = [f"    .globl {f.name}" if globl or f.name == "sable_main" else "", f"    .p2align 2"]

    for i in code:
        if isinstance(i, LabelI):
            out.append(f"{i.label}:")
            if i.label == start:
                inside = True
                if framed:
                    out += prologue(size, light)
            continue
        if isinstance(i, MoveI):
            if colour.get(i.dst, i.dst) == colour.get(i.src, i.src):
                continue
            out.append(f"    {i.asm.split()[0]} {R.reg_name(i.dst, colour, f.phys)}, "
                       f"{R.reg_name(i.src, colour, f.phys)}")
            continue
        if i.asm == "ret":
            if framed and inside:
                out += epilogue(size, light)
            out.append("    ret")
            continue
        text = i.asm if i.slot is None else with_offset(i.asm, offsets[i.slot])
        out.append(R.format_instr(Oper(text, i.dst, i.src), colour, f.phys))
    return out


def data_lines(m: Q.Module) -> list[str]:
    """The module's data: read-only, initialised, then zeroed (.bss)."""
    lines: list[str] = []
    ro = [d for d in m.data if d.readonly]
    data = [d for d in m.data if not d.readonly and d.init is not None]
    bss = [d for d in m.data if d.init is None]
    for section, items in ((".section .rodata", ro), (".data", data)):
        if items:
            lines.append(f"    {section}")
            for d in items:
                assert d.init is not None
                lines.append(f"    .p2align {max(d.align, 1).bit_length() - 1}")
                if d.label in m.exports:
                    lines.append(f"    .globl {d.label}")
                lines.append(f"{d.label}:")
                for k in range(0, len(d.init), 16):
                    lines.append("    .byte " + ", ".join(str(x) for x in d.init[k:k + 16]))
                if d.size > len(d.init):
                    lines.append(f"    .zero {d.size - len(d.init)}")
    if bss:
        lines.append("    .bss")
        for d in bss:
            lines.append(f"    .p2align {max(d.align, 1).bit_length() - 1}")
            if d.label in m.exports:
                lines.append(f"    .globl {d.label}")
            lines.append(f"{d.label}:")
            lines.append(f"    .zero {d.size}")
    return lines


def emit_module(m: Q.Module, code: dict[str, list[Instr]], colours: dict[str, dict[int, int]],
                runtime: bool = True, target: Target | None = None, light: bool = False) -> str:
    """The program's assembly; with ``runtime``, followed by the run-time library's,
    so that the one file assembles and links on its own. ``target`` (RISC-V by
    default) emits the routines; the data is the same on every target."""
    offsets: dict[int, int] = {}
    for f in m.functions:
        offsets.update(frame_layout(f)[0])

    lines = ["# generated by Sable", *(["    .text"] if target is None else target.prelude)]
    for f in m.functions:
        exported = f.name in m.exports
        colour = colours.get(f.name, {})
        if target is None:
            lines += emit_function(f, code[f.name], colour, offsets, exported, light)
        else:
            lines += target.emit_function(f, code[f.name], colour, offsets, exported, light)

    from .target.common import pool
    lines += pool(lines)                # the real constants of AArch64 and x86-64
    lines += data_lines(m)
    if runtime:
        lines.append(runtime_source() if target is None else target.runtime_source())
    return "\n".join(x for x in lines if x != "") + "\n"


def runtime_source(name: str | None = None) -> str:
    """``runtime/<name>``; by default crt0.s and rt.s together, the one file GNU as is given."""
    if name is None:
        return runtime_source("crt0.s") + runtime_source("rt.s")
    return resources.files("sable").joinpath("runtime", name).read_text()
