"""The linker: relocatable objects to a static ELF64 executable, for RISC-V, AArch64 or x86-64.

1. **Layout.** The sections of the same name from every object are laid end to
   end, each object's part aligned as that object asked. ``.text`` and
   ``.rodata`` go in one read-and-execute segment, ``.data`` and ``.bss`` in
   one read-write segment that starts on a new page.
2. **Symbols.** A label is local to its object unless ``.globl`` exports it.
   A reference is looked up in its own object first, then among the exported
   symbols of all objects; a name exported twice, or found nowhere, is an error.
3. **Relocation.** Each reference is filled in with the distance from the
   instruction to the symbol (all references here are PC-relative, which is
   why the program would also run at another address), and its range is
   checked: ±4 KiB for a branch, ±1 MiB for ``jal``, ±2 GiB for an
   ``auipc`` pair. AArch64's and x86-64's references are filled in by
   a64.py's and x64.py's ``patch``; they are PC-relative too, except for the
   low 12 bits of ``add ... :lo12:sym``, which make sense with ``adrp``'s page.

What depends on the machine is in ``Machine``: the ELF machine number, where
the executable is loaded, the page size, and how code is padded.

The executable has no dynamic section and no interpreter; the kernel (or
qemu) maps the two segments and jumps to ``_start``. It also has section
headers and a symbol table, so ``objdump -d`` can disassemble it.

The three steps are functions of their own (``place``, ``symbols`` and
``lookup``, ``patch``) because dynamic linking (``dynamic.py``) does the same
three with more sections, and changes only what a reference to *another file*
becomes.
"""

from __future__ import annotations

import struct
from collections.abc import Callable
from dataclasses import dataclass
from typing import TYPE_CHECKING

from . import a64, isa, x64
from .assembler import SECTIONS, Object, RelocKind

if TYPE_CHECKING:
    from .dynamic import Dynamic

BASE = 0x10000
PAGE = 0x1000
EM_RISCV, EM_AARCH64, EM_X86_64 = 243, 183, 62


class LinkError(Exception):
    """An object that cannot be linked: an undefined symbol, a reference out of reach, ..."""


@dataclass(frozen=True, slots=True)
class Machine:
    """What the linker needs to know of one machine."""
    name: str
    em: int                             # e_machine
    base: int                           # where the executable is loaded: GNU ld's default for RISC-V,
    page: int                           # 0x400000 for the others; AArch64 kernels may have 64 KiB pages
    code_align: int                     # .text's least alignment
    fill: Callable[[int], bytes]        # n bytes of code padding, as GNU ld pads between objects
    insn_align: int                     # each object's .text's least alignment: where an instruction can start


def word_fill(nop: bytes) -> Callable[[int], bytes]:
    """Padding for fixed-width code: zeros up to the next word, then no-ops (as GNU as pads)."""
    return lambda n: bytes(n % 4) + nop * (n // 4)


MACHINES = {
    "riscv64": Machine("riscv64", EM_RISCV, BASE, PAGE, 4, word_fill(b"\x13\x00\x00\x00"), 4),  # addi x0, x0, 0
    "aarch64": Machine("aarch64", EM_AARCH64, 0x400000, 0x10000, 4, a64.fill, 4),
    "x86_64": Machine("x86_64", EM_X86_64, 0x400000, 0x1000, 16, x64.link_fill, 1),
}


def machine_of(objs: list[Object]) -> Machine:
    """The one machine all of ``objs`` are for (RISC-V if there are none)."""
    names = {o.machine for o in objs}
    if len(names) > 1:
        raise LinkError(f"objects for different machines: {', '.join(sorted(names))}")
    return MACHINES[names.pop() if names else "riscv64"]


@dataclass(slots=True)
class Image:
    """A linked static executable, before it is written as ELF."""
    entry: int
    addr: dict[str, int]                # section -> start address
    data: dict[str, bytearray]          # section contents (no .bss)
    bss_size: int
    symbols: dict[str, int]             # every symbol, for the symbol table (locals made unique)
    text_off: int                       # file offset of .text
    machine: Machine


def link(objs: list[Object], entry: str = "_start", dyn: "Dynamic | None" = None) -> bytes:
    """A static executable; with ``dyn``, a dynamic executable or a shared library (dynamic.py)."""
    if dyn is not None:
        if machine_of(objs).name != "riscv64":
            raise LinkError("dynamic linking is RISC-V only (ld-sable.so is RISC-V code)")
        from .dynamic import link_dynamic
        return link_dynamic(objs, entry, dyn)
    return write_elf(layout_and_relocate(objs, entry))


NEW_PAGE = "|"          # in a section order: the writable segment starts here, on the next page


@dataclass(slots=True)
class Layout:
    """Where ``place`` put the sections, and the objects' parts of them."""
    addr: dict[str, int]                # every section -> start address
    size: dict[str, int]                # every section -> size
    out: dict[str, bytearray]           # the objects' sections, concatenated (no .bss)
    part: list[dict[str, int]]          # object i's part of section s starts at part[i][s]


def place(objs: list[Object], start: int, order: list[str], synth: dict[str, tuple[int, int]]) -> Layout:
    """Lay the sections out from ``start`` in ``order``. A section in ``synth`` is one the linker
    makes itself (size, alignment); the others are the objects' parts, end to end."""
    mach = machine_of(objs)
    part: list[dict[str, int]] = [{} for _ in objs]
    out: dict[str, bytearray] = {s: bytearray() for s in SECTIONS if s != ".bss"}
    addr: dict[str, int] = {}
    sizes: dict[str, int] = {}
    cur = start
    for sec in order:
        if sec == NEW_PAGE:                             # the writable segment starts on a new page,
            pg = mach.page                              # at the same offset within it
            cur = (cur + pg - 1) // pg * pg + (cur % pg)
            continue
        if sec in synth:
            size, al = synth[sec]
        else:
            al = max([o.align[sec] for o in objs] + [8 if sec != ".text" else mach.code_align])
        cur = (cur + al - 1) // al * al
        addr[sec] = cur
        if sec not in synth:
            size = 0
            for i, o in enumerate(objs):
                a = max(o.align[sec], mach.insn_align) if sec == ".text" else o.align[sec]
                pad = -size % a
                size += pad
                if sec != ".bss":
                    out[sec] += bytes(pad) if sec != ".text" else mach.fill(pad)
                    out[sec] += o.sections[sec]
                part[i][sec] = cur + size
                size += o.size(sec)
        sizes[sec] = size
        cur += size
    return Layout(addr, sizes, out, part)


def symbols(objs: list[Object], part: list[dict[str, int]]) -> tuple[dict[str, int], dict[str, int]]:
    """The exported symbols, and every symbol for the symbol table (locals made unique)."""
    exported: dict[str, int] = {}
    table: dict[str, int] = {}
    for i, o in enumerate(objs):
        for name, s in o.symbols.items():
            a = part[i][s.section] + s.offset
            if name in o.globals:
                if name in exported:
                    raise LinkError(f"symbol {name} is defined in two objects")
                exported[name] = a
                table[name] = a
            elif not name.startswith(".L"):
                table[name if name not in table else f"{name}.{i}"] = a
        for g in sorted(o.globals):                 # sorted: the same error whatever the hash seed
            if g not in o.symbols:
                raise LinkError(f".globl {g} is not defined")
    return exported, table


def lookup(objs: list[Object], part: list[dict[str, int]], exported: dict[str, int], i: int,
           name: str) -> int | None:
    """Where ``name``, referred to from object i, is: its own label, or another object's export."""
    o = objs[i]
    if name in o.symbols:
        s = o.symbols[name]
        return part[i][s.section] + s.offset
    return exported.get(name)


def patch(buf: bytearray, at: int, kind: RelocKind, place: int, target: int, symbol: str) -> None:
    """Fill in one reference at ``buf[at]`` (address ``place``) to the address ``target``."""
    off = target - place
    word = int.from_bytes(buf[at:at + 4], "little")
    try:
        if kind == RelocKind.ABS64:
            buf[at:at + 8] = (target & ((1 << 64) - 1)).to_bytes(8, "little")
        elif kind in x64.RELOCATIONS:
            x64.patch(buf, at, kind, off)
        elif kind in a64.RELOCATIONS:
            a64.patch(buf, at, kind, place, target)
        elif kind == RelocKind.BRANCH:
            word = (word & 0x01FFF07F) | isa.b_type(0, 0, 0, 0, off)
            buf[at:at + 4] = word.to_bytes(4, "little")
        elif kind == RelocKind.JAL:
            word = (word & 0xFFF) | isa.j_type(0, 0, off)
            buf[at:at + 4] = word.to_bytes(4, "little")
        elif kind in (RelocKind.CALL, RelocKind.PCREL):       # auipc, then addi or jalr
            hi, lo = isa.hi_lo(off)
            w1 = (word & 0xFFF) | (hi << 12)
            w2 = int.from_bytes(buf[at + 4:at + 8], "little")
            w2 = (w2 & 0xFFFFF) | ((lo & 0xFFF) << 20)
            buf[at:at + 8] = w1.to_bytes(4, "little") + w2.to_bytes(4, "little")
        else:
            raise LinkError(f"unknown relocation {kind}")
    except (isa.EncodeError, a64.EncodeError, ValueError) as e:
        raise LinkError(f"{symbol} is out of reach from {place:#x}: {e}") from None


def layout_and_relocate(objs: list[Object], entry: str) -> Image:
    """Place the sections after the headers, and fill in every reference."""
    ehdr, phdr = 64, 56
    text_off = (ehdr + 2 * phdr + 15) & ~15
    lay = place(objs, machine_of(objs).base + text_off, [".text", ".rodata", NEW_PAGE, ".data", ".bss"], {})
    exported, table = symbols(objs, lay.part)
    for i, o in enumerate(objs):
        for r in o.relocs:
            if r.section == ".bss":
                raise LinkError("relocation in .bss")
            target = lookup(objs, lay.part, exported, i, r.symbol)
            if target is None:
                raise LinkError(f"undefined symbol {r.symbol}")
            p = lay.part[i][r.section] + r.offset
            patch(lay.out[r.section], p - lay.addr[r.section], r.kind, p, target + r.addend, r.symbol)
    if entry not in exported:
        raise LinkError(f"no entry point: {entry} is not exported")
    return Image(exported[entry], lay.addr, lay.out, lay.size[".bss"], table, text_off, machine_of(objs))


def write_elf(im: Image) -> bytes:
    """The ELF file of a static executable: the loaded image, then a symbol
    table and section headers for objdump."""
    text, ro, data = im.data[".text"], im.data[".rodata"], im.data[".data"]
    mach = im.machine
    base = mach.base
    off = {s: a - base for s, a in im.addr.items()}       # file offset == address - base
    # The file is the image of [BASE, end of .data); .bss takes no space.
    end_data = off[".data"] + len(data)
    body = bytearray(max(end_data, off[".rodata"] + len(ro)))
    body[off[".text"]:off[".text"] + len(text)] = text
    body[off[".rodata"]:off[".rodata"] + len(ro)] = ro
    body[off[".data"]:off[".data"] + len(data)] = data

    # symbol and string tables, section headers after the loaded image
    shstr = bytearray(b"\0")

    def sname(n: str) -> int:
        shstr.extend(n.encode() + b"\0")
        return len(shstr) - len(n) - 1

    strtab = bytearray(b"\0")
    syms = [bytes(24)]
    secidx = {".text": 1, ".rodata": 2, ".data": 3, ".bss": 4}

    def section_of(a: int) -> int:
        for s in (".bss", ".data", ".rodata", ".text"):
            if a >= im.addr[s]:
                return secidx[s]
        return 1

    for name, a in sorted(im.symbols.items(), key=lambda kv: kv[1]):
        n = len(strtab)
        strtab.extend(name.encode() + b"\0")
        info = 1 << 4           # STB_GLOBAL binding, no type
        syms.append(struct.pack("<IBBHQQ", n, info, 0, section_of(a), a, 0))
    symtab = b"".join(syms)

    blob = bytearray(body)
    symtab_off = (len(blob) + 7) & ~7
    blob += bytes(symtab_off - len(blob)) + symtab
    strtab_off = len(blob)
    blob += strtab
    names = {s: sname(s) for s in (".text", ".rodata", ".data", ".bss", ".symtab", ".strtab", ".shstrtab")}
    shstr_off = len(blob)
    blob += shstr
    shoff = (len(blob) + 7) & ~7
    blob += bytes(shoff - len(blob))

    def sh(name: int, typ: int, flags: int, addr: int, offset: int, size: int, link: int = 0,
           info: int = 0, align: int = 1, entsize: int = 0) -> bytes:
        return struct.pack("<IIQQQQIIQQ", name, typ, flags, addr, offset, size, link, info, align, entsize)

    A, W, X = 2, 1, 4                                     # SHF_ALLOC, SHF_WRITE, SHF_EXECINSTR
    shdrs = [bytes(64),
             sh(names[".text"], 1, A | X, im.addr[".text"], off[".text"], len(text), align=mach.code_align),
             sh(names[".rodata"], 1, A, im.addr[".rodata"], off[".rodata"], len(ro), align=8),
             sh(names[".data"], 1, A | W, im.addr[".data"], off[".data"], len(data), align=8),
             sh(names[".bss"], 8, A | W, im.addr[".bss"], off[".data"] + len(data), im.bss_size, align=8),
             sh(names[".symtab"], 2, 0, 0, symtab_off, len(symtab), link=6, info=1, align=8, entsize=24),
             sh(names[".strtab"], 3, 0, 0, strtab_off, len(strtab)),
             sh(names[".shstrtab"], 3, 0, 0, shstr_off, len(shstr))]
    blob += b"".join(shdrs)

    ident = b"\x7fELF" + bytes([2, 1, 1, 0]) + bytes(8)
    ehdr = ident + struct.pack("<HHIQQQIHHHHHH", 2, mach.em, 1, im.entry, 64, shoff, 0,
                               64, 56, 2, 64, len(shdrs), 7)
    rx_size = off[".rodata"] + len(ro)
    rw_mem = im.addr[".bss"] + im.bss_size - im.addr[".data"]
    ph = struct.pack("<IIQQQQQQ", 1, 4 | 1, 0, base, base, rx_size, rx_size, mach.page)
    ph += struct.pack("<IIQQQQQQ", 1, 4 | 2, off[".data"], im.addr[".data"], im.addr[".data"],
                      len(data), rw_mem, mach.page)
    blob[0:len(ehdr) + len(ph)] = ehdr + ph
    return bytes(blob)
