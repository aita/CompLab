"""AArch64 instruction encodings: the subset Sable's emitter and runtime write.

Every A64 instruction is 32 bits. The register fields are always in the same
places: Rd or Rt in bits 4:0, Rn in 9:5, Rm in 20:16, Ra or Rt2 in 14:10.
Register number 31 is ``xzr`` in most fields and ``sp`` in some (the base of
a load or store, and Rd and Rn of ``add``/``sub`` with an immediate or an
extended register): the instruction decides, not the number. Bit 31 (``sf``)
selects 64-bit operation; Sable only computes in 64 bits, and uses the w
registers only for the byte loads and stores.

What does not fit in 32 bits with the registers is the immediate, so A64 has
several kinds of immediate, each with its own rule:

* ``add``/``sub``: 12 bits unsigned, optionally shifted left by 12;
* ``and``/``orr``/``eor``: a *bitmask* — a run of ones, rotated, in an
  element of 2, 4, ..., 64 bits that is repeated to fill 64 (``bitmask``);
* ``movz``/``movn``/``movk``: 16 bits, at a shift of 0, 16, 32 or 48;
* loads and stores: 12 bits unsigned, scaled by the access size, or 9 bits
  signed, unscaled (``ldur``, and the pre- and post-index forms); pairs 7 bits
  signed, scaled by 8;
* branches: a word offset, 26 bits (``b``, ``bl``: ±128 MiB) or 19 bits
  (``b.cond``, ``cbz``, ``cbnz``: ±1 MiB);
* ``adrp``: the distance in 4 KiB pages, 21 bits (±4 GiB), with the low
  12 bits of the address added by an ``add ... :lo12:sym``.

The aliases are GNU as's: ``mov`` is ``movz``, ``movn``, ``orr`` from ``xzr``
or ``add`` from ``sp``, ``cmp`` is ``subs xzr``, ``lsl`` is ``ubfm``, ``cset``
is ``csinc`` with the inverted condition, an ``ldr`` with an offset that
cannot be scaled is ``ldur``, and so on: the same text gives the same bits.

The book's chapter is doc/13-asm.md §8.3. Entry points: ``parse`` (for
twopass.py), ``encode``, and ``patch`` (for the linker).
"""

from __future__ import annotations

import re
from dataclasses import dataclass
from typing import Literal

from .assembler import RelocKind
from .twopass import Code, Fixup

MACHINE = "aarch64"
MASK = (1 << 64) - 1
NOP = 0xD503201F

# The condition codes, by every name GNU as accepts.
COND = {"eq": 0, "ne": 1, "cs": 2, "hs": 2, "cc": 3, "lo": 3, "mi": 4, "pl": 5, "vs": 6, "vc": 7,
        "hi": 8, "ls": 9, "ge": 10, "lt": 11, "gt": 12, "le": 13, "al": 14, "nv": 15}


def fill(n: int) -> bytes:
    """Padding in code, as GNU as pads: zeros up to the next word, then ``nop``s."""
    return bytes(n % 4) + NOP.to_bytes(4, "little") * (n // 4)


ZR, SP = 31, 32         # xzr and sp are both register 31 in the encoding; the parser tells them apart

XREG: dict[str, int] = {f"x{i}": i for i in range(31)} | {"xzr": ZR, "sp": SP, "fp": 29, "lr": 30}
WREG: dict[str, int] = {f"w{i}": i for i in range(31)} | {"wzr": ZR, "wsp": SP}
DREG: dict[str, int] = {f"d{i}": i for i in range(32)}     # the reals' registers (doc/23-real.md)


@dataclass(frozen=True, slots=True)
class Reg:
    """An x, w or d register."""
    num: int            # 0..30, ZR or SP; 0..31 for a d register
    w: bool = False     # a w register
    d: bool = False     # a d register (64-bit floating point)


@dataclass(frozen=True, slots=True)
class Imm:
    """An immediate, ``#n``."""
    value: int


@dataclass(frozen=True, slots=True)
class Mem:
    """A memory operand in brackets."""
    base: int           # 0..30 or SP
    offset: int | Reg | Lo12    # an immediate, an index register, or :lo12:sym
    pre: bool           # [base, #imm]!: write the address back first
    shift: int | None = None    # [base, index, lsl #n]: the index shifted left by n


@dataclass(frozen=True, slots=True)
class Shift:
    """A shift of the last register operand: ``lsl #n``, the only one Sable writes."""
    kind: Literal["lsl"]
    amount: int


@dataclass(frozen=True, slots=True)
class Lo12:
    """``:lo12:sym``: the low 12 bits of a symbol's address."""
    sym: str


@dataclass(frozen=True, slots=True)
class Sym:
    """A symbol: a branch target or adrp's page."""
    name: str


@dataclass(frozen=True, slots=True)
class Cond:
    """A condition, by its encoding."""
    code: int


Operand = Reg | Imm | Mem | Shift | Lo12 | Sym | Cond

NUMBER = re.compile(r"#?([+-]?(0x[0-9a-fA-F]+|\d+))")
SYMBOL = re.compile(r"[A-Za-z_.$][\w.$]*")


def split(s: str) -> list[str]:
    """Operands, split at commas outside brackets."""
    out, cur, depth = [], "", 0
    for c in s:
        depth += (c == "[") - (c == "]")
        if c == "," and depth == 0:
            out.append(cur.strip())
            cur = ""
        else:
            cur += c
    if cur.strip() or out:
        out.append(cur.strip())
    return out


def operand(s: str) -> Operand:
    """One operand, parsed."""
    s = s.strip()
    if s in XREG:
        return Reg(XREG[s])
    if s in WREG:
        return Reg(WREG[s], True)
    if s in DREG:
        return Reg(DREG[s], d=True)
    if m := NUMBER.fullmatch(s):
        v = int(m.group(1), 0)
        if not -(1 << 63) <= v < 1 << 64:                  # wider than any register: not truncated
            raise EncodeError(f"immediate {v} does not fit in 64 bits")
        return Imm(v)
    if s.startswith("["):
        return memory(s)
    if m := re.fullmatch(r"lsl\s+#?(0|[1-9]\d*)", s):
        return Shift("lsl", int(m.group(1)))
    if s.startswith(":lo12:") and SYMBOL.fullmatch(s[6:]):
        return Lo12(s[6:])
    if s in COND:
        return Cond(COND[s])
    if SYMBOL.fullmatch(s):
        return Sym(s)
    raise ValueError(f"bad operand: {s}")


def memory(s: str) -> Mem:
    """``[base]``, ``[base, #imm]``, ``[base, #imm]!``, ``[base, index]``,
    ``[base, index, lsl #n]`` or ``[base, :lo12:sym]``."""
    m = re.fullmatch(r"\[\s*(\w+)\s*(?:,\s*([^\]]+?))?\s*\](!?)", s)
    if not m or m.group(1) not in XREG or XREG[m.group(1)] == ZR:
        raise ValueError(f"bad memory operand: {s}")
    base, off, pre = XREG[m.group(1)], m.group(2), m.group(3) == "!"
    if off is None:
        if pre:
            raise ValueError(f"bad memory operand: {s}")
        return Mem(base, 0, False)
    if m2 := re.fullmatch(r"(\w+)\s*,\s*lsl\s+#?(0|[1-9]\d*)", off):
        o = operand(m2.group(1))
        if isinstance(o, Reg) and not o.w and not o.d and o.num != SP and not pre and int(m2.group(2)) <= 63:
            return Mem(base, o, False, int(m2.group(2)))
        raise ValueError(f"bad memory operand: {s}")
    o = operand(off)
    if isinstance(o, Imm):
        return Mem(base, o.value, pre)
    if isinstance(o, Lo12) and not pre:
        return Mem(base, o, False)
    if isinstance(o, Reg) and not o.w and not o.d and o.num not in (SP,) and not pre:
        return Mem(base, o, False)
    raise ValueError(f"bad memory operand: {s}")


class EncodeError(ValueError):
    """An operand that the instruction cannot encode."""


def field(v: int, bits: int, signed: bool, what: str) -> int:
    """``v`` as a field of ``bits`` bits, if it fits."""
    lo, hi = (-(1 << (bits - 1)), (1 << (bits - 1)) - 1) if signed else (0, (1 << bits) - 1)
    if not lo <= v <= hi:
        raise EncodeError(f"{what} {v} does not fit in {bits} bits")
    return v & ((1 << bits) - 1)


def bitmask(v: int) -> tuple[int, int, int] | None:
    """The (N, immr, imms) of a logical immediate, or None. The value is an element
    of ``size`` bits (the smallest that repeats), which is ``ones`` ones rotated
    right by ``immr``; imms holds the size in its high bits (N:imms = 1xxxxxx for
    64, 0 0xxxxx for 32, 0 10xxxx for 16, ..., 0 11110x for 2) and ones - 1 below."""
    u = v & MASK
    if u in (0, MASK):
        return None
    size = 64
    while size > 2:
        half = size // 2
        if (u >> half) & ((1 << half) - 1) != u & ((1 << half) - 1):
            break
        size = half
    e = u & ((1 << size) - 1)
    ones = bin(e).count("1")
    run = (1 << ones) - 1
    for r in range(size):
        if ((run >> r) | (run << (size - r))) & ((1 << size) - 1) == e:
            imms = ((-size << 1) & 0x3F) | (ones - 1)
            return (1 if size == 64 else 0), r, imms
    return None


def wide(v: int) -> tuple[int, int] | None:
    """(imm16, hw) if v is a 16-bit value shifted left by 0, 16, 32 or 48."""
    u = v & MASK
    for hw in range(4):
        if u & ~(0xFFFF << (16 * hw)) & MASK == 0:
            return (u >> (16 * hw)) & 0xFFFF, hw
    return None


def rd(r: Reg, sp: bool = False) -> int:
    """A register's number in a field: SP only where the field means sp, ZR where it means xzr."""
    if r.d:
        raise EncodeError("a d register where an x register is wanted")
    if r.num == SP and not sp or r.num == ZR and sp:
        raise EncodeError("sp and xzr are not interchangeable here")
    return 31 if r.num in (SP, ZR) else r.num


# The instruction table: the fixed bits of each 64-bit form, to which the encoders add the operands.
ADDSUB = {"add": 0x00000000, "adds": 0x20000000, "sub": 0x40000000, "subs": 0x60000000}     # op S
ADDSUB_IMM, ADDSUB_SHIFT, ADDSUB_EXT = 0x91000000, 0x8B000000, 0x8B206000   # ext: UXTX, amount 0
LOGIC = {"and": 0x00000000, "orr": 0x20000000, "eor": 0x40000000, "ands": 0x60000000}            # opc
LOGIC_IMM, LOGIC_SHIFT, LOGIC_NOT = 0x92000000, 0x8A000000, 0x00200000     # NOT: bic orn eon bics
NEGATED = {"bic": "and", "orn": "orr", "eon": "eor", "bics": "ands"}
MOVE_WIDE = {"movn": 0x92800000, "movz": 0xD2800000, "movk": 0xF2800000}
DP2 = {"udiv": 0x9AC00800, "sdiv": 0x9AC00C00, "lslv": 0x9AC02000, "lsrv": 0x9AC02400, "asrv": 0x9AC02800,
       "rorv": 0x9AC02C00}
DP2 |= {k[:-1]: v for k, v in DP2.items() if k.endswith("v")}   # lsl x, y, z is lslv
DP3 = {"madd": 0x9B000000, "msub": 0x9B008000}
CSEL = {"csel": 0x9A800000, "csinc": 0x9A800400, "csinv": 0xDA800000, "csneg": 0xDA800400}
# loads and stores: (size, opc) -> the bits they share; then the addressing mode's bits
LDST = {"ldr": (3, 1), "str": (3, 0), "ldrb": (0, 1), "strb": (0, 0), "ldrh": (1, 1), "strh": (1, 0),
        "ldur": (3, 1), "stur": (3, 0), "ldurb": (0, 1), "sturb": (0, 0)}
LDST_UIMM, LDST_IMM9, LDST_REG = 0x39000000, 0x38000000, 0x38206800  # REG: option LSL (011), S = 0
IMM9_MODE = {"unscaled": 0, "post": 1, "pre": 3}
PAIR = {"stp": 0xA8000000, "ldp": 0xA8400000}
PAIR_MODE = {"post": 1, "offset": 2, "pre": 3}
BRANCH = {"b": 0x14000000, "bl": 0x94000000}
CBZ = {"cbz": 0xB4000000, "cbnz": 0xB5000000}
BCOND = 0x54000000
BR = {"br": 0xD61F0000, "blr": 0xD63F0000, "ret": 0xD65F0000}
# the scalar double instructions (type 01): two sources, one source, compare, conversions
FP2 = {"fmul": 0x1E600800, "fdiv": 0x1E601800, "fadd": 0x1E602800, "fsub": 0x1E603800}
FP1 = {"fabs": 0x1E60C000, "fneg": 0x1E614000, "fsqrt": 0x1E61C000}
FCMP, FMOV_D, SCVTF, FCVTZS, FMOV_TO_D, FMOV_TO_X = 0x1E602000, 0x1E604000, 0x9E620000, 0x9E780000, \
    0x9E670000, 0x9E660000
LDST_FP = 1 << 26       # V: a load or store of a SIMD&FP register


def regs(ops: list[Operand], n: int) -> list[Reg]:
    """The first ``n`` operands, which must be registers."""
    if len(ops) < n or not all(isinstance(o, Reg) for o in ops[:n]):
        raise EncodeError("register operands expected")
    return [o for o in ops[:n] if isinstance(o, Reg)]


def x_only(*rs: Reg) -> None:
    """Fail unless every one of ``rs`` is an x register (or xzr or sp)."""
    if any(r.w for r in rs):
        raise EncodeError("w registers are only for byte loads and stores")
    if any(r.d for r in rs):
        raise EncodeError("a d register where an x register is wanted")


def fd(r: Reg) -> int:
    """A d register's number."""
    if not r.d:
        raise EncodeError("a d register expected")
    return r.num


def shift_of(ops: list[Operand], k: int) -> int:
    """An optional ``lsl #n`` at ops[k]: the shifted-register forms' imm6."""
    if len(ops) == k:
        return 0
    s = ops[k]
    if len(ops) != k + 1 or not isinstance(s, Shift):
        raise EncodeError("lsl #n expected")
    return field(s.amount, 6, False, "shift")


def add_sub(name: str, d: Reg, n: Reg, o: Operand, rest: list[Operand]) -> Code:
    """add/adds/sub/subs: immediate (12 bits, or 12 bits << 12), :lo12:, register."""
    x_only(d, n)
    s_form = name.endswith("s")
    if isinstance(o, Lo12):
        if name != "add" or rest:
            raise EncodeError(":lo12: is only for add, without a shift")
        word = ADDSUB_IMM | ADDSUB[name] | rd(n, True) << 5 | rd(d, not s_form)
        return Code(word.to_bytes(4, "little"), [Fixup(0, RelocKind.ADD_LO12, o.sym, 0)])
    if isinstance(o, Imm):
        v, sh = o.value, shift_of(rest, 0) if rest else 0
        if sh not in (0, 12):
            raise EncodeError("the shift of an add immediate is 0 or 12")
        if v < 0 and not rest:                      # add #-n is sub #n, as GNU as reads it
            name, v = {"add": "sub", "sub": "add", "adds": "subs", "subs": "adds"}[name], -v
        if sh == 0 and v > 0xFFF and v & 0xFFF == 0:
            v, sh = v >> 12, 12
        word = ADDSUB_IMM | ADDSUB[name] | (sh == 12) << 22 | field(v, 12, False, "immediate") << 10 \
            | rd(n, True) << 5 | rd(d, not s_form)
        return Code(word.to_bytes(4, "little"), [])
    if isinstance(o, Reg):
        x_only(o)
        if n.num == SP or d.num == SP and not s_form:     # sp: only the extended-register form takes it
            if rest:
                raise EncodeError("no shift with sp")
            word = ADDSUB_EXT | ADDSUB[name] | rd(o) << 16 | rd(n, True) << 5 | rd(d, not s_form)
        else:
            word = ADDSUB_SHIFT | ADDSUB[name] | rd(o) << 16 | shift_of(rest, 0) << 10 | rd(n) << 5 | rd(d)
        return Code(word.to_bytes(4, "little"), [])
    raise EncodeError("bad operand")


def logical(name: str, d: Reg, n: Reg, o: Operand, rest: list[Operand]) -> int:
    """and/orr/eor/ands and their negated forms: a bitmask immediate or a shifted register."""
    x_only(d, n)
    if name in NEGATED:
        if not isinstance(o, Reg):
            raise EncodeError("register expected")
        return LOGIC_SHIFT | LOGIC_NOT | LOGIC[NEGATED[name]] | rd(o) << 16 | shift_of(rest, 0) << 10 \
            | rd(n) << 5 | rd(d)
    if isinstance(o, Imm):
        enc = bitmask(o.value)
        if enc is None or rest:
            raise EncodeError(f"{o.value:#x} is not a bitmask immediate")
        nb, immr, imms = enc
        return LOGIC_IMM | LOGIC[name] | nb << 22 | immr << 16 | imms << 10 | rd(n) << 5 \
            | rd(d, name != "ands")
    if isinstance(o, Reg):
        x_only(o)
        return LOGIC_SHIFT | LOGIC[name] | rd(o) << 16 | shift_of(rest, 0) << 10 | rd(n) << 5 | rd(d)
    raise EncodeError("bad operand")


def move_wide(name: str, d: Reg, v: int, rest: list[Operand]) -> int:
    """movz/movn/movk: 16 bits at a shift of 0, 16, 32 or 48."""
    x_only(d)
    sh = shift_of(rest, 0) if rest else 0
    if sh % 16:
        raise EncodeError("the shift of a move-wide immediate is 0, 16, 32 or 48")
    return MOVE_WIDE[name] | (sh // 16) << 21 | field(v, 16, False, "immediate") << 5 | rd(d)


def mov(d: Reg, o: Operand) -> int:
    """The ``mov`` aliases, in GNU as's order of preference."""
    x_only(d)
    if isinstance(o, Reg):
        x_only(o)
        if SP in (d.num, o.num):
            return ADDSUB_IMM | rd(o, True) << 5 | rd(d, True)              # add d, n, #0
        return LOGIC_SHIFT | LOGIC["orr"] | rd(o) << 16 | ZR << 5 | rd(d)  # orr d, xzr, m
    if not isinstance(o, Imm):
        raise EncodeError("bad operand")
    if (z := wide(o.value)) is not None:
        return MOVE_WIDE["movz"] | z[1] << 21 | z[0] << 5 | rd(d)
    if (z := wide(~o.value)) is not None:
        return MOVE_WIDE["movn"] | z[1] << 21 | z[0] << 5 | rd(d)
    if (enc := bitmask(o.value)) is not None:
        nb, immr, imms = enc
        return LOGIC_IMM | LOGIC["orr"] | nb << 22 | immr << 16 | imms << 10 | ZR << 5 | rd(d, True)
    raise EncodeError(f"mov #{o.value}: not one instruction (use movz and movk)")


def load_store(name: str, t: Reg, ops: list[Operand]) -> int:
    """ldr/str/ldrb/strb/ldur/stur: unsigned scaled offset, unscaled, pre- and
    post-index, register offset. ``ldr`` with an offset that does not scale is
    ``ldur``, as GNU as reads it."""
    size, opc = LDST[name]
    if t.d and size == 3:                           # a d register: the same, with V
        t, v = Reg(t.num), LDST_FP
    else:
        v = 0
        if t.w != (size < 3) or t.num == SP or t.d:
            raise EncodeError(f"{name} takes {'a w' if size < 3 else 'an x'} register")
    m = ops[0]
    if not isinstance(m, Mem):
        raise EncodeError("memory operand expected")
    if name.startswith(("ldur", "stur")) and (len(ops) == 2 or m.pre or not isinstance(m.offset, int)):
        raise EncodeError(f"{name} takes [base, #imm] only")
    common = v | size << 30 | opc << 22 | rd(Reg(m.base), True) << 5 | rd(t)
    if isinstance(m.offset, Lo12):
        raise EncodeError(":lo12: in a load or store is for 8 bytes, as ldr and str")
    if len(ops) == 2:                                           # [base], #imm: post-index
        post = ops[1]
        if not isinstance(post, Imm) or m.offset != 0 or m.pre:
            raise EncodeError("bad post-index")
        return LDST_IMM9 | common | field(post.value, 9, True, "offset") << 12 | IMM9_MODE["post"] << 10
    if isinstance(m.offset, Reg):                               # S (bit 12): index << size
        if m.shift not in (None, 0, size):
            raise EncodeError(f"{name} scales its index by lsl #{size}, not #{m.shift}")
        # an index written with lsl #0 on a byte access still sets S, as in GNU as
        return LDST_REG | common | rd(m.offset) << 16 | (m.shift == size) << 12
    off = m.offset
    if m.pre:
        return LDST_IMM9 | common | field(off, 9, True, "offset") << 12 | IMM9_MODE["pre"] << 10
    scale = 1 << size
    if not name.startswith(("ldur", "stur")) and off >= 0 and off % scale == 0 and off // scale < 4096:
        return LDST_UIMM | common | (off // scale) << 10
    return LDST_IMM9 | common | field(off, 9, True, "offset") << 12 | IMM9_MODE["unscaled"] << 10


def pair(name: str, t1: Reg, t2: Reg, ops: list[Operand]) -> int:
    """stp/ldp: offset, pre-index or post-index, a multiple of 8."""
    x_only(t1, t2)
    m = ops[0]
    if not isinstance(m, Mem) or isinstance(m.offset, (Reg, Lo12)):
        raise EncodeError("memory operand expected")
    if len(ops) == 2:
        post = ops[1]
        if not isinstance(post, Imm) or m.offset != 0 or m.pre:
            raise EncodeError("bad post-index")
        mode, off = "post", post.value
    else:
        mode, off = ("pre" if m.pre else "offset"), m.offset
    if off % 8:
        raise EncodeError("a pair's offset is a multiple of 8")
    return PAIR[name] | PAIR_MODE[mode] << 23 | field(off // 8, 7, True, "offset") << 15 | rd(t2) << 10 \
        | rd(Reg(m.base), True) << 5 | rd(t1)


def word(w: int) -> Code:
    """An instruction with no reference to a symbol."""
    return Code(w.to_bytes(4, "little"), [])


def branch_to(w: int, kind: RelocKind, o: Operand) -> Code:
    """A branch to label ``o``, whose offset the linker fills in."""
    if not isinstance(o, Sym):
        raise EncodeError("label expected")
    return Code(w.to_bytes(4, "little"), [Fixup(0, kind, o.name, 0)])


def encode(op: str, ops: list[Operand]) -> Code:
    """The bytes of instruction ``op`` with operands ``ops``."""
    for group in (encode_arith, encode_memory, encode_float, encode_control):
        code = group(op, ops)
        if code is not None:
            return code
    raise EncodeError(f"unknown instruction or operands: {op}")


def encode_arith(op: str, ops: list[Operand]) -> Code | None:
    """An integer data-processing instruction; None for any other."""
    n = len(ops)
    if op in ADDSUB and n >= 3:
        d, s = regs(ops, 2)
        return add_sub(op, d, s, ops[2], ops[3:])
    if op in ("cmp", "cmn") and n >= 2:                     # subs/adds xzr, n, ...
        (s,) = regs(ops, 1)
        return add_sub("subs" if op == "cmp" else "adds", Reg(ZR), s, ops[1], ops[2:])
    if (op in LOGIC or op in NEGATED) and n >= 3:
        d, s = regs(ops, 2)
        return word(logical(op, d, s, ops[2], ops[3:]))
    if op == "tst" and n >= 2:
        (s,) = regs(ops, 1)
        return word(logical("ands", Reg(ZR), s, ops[1], ops[2:]))
    if op in ("neg", "negs", "mvn") and n == 2:             # sub d, xzr, m ; orn d, xzr, m
        d, m = regs(ops, 2)
        if op == "mvn":
            return word(logical("orn", d, Reg(ZR), m, []))
        return add_sub("sub" if op == "neg" else "subs", d, Reg(ZR), m, [])
    if op == "mov" and n == 2:
        (d,) = regs(ops, 1)
        return word(mov(d, ops[1]))
    if op in MOVE_WIDE and n >= 2 and isinstance(ops[1], Imm):
        (d,) = regs(ops, 1)
        return word(move_wide(op, d, ops[1].value, ops[2:]))
    if op in ("lsl", "lsr", "asr") and n == 3 and isinstance(ops[2], Imm):     # ubfm / sbfm
        d, s = regs(ops, 2)
        x_only(d, s)
        sh = field(ops[2].value, 6, False, "shift")
        immr, imms = ((-sh) % 64, 63 - sh) if op == "lsl" else (sh, 63)
        base = 0x93400000 if op == "asr" else 0xD3400000
        return word(base | immr << 16 | imms << 10 | rd(s) << 5 | rd(d))
    if op in DP2 and n == 3:
        d, s, m = regs(ops, 3)
        x_only(d, s, m)
        return word(DP2[op] | rd(m) << 16 | rd(s) << 5 | rd(d))
    if op in DP3 and n == 4:
        d, s, m, a = regs(ops, 4)
        x_only(d, s, m, a)
        return word(DP3[op] | rd(m) << 16 | rd(a) << 10 | rd(s) << 5 | rd(d))
    if op == "mul" and n == 3:
        d, s, m = regs(ops, 3)
        x_only(d, s, m)
        return word(DP3["madd"] | rd(m) << 16 | ZR << 10 | rd(s) << 5 | rd(d))
    if op in CSEL and n == 4 and isinstance(ops[3], Cond):
        d, s, m = regs(ops, 3)
        x_only(d, s, m)
        return word(CSEL[op] | rd(m) << 16 | ops[3].code << 12 | rd(s) << 5 | rd(d))
    if op in ("cset", "csetm") and n == 2 and isinstance(ops[1], Cond):      # csinc/csinv d, xzr, xzr, !cond
        (d,) = regs(ops, 1)
        x_only(d)
        if ops[1].code >= 14:                       # al and nv have no inverse
            raise EncodeError(f"{op} takes a condition other than al and nv")
        return word(CSEL["csinc" if op == "cset" else "csinv"] | ZR << 16 | (ops[1].code ^ 1) << 12
                    | ZR << 5 | rd(d))
    return None


def encode_memory(op: str, ops: list[Operand]) -> Code | None:
    """A load or store, of one register or a pair, or ``adrp``; None for any other."""
    n = len(ops)
    if op in LDST and n in (2, 3):
        (t,) = regs(ops, 1)
        m = ops[1]
        if isinstance(m, Mem) and isinstance(m.offset, Lo12):
            if n != 2 or op not in ("ldr", "str") or t.w or t.num == SP:
                raise EncodeError(":lo12: in a load or store is for 8 bytes, as ldr and str")
            w = LDST_UIMM | (LDST_FP if t.d else 0) | 3 << 30 | LDST[op][1] << 22 | rd(Reg(m.base), True) << 5 \
                | (t.num if t.d else rd(t))
            return Code(w.to_bytes(4, "little"), [Fixup(0, RelocKind.LDST64_LO12, m.offset.sym, 0)])
        return word(load_store(op, t, ops[1:]))
    if op in PAIR and n in (3, 4):
        t1, t2 = regs(ops, 2)
        return word(pair(op, t1, t2, ops[2:]))
    if op == "adrp" and n == 2 and isinstance(ops[1], Sym):
        (d,) = regs(ops, 1)
        x_only(d)
        return Code((0x90000000 | rd(d)).to_bytes(4, "little"), [Fixup(0, RelocKind.ADR_PAGE, ops[1].name, 0)])
    return None


def encode_float(op: str, ops: list[Operand]) -> Code | None:
    """A floating-point instruction, or a conversion; None for any other."""
    n = len(ops)
    if op in FP2 and n == 3:
        d, s, m = regs(ops, 3)
        return word(FP2[op] | fd(m) << 16 | fd(s) << 5 | fd(d))
    if op in FP1 and n == 2:
        d, s = regs(ops, 2)
        return word(FP1[op] | fd(s) << 5 | fd(d))
    if op == "fcmp" and n == 2:
        s, m = regs(ops, 2)
        return word(FCMP | fd(m) << 16 | fd(s) << 5)
    if op == "fmov" and n == 2:                     # d <- d, d <- x (xzr too), x <- d
        d, s = regs(ops, 2)
        if d.d and s.d:
            return word(FMOV_D | fd(s) << 5 | fd(d))
        if d.d:
            x_only(s)
            return word(FMOV_TO_D | rd(s) << 5 | fd(d))
        x_only(d)
        return word(FMOV_TO_X | fd(s) << 5 | rd(d))
    if op == "scvtf" and n == 2:
        d, s = regs(ops, 2)
        x_only(s)
        return word(SCVTF | rd(s) << 5 | fd(d))
    if op == "fcvtzs" and n == 2:
        d, s = regs(ops, 2)
        x_only(d)
        return word(FCVTZS | fd(s) << 5 | rd(d))
    return None


def encode_control(op: str, ops: list[Operand]) -> Code | None:
    """A branch, a return, ``svc`` or ``nop``; None for any other."""
    n = len(ops)
    if op in BRANCH and n == 1:
        return branch_to(BRANCH[op], RelocKind.JUMP26, ops[0])
    if op.startswith("b.") and op[2:] in COND and n == 1:
        return branch_to(BCOND | COND[op[2:]], RelocKind.CONDBR19, ops[0])
    if op in CBZ and n == 2:
        (t,) = regs(ops, 1)
        x_only(t)
        return branch_to(CBZ[op] | rd(t), RelocKind.CONDBR19, ops[1])
    if op in BR and (n == 1 or op == "ret" and n == 0):
        (r,) = regs(ops, 1) if n else [Reg(30)]
        return word(BR[op] | rd(r) << 5)
    if op == "svc" and n == 1 and isinstance(ops[0], Imm):
        return word(0xD4000001 | field(ops[0].value, 16, False, "immediate") << 5)
    if op == "nop" and n == 0:
        return word(NOP)
    return None


@dataclass(slots=True)
class Insn:
    """An instruction: always four bytes, so nothing to relax."""
    code: Code
    target: str | None = None

    def size(self, long: bool) -> int:
        """Four."""
        return 4

    def encode(self, long: bool) -> Code:
        """The bytes, encoded when the instruction was parsed."""
        return self.code


def parse(op: str, args: list[str]) -> Insn:
    """An instruction, parsed and encoded."""
    return Insn(encode(op, [operand(a) for a in args]))


# The relocations a64.py's instructions make, which ``patch`` fills in.
RELOCATIONS = frozenset({RelocKind.JUMP26, RelocKind.CONDBR19, RelocKind.ADR_PAGE, RelocKind.ADD_LO12,
                         RelocKind.LDST64_LO12})


def patch(buf: bytearray, at: int, kind: RelocKind, place: int, target: int) -> None:
    """Fill in the field of the instruction at ``buf[at]`` (address ``place``)."""
    w = int.from_bytes(buf[at:at + 4], "little")
    off = target - place
    if kind == RelocKind.JUMP26:
        if off & 3:
            raise EncodeError("branch target not word-aligned")
        w = (w & ~0x03FFFFFF) | field(off >> 2, 26, True, "branch offset")
    elif kind == RelocKind.CONDBR19:
        if off & 3:
            raise EncodeError("branch target not word-aligned")
        w = (w & ~(0x7FFFF << 5)) | field(off >> 2, 19, True, "branch offset") << 5
    elif kind == RelocKind.ADR_PAGE:
        pages = field((target >> 12) - (place >> 12), 21, True, "page offset")
        w = (w & ~(3 << 29 | 0x7FFFF << 5)) | (pages & 3) << 29 | (pages >> 2) << 5
    elif kind == RelocKind.ADD_LO12:
        w = (w & ~(0xFFF << 10)) | (target & 0xFFF) << 10
    elif kind == RelocKind.LDST64_LO12:
        if target & 7:
            raise EncodeError("the target of an 8-byte :lo12: load or store is not 8-byte aligned")
        w = (w & ~(0xFFF << 10)) | ((target & 0xFFF) >> 3) << 10
    else:
        raise EncodeError(f"unknown relocation {kind}")
    buf[at:at + 4] = w.to_bytes(4, "little")

