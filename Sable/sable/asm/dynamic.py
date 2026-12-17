"""Dynamic linking: executables that ld-sable.so loads, and the shared libraries they need.

The objects are the same as for a static link (the compiler's assembly does
not change); what changes is what happens to a reference whose symbol is in
*another file*, a shared library that is only there when the program runs.
The linker cannot put an address into the instruction, so it makes the
instruction go through a table that the loader fills in:

==========================  ==========================================================
reference (``Reloc``)       to a symbol in another file
==========================  ==========================================================
``CALL``, ``JAL``           to this file's ``.plt`` stub, which jumps through a GOT slot
``PCREL`` (``la``)          ``auipc rd`` + ``addi rd, rd, lo`` becomes ``auipc rd`` +
                            ``ld rd, lo(rd)``: it reads the address from a GOT slot
``ABS64`` (``.dword s``)    an ``R_RISCV_64`` dynamic relocation at the place
``BRANCH``                  an error: a branch reaches only ±4 KiB
==========================  ==========================================================

and, in a shared library, which the loader puts at an address it chooses, an
``ABS64`` to the library's own symbol becomes an ``R_RISCV_RELATIVE``. Every
other reference inside a file is PC-relative and is resolved here, as in a
static link; a shared library's references to its own exported symbols too
(as ``-Bsymbolic``: nothing outside can replace them).

The output has the sections and segments below (an executable at 0x10000,
a shared library at 0; doc/B-units-dynlink.md §2 is the specification)::

    PT_LOAD R X   ELF header, program headers, .interp (executable only),
                  .dynsym .dynstr .hash .rela.dyn .rela.plt .plt .text .rodata
    PT_LOAD RW    (next page) .dynamic .got .data .bss

``.dynsym`` holds the symbols the loader needs: every undefined one that is
referred to and, in a shared library, every ``.globl`` one defined here.
``.hash`` is the SysV hash table the loader looks them up in. ``.got`` has one
8-byte slot per symbol called through the PLT (``R_RISCV_JUMP_SLOT`` in
``.rela.plt``), then one per symbol whose address is loaded with ``la``
(``R_RISCV_64`` in ``.rela.dyn``). There is no lazy binding, so no reserved GOT slots:
the loader fills every slot before the program starts (``DF_BIND_NOW``). The
first 32 bytes of ``.plt`` are where GNU ld puts the lazy-binding code (PLT0);
here they are eight ``ebreak`` that nothing jumps to, kept so that ``objdump``,
which counts the stubs from after them, names each stub ``sym@plt`` rightly.

The book's chapter is doc/15-dynlink.md. Entry points: ``link_dynamic`` (through
``linker.link``) and ``read_shared``.
"""

from __future__ import annotations

import struct
from dataclasses import dataclass, field

from . import isa
from .assembler import Object, Reloc, RelocKind
from .elf import ET_DYN, ET_EXEC, PF_R, PF_W, PF_X, PT_DYNAMIC, PT_INTERP, PT_LOAD, PT_PHDR, SHF_ALLOC, \
    SHF_EXECINSTR, SHF_INFO_LINK, SHF_WRITE, SHT_DYNAMIC, SHT_DYNSYM, SHT_HASH, SHT_NOBITS, SHT_PROGBITS, \
    SHT_RELA, SHT_STRTAB, SHT_SYMTAB, STB_GLOBAL, STT_FUNC, STT_NOTYPE, STT_OBJECT, STT_SECTION, \
    append_tables, elf_header, program_header, section_header, string_table, symbol
from .linker import BASE, EM_RISCV, NEW_PAGE, PAGE, Layout, LinkError, lookup, patch, place, symbols

DEFAULT_INTERP = "/usr/lib/sable/ld-sable.so"

R_RISCV_64, R_RISCV_RELATIVE, R_RISCV_JUMP_SLOT = 2, 3, 5
DT_NULL, DT_NEEDED, DT_PLTRELSZ, DT_HASH, DT_STRTAB, DT_SYMTAB, DT_RELA, DT_RELASZ, DT_RELAENT = 0, 1, 2, 4, 5, 6, 7, 8, 9
DT_STRSZ, DT_SYMENT, DT_SONAME, DT_PLTREL, DT_JMPREL, DT_RUNPATH, DT_FLAGS = 10, 11, 14, 20, 23, 29, 30
DT_FLAGS_1 = 0x6FFFFFFB
DF_BIND_NOW, DF_1_NOW = 8, 1

PLT_STUB = 16           # bytes per PLT stub
PLT_HEADER = 32         # GNU's lazy-binding PLT0; unused here, but objdump counts the stubs from after it
EBREAK = 0x00100073
T1, T3 = 6, 28          # the stub's registers (t2 is the static link: the stub must not touch it)


@dataclass(slots=True)
class SharedLib:
    """What linking against a shared library needs from it: its name and what it defines."""
    soname: str
    defines: set[str]


@dataclass(slots=True)
class Dynamic:
    """What kind of dynamic file to link, and what it needs."""
    shared: bool = False                                # a shared library (ET_DYN), else an executable
    needed: list[SharedLib] = field(default_factory=list)   # DT_NEEDED, in this order
    interp: str = DEFAULT_INTERP                        # PT_INTERP (executables)
    runpath: list[str] = field(default_factory=lambda: ["$ORIGIN"])   # DT_RUNPATH, joined with ':'
    soname: str | None = None                           # DT_SONAME (shared libraries)


def elf_hash(name: bytes) -> int:
    """The SysV ELF hash (the same function is in ldsable.s), in 32-bit arithmetic."""
    h = 0
    for c in name:
        h = ((h << 4) + c) & 0xFFFFFFFF
        g = h & 0xF0000000
        if g:
            h ^= g >> 24
        h &= ~g & 0xFFFFFFFF
    return h


def nbucket_for(n: int) -> int:
    """The smallest prime that is at least n (the number of .dynsym entries, the null one included)."""
    k = max(n, 2)
    while any(k % d == 0 for d in range(2, int(k ** 0.5) + 1)):
        k += 1
    return k


def read_shared(data: bytes, filename: str) -> SharedLib:
    """The SONAME (or else the file's name) and the defined dynamic symbols of a shared library."""
    if data[:4] != b"\x7fELF" or data[4] != 2 or struct.unpack_from("<HH", data, 16) != (ET_DYN, EM_RISCV):
        raise LinkError(f"{filename}: not a RISC-V shared object")
    shoff, = struct.unpack_from("<Q", data, 40)
    shnum, = struct.unpack_from("<H", data, 60)
    shdrs = [struct.unpack_from("<IIQQQQIIQQ", data, shoff + 64 * k) for k in range(shnum)]
    soname, defines = filename.rsplit("/", 1)[-1], set()

    def cstr(sec: int, off: int) -> str:
        base = shdrs[sec][4] + off
        return data[base:data.index(b"\0", base)].decode()

    for _, typ, _, _, off, size, link, _, _, _ in shdrs:
        if typ == SHT_DYNSYM:
            for k in range(1, size // 24):
                name, _, _, shndx, _, _ = struct.unpack_from("<IBBHQQ", data, off + 24 * k)
                if shndx != 0:
                    defines.add(cstr(link, name))
        elif typ == SHT_DYNAMIC:
            for k in range(size // 16):
                tag, val = struct.unpack_from("<qQ", data, off + 16 * k)
                if tag == DT_SONAME:
                    soname = cstr(link, val)
    return SharedLib(soname, defines)


@dataclass(slots=True)
class DynReloc:
    """A relocation for the loader (an entry of .rela.dyn or .rela.plt)."""
    place: int          # address of the 8 bytes to fill
    kind: int           # R_RISCV_*
    symbol: str         # "" for R_RISCV_RELATIVE
    addend: int


CALLS = (RelocKind.CALL, RelocKind.JAL)


@dataclass(slots=True)
class External:
    """The references of the objects to symbols in another file."""
    plt: list[str]          # symbols called through the PLT, in order of first call
    got: list[str]          # symbols whose address is loaded from the GOT
    undefined: list[str]    # every external symbol, for .dynsym


def external_references(objs: list[Object], dyn: Dynamic, part: list[dict[str, int]],
                        exported: dict[str, int]) -> External:
    """Step 1: which references go to another file, and what each needs."""
    provided = {s for lib in dyn.needed for s in lib.defines}
    ext = External([], [], [])
    for i, o in enumerate(objs):
        for r in o.relocs:
            if lookup(objs, part, exported, i, r.symbol) is not None:
                continue
            if not dyn.shared and r.symbol not in provided:
                raise LinkError(f"undefined symbol {r.symbol}")
            if r.kind == RelocKind.BRANCH:
                raise LinkError(f"branch to symbol in another object: {r.symbol}")
            if r.kind == RelocKind.PCREL:
                w2 = int.from_bytes(o.sections[r.section][r.offset + 4:r.offset + 8], "little")
                if w2 & 0x707F != 0x0013:
                    raise LinkError(f"{r.symbol} is in another object: only la (auipc+addi) can refer to it")
            table = ext.plt if r.kind in CALLS else ext.got if r.kind == RelocKind.PCREL else None
            if table is not None and r.symbol not in table:
                table.append(r.symbol)
            if r.symbol not in ext.undefined:
                ext.undefined.append(r.symbol)
    return ext


@dataclass(slots=True)
class StringTable:
    """.dynstr: the strings, each once, and where each starts."""
    data: bytearray = field(default_factory=lambda: bytearray(b"\0"))
    offset: dict[str, int] = field(default_factory=dict)

    def intern(self, s: str) -> int:
        """Where ``s`` starts, added if it is not there yet."""
        if s not in self.offset:
            self.offset[s] = len(self.data)
            self.data.extend(s.encode() + b"\0")
        return self.offset[s]


@dataclass(slots=True)
class Indirect:
    """Where the PLT stubs and GOT slots of the external symbols are."""
    plt: list[str]                  # symbols called through the PLT
    got: list[str]                  # symbols whose address is loaded from the GOT
    slot: dict[str, int]            # PLT symbol -> its GOT slot
    gslot: dict[str, int]           # GOT symbol -> its GOT slot
    stub: dict[str, int]            # PLT symbol -> its stub


# The DT_ tags of .dynamic that every file has (and DT_NULL), after DT_NEEDED,
# DT_RUNPATH and DT_SONAME: see dynamic_section.
FIXED_TAGS = 14


def link_dynamic(objs: list[Object], entry: str, dyn: Dynamic) -> bytes:
    """A dynamic executable or a shared library, in the four steps below."""
    base = 0 if dyn.shared else BASE

    probe = place(objs, 0, [".text", ".rodata", ".data", ".bss"], {})   # addresses do not matter yet
    exported, _ = symbols(objs, probe.part)
    ext = external_references(objs, dyn, probe.part, exported)
    plt, got = ext.plt, ext.got
    defined = sorted(exported, key=lambda n: (exported[n], n)) if dyn.shared else []

    # Step 2: the dynamic symbol table, its strings, the hash table: their sizes are known now.
    dynsyms = ext.undefined + defined
    strings = StringTable()
    for s in dynsyms:
        strings.intern(s)
    tags = file_tags(dyn, strings)
    nchain = 1 + len(dynsyms)
    nbucket = nbucket_for(nchain)
    # .rela.dyn: one per GOT address slot, one per ABS64 that the loader must fill
    abs_dyn = [(i, r) for i, o in enumerate(objs) for r in o.relocs if r.kind == RelocKind.ABS64
               and (dyn.shared or lookup(objs, probe.part, exported, i, r.symbol) is None)]
    n_rela = len(got) + len(abs_dyn)
    n_dynamic = len(tags) + FIXED_TAGS
    interp = dyn.interp.encode() + b"\0"
    synth = {
        ".interp": (len(interp), 1),
        ".dynsym": (24 * nchain, 8),
        ".dynstr": (len(strings.data), 1),
        ".hash": (4 * (2 + nbucket + nchain), 8),
        ".rela.dyn": (24 * n_rela, 8),
        ".rela.plt": (24 * len(plt), 8),
        ".plt": ((PLT_HEADER + PLT_STUB * len(plt)) if plt else 0, 16),
        ".dynamic": (16 * n_dynamic, 8),
        ".got": (8 * (len(plt) + len(got)), 8),
    }
    order = [".interp"] if not dyn.shared else []
    order += [".dynsym", ".dynstr", ".hash", ".rela.dyn", ".rela.plt", ".plt", ".text", ".rodata",
              NEW_PAGE, ".dynamic", ".got", ".data", ".bss"]
    phnum = 3 if dyn.shared else 5
    lay = place(objs, base + 64 + 56 * phnum, order, synth)
    addr = lay.addr
    exported, table = symbols(objs, lay.part)
    ind = Indirect(plt, got,
                   {s: addr[".got"] + 8 * k for k, s in enumerate(plt)},
                   {s: addr[".got"] + 8 * (len(plt) + k) for k, s in enumerate(got)},
                   {s: addr[".plt"] + PLT_HEADER + PLT_STUB * k for k, s in enumerate(plt)})

    # Step 3: relocation.
    rela = relocate(objs, lay, exported, dyn.shared, ind)
    assert len(rela) == n_rela
    jmprel = [DynReloc(ind.slot[s], R_RISCV_JUMP_SLOT, s, 0) for s in plt]

    # Step 4: the linker's own sections.
    content: dict[str, bytes] = {} if dyn.shared else {".interp": interp}
    content[".dynstr"] = bytes(strings.data)
    content[".dynsym"] = dynsym_section(objs, dynsyms, strings.offset, exported, section_indices(dyn.shared))
    content[".hash"] = hash_section(dynsyms, nbucket)
    symidx = {s: k + 1 for k, s in enumerate(dynsyms)}
    content[".rela.dyn"] = rela_section(rela, symidx)
    content[".rela.plt"] = rela_section(jmprel, symidx)
    content[".plt"] = plt_section(plt, ind.slot, ind.stub)
    content[".got"] = bytes(8 * (len(plt) + len(got)))
    content[".dynamic"] = dynamic_section(tags, addr, len(strings.data), n_rela, len(plt))
    assert len(content[".dynamic"]) == 16 * n_dynamic
    for s in (".text", ".rodata", ".data"):
        content[s] = bytes(lay.out[s])
    for s, b in content.items():
        assert len(b) == lay.size[s], s

    if entry in exported:
        e_entry = exported[entry]
    elif dyn.shared:
        e_entry = 0
    else:
        raise LinkError(f"no entry point: {entry} is not exported")
    return write_dynamic_elf(dyn.shared, base, addr, lay.size, content, table, e_entry, phnum)


def file_tags(dyn: Dynamic, strings: StringTable) -> list[tuple[int, int]]:
    """The tags of .dynamic that depend on the file: DT_NEEDED, DT_RUNPATH, DT_SONAME."""
    tags: list[tuple[int, int]] = [(DT_NEEDED, strings.intern(lib.soname)) for lib in dyn.needed]
    if dyn.runpath:
        tags.append((DT_RUNPATH, strings.intern(":".join(dyn.runpath))))
    if dyn.shared:
        tags.append((DT_SONAME, strings.intern(dyn.soname or "a.so")))
    return tags


def relocate(objs: list[Object], lay: Layout, exported: dict[str, int], shared: bool,
             ind: Indirect) -> list[DynReloc]:
    """Fill in every reference that the linker can; return .rela.dyn, the
    relocations left to the loader (R_RISCV_RELATIVE first, as GNU ld has them)."""
    addr, out = lay.addr, lay.out
    rela: list[DynReloc] = []
    for i, o in enumerate(objs):
        for r in o.relocs:
            if r.section == ".bss":
                raise LinkError("relocation in .bss")
            p = lay.part[i][r.section] + r.offset
            buf, at = out[r.section], p - addr[r.section]
            target = lookup(objs, lay.part, exported, i, r.symbol)
            if target is not None:                              # in this file: as in a static link
                patch(buf, at, r.kind, p, target + r.addend, r.symbol)
                if r.kind == RelocKind.ABS64 and shared:                # ... but the library can be anywhere
                    rela.append(DynReloc(p, R_RISCV_RELATIVE, "", target + r.addend))
                    writable(r, p)
            elif r.kind in CALLS:
                patch(buf, at, r.kind, p, ind.stub[r.symbol], r.symbol)
            elif r.kind == RelocKind.PCREL:                     # addi -> ld: load the address
                w2 = int.from_bytes(buf[at + 4:at + 8], "little")
                buf[at + 4:at + 8] = ((w2 & ~0x707F) | 0x3003).to_bytes(4, "little")
                patch(buf, at, r.kind, p, ind.gslot[r.symbol], r.symbol)
            else:                                               # ABS64
                writable(r, p)
                rela.append(DynReloc(p, R_RISCV_64, r.symbol, r.addend))
    rela = [DynReloc(ind.gslot[s], R_RISCV_64, s, 0) for s in ind.got] + rela
    rela.sort(key=lambda d: (d.kind != R_RISCV_RELATIVE, d.place))
    return rela


def rela_section(rs: list[DynReloc], symidx: dict[str, int]) -> bytes:
    """.rela.dyn or .rela.plt: an Elf64_Rela per relocation."""
    return b"".join(struct.pack("<QQq", d.place, (symidx[d.symbol] << 32 if d.symbol else 0) | d.kind,
                                d.addend) for d in rs)


def dynamic_section(tags: list[tuple[int, int]], addr: dict[str, int], strsz: int, n_rela: int,
                    n_plt: int) -> bytes:
    """.dynamic: the file's own tags, then the fixed ones."""
    tags = tags + [(DT_HASH, addr[".hash"]), (DT_STRTAB, addr[".dynstr"]), (DT_SYMTAB, addr[".dynsym"]),
                   (DT_STRSZ, strsz), (DT_SYMENT, 24),
                   (DT_RELA, addr[".rela.dyn"]), (DT_RELASZ, 24 * n_rela), (DT_RELAENT, 24),
                   (DT_JMPREL, addr[".rela.plt"]), (DT_PLTRELSZ, 24 * n_plt), (DT_PLTREL, DT_RELA),
                   (DT_FLAGS, DF_BIND_NOW), (DT_FLAGS_1, DF_1_NOW), (DT_NULL, 0)]
    return b"".join(struct.pack("<qQ", t, v) for t, v in tags)


def dynsym_section(objs: list[Object], dynsyms: list[str], stroff: dict[str, int], exported: dict[str, int],
                   sec_index: dict[str, int]) -> bytes:
    """.dynsym: the null symbol, then each of ``dynsyms``, defined here or not."""
    syms = [bytes(24)]
    for s in dynsyms:
        if s in exported:
            a = exported[s]
            sec = next(o.symbols[s].section for o in objs if s in o.globals)
            typ = STT_FUNC if sec == ".text" else STT_OBJECT
            syms.append(symbol(stroff[s], (STB_GLOBAL << 4) | typ, sec_index[sec], a))
        else:
            syms.append(symbol(stroff[s], (STB_GLOBAL << 4) | STT_NOTYPE, 0, 0))
    return b"".join(syms)


def hash_section(dynsyms: list[str], nbucket: int) -> bytes:
    """.hash: the SysV hash table of .dynsym (symbol k + 1 is dynsyms[k])."""
    nchain = 1 + len(dynsyms)
    bucket, chain = [0] * nbucket, [0] * nchain
    for k in range(1, nchain):
        h = elf_hash(dynsyms[k - 1].encode()) % nbucket
        chain[k], bucket[h] = bucket[h], k          # k goes in front of the bucket's chain
    return struct.pack(f"<{2 + nbucket + nchain}I", nbucket, nchain, *bucket, *chain)


def plt_section(plt: list[str], slot: dict[str, int], stub: dict[str, int]) -> bytes:
    """.plt: the unused header, then a stub per symbol that jumps through its GOT slot."""
    stubs = bytearray(EBREAK.to_bytes(4, "little") * (PLT_HEADER // 4) if plt else b"")
    for s in plt:
        hi, lo = isa.hi_lo(slot[s] - stub[s])
        for w in (isa.u_type(0x17, T3, hi), isa.i_type(0x03, 3, T3, T3, lo),   # auipc t3 ; ld t3, lo(t3)
                  isa.i_type(0x67, 0, T1, T3, 0), isa.i_type(0x13, 0, 0, 0, 0)):   # jalr t1, t3 ; nop
            stubs += w.to_bytes(4, "little")
    return bytes(stubs)


def writable(r: Reloc, place: int) -> None:
    """The loader writes only into the RW segment: a dynamic relocation must be in .data."""
    if r.section != ".data":
        raise LinkError(f"{r.symbol}: a dynamic relocation at {place:#x} would be in {r.section}, "
                        f"which is not writable (put the .dword in .data)")


def section_indices(shared: bool) -> dict[str, int]:
    """The index of each section header, by name."""
    names = ([] if shared else [".interp"]) + [".dynsym", ".dynstr", ".hash", ".rela.dyn", ".rela.plt", ".plt",
                                               ".text", ".rodata", ".dynamic", ".got", ".data", ".bss",
                                               ".symtab", ".strtab", ".shstrtab"]
    return {n: k + 1 for k, n in enumerate(names)}


def section_at(addr: dict[str, int], a: int) -> str:
    """The section a label at address ``a`` is in (for .symtab), as the static linker finds it."""
    for s in (".bss", ".data", ".rodata"):
        if a >= addr[s]:
            return s
    return ".text"


def write_dynamic_elf(shared: bool, base: int, addr: dict[str, int], size: dict[str, int],
                      content: dict[str, bytes], table: dict[str, int], entry: int, phnum: int) -> bytes:
    """The file is the image of [base, end of .data) (file offset = address - base), then the
    symbol table and the section headers, which are not loaded."""
    off = {s: a - base for s, a in addr.items()}
    end_data = off[".data"] + size[".data"]
    blob = bytearray(end_data)
    for s, b in content.items():
        if s in off:
            blob[off[s]:off[s] + len(b)] = b

    idx = section_indices(shared)
    symtab, strtab, nlocal = dynamic_symtab(idx, addr, size, table)
    shstr, sname = string_table(list(idx))
    symtab_off, strtab_off, shstr_off, shoff = append_tables(blob, symtab, strtab, shstr)

    shdrs = [bytes(64)] + loaded_section_headers(idx, sname, addr, size, off, end_data)
    shdrs.append(section_header(sname[".symtab"], SHT_SYMTAB, 0, 0, symtab_off, len(symtab),
                                idx[".strtab"], nlocal, 8, 24))
    shdrs.append(section_header(sname[".strtab"], SHT_STRTAB, 0, 0, strtab_off, len(strtab), 0, 0, 1, 0))
    shdrs.append(section_header(sname[".shstrtab"], SHT_STRTAB, 0, 0, shstr_off, len(shstr), 0, 0, 1, 0))
    blob += b"".join(shdrs)

    ehdr = elf_header(ET_DYN if shared else ET_EXEC, EM_RISCV, entry, shoff, phnum, len(shdrs), idx[".shstrtab"])
    phdrs = dynamic_program_headers(shared, base, addr, size, off, end_data, phnum)
    blob[0:len(ehdr) + len(phdrs)] = ehdr + phdrs
    return bytes(blob)


def dynamic_symtab(idx: dict[str, int], addr: dict[str, int], size: dict[str, int],
                   table: dict[str, int]) -> tuple[bytes, bytes, int]:
    """.symtab and .strtab: every label but .L ones, as in the static link; first, a
    section symbol for .plt (STB_LOCAL, STT_SECTION), so that objdump calls the unused
    header <.plt>. Also the number of local symbols."""
    strtab, syms = bytearray(b"\0"), [bytes(24)]
    if size[".plt"]:
        syms.append(symbol(0, STT_SECTION, idx[".plt"], addr[".plt"]))
    nlocal = len(syms)
    for name, a in sorted(table.items(), key=lambda kv: kv[1]):
        n = len(strtab)
        strtab.extend(name.encode() + b"\0")
        syms.append(symbol(n, STB_GLOBAL << 4, idx[section_at(addr, a)], a))
    return b"".join(syms), bytes(strtab), nlocal


def loaded_section_headers(idx: dict[str, int], sname: dict[str, int], addr: dict[str, int],
                           size: dict[str, int], off: dict[str, int], end_data: int) -> list[bytes]:
    """The headers of the sections that are loaded, in the order of ``idx``."""
    A, W, X = SHF_ALLOC, SHF_WRITE, SHF_EXECINSTR
    # name -> (type, flags, link, info, align, entsize)
    kinds: dict[str, tuple[int, int, str, int, int, int]] = {
        ".interp": (SHT_PROGBITS, A, "", 0, 1, 0),
        ".dynsym": (SHT_DYNSYM, A, ".dynstr", 1, 8, 24),
        ".dynstr": (SHT_STRTAB, A, "", 0, 1, 0),
        ".hash": (SHT_HASH, A, ".dynsym", 0, 8, 4),
        ".rela.dyn": (SHT_RELA, A, ".dynsym", 0, 8, 24),
        ".rela.plt": (SHT_RELA, A | SHF_INFO_LINK, ".dynsym", idx[".got"], 8, 24),
        ".plt": (SHT_PROGBITS, A | X, "", 0, 16, 16),
        ".text": (SHT_PROGBITS, A | X, "", 0, 4, 0),
        ".rodata": (SHT_PROGBITS, A, "", 0, 8, 0),
        ".dynamic": (SHT_DYNAMIC, A | W, ".dynstr", 0, 8, 16),
        ".got": (SHT_PROGBITS, A | W, "", 0, 8, 8),
        ".data": (SHT_PROGBITS, A | W, "", 0, 8, 0),
        ".bss": (SHT_NOBITS, A | W, "", 0, 8, 0),
    }
    shdrs = []
    for n in idx:
        if n in kinds:
            typ, flags, link, info, align, ent = kinds[n]
            o = off[n] if n != ".bss" else end_data
            shdrs.append(section_header(sname[n], typ, flags, addr[n], o, size[n],
                                        idx[link] if link else 0, info, align, ent))
    return shdrs


def dynamic_program_headers(shared: bool, base: int, addr: dict[str, int], size: dict[str, int],
                            off: dict[str, int], end_data: int, phnum: int) -> bytes:
    """PT_PHDR and PT_INTERP (executables only), the two PT_LOAD segments, PT_DYNAMIC."""
    rx_end = off[".rodata"] + size[".rodata"]
    rw_file = end_data - off[".dynamic"]
    rw_mem = addr[".bss"] + size[".bss"] - addr[".dynamic"]
    phdrs = b""
    if not shared:
        phdrs += program_header(PT_PHDR, PF_R, 64, base + 64, 56 * phnum, 56 * phnum, 8)
        phdrs += program_header(PT_INTERP, PF_R, off[".interp"], addr[".interp"], size[".interp"],
                                size[".interp"], 1)
    phdrs += program_header(PT_LOAD, PF_R | PF_X, 0, base, rx_end, rx_end, PAGE)
    phdrs += program_header(PT_LOAD, PF_R | PF_W, off[".dynamic"], addr[".dynamic"], rw_file, rw_mem, PAGE)
    phdrs += program_header(PT_DYNAMIC, PF_R | PF_W, off[".dynamic"], addr[".dynamic"], size[".dynamic"],
                            size[".dynamic"], 8)
    return phdrs
