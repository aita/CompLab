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
"""

from __future__ import annotations

import re
from dataclasses import dataclass, field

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
    def __init__(self, line: int, msg: str) -> None:
        super().__init__(f"line {line}: {msg}")
        self.line = line


@dataclass(slots=True)
class Reloc:
    section: str
    offset: int
    kind: str          # BRANCH, JAL, CALL (auipc+jalr), PCREL (auipc+addi), ABS64; a64.py and x64.py add theirs
    symbol: str
    addend: int = 0
    rd: int = 0        # for CALL and PCREL: the register of the pair


@dataclass(slots=True)
class Symbol:
    name: str
    section: str
    offset: int


@dataclass(slots=True)
class Object:
    machine: str = "riscv64"            # riscv64 (here), aarch64 or x86_64 (twopass.py)
    sections: dict[str, bytearray] = field(default_factory=lambda: {s: bytearray() for s in SECTIONS})
    bss_size: int = 0
    align: dict[str, int] = field(default_factory=lambda: {s: 1 for s in SECTIONS})
    symbols: dict[str, Symbol] = field(default_factory=dict)
    globals: set[str] = field(default_factory=set)
    relocs: list[Reloc] = field(default_factory=list)

    def size(self, sec: str) -> int:
        return self.bss_size if sec == ".bss" else len(self.sections[sec])


# ---------------------------------------------------------------- lexing

LABEL = re.compile(r"^\s*([A-Za-z_.$][\w.$]*|\d+):")
NUM = re.compile(r"^[+-]?(0x[0-9a-fA-F]+|\d+)$")
MEM = re.compile(r"^(.*)\((\w+)\)$")


def strip_comment(s: str) -> str:
    out, q = [], False
    for i, c in enumerate(s):
        if c == '"' and (i == 0 or s[i - 1] != "\\"):
            q = not q
        if c == "#" and not q:
            break
        out.append(c)
    return "".join(out)


def split_operands(s: str) -> list[str]:
    parts, cur, q = [], "", False
    for i, c in enumerate(s):
        if c == '"' and (i == 0 or s[i - 1] != "\\"):
            q = not q
        if c == "," and not q:
            parts.append(cur.strip())
            cur = ""
        else:
            cur += c
    if cur.strip():
        parts.append(cur.strip())
    return parts


def parse_string(s: str) -> bytes:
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
    if not NUM.match(s.strip()):
        raise ValueError(f"number expected: {s}")
    return int(s.strip(), 0)


@dataclass(slots=True)
class Line:
    no: int
    section: str
    offset: int
    op: str
    args: list[str]


# ------------------------------------------------------------------ the passes

def assemble(text: str) -> Object:
    obj = Object()
    sec = ".text"
    lines: list[Line] = []
    numeric: dict[str, list[tuple[int, str]]] = {}     # "1" -> [(line index, unique name)]
    counter = 0
    pending_refs: list[tuple[int, int, str]] = []       # (lines index, operand index, "1f")

    def here() -> int:
        return obj.size(sec)

    # ---- pass 1: labels, directives, sizes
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
        try:
            if op in (".text", ".data", ".bss"):
                sec = op
            elif op == ".section":
                name = args[0].split(",")[0]
                if name not in SECTIONS:
                    raise AsmError(no, f"unknown section {name}")
                sec = name
            elif op in (".globl", ".global"):
                obj.globals.update(args)
            elif op in (".p2align", ".align", ".balign"):
                a = number(args[0])
                if not (a in ALIGNS if op == ".balign" else 0 <= a <= MAX_P2ALIGN):
                    raise ValueError(f"bad alignment: {args[0]} (a power of two up to {1 << MAX_P2ALIGN})")
                n = a if op == ".balign" else 1 << a
                obj.align[sec] = max(obj.align[sec], n)
                pad = -here() % n
                if sec == ".bss":
                    obj.bss_size += pad
                else:
                    fill = b"\x13\x00\x00\x00" if sec == ".text" and pad % 4 == 0 else b"\0"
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
            elif op in (".byte", ".half", ".word", ".dword", ".quad"):
                if sec == ".bss":
                    raise AsmError(no, "data in .bss")
                width = {".byte": 1, ".half": 2, ".word": 4, ".dword": 8, ".quad": 8}[op]
                for a in args:
                    if NUM.match(a):
                        obj.sections[sec] += (number(a) & ((1 << (8 * width)) - 1)).to_bytes(width, "little")
                    elif width == 8:
                        obj.relocs.append(Reloc(sec, here(), "ABS64", a))
                        obj.sections[sec] += bytes(8)
                    else:
                        raise AsmError(no, f"a symbol needs 8 bytes: {a}")
            elif op in (".ascii", ".asciz", ".string"):
                for a in args:
                    obj.sections[sec] += parse_string(a) + (b"\0" if op != ".ascii" else b"")
            elif op.startswith("."):
                raise AsmError(no, f"unknown directive {op}")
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

    # numeric labels: 1f is the next definition after the reference, 1b the last one before
    for li, k, ref in pending_refs:
        name, d = ref[:-1], ref[-1]
        defs = numeric.get(name, [])
        cand = [u for at, u in defs if at > li] if d == "f" else [u for at, u in defs if at <= li]
        if not cand:
            raise AsmError(lines[li].no, f"no label {ref}")
        lines[li].args[k] = cand[0] if d == "f" else cand[-1]

    # ---- pass 2: encode
    for ln in lines:
        try:
            words = encode(ln, obj)
        except (ValueError, IndexError, KeyError, EncodeError) as e:
            raise AsmError(ln.no, f"{ln.op} {', '.join(ln.args)}: {e}") from None
        code = b"".join(w.to_bytes(4, "little") for w in words)
        assert len(code) == 4 * instr_words(ln.op, ln.args), ln
        obj.sections[ln.section][ln.offset:ln.offset + len(code)] = code
    return obj


def instr_words(op: str, args: list[str]) -> int:
    if op == "li":
        return len(isa.li_sequence(0, number(args[1])))
    if op in ("la", "call", "tail", "lla"):
        return 2
    return 1


def reg(s: str) -> int:
    if s not in REG:
        raise ValueError(f"not a register: {s}")
    return REG[s]


def freg(s: str) -> int:
    if s not in isa.FREG:
        raise ValueError(f"not a floating-point register: {s}")
    return isa.FREG[s]


def mem(s: str) -> tuple[int, int]:
    m = MEM.match(s.replace(" ", ""))
    if not m:
        raise ValueError(f"memory operand expected: {s}")
    off = m.group(1)
    return (number(off) if off else 0), reg(m.group(2))


def rounding(a: list[str], k: int) -> int:
    """The rounding mode written as operand k, or dynamic."""
    if len(a) <= k:
        return 7
    if a[k] not in isa.ROUNDING:
        raise ValueError(f"not a rounding mode: {a[k]}")
    return isa.ROUNDING[a[k]]


SWAPPED = {"bgt": "blt", "ble": "bge", "bgtu": "bltu", "bleu": "bgeu"}
ZERO_BRANCH = {"beqz": ("beq", False), "bnez": ("bne", False), "bltz": ("blt", False), "bgez": ("bge", False),
               "blez": ("bge", True), "bgtz": ("blt", True)}


def encode(ln: Line, obj: Object) -> list[int]:
    op, a = ln.op, ln.args

    def reloc(kind: str, sym: str, rd: int = 0) -> None:
        obj.relocs.append(Reloc(ln.section, ln.offset, kind, sym, 0, rd))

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
    if op in isa.FP_OPS:
        f7, f3 = isa.FP_OPS[op]
        return [isa.r_type(0x53, f3, f7, freg(a[0]), freg(a[1]), freg(a[2]))]
    if op in isa.FP_SIGN:
        return [isa.r_type(0x53, isa.FP_SIGN[op], 0x11, freg(a[0]), freg(a[1]), freg(a[1]))]
    if op in isa.FP_CMPS:
        return [isa.r_type(0x53, isa.FP_CMPS[op], 0x51, reg(a[0]), freg(a[1]), freg(a[2]))]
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
    if op in isa.BRANCHES or op in SWAPPED or op in ZERO_BRANCH:
        if op in SWAPPED:
            op, r1, r2 = SWAPPED[op], reg(a[1]), reg(a[0])
            target = a[2]
        elif op in ZERO_BRANCH:
            op, swap = ZERO_BRANCH[op]
            r1, r2 = (0, reg(a[0])) if swap else (reg(a[0]), 0)
            target = a[1]
        else:
            r1, r2, target = reg(a[0]), reg(a[1]), a[2]
        reloc("BRANCH", target)
        return [isa.b_type(0x63, isa.BRANCHES[op], r1, r2, 0)]
    match op:
        case "lui":
            return [isa.u_type(0x37, reg(a[0]), number(a[1]))]
        case "auipc":
            return [isa.u_type(0x17, reg(a[0]), number(a[1]))]
        case "jal":
            rd, target = (1, a[0]) if len(a) == 1 else (reg(a[0]), a[1])
            reloc("JAL", target)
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
            reloc("JAL", a[0])
            return [isa.j_type(0x6F, 0, 0)]
        case "ret":
            return [isa.i_type(0x67, 0, 0, 1, 0)]
        case "la" | "lla":
            rd = reg(a[0])
            reloc("PCREL", a[1], rd)
            return [isa.u_type(0x17, rd, 0), isa.i_type(0x13, 0, rd, rd, 0)]
        case "call":
            reloc("CALL", a[0], 1)
            return [isa.u_type(0x17, 1, 0), isa.i_type(0x67, 0, 1, 1, 0)]
        case "tail":
            reloc("CALL", a[0], 6)
            return [isa.u_type(0x17, 6, 0), isa.i_type(0x67, 0, 0, 6, 0)]
    raise ValueError(f"unknown instruction {op}")
