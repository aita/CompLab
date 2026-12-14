"""The linker: relocatable objects to a static ELF64 RISC-V executable.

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
   ``auipc`` pair.

The executable has no dynamic section and no interpreter; the kernel (or
qemu) maps the two segments and jumps to ``_start``. It also has section
headers and a symbol table, so ``objdump -d`` can disassemble it.
"""

from __future__ import annotations

import struct
from dataclasses import dataclass

from . import isa
from .assembler import SECTIONS, Object

BASE = 0x10000
PAGE = 0x1000
EM_RISCV = 243


class LinkError(Exception):
    pass


@dataclass(slots=True)
class Image:
    entry: int
    addr: dict[str, int]                # section -> start address
    data: dict[str, bytearray]          # section contents (no .bss)
    bss_size: int
    symbols: dict[str, int]             # every symbol, for the symbol table (locals made unique)
    text_off: int                       # file offset of .text


def link(objs: list[Object], entry: str = "_start") -> bytes:
    return write_elf(layout_and_relocate(objs, entry))


def layout_and_relocate(objs: list[Object], entry: str) -> Image:
    # ---- placement of every object's part of every section
    ehdr, phdr = 64, 56
    text_off = (ehdr + 2 * phdr + 15) & ~15
    start = {".text": BASE + text_off}
    part: list[dict[str, int]] = [{} for _ in objs]
    out: dict[str, bytearray] = {s: bytearray() for s in SECTIONS if s != ".bss"}
    bss = 0
    addr: dict[str, int] = {}
    cur = start[".text"]
    for sec in SECTIONS:
        if sec == ".data":                              # the writable segment starts on a new page,
            cur = (cur + PAGE - 1) // PAGE * PAGE + (cur % PAGE)   # at the same offset within it
        al = max([o.align[sec] for o in objs] + [8 if sec != ".text" else 4])
        cur = (cur + al - 1) // al * al
        addr[sec] = cur
        size = 0
        for i, o in enumerate(objs):
            a = o.align[sec]
            pad = -size % a
            size += pad
            if sec != ".bss":
                out[sec] += bytes(pad) if sec != ".text" else b"\x13\x00\x00\x00" * (pad // 4)
                out[sec] += o.sections[sec]
            part[i][sec] = cur + size
            size += o.size(sec)
        if sec == ".bss":
            bss = size
        cur += size

    # ---- symbols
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
        for g in o.globals:
            if g not in o.symbols:
                raise LinkError(f".globl {g} is not defined")

    def resolve(i: int, name: str) -> int:
        o = objs[i]
        if name in o.symbols:
            s = o.symbols[name]
            return part[i][s.section] + s.offset
        if name in exported:
            return exported[name]
        raise LinkError(f"undefined symbol {name}")

    # ---- relocation
    for i, o in enumerate(objs):
        for r in o.relocs:
            if r.section == ".bss":
                raise LinkError("relocation in .bss")
            place = part[i][r.section] + r.offset
            target = resolve(i, r.symbol) + r.addend
            off = target - place
            buf = out[r.section]
            at = place - addr[r.section]
            word = int.from_bytes(buf[at:at + 4], "little")
            try:
                if r.kind == "BRANCH":
                    word = (word & 0x01FFF07F) | isa.b_type(0, 0, 0, 0, off)
                    buf[at:at + 4] = word.to_bytes(4, "little")
                elif r.kind == "JAL":
                    word = (word & 0xFFF) | isa.j_type(0, 0, off)
                    buf[at:at + 4] = word.to_bytes(4, "little")
                elif r.kind in ("CALL", "PCREL"):
                    hi, lo = isa.hi_lo(off)
                    w1 = (word & 0xFFF) | (hi << 12)
                    w2 = int.from_bytes(buf[at + 4:at + 8], "little")
                    w2 = (w2 & 0xFFFFF) | ((lo & 0xFFF) << 20)
                    buf[at:at + 8] = w1.to_bytes(4, "little") + w2.to_bytes(4, "little")
                elif r.kind == "ABS64":
                    buf[at:at + 8] = target.to_bytes(8, "little")
                else:
                    raise LinkError(f"unknown relocation {r.kind}")
            except isa.EncodeError as e:
                raise LinkError(f"{r.symbol} is out of reach from {place:#x}: {e}") from None
    if entry not in exported:
        raise LinkError(f"no entry point: {entry} is not exported")
    return Image(exported[entry], addr, out, bss, table, text_off)


# ---------------------------------------------------------------------- ELF

def write_elf(im: Image) -> bytes:
    text, ro, data = im.data[".text"], im.data[".rodata"], im.data[".data"]
    off = {s: a - BASE for s, a in im.addr.items()}       # file offset == address - BASE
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
        info = (1 << 4) | 0     # STB_GLOBAL? keep simple: global binding, no type
        syms.append(struct.pack("<IBBHQQ", n, info, 0, section_of(a), a, 0))
    symtab = b"".join(syms)

    sh_off_data = len(body)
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
    A, W, X = 2, 1, 4
    shdrs = [bytes(64),
             sh(names[".text"], 1, A | X, im.addr[".text"], off[".text"], len(text), align=4),
             sh(names[".rodata"], 1, A, im.addr[".rodata"], off[".rodata"], len(ro), align=8),
             sh(names[".data"], 1, A | W, im.addr[".data"], off[".data"], len(data), align=8),
             sh(names[".bss"], 8, A | W, im.addr[".bss"], off[".data"] + len(data), im.bss_size, align=8),
             sh(names[".symtab"], 2, 0, 0, symtab_off, len(symtab), link=6, info=1, align=8, entsize=24),
             sh(names[".strtab"], 3, 0, 0, strtab_off, len(strtab)),
             sh(names[".shstrtab"], 3, 0, 0, shstr_off, len(shstr))]
    blob += b"".join(shdrs)

    ident = b"\x7fELF" + bytes([2, 1, 1, 0]) + bytes(8)
    ehdr = ident + struct.pack("<HHIQQQIHHHHHH", 2, EM_RISCV, 1, im.entry, 64, shoff, 0,
                               64, 56, 2, 64, len(shdrs), 7)
    rx_size = off[".rodata"] + len(ro)
    rw_mem = im.addr[".bss"] + im.bss_size - im.addr[".data"]
    ph = struct.pack("<IIQQQQQQ", 1, 4 | 1, 0, BASE, BASE, rx_size, rx_size, PAGE)
    ph += struct.pack("<IIQQQQQQ", 1, 4 | 2, off[".data"], im.addr[".data"], im.addr[".data"],
                      len(data), rw_mem, PAGE)
    blob[0:len(ehdr) + len(ph)] = ehdr + ph
    del sh_off_data
    return bytes(blob)
