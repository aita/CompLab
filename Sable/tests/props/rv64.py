"""A decoder and a tiny interpreter for the RV64IM instructions Sable's assembler knows.

Both are written from the RISC-V manual's encoding tables (the bit positions
are spelled out here), not from ``sable.asm.isa``, so that they can check it.
"""

from __future__ import annotations

from dataclasses import dataclass

REGS = ["zero", "ra", "sp", "gp", "tp", "t0", "t1", "t2", "s0", "s1",
        "a0", "a1", "a2", "a3", "a4", "a5", "a6", "a7",
        "s2", "s3", "s4", "s5", "s6", "s7", "s8", "s9", "s10", "s11",
        "t3", "t4", "t5", "t6"]

# (opcode, funct3, funct7) -> name
R = {(0x33, 0, 0x00): "add", (0x33, 0, 0x20): "sub", (0x33, 1, 0x00): "sll", (0x33, 2, 0x00): "slt",
     (0x33, 3, 0x00): "sltu", (0x33, 4, 0x00): "xor", (0x33, 5, 0x00): "srl", (0x33, 5, 0x20): "sra",
     (0x33, 6, 0x00): "or", (0x33, 7, 0x00): "and",
     (0x33, 0, 0x01): "mul", (0x33, 1, 0x01): "mulh", (0x33, 2, 0x01): "mulhsu", (0x33, 3, 0x01): "mulhu",
     (0x33, 4, 0x01): "div", (0x33, 5, 0x01): "divu", (0x33, 6, 0x01): "rem", (0x33, 7, 0x01): "remu",
     (0x3B, 0, 0x00): "addw", (0x3B, 0, 0x20): "subw", (0x3B, 1, 0x00): "sllw", (0x3B, 5, 0x00): "srlw",
     (0x3B, 5, 0x20): "sraw", (0x3B, 0, 0x01): "mulw", (0x3B, 4, 0x01): "divw", (0x3B, 5, 0x01): "divuw",
     (0x3B, 6, 0x01): "remw", (0x3B, 7, 0x01): "remuw"}
I = {(0x13, 0): "addi", (0x13, 2): "slti", (0x13, 3): "sltiu", (0x13, 4): "xori", (0x13, 6): "ori",
     (0x13, 7): "andi", (0x1B, 0): "addiw"}
# (opcode, funct3, the bits above the shift amount) -> name; RV64 shifts take 6 bits, the W forms 5
SH = {(0x13, 1, 0x00): "slli", (0x13, 5, 0x00): "srli", (0x13, 5, 0x10): "srai",
      (0x1B, 1, 0x00): "slliw", (0x1B, 5, 0x00): "srliw", (0x1B, 5, 0x20): "sraiw"}
LOADS = {0: "lb", 1: "lh", 2: "lw", 3: "ld", 4: "lbu", 5: "lhu", 6: "lwu"}
STORES = {0: "sb", 1: "sh", 2: "sw", 3: "sd"}
BRANCHES = {0: "beq", 1: "bne", 4: "blt", 5: "bge", 6: "bltu", 7: "bgeu"}


def bits(w: int, hi: int, lo: int) -> int:
    return (w >> lo) & ((1 << (hi - lo + 1)) - 1)


def sext(v: int, n: int) -> int:
    v &= (1 << n) - 1
    return v - (1 << n) if v >> (n - 1) else v


@dataclass(frozen=True)
class Decoded:
    name: str
    rd: int = 0
    rs1: int = 0
    rs2: int = 0
    imm: int = 0
    kind: str = ""          # R I SH L S U B J JALR SYS

    def text(self, target: str = "") -> str:
        """Assembly text; a branch or jal names ``target`` instead of its offset."""
        r = REGS
        match self.kind:
            case "R":
                return f"{self.name} {r[self.rd]}, {r[self.rs1]}, {r[self.rs2]}"
            case "I" | "SH":
                return f"{self.name} {r[self.rd]}, {r[self.rs1]}, {self.imm}"
            case "L":
                return f"{self.name} {r[self.rd]}, {self.imm}({r[self.rs1]})"
            case "S":
                return f"{self.name} {r[self.rs2]}, {self.imm}({r[self.rs1]})"
            case "U":
                return f"{self.name} {r[self.rd]}, {self.imm}"
            case "JALR":
                return f"jalr {r[self.rd]}, {self.imm}({r[self.rs1]})"
            case "B":
                return f"{self.name} {r[self.rs1]}, {r[self.rs2]}, {target}"
            case "J":
                return f"jal {r[self.rd]}, {target}"
        return self.name


def decode(w: int) -> Decoded | None:
    op, rd, f3, rs1, rs2, f7 = bits(w, 6, 0), bits(w, 11, 7), bits(w, 14, 12), bits(w, 19, 15), bits(w, 24, 20), bits(w, 31, 25)
    if (op, f3, f7) in R:
        return Decoded(R[(op, f3, f7)], rd, rs1, rs2, kind="R")
    if op in (0x13, 0x1B) and f3 in (1, 5):
        hi, sh = (bits(w, 31, 26), bits(w, 25, 20)) if op == 0x13 else (bits(w, 31, 25), bits(w, 24, 20))
        name = SH.get((op, f3, hi))
        return None if name is None else Decoded(name, rd, rs1, imm=sh, kind="SH")
    if (op, f3) in I:
        return Decoded(I[(op, f3)], rd, rs1, imm=sext(bits(w, 31, 20), 12), kind="I")
    if op == 0x03 and f3 in LOADS:
        return Decoded(LOADS[f3], rd, rs1, imm=sext(bits(w, 31, 20), 12), kind="L")
    if op == 0x23 and f3 in STORES:
        return Decoded(STORES[f3], 0, rs1, rs2, imm=sext((f7 << 5) | rd, 12), kind="S")
    if op in (0x37, 0x17):
        return Decoded("lui" if op == 0x37 else "auipc", rd, imm=bits(w, 31, 12), kind="U")
    if op == 0x67 and f3 == 0:
        return Decoded("jalr", rd, rs1, imm=sext(bits(w, 31, 20), 12), kind="JALR")
    if op == 0x63 and f3 in BRANCHES:
        off = (bits(w, 31, 31) << 12) | (bits(w, 7, 7) << 11) | (bits(w, 30, 25) << 5) | (bits(w, 11, 8) << 1)
        return Decoded(BRANCHES[f3], 0, rs1, rs2, imm=sext(off, 13), kind="B")
    if op == 0x6F:
        off = (bits(w, 31, 31) << 20) | (bits(w, 19, 12) << 12) | (bits(w, 20, 20) << 11) | (bits(w, 30, 21) << 1)
        return Decoded("jal", rd, imm=sext(off, 21), kind="J")
    if w == 0x00000073:
        return Decoded("ecall", kind="SYS")
    if w == 0x00100073:
        return Decoded("ebreak", kind="SYS")
    return None


def execute(words: list[int], regs: list[int] | None = None) -> list[int]:
    """Run straight-line integer code (no memory, no jumps); registers as signed 64-bit values."""
    x = list(regs) if regs is not None else [0] * 32
    for w in words:
        d = decode(w)
        assert d is not None, hex(w)
        a, b = x[d.rs1], x[d.rs2]
        match d.name:
            case "lui":
                v = sext(d.imm << 12, 32)
            case "addi":
                v = sext(a + d.imm, 64)
            case "addiw":
                v = sext(a + d.imm, 32)
            case "slli":
                v = sext(a << d.imm, 64)
            case "srli":
                v = sext((a & ((1 << 64) - 1)) >> d.imm, 64)
            case "srai":
                v = a >> d.imm
            case "xori":
                v = a ^ d.imm
            case "ori":
                v = a | d.imm
            case "andi":
                v = a & d.imm
            case "add":
                v = sext(a + b, 64)
            case "sub":
                v = sext(a - b, 64)
            case _:
                raise AssertionError(f"not modelled: {d.name}")
        if d.rd != 0:
            x[d.rd] = v
    return x
