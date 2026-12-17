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

The book's chapter is doc/13-asm.md §5 and §6. Entry points: ``link``,
``layout_and_relocate`` and ``write_elf``.
"""

from __future__ import annotations

from collections.abc import Callable
from dataclasses import dataclass
from typing import TYPE_CHECKING

from . import a64, isa, x64
from .assembler import SECTIONS, Object, RelocKind
from .elf import ET_EXEC, PF_R, PF_W, PF_X, PT_LOAD, SHDR_SIZE, SHF_ALLOC, SHF_EXECINSTR, SHF_WRITE, SHT_NOBITS, \
    SHT_PROGBITS, SHT_STRTAB, SHT_SYMTAB, STB_GLOBAL, SYM_SIZE, append_tables, elf_header, program_header, \
    section_header, string_table, symbol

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


# The section headers of a static executable, in order (index 0 is the null one).
STATIC_SECTIONS = (".text", ".rodata", ".data", ".bss", ".symtab", ".strtab", ".shstrtab")


def write_elf(im: Image) -> bytes:
    """The ELF file of a static executable: the loaded image, then a symbol
    table and section headers for objdump."""
    off = {s: a - im.machine.base for s, a in im.addr.items()}       # file offset == address - base
    blob = loaded_image(im, off)
    symtab, strtab = static_symbols(im)
    shstr, names = string_table(list(STATIC_SECTIONS))
    symtab_off, strtab_off, shstr_off, shoff = append_tables(blob, symtab, strtab, shstr)

    shdrs = static_section_headers(im, off, names, (symtab_off, len(symtab)), (strtab_off, len(strtab)),
                                   (shstr_off, len(shstr)))
    blob += b"".join(shdrs)
    headers = elf_header(ET_EXEC, im.machine.em, im.entry, shoff, 2, len(shdrs),
                         STATIC_SECTIONS.index(".shstrtab") + 1) + static_program_headers(im, off)
    blob[0:len(headers)] = headers
    return bytes(blob)


def loaded_image(im: Image, off: dict[str, int]) -> bytearray:
    """The bytes of [base, end of .data), which the kernel maps; .bss takes no space."""
    text, ro, data = im.data[".text"], im.data[".rodata"], im.data[".data"]
    end_data = off[".data"] + len(data)
    body = bytearray(max(end_data, off[".rodata"] + len(ro)))
    body[off[".text"]:off[".text"] + len(text)] = text
    body[off[".rodata"]:off[".rodata"] + len(ro)] = ro
    body[off[".data"]:off[".data"] + len(data)] = data
    return body


def static_symbols(im: Image) -> tuple[bytes, bytes]:
    """.symtab and .strtab: every symbol, by address, as a global of no type."""
    secidx = {s: STATIC_SECTIONS.index(s) + 1 for s in (".text", ".rodata", ".data", ".bss")}

    def section_of(a: int) -> int:
        for s in (".bss", ".data", ".rodata", ".text"):
            if a >= im.addr[s]:
                return secidx[s]
        return secidx[".text"]

    strtab = bytearray(b"\0")
    syms = [bytes(SYM_SIZE)]
    for name, a in sorted(im.symbols.items(), key=lambda kv: kv[1]):
        n = len(strtab)
        strtab.extend(name.encode() + b"\0")
        syms.append(symbol(n, STB_GLOBAL << 4, section_of(a), a))
    return b"".join(syms), bytes(strtab)


def static_section_headers(im: Image, off: dict[str, int], names: dict[str, int], symtab: tuple[int, int],
                           strtab: tuple[int, int], shstr: tuple[int, int]) -> list[bytes]:
    """The section headers; the last three tables are given as (offset, size)."""
    text, ro, data = im.data[".text"], im.data[".rodata"], im.data[".data"]
    A, W, X = SHF_ALLOC, SHF_WRITE, SHF_EXECINSTR
    strtab_index = STATIC_SECTIONS.index(".strtab") + 1
    return [bytes(SHDR_SIZE),
            section_header(names[".text"], SHT_PROGBITS, A | X, im.addr[".text"], off[".text"], len(text),
                           align=im.machine.code_align),
            section_header(names[".rodata"], SHT_PROGBITS, A, im.addr[".rodata"], off[".rodata"], len(ro), align=8),
            section_header(names[".data"], SHT_PROGBITS, A | W, im.addr[".data"], off[".data"], len(data), align=8),
            section_header(names[".bss"], SHT_NOBITS, A | W, im.addr[".bss"], off[".data"] + len(data), im.bss_size,
                           align=8),
            section_header(names[".symtab"], SHT_SYMTAB, 0, 0, *symtab, link=strtab_index, info=1, align=8,
                           entsize=SYM_SIZE),
            section_header(names[".strtab"], SHT_STRTAB, 0, 0, *strtab),
            section_header(names[".shstrtab"], SHT_STRTAB, 0, 0, *shstr)]


def static_program_headers(im: Image, off: dict[str, int]) -> bytes:
    """Two segments: .text and .rodata read and execute, .data and .bss read and write."""
    base, page = im.machine.base, im.machine.page
    rx_size = off[".rodata"] + len(im.data[".rodata"])
    rw_mem = im.addr[".bss"] + im.bss_size - im.addr[".data"]
    return (program_header(PT_LOAD, PF_R | PF_X, 0, base, rx_size, rx_size, page)
            + program_header(PT_LOAD, PF_R | PF_W, off[".data"], im.addr[".data"], len(im.data[".data"]), rw_mem,
                             page))
