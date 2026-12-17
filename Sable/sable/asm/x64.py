"""x86-64 instruction encodings: the subset Sable's emitter and runtime write (Intel syntax).

An x86-64 instruction is a string of bytes, from 1 to 15 long::

    [REX] opcode (1 or 2 bytes) [ModRM [SIB] [disp8 | disp32]] [imm8 | imm32 | imm64]

* **REX** (0x40-0x4F) is there when the instruction needs one of its four bits:
  W (64-bit operand size), R (bit 3 of ModRM.reg), X (bit 3 of SIB.index),
  B (bit 3 of ModRM.rm, SIB.base or the register in the opcode); and also, with
  no bit set, when a byte register is spl, bpl, sil or dil, which without a REX
  would be ah, ch, dh, bh.
* **ModRM** names two operands: ``mod`` (2 bits) says whether ``rm`` (3 bits)
  is a register (11) or memory with no, an 8-bit or a 32-bit displacement
  (00, 01, 10); ``reg`` (3 bits) is the other register, or for instructions
  with one operand a digit that extends the opcode (``/digit``).
* **SIB** follows when ``rm`` is 100: scale, index, base, for [base + index]
  and for every address based on rsp or r12. ``mod`` 00 with ``rm`` 101 is
  [rip + disp32]; with base rbp or r13, ``mod`` 00 is not available, so [rbp]
  is [rbp + 0] with an 8-bit 0.
* **Immediates** come last: 8 bits sign-extended when the value fits (the
  0x83 and 0x6B forms), 32 bits otherwise, 64 bits only in ``movabs``.

The encodings are a table (``FORMS``): for each mnemonic, its operand forms in
the order GNU as prefers them; the first that matches the operands is used.
For every form in the table the bytes are the ones GNU as 2.42 writes (the
property tests check this). What GNU as refuses, x64.py refuses too: a memory
operand with no size where no register operand gives one (``inc [rax]``,
``mov [rax], 1``) is ambiguous, and an immediate out of its field's range
(``shl rax, -1``, ``ret 0x10000``) is an error. x64.py also refuses what GNU as
quietly truncates, an 8- or 32-bit immediate out of range (``mov al, 256``),
and the forms outside its table (doc/13-asm.md, section 8).

Jumps to a label in the same section are *relaxed* by the assembler
(twopass.py): two bytes (rel8) when the label is near, five or six (rel32)
otherwise. Every symbol is left to the linker, as on RISC-V: a ``PC8`` or a
``PC32`` relocation at the displacement, whose addend makes it relative to the
end of the instruction.

The book's chapter is doc/13-asm.md §8.2. Entry points: ``parse`` (for
twopass.py) and ``patch`` (for the linker).
"""

from __future__ import annotations

import re
from dataclasses import dataclass
from typing import Literal

from .assembler import RelocKind
from .twopass import Code, Fixup

MACHINE = "x86_64"

REG64 = ["rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi"] + [f"r{n}" for n in range(8, 16)]
REG32 = ["eax", "ecx", "edx", "ebx", "esp", "ebp", "esi", "edi"] + [f"r{n}d" for n in range(8, 16)]
REG8 = ["al", "cl", "dl", "bl", "spl", "bpl", "sil", "dil"] + [f"r{n}b" for n in range(8, 16)]
XMM = [f"xmm{n}" for n in range(16)]
# an xmm register's width is 128: the SSE2 registers of the reals (doc/23-real.md)
REGS: dict[str, tuple[int, int]] = {n: (i, 64) for i, n in enumerate(REG64)} \
    | {n: (i, 32) for i, n in enumerate(REG32)} | {n: (i, 8) for i, n in enumerate(REG8)} \
    | {n: (i, 128) for i, n in enumerate(XMM)}
WIDTH = {"byte": 8, "word": 16, "dword": 32, "qword": 64, "xmmword": 128}

# condition codes, the low nibble of jcc (0x70+cc, 0x0F 0x80+cc) and setcc (0x0F 0x90+cc)
CC = {"o": 0, "no": 1, "b": 2, "c": 2, "nae": 2, "ae": 3, "nb": 3, "nc": 3, "e": 4, "z": 4, "ne": 5, "nz": 5,
      "be": 6, "na": 6, "a": 7, "nbe": 7, "s": 8, "ns": 9, "p": 10, "pe": 10, "np": 11, "po": 11,
      "l": 12, "nge": 12, "ge": 13, "nl": 13, "le": 14, "ng": 14, "g": 15, "nle": 15}

# GNU as's padding for code alignment: one instruction of each length up to 11
NOPS = [bytes.fromhex(h) for h in (
    "", "90", "6690", "0f1f00", "0f1f4000", "0f1f440000", "660f1f440000", "0f1f8000000000",
    "0f1f840000000000", "660f1f840000000000", "662e0f1f840000000000", "66662e0f1f840000000000")]


def fill(n: int, longest: int = 11) -> bytes:
    """``n`` bytes of no-ops: ``longest``-byte ones, then one for the rest. GNU as
    pads code with no-ops of up to 11 bytes; GNU ld, between two objects' code,
    with no-ops of up to 10 (``link_fill``)."""
    out = b""
    while n > longest:
        out += NOPS[longest]
        n -= longest
    return out + NOPS[n]


def pad(n: int, after_data: bool) -> bytes:
    """What GNU as writes for an alignment in code, ``n`` bytes: a one-byte nop
    first when data came before it, and a jump over the rest from 88 bytes on."""
    if after_data and n:
        return b"\x90" + pad(n - 1, False)
    if n < 88:
        return fill(n)
    if n - 2 <= 127:
        return bytes([0xEB, n - 2]) + fill(n - 2)
    return b"\xe9" + (n - 5).to_bytes(4, "little") + fill(n - 5)


def link_fill(n: int) -> bytes:
    """What GNU ld pads code with between two objects: no-ops of up to 10 bytes."""
    return fill(n, 10)


@dataclass(frozen=True, slots=True)
class Reg:
    """A general register at a width, or an xmm register (width 128)."""
    num: int            # 0..15
    width: int          # 8, 32, 64, 128


@dataclass(frozen=True, slots=True)
class Mem:
    """A memory operand: [base + index*scale + disp] or [rip + sym + disp]."""
    base: int | None    # a 64-bit register, or None for [rip + sym]
    index: int | None
    scale: int
    disp: int
    sym: str | None     # [rip + sym + disp]
    width: int | None   # from "qword ptr", "byte ptr"; None: from the other operand


@dataclass(frozen=True, slots=True)
class Imm:
    """An immediate."""
    value: int


@dataclass(frozen=True, slots=True)
class Sym:
    """A symbol: a jump or call target."""
    name: str


Operand = Reg | Mem | Imm | Sym

NUMBER = re.compile(r"[+-]?(0x[0-9a-fA-F]+|\d+)")
SYMBOL = re.compile(r"[A-Za-z_.$][\w.$]*")


def operand(s: str) -> Operand:
    """One operand, parsed; ``qword ptr`` and the like give a memory operand its width."""
    s = s.strip()
    m = re.fullmatch(r"(byte|word|dword|qword|xmmword)\s+ptr\s*(\[.*\])", s)
    if m:
        return memory(m.group(2), WIDTH[m.group(1)])
    if s.startswith("["):
        return memory(s, None)
    if s in REGS:
        return Reg(*REGS[s])
    if NUMBER.fullmatch(s):
        return Imm(int(s, 0))
    if SYMBOL.fullmatch(s):
        return Sym(s)
    raise ValueError(f"bad operand: {s}")


def memory(s: str, width: int | None) -> Mem:
    """``[base + index*scale + disp]`` or ``[rip + sym + disp]``: the first register
    is the base, the second the index, as GNU as reads them."""
    if not s.endswith("]"):
        raise ValueError(f"bad memory operand: {s}")
    terms = re.findall(r"([+-]?)\s*([^+-]+)", s[1:-1])
    regs: list[tuple[int, int]] = []
    disp, sym, rip = 0, None, False
    for sign, t in terms:
        t = t.strip()
        if NUMBER.fullmatch(t):
            disp += -int(t, 0) if sign == "-" else int(t, 0)
            continue
        if sign == "-":
            raise ValueError(f"bad memory operand: {s}")
        r, _, sc = t.partition("*")
        r = r.strip()
        if r == "rip" and not sc and not regs and not rip:
            rip = True
        elif r in REGS and REGS[r][1] == 64:
            scale = int(sc) if sc else 1
            if scale not in (1, 2, 4, 8):
                raise ValueError(f"bad scale: {sc}")
            regs.append((REGS[r][0], scale))
        elif rip and sym is None and SYMBOL.fullmatch(t):
            sym = t
        else:
            raise ValueError(f"bad memory operand: {s}")
    if rip:
        if regs or sym is None:
            raise ValueError(f"bad memory operand: {s}")
        return Mem(None, None, 1, disp, sym, width)
    if not regs or len(regs) > 2:
        raise ValueError(f"bad memory operand: {s}")
    if len(regs) == 2 and regs[0][1] != 1:           # [rcx*8 + rax]: the scaled one is the index
        regs.reverse()
    (base, bs), (index, scale) = regs[0], (regs[1] if len(regs) == 2 else (None, 1))
    if bs != 1 or index == 4:
        raise ValueError(f"bad memory operand: {s}")
    return Mem(base, index, scale, disp, None, width)


def fits(v: int, bits: int) -> bool:
    """Whether ``v`` fits ``bits`` bits, signed."""
    return -(1 << (bits - 1)) <= v < 1 << (bits - 1)


def sext(v: int, bits: int) -> int:
    """The low ``bits`` bits of ``v``, sign-extended."""
    v &= (1 << bits) - 1
    return v - (1 << bits) if v >> (bits - 1) else v


def le(v: int, n: int) -> bytes:
    """``v`` as ``n`` little-endian bytes, wrapped."""
    return (v & ((1 << (8 * n)) - 1)).to_bytes(n, "little")


def modrm(reg: int, rm: Reg | Mem) -> tuple[int, bytes, str | None]:
    """ModRM, then SIB and displacement, for ``reg`` and ``rm``: the REX bits R, X
    and B they need, their bytes, and the symbol of a [rip + sym] (whose disp32
    is right after the ModRM byte)."""
    r = (reg >> 3) & 1
    if isinstance(rm, Reg):
        return r << 2 | rm.num >> 3, bytes([0xC0 | (reg & 7) << 3 | (rm.num & 7)]), None
    if rm.base is None:                                     # mod 00, rm 101: [rip + disp32]
        if not fits(rm.disp, 32):                           # the linker adds it to the PC32 addend
            raise ValueError(f"displacement {rm.disp} does not fit in 32 bits")
        return r << 2, bytes([(reg & 7) << 3 | 5]) + bytes(4), rm.sym
    base, index = rm.base, rm.index
    if rm.disp == 0 and base & 7 != 5:                      # rbp and r13 always have a displacement
        mod, disp = 0, b""
    elif fits(rm.disp, 8):
        mod, disp = 1, le(rm.disp, 1)
    elif fits(rm.disp, 32):
        mod, disp = 2, le(rm.disp, 4)
    else:
        raise ValueError(f"displacement {rm.disp} does not fit in 32 bits")
    b = base >> 3
    if index is None and base & 7 != 4:                     # rsp and r12 always have a SIB
        return r << 2 | b, bytes([mod << 6 | (reg & 7) << 3 | (base & 7)]) + disp, None
    x = (index or 0) >> 3
    sib = SCALE[rm.scale] << 6 | ((4 if index is None else index) & 7) << 3 | (base & 7)   # index 100: none
    return r << 2 | x << 1 | b, bytes([mod << 6 | (reg & 7) << 3 | 4, sib]) + disp, None


SCALE = {1: 0, 2: 1, 4: 2, 8: 3}         # SIB.scale


def instruction(opcode: bytes, w: bool, reg: int, rm: Reg | Mem | None, imm: bytes = b"",
                regs: tuple[Reg, ...] = (), opreg: int | None = None, prefix: bytes = b"") -> Code:
    """The mandatory prefix of an SSE2 instruction, REX, opcode, then
    ModRM/SIB/displacement (or, with ``opreg``, the register in the opcode's low
    three bits), then the immediate."""
    rex = 8 if w else 0                                     # REX.W
    tail, sym = b"", None
    if rm is not None:
        bits, tail, sym = modrm(reg, rm)
        rex |= bits
    elif opreg is not None:
        rex |= opreg >> 3                                   # REX.B
        opcode = opcode[:-1] + bytes([opcode[-1] + (opreg & 7)])
    byte_reg = any(r.width == 8 and 4 <= r.num < 8 for r in regs)     # spl bpl sil dil, not ah ch dh bh
    head = prefix + (bytes([0x40 | rex]) if rex or byte_reg else b"") + opcode
    # [rip + sym + disp]: the field holds sym + disp - (the end of the instruction)
    disp = rm.disp if isinstance(rm, Mem) else 0
    fix = [Fixup(len(head) + 1, RelocKind.PC32, sym, disp - (4 + len(imm)))] if sym is not None else []
    return Code(head + tail + imm, fix)


# The form table. An operand kind is checked by ``matches``:
#   r64 r32 r8        a register of that width
#   rm64 rm32 rm8     a register of that width, or memory of that width; memory of no stated
#                     width only when an operand of kind r64 (r32, r8) gives it the width:
#                     otherwise it is ambiguous, as GNU as says (``inc [rax]``, ``mov [rax], 1``)
#   rm64u rm8u        the same, but memory of no stated width is that width: the instruction
#                     has no other (jmp and call: 64; setcc: 8)
#   m                 memory of any width (lea)
#   rax eax al cl     that register
#   i8 i32            an immediate that fits signed in 8 / 32 bits (as a 64-bit value)
#   d8                a 32-bit immediate that is a sign-extended 8-bit one
#   u8 u16 u32        one that fits in 8 / 16 / 32 bits, signed or not
#   c8                a shift count of shl, shr, sar: 0 to 255 (GNU as refuses a negative one;
#                     rol and ror take -128 to 255, u8)
#   i64               any 64-bit immediate
#   one               the immediate 1
#   rel               a symbol (a jump or call target)
#   x                 an xmm register
#   xm64 xm128        an xmm register, or memory of that width (or of no stated width)
#
# How the operands go into the instruction:
#   MR   ModRM.rm = operand 0, ModRM.reg = operand 1
#   RM   ModRM.reg = operand 0, ModRM.rm = operand 1
#   M    ModRM.rm = operand 0, ModRM.reg = the digit      (and an immediate, if the form has one)
#   RMI  ModRM.reg = operand 0, ModRM.rm = operand 1, immediate = operand 2
#   O    the register in the opcode's low three bits      (and an immediate)
#   I    no ModRM: the opcode and the immediate (the short forms with rax, eax, al)
#   Z    the opcode alone
#   J    a relaxable jump: (short opcode, near opcode)
#   C    call rel32
type How = Literal["MR", "RM", "M", "RMI", "O", "I", "Z", "J", "C"]


@dataclass(frozen=True, slots=True)
class Form:
    """One operand form of a mnemonic, and how it is encoded."""
    kinds: tuple[str, ...]
    how: How
    opcode: bytes
    w: bool = False
    digit: int = 0
    imm: int = 0            # immediate size in bytes
    near: bytes = b""       # J: the rel32 opcode
    prefix: bytes = b""     # SSE2: the mandatory prefix (66, F2), before REX
    suffix: bytes = b""     # cmpeqsd and the like: the predicate, an immediate byte


def F(kinds: str, how: How, opcode: str, w: bool = False, digit: int = 0, imm: int = 0, near: str = "",
      prefix: str = "", suffix: str = "") -> Form:
    """A ``Form``, written compactly: the kinds comma-separated, the bytes in hex."""
    return Form(tuple(kinds.split(",")) if kinds else (), how, bytes.fromhex(opcode), w, digit, imm,
                bytes.fromhex(near), bytes.fromhex(prefix), bytes.fromhex(suffix))


FORMS: dict[str, list[Form]] = {}

# add, or, and, sub, xor, cmp: opcode 8*digit + (0 r/m8,r8 ; 1 r/m,r ; 2 r8,r/m8 ; 3 r,r/m ; 4 al,imm8 ; 5 eax,imm32)
for _name, _d in (("add", 0), ("or", 1), ("and", 4), ("sub", 5), ("xor", 6), ("cmp", 7)):
    FORMS[_name] = [
        F("rm64,i8", "M", "83", True, _d, 1), F("rax,i32", "I", f"{8 * _d + 5:02x}", True, imm=4),
        F("rm64,i32", "M", "81", True, _d, 4),
        F("rm32,d8", "M", "83", False, _d, 1), F("eax,u32", "I", f"{8 * _d + 5:02x}", imm=4),
        F("rm32,u32", "M", "81", False, _d, 4),
        F("al,u8", "I", f"{8 * _d + 4:02x}", imm=1), F("rm8,u8", "M", "80", False, _d, 1),
        F("rm64,r64", "MR", f"{8 * _d + 1:02x}", True), F("r64,rm64", "RM", f"{8 * _d + 3:02x}", True),
        F("rm32,r32", "MR", f"{8 * _d + 1:02x}"), F("r32,rm32", "RM", f"{8 * _d + 3:02x}"),
        F("rm8,r8", "MR", f"{8 * _d:02x}"), F("r8,rm8", "RM", f"{8 * _d + 2:02x}"),
    ]
FORMS["mov"] = [
    F("rm64,r64", "MR", "89", True), F("r64,rm64", "RM", "8b", True),
    F("rm32,r32", "MR", "89"), F("r32,rm32", "RM", "8b"),
    F("rm8,r8", "MR", "88"), F("r8,rm8", "RM", "8a"),
    F("r32,u32", "O", "b8", imm=4), F("rm64,i32", "M", "c7", True, 0, 4), F("r64,i64", "O", "b8", True, imm=8),
    F("rm32,u32", "M", "c7", False, 0, 4), F("r8,u8", "O", "b0", imm=1), F("rm8,u8", "M", "c6", False, 0, 1),
]
FORMS["movabs"] = [F("r64,i64", "O", "b8", True, imm=8)]
FORMS["movzx"] = [F("r32,rm8", "RM", "0fb6"), F("r64,rm8", "RM", "0fb6", True)]
FORMS["lea"] = [F("r64,m", "RM", "8d", True)]
FORMS["test"] = [
    F("rax,i32", "I", "a9", True, imm=4), F("rm64,i32", "M", "f7", True, 0, 4),
    F("eax,u32", "I", "a9", imm=4), F("rm32,u32", "M", "f7", False, 0, 4),
    F("rm64,r64", "MR", "85", True), F("rm32,r32", "MR", "85"), F("rm8,r8", "MR", "84"),
]
for _name, _d in (("inc", 0), ("dec", 1)):
    FORMS[_name] = [F("rm64", "M", "ff", True, _d), F("rm32", "M", "ff", False, _d), F("rm8", "M", "fe", False, _d)]
for _name, _d in (("not", 2), ("neg", 3), ("mul", 4), ("div", 6), ("idiv", 7)):
    FORMS[_name] = [F("rm64", "M", "f7", True, _d), F("rm32", "M", "f7", False, _d)]
FORMS["imul"] = [
    F("rm64", "M", "f7", True, 5), F("r64,rm64", "RM", "0faf", True),
    F("r64,rm64,i8", "RMI", "6b", True, imm=1), F("r64,rm64,i32", "RMI", "69", True, imm=4),
]
for _name, _d in (("rol", 0), ("ror", 1), ("shl", 4), ("sal", 4), ("shr", 5), ("sar", 7)):
    _c = "u8" if _name in ("rol", "ror") else "c8"
    FORMS[_name] = [
        F("rm64,one", "M", "d1", True, _d), F(f"rm64,{_c}", "M", "c1", True, _d, 1), F("rm64,cl", "M", "d3", True, _d),
        F("rm32,one", "M", "d1", False, _d), F(f"rm32,{_c}", "M", "c1", False, _d, 1), F("rm32,cl", "M", "d3", False, _d),
    ]
FORMS["push"] = [F("r64", "O", "50")]
FORMS["pop"] = [F("r64", "O", "58")]
for _cc, _n in CC.items():
    FORMS["set" + _cc] = [F("rm8u", "M", f"0f{0x90 + _n:02x}")]
    FORMS["j" + _cc] = [F("rel", "J", f"{0x70 + _n:02x}", near=f"0f{0x80 + _n:02x}")]
FORMS["jmp"] = [F("rel", "J", "eb", near="e9"), F("rm64u", "M", "ff", False, 4)]
FORMS["call"] = [F("rel", "C", "e8"), F("rm64u", "M", "ff", False, 2)]
FORMS["ret"] = [F("", "Z", "c3"), F("u16", "I", "c2", imm=2)]
for _name, _op in (("cqo", "4899"), ("cdq", "99"), ("syscall", "0f05"), ("nop", "90"),
                    ("leave", "c9"), ("ud2", "0f0b"), ("hlt", "f4")):
    FORMS[_name] = [F("", "Z", _op)]
# SSE2 scalar doubles (doc/23-real.md): xmm, xmm/m64 (RM), with a mandatory prefix
for _name, _op in (("addsd", "0f58"), ("subsd", "0f5c"), ("mulsd", "0f59"), ("divsd", "0f5e"),
                   ("sqrtsd", "0f51")):
    FORMS[_name] = [F("x,xm64", "RM", _op, prefix="f2")]
for _name, _pred in (("cmpeqsd", "00"), ("cmpltsd", "01"), ("cmplesd", "02")):
    FORMS[_name] = [F("x,xm64", "RM", "0fc2", prefix="f2", suffix=_pred)]
for _name, _op in (("xorpd", "0f57"), ("andpd", "0f54")):
    FORMS[_name] = [F("x,xm128", "RM", _op, prefix="66")]
FORMS["movapd"] = [F("x,xm128", "RM", "0f28", prefix="66")]
FORMS["movsd"] = [F("x,xm64", "RM", "0f10", prefix="f2"), F("xm64,x", "MR", "0f11", prefix="f2")]
FORMS["movq"] = [F("r64,x", "MR", "0f7e", True, prefix="66"), F("x,r64", "RM", "0f6e", True, prefix="66")]
FORMS["cvtsi2sd"] = [F("x,rm64", "RM", "0f2a", True, prefix="f2")]
FORMS["cvttsd2si"] = [F("r64,xm64", "RM", "0f2c", True, prefix="f2")]


def matches(kind: str, o: Operand) -> bool:
    """Whether operand ``o`` is of operand kind ``kind`` (the list above ``Form``)."""
    match kind:
        case "r64" | "r32" | "r8":
            return isinstance(o, Reg) and o.width == int(kind[1:])
        case "rm64" | "rm32" | "rm8" | "rm64u" | "rm8u":       # no stated width: see ``sized``
            w = int(kind[2:].rstrip("u"))
            return isinstance(o, Reg) and o.width == w or isinstance(o, Mem) and o.width in (None, w)
        case "x":
            return isinstance(o, Reg) and o.width == 128
        case "xm64" | "xm128":
            return isinstance(o, Reg) and o.width == 128 or isinstance(o, Mem) and o.width in (None, int(kind[2:]))
        case "m":
            return isinstance(o, Mem)
        case "rax" | "eax" | "al" | "cl":
            return isinstance(o, Reg) and (o.num, o.width) == REGS[kind]
        case "i8" | "i32":                      # a 64-bit value, as 2**64 - 1 is -1
            return isinstance(o, Imm) and -(1 << 63) <= o.value < 1 << 64 and fits(sext(o.value, 64), int(kind[1:]))
        case "d8":                              # a 32-bit value that is a sign-extended 8-bit one
            return isinstance(o, Imm) and -(1 << 31) <= o.value < 1 << 32 and fits(sext(o.value, 32), 8)
        case "u8" | "u16" | "u32":
            n = int(kind[1:])
            return isinstance(o, Imm) and -(1 << (n - 1)) <= o.value < 1 << n
        case "c8":
            return isinstance(o, Imm) and 0 <= o.value < 1 << 8
        case "i64":
            return isinstance(o, Imm) and -(1 << 63) <= o.value < 1 << 64
        case "one":
            return isinstance(o, Imm) and o.value == 1
        case "rel":
            return isinstance(o, Sym)
    raise AssertionError(kind)


# the kinds of immediates (``one`` aside: 1 fits every one of them)
IMMEDIATES = frozenset({"i8", "i32", "d8", "u8", "u16", "u32", "c8", "i64"})


def sized(f: Form, ops: tuple[Operand, ...]) -> bool:
    """Whether every memory operand of no stated width that ``f`` takes as rm64
    (rm32, rm8) gets its width from an r64 (r32, r8) operand, as in
    ``mov [rax], rbx``; in ``inc [rax]``, ``mov [rax], 1``, ``movzx eax, [rax]``
    or ``shl [rax], cl`` nothing does, and GNU as calls the size ambiguous."""
    return all(not (isinstance(o, Mem) and o.width is None and k in ("rm64", "rm32", "rm8"))
               or "r" + k[2:] in f.kinds for k, o in zip(f.kinds, ops))


@dataclass(slots=True)
class Insn:
    """One instruction, its operands parsed and its form chosen."""
    op: str
    form: Form
    ops: tuple[Operand, ...]

    @property
    def target(self) -> str | None:
        """A relaxable jump's label: the assembler chooses rel8 or rel32."""
        return self.ops[0].name if self.form.how == "J" and isinstance(self.ops[0], Sym) else None

    def size(self, long: bool) -> int:
        """Its size in bytes (a relaxable jump: short or long)."""
        f = self.form
        if f.how == "J":
            return 1 + len(f.near) + 3 if long else 2
        return len(self.encode(long).data)

    def encode(self, long: bool) -> Code:
        """Its bytes, by its form's ``how``."""
        f, o = self.form, self.ops
        imm = f.suffix
        if f.imm:
            v = o[-1]
            assert isinstance(v, Imm)
            imm = le(v.value, f.imm)
        regs = tuple(x for x in o if isinstance(x, Reg))
        match f.how:
            case "MR":
                assert isinstance(o[1], Reg) and isinstance(o[0], (Reg, Mem))
                return instruction(f.opcode, f.w, o[1].num, o[0], imm, regs, prefix=f.prefix)
            case "RM" | "RMI":
                assert isinstance(o[0], Reg) and isinstance(o[1], (Reg, Mem))
                return instruction(f.opcode, f.w, o[0].num, o[1], imm, regs, prefix=f.prefix)
            case "M":
                assert isinstance(o[0], (Reg, Mem))
                return instruction(f.opcode, f.w, f.digit, o[0], imm, regs)
            case "O":
                assert isinstance(o[0], Reg)
                return instruction(f.opcode, f.w, 0, None, imm, regs, opreg=o[0].num)
            case "I":
                return instruction(f.opcode, f.w, 0, None, imm)
            case "Z":
                return Code(f.opcode, [])
            case "J":
                assert isinstance(o[0], Sym)
                if long:
                    return Code(f.near + bytes(4), [Fixup(len(f.near), RelocKind.PC32, o[0].name, -4)])
                return Code(f.opcode + bytes(1), [Fixup(1, RelocKind.PC8, o[0].name, -1)])
            case "C":
                assert isinstance(o[0], Sym)
                return Code(f.opcode + bytes(4), [Fixup(1, RelocKind.PC32, o[0].name, -4)])
        raise AssertionError(f.how)


def parse(op: str, args: list[str]) -> Insn:
    """An instruction's operands, and the first form in ``FORMS`` that takes them."""
    if op not in FORMS:
        raise ValueError(f"unknown instruction {op}")
    ops = tuple(operand(a) for a in args)
    forms = [f for f in FORMS[op] if len(f.kinds) == len(ops)]

    def takes(f: Form, any_imm: bool = False) -> bool:
        return all(matches(k, x) or any_imm and k in IMMEDIATES and isinstance(x, Imm) for k, x in zip(f.kinds, ops))
    for f in forms:
        if takes(f) and sized(f, ops):
            ins = Insn(op, f, ops)
            ins.encode(False)           # a displacement out of range: an error of this line, now
            return ins
    if any(takes(f) for f in forms):
        raise ValueError(f"ambiguous operand size for {op}: give the memory operand a size (byte ptr, dword ptr, "
                         "qword ptr)")
    if any(takes(f, True) for f in forms):
        v = next(x.value for x in ops if isinstance(x, Imm))
        raise ValueError(f"immediate {v} out of range for {op}")
    raise ValueError("no form of the instruction takes these operands")


# The relocations x64.py's instructions make, which ``patch`` fills in.
RELOCATIONS = frozenset({RelocKind.PC8, RelocKind.PC32})


def patch(buf: bytearray, at: int, kind: RelocKind, value: int) -> None:
    """Fill in a PC8 or PC32 field (value = target + addend - place)."""
    if kind == RelocKind.PC8:
        if not fits(value, 8):
            raise ValueError(f"jump offset {value} does not fit in 8 bits")
        buf[at] = value & 0xFF
    elif kind == RelocKind.PC32:
        if not fits(value, 32):
            raise ValueError(f"offset {value} does not fit in 32 bits")
        buf[at:at + 4] = le(value, 4)
    else:
        raise ValueError(f"unknown relocation {kind}")
