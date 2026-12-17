"""The assembler: RISC-V assembly text to a relocatable object.

Two passes, as in every textbook assembler. The first reads each line,
gives numeric local labels (``1:``, ``1f``, ``1b``) unique names, and fixes
the size of every instruction — the only instruction whose size depends on
its operand is ``li``, and its operand is a number, so sizes are known
without knowing any address. The second encodes.

Nothing that refers to a symbol is resolved here, not even a branch to the
next line: each such reference becomes a *relocation* that the linker fills
in once it has placed the sections. That is one rule instead of two, and it
lets the linker check every branch's range in one place.

The pseudo-instructions are the ones the RISC-V assembly manual defines and
this compiler emits: ``li la mv not neg seqz snez j call ret nop`` and the
branches against zero or with swapped operands.

The book's chapter is doc/13-asm.md §3 and §4. Entry point: ``assemble``.
The object format (``Object``, ``Reloc``, ``Symbol``) and the helpers that
twopass.py shares are here too.
"""

from __future__ import annotations

import re
from dataclasses import dataclass, field
from enum import StrEnum
from collections.abc import Callable, Sequence
from typing import Protocol

from . import isa
from .isa import REG, EncodeError

SECTIONS = (".text", ".rodata", ".data", ".bss")
# Limits that keep absurd directives from exhausting memory: .p2align up to
# 2**16, .zero up to 1 TiB in .bss (only a size) and 256 MiB elsewhere (bytes).
MAX_P2ALIGN = 16
ALIGNS = {1 << k for k in range(MAX_P2ALIGN + 1)}
MAX_BSS = 1 << 40
MAX_ZERO = 1 << 28


class AsmError(Exception):
    """An error in the assembly text, at line ``line``."""

    def __init__(self, line: int, msg: str) -> None:
        super().__init__(f"line {line}: {msg}")
        self.line = line


class RelocKind(StrEnum):
    """What a relocation fills in, and how (linker.patch)."""
    ABS64 = "ABS64"                 # 8 bytes of data: the symbol's address
    # RISC-V
    BRANCH = "BRANCH"               # a conditional branch's 13-bit offset
    JAL = "JAL"                     # jal's 21-bit offset
    CALL = "CALL"                   # auipc + jalr: a 32-bit offset in two halves
    PCREL = "PCREL"                 # auipc + addi: the same, for an address
    # AArch64 (a64.py)
    JUMP26 = "JUMP26"               # b and bl: a 26-bit word offset
    CONDBR19 = "CONDBR19"           # b.cond, cbz, cbnz: a 19-bit word offset
    ADR_PAGE = "ADR_PAGE"           # adrp: the distance in 4 KiB pages
    ADD_LO12 = "ADD_LO12"           # add ... :lo12:sym: the low 12 bits of the address
    LDST64_LO12 = "LDST64_LO12"     # ldr/str of 8 bytes at [base, :lo12:sym]: the low 12 bits, scaled by 8
    # x86-64 (x64.py)
    PC8 = "PC8"                     # a short jump's 8-bit displacement
    PC32 = "PC32"                   # a 32-bit displacement from the end of the instruction


@dataclass(slots=True)
class Reloc:
    """A reference from an object's section to a symbol, for the linker to fill in."""
    section: str
    offset: int
    kind: RelocKind
    symbol: str
    addend: int = 0
    rd: int = 0        # for CALL and PCREL: the register of the pair


@dataclass(slots=True)
class Symbol:
    """A label: where in which section of its object it is."""
    name: str
    section: str
    offset: int


@dataclass(slots=True)
class Object:
    """A relocatable object: the sections' bytes, the labels, the exports and the relocations."""
    machine: str = "riscv64"            # riscv64 (here), aarch64 or x86_64 (twopass.py)
    sections: dict[str, bytearray] = field(default_factory=lambda: {s: bytearray() for s in SECTIONS})
    bss_size: int = 0
    align: dict[str, int] = field(default_factory=lambda: {s: 1 for s in SECTIONS})
    symbols: dict[str, Symbol] = field(default_factory=dict)
    globals: set[str] = field(default_factory=set)
    relocs: list[Reloc] = field(default_factory=list)

    def size(self, sec: str) -> int:
        """The size of section ``sec`` (.bss has a size and no bytes)."""
        return self.bss_size if sec == ".bss" else len(self.sections[sec])


LABEL = re.compile(r"^\s*([A-Za-z_.$][\w.$]*|\d+):")
NUM = re.compile(r"^[+-]?(0x[0-9a-fA-F]+|\d+)$")
MEM = re.compile(r"^(.*)\((\w+)\)$")


def strip_comment(s: str) -> str:
    """The line without its ``#`` comment (a ``#`` in a string does not start one)."""
    out, q = [], False
    for i, c in enumerate(s):
        if c == '"' and (i == 0 or s[i - 1] != "\\"):
            q = not q
        if c == "#" and not q:
            break
        out.append(c)
    return "".join(out)


def split_operands(s: str) -> list[str]:
    """Operands, split at commas outside strings; a comma with nothing after it
    leaves an empty last operand, which the caller rejects."""
    parts, cur, q = [], "", False
    for i, c in enumerate(s):
        if c == '"' and (i == 0 or s[i - 1] != "\\"):
            q = not q
        if c == "," and not q:
            parts.append(cur.strip())
            cur = ""
        else:
            cur += c
    if cur.strip() or parts:
        parts.append(cur.strip())
    return parts


def parse_string(s: str) -> bytes:
    """The bytes of a quoted string, with its backslash escapes."""
    if not (len(s) >= 2 and s[0] == s[-1] == '"'):
        raise ValueError(f"string expected: {s}")
    body, out, i = s[1:-1], bytearray(), 0
    esc = {"n": 10, "t": 9, "r": 13, "0": 0, "\\": 92, '"': 34}
    while i < len(body):
        c = body[i]
        if c == "\\" and i + 1 < len(body):
            out.append(esc.get(body[i + 1], ord(body[i + 1])))
            i += 2
        else:
            out += c.encode()
            i += 1
    return bytes(out)


def number(s: str) -> int:
    """A decimal or hexadecimal integer, perhaps signed."""
    if not NUM.match(s.strip()):
        raise ValueError(f"number expected: {s}")
    return int(s.strip(), 0)


@dataclass(slots=True)
class Line:
    """An instruction, read in the first pass: where it goes, and its text."""
    no: int
    section: str
    offset: int
    op: str
    args: list[str]


class Numbered(Protocol):
    """A line with operands (this module's and twopass.py's ``Line``)."""
    no: int
    args: list[str]


def resolve_numeric_labels(refs: list[tuple[int, int, str]], numeric: dict[str, list[tuple[int, str]]],
                           lines: Sequence[Numbered]) -> None:
    """Replace each ``1f`` and ``1b`` operand by the unique name of its label:
    ``1f`` is the next definition after the reference, ``1b`` the last one before.
    ``refs`` are (line index, operand index, reference); ``numeric`` maps a
    label's number to the (line index, unique name) of each definition."""
    for li, k, ref in refs:
        name, direction = ref[:-1], ref[-1]
        defs = numeric.get(name, [])
        if direction == "f":
            candidates = [u for at, u in defs if at > li]
        else:
            candidates = [u for at, u in defs if at <= li]
        if not candidates:
            raise AsmError(lines[li].no, f"no label {ref}")
        lines[li].args[k] = candidates[0] if direction == "f" else candidates[-1]


def assemble(text: str) -> Object:
    """RISC-V assembly text to an object, in two passes (see the module docstring)."""
    obj = Object()
    sec = ".text"
    lines: list[Line] = []
    numeric: dict[str, list[tuple[int, str]]] = {}     # "1" -> [(line index, unique name)]
    counter = 0
    pending_refs: list[tuple[int, int, str]] = []       # (lines index, operand index, "1f")

    def here() -> int:
        return obj.size(sec)

    # Pass 1: labels, directives, and the size of every instruction.
    for no, raw in enumerate(text.splitlines(), 1):
        s = strip_comment(raw).strip()
        while True:
            m = LABEL.match(s)
            if not m:
                break
            name = m.group(1)
            if name.isdigit():
                counter += 1
                uniq = f".L{name}.{counter}"
                numeric.setdefault(name, []).append((len(lines), uniq))
                name = uniq
            if name in obj.symbols:
                raise AsmError(no, f"label {name} defined twice")
            obj.symbols[name] = Symbol(name, sec, here())
            s = s[m.end():].strip()
        if not s:
            continue
        op, _, rest = s.partition(" ")
        op = op.strip()
        args = split_operands(rest.strip())
        if "" in args:                           # "a,,b" or "a," (GNU as: illegal operands)
            raise AsmError(no, f"missing operand: {s}")
        try:
            if op.startswith("."):
                sec = directive(obj, sec, no, op, args)
            else:
                if sec != ".text":
                    raise AsmError(no, "instruction outside .text")
                size = 4 * instr_words(op, args)
                for k, a in enumerate(args):
                    if re.fullmatch(r"\d+[fb]", a):
                        pending_refs.append((len(lines), k, a))
                lines.append(Line(no, sec, here(), op, args))
                obj.sections[sec] += bytes(size)
        except (ValueError, IndexError, EncodeError) as e:
            raise AsmError(no, str(e)) from None

    resolve_numeric_labels(pending_refs, numeric, lines)
    encode_lines(obj, lines)
    return obj


def encode_lines(obj: Object, lines: list[Line]) -> None:
    """Pass 2: encode each instruction into the room pass 1 left for it."""
    for ln in lines:
        try:
            words = encode(ln, obj)
        except (ValueError, IndexError, KeyError, EncodeError) as e:
            raise AsmError(ln.no, f"{ln.op} {', '.join(ln.args)}: {e}") from None
        code = b"".join(w.to_bytes(4, "little") for w in words)
        assert len(code) == 4 * instr_words(ln.op, ln.args), ln
        obj.sections[ln.section][ln.offset:ln.offset + len(code)] = code


DATA_WIDTHS = {".byte": 1, ".half": 2, ".word": 4, ".dword": 8, ".quad": 8}


def directive(obj: Object, sec: str, no: int, op: str, args: list[str]) -> str:
    """Carry out directive ``op`` of line ``no`` in section ``sec`` of ``obj``;
    return the section the next line is in."""
    here = obj.size(sec)
    if op in (".text", ".data", ".bss"):
        return op
    if op == ".section":
        name = args[0].split(",")[0]
        if name not in SECTIONS:
            raise AsmError(no, f"unknown section {name}")
        return name
    if op in (".globl", ".global"):
        obj.globals.update(args)
    elif op in (".p2align", ".align", ".balign"):
        a = number(args[0])
        if not (a in ALIGNS if op == ".balign" else 0 <= a <= MAX_P2ALIGN):
            raise ValueError(f"bad alignment: {args[0]} (a power of two up to {1 << MAX_P2ALIGN})")
        n = a if op == ".balign" else 1 << a
        obj.align[sec] = max(obj.align[sec], n)
        pad = -here % n
        if sec == ".bss":
            obj.bss_size += pad
        else:
            fill = b"\x13\x00\x00\x00" if sec == ".text" and pad % 4 == 0 else b"\0"     # nop in code
            obj.sections[sec] += (fill * (pad // len(fill)))
    elif op == ".zero" or op == ".space":
        n = number(args[0])
        if not 0 <= n <= (MAX_BSS if sec == ".bss" else MAX_ZERO):
            raise ValueError(f"bad size: {args[0]} (0 to {MAX_BSS} in .bss, "
                             f"to {MAX_ZERO} elsewhere)")
        if sec == ".bss":
            obj.bss_size += n
        else:
            obj.sections[sec] += bytes(n)
    elif op in DATA_WIDTHS:
        if sec == ".bss":
            raise AsmError(no, "data in .bss")
        width = DATA_WIDTHS[op]
        for a in args:
            if NUM.match(a):
                obj.sections[sec] += (number(a) & ((1 << (8 * width)) - 1)).to_bytes(width, "little")
            elif width == 8:
                obj.relocs.append(Reloc(sec, obj.size(sec), RelocKind.ABS64, a))
                obj.sections[sec] += bytes(8)
            else:
                raise AsmError(no, f"a symbol needs 8 bytes: {a}")
    elif op in (".ascii", ".asciz", ".string"):
        for a in args:
            obj.sections[sec] += parse_string(a) + (b"\0" if op != ".ascii" else b"")
    else:
        raise AsmError(no, f"unknown directive {op}")
    return sec


def instr_words(op: str, args: list[str]) -> int:
    """How many 4-byte words an instruction (or pseudo-instruction) takes."""
    if op == "li":
        return len(isa.li_sequence(0, number(args[1])))
    if op in ("la", "call", "tail", "lla"):
        return 2
    return 1


def reg(s: str) -> int:
    """An integer register's number, by its ABI name or as xN."""
    if s not in REG:
        raise ValueError(f"not a register: {s}")
    return REG[s]


def freg(s: str) -> int:
    """A floating-point register's number, by its ABI name or as fN."""
    if s not in isa.FREG:
        raise ValueError(f"not a floating-point register: {s}")
    return isa.FREG[s]


def mem(s: str) -> tuple[int, int]:
    """A memory operand ``off(base)``: the offset and the base register."""
    m = MEM.match(s.replace(" ", ""))
    if not m:
        raise ValueError(f"memory operand expected: {s}")
    off = m.group(1)
    return (number(off) if off else 0), reg(m.group(2))


def at_most(op: str, a: list[str], n: int, rounds: bool) -> None:
    """GNU as takes no operand past the n of a D-extension instruction, but a
    rounding mode if the instruction rounds (``rounds``)."""
    if len(a) > n + rounds:
        raise ValueError(f"too many operands: {op} takes {n}" + (" and a rounding mode" if rounds else ""))


def rounding(a: list[str], k: int) -> int:
    """The rounding mode written as operand k, or dynamic."""
    if len(a) <= k:
        return 7
    if a[k] not in isa.ROUNDING:
        raise ValueError(f"not a rounding mode: {a[k]}")
    return isa.ROUNDING[a[k]]


# Branches written with their operands swapped, and branches against zero
# (the real branch, and whether zero is its first operand).
SWAPPED = {"bgt": "blt", "ble": "bge", "bgtu": "bltu", "bleu": "bgeu"}
ZERO_BRANCH = {"beqz": ("beq", False), "bnez": ("bne", False), "bltz": ("blt", False), "bgez": ("bge", False),
               "blez": ("bge", True), "bgtz": ("blt", True)}


type Relocate = Callable[[RelocKind, str, int], None]


def encode(ln: Line, obj: Object) -> list[int]:
    """The words of one instruction; a reference to a symbol is left as zero
    bits and recorded in ``obj`` as a relocation."""
    op, a = ln.op, ln.args

    def reloc(kind: RelocKind, sym: str, rd: int = 0) -> None:
        obj.relocs.append(Reloc(ln.section, ln.offset, kind, sym, 0, rd))

    words = encode_format(op, a)
    if words is None:
        words = encode_float(op, a)
    if words is None:
        words = encode_branch(op, a, reloc)
    if words is None:
        words = encode_other(op, a, reloc)
    return words


def encode_format(op: str, a: list[str]) -> list[int] | None:
    """An integer instruction of one of the tables of isa.py, by its format; None for any other."""
    if op in isa.R_OPS:
        o, f3, f7 = isa.R_OPS[op]
        return [isa.r_type(o, f3, f7, reg(a[0]), reg(a[1]), reg(a[2]))]
    if op in isa.I_OPS:
        o, f3 = isa.I_OPS[op]
        return [isa.i_type(o, f3, reg(a[0]), reg(a[1]), number(a[2]))]
    if op in isa.SHIFTS:
        return [isa.shift(op, reg(a[0]), reg(a[1]), number(a[2]))]
    if op in isa.LOADS:
        off, base = mem(a[1])
        return [isa.i_type(0x03, isa.LOADS[op], reg(a[0]), base, off)]
    if op in isa.STORES:
        off, base = mem(a[1])
        return [isa.s_type(0x23, isa.STORES[op], base, reg(a[0]), off)]
    return None


def encode_float(op: str, a: list[str]) -> list[int] | None:
    """A D-extension instruction; None for any other."""
    if op in isa.FP_OPS:
        f7, f3 = isa.FP_OPS[op]
        rounds = f3 == 7                  # fadd.d and the like; not the sign injections
        at_most(op, a, 3, rounds)
        if rounds:
            f3 = rounding(a, 3)
        return [isa.r_type(0x53, f3, f7, freg(a[0]), freg(a[1]), freg(a[2]))]
    if op in isa.FP_SIGN:
        at_most(op, a, 2, False)
        return [isa.r_type(0x53, isa.FP_SIGN[op], 0x11, freg(a[0]), freg(a[1]), freg(a[1]))]
    if op in isa.FP_CMPS:
        at_most(op, a, 3, False)
        return [isa.r_type(0x53, isa.FP_CMPS[op], 0x51, reg(a[0]), freg(a[1]), freg(a[2]))]
    if op in isa.FP_OTHERS:
        at_most(op, a, 2, op in isa.FP_ROUNDING)
    match op:
        case "fld":
            off, base = mem(a[1])
            return [isa.i_type(0x07, 3, freg(a[0]), base, off)]
        case "fsd":
            off, base = mem(a[1])
            return [isa.s_type(0x27, 3, base, freg(a[0]), off)]
        case "fsqrt.d":
            return [isa.r_type(0x53, rounding(a, 2), 0x2D, freg(a[0]), freg(a[1]), 0)]
        case "fcvt.d.l":
            return [isa.r_type(0x53, rounding(a, 2), 0x69, freg(a[0]), reg(a[1]), 2)]
        case "fcvt.l.d":
            return [isa.r_type(0x53, rounding(a, 2), 0x61, reg(a[0]), freg(a[1]), 2)]
        case "fmv.x.d":
            return [isa.r_type(0x53, 0, 0x71, reg(a[0]), freg(a[1]), 0)]
        case "fmv.d.x":
            return [isa.r_type(0x53, 0, 0x79, freg(a[0]), reg(a[1]), 0)]
    return None


def encode_branch(op: str, a: list[str], reloc: Relocate) -> list[int] | None:
    """A conditional branch, also one with its operands swapped or against
    zero; None for any other instruction."""
    if not (op in isa.BRANCHES or op in SWAPPED or op in ZERO_BRANCH):
        return None
    if op in SWAPPED:
        op, r1, r2 = SWAPPED[op], reg(a[1]), reg(a[0])
        target = a[2]
    elif op in ZERO_BRANCH:
        op, swap = ZERO_BRANCH[op]
        r1, r2 = (0, reg(a[0])) if swap else (reg(a[0]), 0)
        target = a[1]
    else:
        r1, r2, target = reg(a[0]), reg(a[1]), a[2]
    reloc(RelocKind.BRANCH, target, 0)
    return [isa.b_type(0x63, isa.BRANCHES[op], r1, r2, 0)]


def encode_other(op: str, a: list[str], reloc: Relocate) -> list[int]:
    """The other base instructions, and the pseudo-instructions."""
    match op:
        case "lui":
            return [isa.u_type(0x37, reg(a[0]), number(a[1]))]
        case "auipc":
            return [isa.u_type(0x17, reg(a[0]), number(a[1]))]
        case "jal":
            rd, target = (1, a[0]) if len(a) == 1 else (reg(a[0]), a[1])
            reloc(RelocKind.JAL, target, 0)
            return [isa.j_type(0x6F, rd, 0)]
        case "jalr":
            if len(a) == 1:
                return [isa.i_type(0x67, 0, 1, reg(a[0]), 0)]
            off, base = mem(a[1])
            return [isa.i_type(0x67, 0, reg(a[0]), base, off)]
        case "ecall":
            return [0x00000073]
        case "ebreak":
            return [0x00100073]
        case "nop":
            return [isa.i_type(0x13, 0, 0, 0, 0)]
        case "li":
            return isa.li_sequence(reg(a[0]), number(a[1]))
        case "mv":
            return [isa.i_type(0x13, 0, reg(a[0]), reg(a[1]), 0)]
        case "not":
            return [isa.i_type(0x13, 4, reg(a[0]), reg(a[1]), -1)]
        case "neg":
            return [isa.r_type(0x33, 0, 0x20, reg(a[0]), 0, reg(a[1]))]
        case "seqz":
            return [isa.i_type(0x13, 3, reg(a[0]), reg(a[1]), 1)]
        case "snez":
            return [isa.r_type(0x33, 3, 0, reg(a[0]), 0, reg(a[1]))]
        case "sltz":
            return [isa.r_type(0x33, 2, 0, reg(a[0]), reg(a[1]), 0)]
        case "sgtz":
            return [isa.r_type(0x33, 2, 0, reg(a[0]), 0, reg(a[1]))]
        case "j":
            reloc(RelocKind.JAL, a[0], 0)
            return [isa.j_type(0x6F, 0, 0)]
        case "ret":
            return [isa.i_type(0x67, 0, 0, 1, 0)]
        case "la" | "lla":
            rd = reg(a[0])
            reloc(RelocKind.PCREL, a[1], rd)
            return [isa.u_type(0x17, rd, 0), isa.i_type(0x13, 0, rd, rd, 0)]
        case "call":
            reloc(RelocKind.CALL, a[0], 1)
            return [isa.u_type(0x17, 1, 0), isa.i_type(0x67, 0, 1, 1, 0)]
        case "tail":
            reloc(RelocKind.CALL, a[0], 6)
            return [isa.u_type(0x17, 6, 0), isa.i_type(0x67, 0, 0, 6, 0)]
    raise ValueError(f"unknown instruction {op}")
