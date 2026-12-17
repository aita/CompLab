"""RV64IMD instruction encodings: the six formats, the base instructions, and
the D extension's that Sable uses (doc/23-real.md).

Every RISC-V instruction is 32 bits in one of six formats, which differ only
in where the immediate's bits go::

    R  funct7 | rs2 | rs1 | funct3 | rd | opcode
    I  imm[11:0]    | rs1 | funct3 | rd | opcode
    S  imm[11:5] | rs2 | rs1 | funct3 | imm[4:0] | opcode
    B  imm[12|10:5] | rs2 | rs1 | funct3 | imm[4:1|11] | opcode
    U  imm[31:12]                    | rd | opcode
    J  imm[20|10:1|11|19:12]         | rd | opcode

The B and J immediates are scrambled so that the sign bit is always bit 31
and as many bits as possible stay where the I and S formats have them.

The book's chapter is doc/13-asm.md §2. Entry points: the format encoders
(``r_type`` ... ``j_type``), the instruction tables, and ``li_sequence``.
"""

from __future__ import annotations

REGS = ["zero", "ra", "sp", "gp", "tp", "t0", "t1", "t2", "s0", "s1",
        "a0", "a1", "a2", "a3", "a4", "a5", "a6", "a7",
        "s2", "s3", "s4", "s5", "s6", "s7", "s8", "s9", "s10", "s11",
        "t3", "t4", "t5", "t6"]
REG = {n: i for i, n in enumerate(REGS)} | {f"x{i}": i for i in range(32)} | {"fp": 8}
FREGS = ["ft0", "ft1", "ft2", "ft3", "ft4", "ft5", "ft6", "ft7", "fs0", "fs1",
         "fa0", "fa1", "fa2", "fa3", "fa4", "fa5", "fa6", "fa7",
         "fs2", "fs3", "fs4", "fs5", "fs6", "fs7", "fs8", "fs9", "fs10", "fs11",
         "ft8", "ft9", "ft10", "ft11"]
FREG = {n: i for i, n in enumerate(FREGS)} | {f"f{i}": i for i in range(32)}


class EncodeError(ValueError):
    """An operand that the instruction cannot hold."""


def check(v: int, bits: int, signed: bool, what: str) -> None:
    """Raise EncodeError unless ``v`` fits in a field of ``bits`` bits."""
    lo, hi = (-(1 << (bits - 1)), (1 << (bits - 1)) - 1) if signed else (0, (1 << bits) - 1)
    if not lo <= v <= hi:
        raise EncodeError(f"{what} {v} does not fit in {bits} bits")


def r_type(op: int, f3: int, f7: int, rd: int, rs1: int, rs2: int) -> int:
    """An R-type word: three registers."""
    return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op


def i_type(op: int, f3: int, rd: int, rs1: int, imm: int) -> int:
    """An I-type word: two registers and a 12-bit signed immediate."""
    check(imm, 12, True, "immediate")
    return ((imm & 0xFFF) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op


def s_type(op: int, f3: int, rs1: int, rs2: int, imm: int) -> int:
    """An S-type word (a store): the 12-bit offset is split around rs2."""
    check(imm, 12, True, "offset")
    imm &= 0xFFF
    return ((imm >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | ((imm & 0x1F) << 7) | op


def b_type(op: int, f3: int, rs1: int, rs2: int, off: int) -> int:
    """A B-type word (a branch): the even 13-bit offset, its bits scattered."""
    check(off, 13, True, "branch offset")
    if off & 1:
        raise EncodeError("branch offset is odd")
    o = off & 0x1FFF
    return (((o >> 12) & 1) << 31) | (((o >> 5) & 0x3F) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) \
        | (((o >> 1) & 0xF) << 8) | (((o >> 11) & 1) << 7) | op


def u_type(op: int, rd: int, imm20: int) -> int:
    """A U-type word: the upper 20 bits of a 32-bit value."""
    check(imm20, 20, False, "upper immediate")
    return (imm20 << 12) | (rd << 7) | op


def j_type(op: int, rd: int, off: int) -> int:
    """A J-type word (jal): the even 21-bit offset, its bits scattered."""
    check(off, 21, True, "jump offset")
    if off & 1:
        raise EncodeError("jump offset is odd")
    o = off & 0x1FFFFF
    return (((o >> 20) & 1) << 31) | (((o >> 1) & 0x3FF) << 21) | (((o >> 11) & 1) << 20) \
        | (((o >> 12) & 0xFF) << 12) | (rd << 7) | op


# opcode, funct3, funct7 of the R-type instructions (OP and OP-32)
R_OPS = {
    "add": (0x33, 0, 0x00), "sub": (0x33, 0, 0x20), "sll": (0x33, 1, 0x00), "slt": (0x33, 2, 0x00),
    "sltu": (0x33, 3, 0x00), "xor": (0x33, 4, 0x00), "srl": (0x33, 5, 0x00), "sra": (0x33, 5, 0x20),
    "or": (0x33, 6, 0x00), "and": (0x33, 7, 0x00),
    "mul": (0x33, 0, 0x01), "mulh": (0x33, 1, 0x01), "mulhsu": (0x33, 2, 0x01), "mulhu": (0x33, 3, 0x01),
    "div": (0x33, 4, 0x01), "divu": (0x33, 5, 0x01), "rem": (0x33, 6, 0x01), "remu": (0x33, 7, 0x01),
    "addw": (0x3B, 0, 0x00), "subw": (0x3B, 0, 0x20), "sllw": (0x3B, 1, 0x00), "srlw": (0x3B, 5, 0x00),
    "sraw": (0x3B, 5, 0x20), "mulw": (0x3B, 0, 0x01), "divw": (0x3B, 4, 0x01), "divuw": (0x3B, 5, 0x01),
    "remw": (0x3B, 6, 0x01), "remuw": (0x3B, 7, 0x01),
}
# opcode, funct3 of the I-type arithmetic instructions
I_OPS = {"addi": (0x13, 0), "slti": (0x13, 2), "sltiu": (0x13, 3), "xori": (0x13, 4), "ori": (0x13, 6),
         "andi": (0x13, 7), "addiw": (0x1B, 0)}
# opcode, funct3, the high bits of the immediate, and the shift-amount width
SHIFTS = {"slli": (0x13, 1, 0x00, 6), "srli": (0x13, 5, 0x00, 6), "srai": (0x13, 5, 0x10, 6),
          "slliw": (0x1B, 1, 0x00, 5), "srliw": (0x1B, 5, 0x00, 5), "sraiw": (0x1B, 5, 0x20, 5)}
# The D extension (OP-FP, 0x53): funct7 and funct3 of the instructions on two
# doubles. A funct3 of 7 is a rounding mode (fadd.d rd, rs1, rs2, rtz): with
# none written it stays 7 (dynamic), as GNU as has it.
FP_OPS = {"fadd.d": (0x01, 7), "fsub.d": (0x05, 7), "fmul.d": (0x09, 7), "fdiv.d": (0x0D, 7),
          "fsgnj.d": (0x11, 0), "fsgnjn.d": (0x11, 1), "fsgnjx.d": (0x11, 2)}
FP_CMPS = {"feq.d": 2, "flt.d": 1, "fle.d": 0}            # funct7 0x51: x[rd] = f[rs1] op f[rs2]
FP_SIGN = {"fmv.d": 0, "fneg.d": 1, "fabs.d": 2}          # fsgnj*.d rd, rs, rs
ROUNDING = {"rne": 0, "rtz": 1, "rdn": 2, "rup": 3, "rmm": 4, "dyn": 7}
# the rest, each with two operands; those that round take a rounding mode after them
FP_OTHERS = ("fld", "fsd", "fsqrt.d", "fcvt.d.l", "fcvt.l.d", "fmv.x.d", "fmv.d.x")
FP_ROUNDING = ("fsqrt.d", "fcvt.d.l", "fcvt.l.d")
LOADS = {"lb": 0, "lh": 1, "lw": 2, "ld": 3, "lbu": 4, "lhu": 5, "lwu": 6}
STORES = {"sb": 0, "sh": 1, "sw": 2, "sd": 3}
BRANCHES = {"beq": 0, "bne": 1, "blt": 4, "bge": 5, "bltu": 6, "bgeu": 7}


def shift(name: str, rd: int, rs1: int, sh: int) -> int:
    """A shift by a constant amount, e.g. ``slli rd, rs1, sh``."""
    op, f3, hi, width = SHIFTS[name]
    check(sh, width, False, "shift amount")
    return ((hi << 26) if width == 6 else (hi << 25)) | (sh << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op


def sext(v: int, bits: int) -> int:
    """The low ``bits`` bits of ``v``, read as a signed number."""
    v &= (1 << bits) - 1
    return v - (1 << bits) if v >> (bits - 1) else v


def li_sequence(rd: int, v: int, top: bool = True) -> list[int]:
    """``li rd, v`` for any 64-bit v: the usual recursive expansion.

    12 bits: ``addi``. 32 bits: ``lui`` then ``addiw`` (``addiw`` because the
    sum must wrap at 32 bits, as when v is just below 2³¹). Otherwise: load
    the upper part shifted right, shift it back, add the low 12 bits. Inside
    such a sequence the first instruction is ``addiw``, not ``addi``: the
    value is the same, and it is what GNU as emits, so the bytes match.
    """
    v = sext(v, 64)
    if -2048 <= v < 2048:
        return [i_type(0x13 if top else 0x1B, 0, rd, 0, v)]
    if -(1 << 31) <= v < (1 << 31):
        hi = ((v + 0x800) >> 12) & 0xFFFFF
        lo = sext(v, 12)
        out = [u_type(0x37, rd, hi)]
        if lo:
            out.append(i_type(0x1B, 0, rd, rd, lo))
        return out
    lo = sext(v, 12)
    hi = sext(v - lo, 64) >> 12          # wraps like GNU as near 2^63
    s = 0
    while not hi & 1:
        hi >>= 1
        s += 1
    out = li_sequence(rd, hi, top=False)
    out.append(shift("slli", rd, rd, 12 + s))
    if lo:
        out.append(i_type(0x13, 0, rd, rd, lo))
    return out


def hi_lo(off: int) -> tuple[int, int]:
    """Split a 32-bit PC-relative offset for ``auipc`` + a 12-bit signed part."""
    check(off, 32, True, "PC-relative offset")
    hi = ((off + 0x800) >> 12) & 0xFFFFF
    return hi, sext(off, 12)
