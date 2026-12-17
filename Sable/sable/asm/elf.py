"""The ELF64 file format, as far as the linkers write it (doc/13-asm.md §6,
doc/15-dynlink.md): the constants, and the headers and tables that a static
executable (linker.py) and a dynamic one (dynamic.py) both have.

Entry points: ``elf_header``, ``program_header``, ``section_header``,
``symbol``, ``string_table`` and ``append_tables``.
"""

from __future__ import annotations

import struct

ET_EXEC, ET_DYN = 2, 3
PT_LOAD, PT_DYNAMIC, PT_INTERP, PT_PHDR = 1, 2, 3, 6
PF_X, PF_W, PF_R = 1, 2, 4
SHT_PROGBITS, SHT_SYMTAB, SHT_STRTAB, SHT_RELA, SHT_HASH, SHT_DYNAMIC, SHT_NOBITS, SHT_DYNSYM = 1, 2, 3, 4, 5, 6, 8, 11
SHF_WRITE, SHF_ALLOC, SHF_EXECINSTR, SHF_INFO_LINK = 1, 2, 4, 0x40
STB_GLOBAL = 1
STT_NOTYPE, STT_OBJECT, STT_FUNC, STT_SECTION = 0, 1, 2, 3

# The sizes of the ELF header, a program header, a section header and a symbol.
EHDR_SIZE, PHDR_SIZE, SHDR_SIZE, SYM_SIZE = 64, 56, 64, 24


def elf_header(typ: int, machine: int, entry: int, shoff: int, phnum: int, shnum: int, shstrndx: int) -> bytes:
    """The ELF header of a 64-bit little-endian file whose program headers follow it."""
    ident = b"\x7fELF" + bytes([2, 1, 1, 0]) + bytes(8)       # ELFCLASS64, ELFDATA2LSB, EV_CURRENT, SysV
    return ident + struct.pack("<HHIQQQIHHHHHH", typ, machine, 1, entry, EHDR_SIZE, shoff, 0,
                               EHDR_SIZE, PHDR_SIZE, phnum, SHDR_SIZE, shnum, shstrndx)


def program_header(typ: int, flags: int, offset: int, vaddr: int, filesz: int, memsz: int, align: int) -> bytes:
    """A program header (its physical address is its virtual one)."""
    return struct.pack("<IIQQQQQQ", typ, flags, offset, vaddr, vaddr, filesz, memsz, align)


def section_header(name: int, typ: int, flags: int, addr: int, offset: int, size: int, link: int = 0,
                   info: int = 0, align: int = 1, entsize: int = 0) -> bytes:
    """A section header; ``name`` is the offset of its name in .shstrtab."""
    return struct.pack("<IIQQQQIIQQ", name, typ, flags, addr, offset, size, link, info, align, entsize)


def symbol(name: int, info: int, shndx: int, value: int) -> bytes:
    """A symbol of size 0; ``name`` is the offset of its name in the string table."""
    return struct.pack("<IBBHQQ", name, info, 0, shndx, value, 0)


def string_table(names: list[str]) -> tuple[bytearray, dict[str, int]]:
    """A string table of ``names``, and where each starts in it."""
    table = bytearray(b"\0")
    at: dict[str, int] = {}
    for n in names:
        at[n] = len(table)
        table.extend(n.encode() + b"\0")
    return table, at


def append_tables(blob: bytearray, symtab: bytes, strtab: bytes | bytearray,
                  shstrtab: bytes | bytearray) -> tuple[int, int, int, int]:
    """Append .symtab (8-aligned), .strtab and .shstrtab to ``blob``, and pad it
    for the section headers, which go last. Returns their offsets: symtab,
    strtab, shstrtab, section headers."""
    symtab_off = (len(blob) + 7) & ~7
    blob += bytes(symtab_off - len(blob)) + symtab
    strtab_off = len(blob)
    blob += strtab
    shstr_off = len(blob)
    blob += shstrtab
    shoff = (len(blob) + 7) & ~7
    blob += bytes(shoff - len(blob))
    return symtab_off, strtab_off, shstr_off, shoff
