"""x86-64 (Linux): registers, instruction selection, frames. Intel syntax
(``.intel_syntax noprefix``): destination first, as in every other target's
templates, and no ``%`` or ``$`` to confuse with Sable's own ``%t``.

Registers. Temp n is the register numbered n-1 by the hardware (rax=1,
rcx=2, rdx=3, rbx=4, rsp=5, rbp=6, rsi=7, rdi=8, r8..r15=9..16); temp 0 is
not a register, so that no colour is 0 (the Lean checker wants 1..31).

The convention is System V's, adjusted to Sable:

* arguments in rdi, rsi, rdx, rcx, r8, r9, and then r10, r11: the two
  remaining caller-saved registers that are not rax keep eight arguments in
  registers, so calls look the same as on the other targets; the ninth and
  later go on the stack as there (``common``): at [rsp], [rsp+8], ... before
  the call, which the callee finds at [rbp], [rbp+8], ...;
* the result in rax;
* the static link in rax too: it is caller-saved, never an argument, and
  free at the moment of a call (the result comes back in it only after).
  System V would use r10, but r10 is the seventh argument here;
* rax and the eight argument registers are the caller-saved registers (all
  that System V has), rbx and r12..r15 callee-saved, rbp the frame pointer.

That is 14 colours, K = 9..14 (the eight arguments and rax are always colours).

x86 is two-address: ``d = a op b`` is selected as ``mov t, a ; op t, b ;
mov d, t``, where the ``op`` both reads and writes ``t`` (``dst=[t]``,
``src=[t, b]``), and coalescing removes the moves. ``t`` is ``d`` itself
unless ``d`` is ``b``. Instructions with fixed registers use precoloured
temps, the textbook way: a shift by a register reads ``cl`` (``mov rcx, b``
first); ``idiv`` divides rdx:rax and defines both (``mov rax, a ; cqo ;
idiv b``). ``idiv`` traps on a zero divisor and on INT_MIN / -1, where RV64
gives -1 (or the dividend) and INT_MIN (or 0), so a divisor that is not a
known constant is tested first.
"""

from __future__ import annotations

from .. import quad as Q
from ..assem import Instr, LabelI, MoveI, Oper
from ..quad import Imm, Op, Operand
from . import Target, Tuning, host_runs
from .common import BaseSelector, globl_line, needs_frame

HW = ["rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi"] + [f"r{n}" for n in range(8, 16)]
REGS = ["-"] + HW + [f"-{n}" for n in range(17, 32)]
BYTE = ["-", "al", "cl", "dl", "bl", "spl", "bpl", "sil", "dil"] + [f"r{n}b" for n in range(8, 16)] \
    + [f"-{n}" for n in range(17, 32)]
DWORD = ["-", "eax", "ecx", "edx", "ebx", "esp", "ebp", "esi", "edi"] + [f"r{n}d" for n in range(8, 16)] \
    + [f"-{n}" for n in range(17, 32)]
NUM = {n: i for i, n in enumerate(REGS)}
RAX, RCX, RDX, RBX, RSP, RBP = (NUM[n] for n in ("rax", "rcx", "rdx", "rbx", "rsp", "rbp"))

CC = {Op.EQ: "e", Op.NE: "ne", Op.LT: "l", Op.GE: "ge", Op.LE: "le", Op.GT: "g",
      Op.LTU: "b", Op.GEU: "ae", Op.LEU: "be", Op.GTU: "a"}
ALU = {Op.ADD: "add", Op.SUB: "sub", Op.MUL: "imul", Op.AND: "and", Op.OR: "or", Op.XOR: "xor",
       Op.SHL: "shl", Op.SHR: "shr", Op.SAR: "sar"}
SHIFTS = (Op.SHL, Op.SHR, Op.SAR)

# A divisor in a register, after mov rax, a ; cqo. Every path reads `s2 before
# it writes rax or rdx, so `s2 may share a register with neither.
DIV = """cmp `s2, -1
    je 1f
    test `s2, `s2
    je 2f
    idiv `s2
    jmp 3f
1:  neg rax
    jmp 3f
2:  mov rax, -1
3:"""
REM = """cmp `s2, -1
    je 1f
    test `s2, `s2
    je 2f
    idiv `s2
    jmp 3f
1:  xor edx, edx
    jmp 3f
2:  mov rdx, rax
3:"""


def fits32(v: int) -> bool:
    return -(1 << 31) <= v < 1 << 31


def disp(o: int) -> str:
    return "" if o == 0 else f"{o:+d}"


class Selector(BaseSelector):
    def li(self, d: int, v: int) -> None:
        if v == 0:
            self.op("xor `d0.d, `d0.d", [d], [])
        elif fits32(v):
            self.op(f"mov `d0, {v}", [d], [])
        elif 0 <= v < 1 << 32:
            self.op(f"mov `d0.d, {v}", [d], [])     # writing the low half clears the high half
        else:
            self.op(f"movabs `d0, {v}", [d], [])

    def store_arg(self, off: int, a: Operand) -> None:
        self.quad(Q.Store(RSP, off, a, 8))

    def call_asm(self, fn: str) -> str:
        return f"call {fn}"

    def jump_asm(self, label: str) -> str:
        return f"jmp {label}"

    def quad(self, q: Q.Quad) -> None:
        match q:
            case Q.Bin(dst=d, op=op, a=a, b=b):
                self.binop(d, op, a, b)
            case Q.Copy(dst=d, src=s):
                self.to(d, s)
            case Q.Load(dst=d, base=b, off=o, width=w):
                ins = "movzx `d0.d, byte ptr" if w == 1 else "mov `d0, qword ptr"
                if fits32(o):
                    self.op(f"{ins} [`s0{disp(o)}]", [d], [b])
                else:
                    self.op(f"{ins} [`s0 + `s1]", [d], [b, self.reg(Imm(o))])
            case Q.Store(base=b, off=o, src=s, width=w):
                size = "byte" if w == 1 else "qword"
                if not fits32(o):
                    t = self.tmp()
                    self.li(t, o)
                    self.op("add `d0, `s1", [t], [t, b])
                    b, o = t, 0
                if isinstance(s, Imm) and (w == 1 or fits32(s.value)):
                    v = s.value & 0xFF if w == 1 else s.value
                    self.op(f"mov {size} ptr [`s0{disp(o)}], {v}", [], [b])
                else:
                    r = "`s0.b" if w == 1 else "`s0"
                    self.op(f"mov {size} ptr [`s1{disp(o)}], {r}", [], [self.reg(s), b])
            case Q.FrameAddr(dst=d, slot=s, base=b):
                base = RBP if b is None else b
                if s is None:
                    self.op("lea `d0, [`s0]", [d], [base])
                else:
                    self.op("lea `d0, [`s0{off}]", [d], [base], slot=s)
            case Q.Addr(dst=d, sym=n):
                self.op(f"lea `d0, [rip + {n}]", [d], [])
            case Q.Call(dst=d, fn=fn, args=args, link=lk):
                self.call(d, fn, list(args), lk)
            case Q.Check(code=c, rel=r, a=a, b=b):
                text, src, r = self.cmp(r, a, b)
                self.op(f"{text}\n    j{CC[Q.NEGATE[r]]} __rt_error{c}", [], src)
            case Q.Phi():
                raise AssertionError("φ reached instruction selection")

    def cmp(self, r: Op, a: Operand, b: Operand) -> tuple[str, list[int], Op]:
        if isinstance(a, Imm) and not isinstance(b, Imm):
            r, a, b = Q.SWAP[r], b, a
        ra = self.reg(a)
        if isinstance(b, Imm) and fits32(b.value):
            return f"cmp `s0, {b.value}", [ra], r
        return "cmp `s0, `s1", [ra, self.reg(b)], r

    def branch(self, r: Op, a: Operand, b: Operand, target: str, jumps: list[str]) -> None:
        text, src, r = self.cmp(r, a, b)
        self.op(f"{text}\n    j{CC[r]} {target}", [], src, jumps)

    def binop(self, d: int, op: Op, a: Operand, b: Operand) -> None:
        if isinstance(a, Imm) and isinstance(b, int) and op in (Op.ADD, Op.AND, Op.OR, Op.XOR, Op.MUL, Op.EQ, Op.NE):
            a, b = b, a
        if op in Q.RELS:
            text, src, r = self.cmp(op, a, b)
            # setcc writes only the low byte; movzx clears the rest. The cmp comes
            # first, so `d0 may share a register with a source.
            self.op(f"{text}\n    set{CC[r]} `d0.b\n    movzx `d0.d, `d0.b", [d], src)
            return
        if op in (Op.DIV, Op.REM):
            self.divide(d, op, a, b)
            return
        if op == Op.MUL and isinstance(b, Imm) and fits32(b.value):
            self.op(f"imul `d0, `s0, {b.value}", [d], [self.reg(a)])     # three operands
            return
        t = self.tmp() if b == d else d          # mov t, a must not overwrite b
        if op in SHIFTS:
            if isinstance(b, Imm):
                self.to(t, a)
                self.op(f"{ALU[op]} `d0, {b.value & 63}", [t], [t])
            else:
                self.to(t, a)
                self.mv(RCX, b)
                self.op(f"{ALU[op]} `d0, cl", [t], [t, RCX])
        elif isinstance(b, Imm) and fits32(b.value):
            self.to(t, a)
            self.op(f"{ALU[op]} `d0, {b.value}", [t], [t])
        else:
            rb = self.reg(b)
            self.to(t, a)
            self.op(f"{ALU[op]} `d0, `s1", [t], [t, rb])
        self.mv(d, t)

    def divide(self, d: int, op: Op, a: Operand, b: Operand) -> None:
        out = RAX if op == Op.DIV else RDX
        if isinstance(b, Imm) and b.value == 0:            # RV64: x div 0 = -1, x rem 0 = x
            if op == Op.DIV:
                self.li(d, -1)
            else:
                self.to(d, a)
            return
        if isinstance(b, Imm) and b.value == -1:           # no idiv: INT_MIN / -1 traps
            if op == Op.DIV:
                self.to(d, a)
                self.op("neg `d0", [d], [d])
            else:
                self.li(d, 0)
            return
        if isinstance(b, Imm) and self.tune is not None and b.value != -(1 << 63) \
                and abs(b.value) & (abs(b.value) - 1) != 0:
            self.reciprocal(d, op, a, b.value)
            return
        if isinstance(b, Imm):
            rb = self.reg(b)
            self.to(RAX, a)
            self.op("cqo", [RDX], [RAX])
            self.op("idiv `s2", [RAX, RDX], [RAX, RDX, rb])
        else:
            self.to(RAX, a)
            self.op("cqo", [RDX], [RAX])
            self.op(DIV if op == Op.DIV else REM, [RAX, RDX], [RAX, RDX, b])
        self.mv(d, out)


    def reciprocal(self, d: int, op: Op, a: Operand, c: int) -> None:
        """-O: x div c and x mod c by a multiplication by the reciprocal of c
        (opt/arith.py ``magic``, doc/21-backopt.md §11): ``mov rax, M ; imul x``
        leaves the high half of x * M in rdx, which a correction and two shifts
        turn into the quotient; the remainder is x - q * c."""
        from ..opt.arith import magic
        m, sh, corr = magic(c)
        x = self.reg(a)
        self.li(RAX, m)
        self.op("imul `s1", [RAX, RDX], [RAX, x])          # rdx:rax = rax * x
        q = self.tmp()
        self.mv(q, RDX)
        if corr:
            self.op(f"{'add' if corr > 0 else 'sub'} `d0, `s1", [q], [q, x])
        if sh:
            self.op(f"sar `d0, {sh}", [q], [q])
        t = self.tmp()
        self.mv(t, q)
        self.op("shr `d0, 63", [t], [t])
        self.op("add `d0, `s1", [q], [q, t])
        if op == Op.DIV:
            self.mv(d, q)
            return
        p = self.tmp()
        if fits32(c):
            self.op(f"imul `d0, `s0, {c}", [p], [q])
        else:
            self.li(p, c)
            self.op("imul `d0, `s1", [p], [p, q])
        r = self.tmp()
        self.mv(r, x)
        self.op("sub `d0, `s1", [r], [r, p])
        self.mv(d, r)


class X86_64(Target):
    name = "x86_64"
    regs = REGS
    wide = {"b": BYTE, "d": DWORD}
    zero = None
    fp = RBP
    args = [NUM[n] for n in ("rdi", "rsi", "rdx", "rcx", "r8", "r9", "r10", "r11")]
    ret = RAX
    link = RAX
    temps = [RAX]
    callee = [NUM[n] for n in ("rbx", "r12", "r13", "r14", "r15")]
    k_reason = "the eight argument registers and rax are needed for every call, and there are 14 in all"
    # Callee-saved: the naive allocator saves them itself (naive.py), since
    # every caller-saved register may hold an argument, rax or rdx at the moment
    # it would need one.
    naive_scratch = [RBX, NUM["r12"], NUM["r13"]]
    move_asm = "mov `d0, `s0"
    # `xor r32, r32` (a zero) writes the flags, and rematerialisation puts it
    # between two selected instructions: safe because every flags reader (jcc,
    # setcc) is in the same Oper as its cmp or test (test_targets.py
    # test_x86_flags_consumers_carry_their_compare). A selection that splits them
    # must drop "xor" here (or rebuild a zero as mov r, 0).
    remat_ops = frozenset({"mov", "xor", "movabs", "lea"})
    frame_ops = frozenset({"lea"})
    prelude = ["    .intel_syntax noprefix", "    .text"]

    def select(self, f: Q.Function, callee_saved: list[int], long_branches: bool = False,
               tune: Tuning | None = None) -> list[Instr]:
        return Selector(self, f, callee_saved, tune).run()

    def spill_load(self, r: int, slot: int) -> Oper:
        return Oper("mov `d0, qword ptr [`s0{off}]", [r], [RBP], slot=slot)

    def spill_store(self, r: int, slot: int) -> Oper:
        return Oper("mov qword ptr [`s1{off}], `s0", [], [r, RBP], slot=slot)

    def emit_function(self, f: Q.Function, code: list[Instr], colour: dict[int, int],
                      offsets: dict[int, int], globl: bool = False, light: bool = False) -> list[str]:
        """The frame has RISC-V's shape: rbp is the stack pointer at entry plus 8
        (call pushed the return address), so the return address is at fp-8,
        the caller's rbp at fp-16 and the slots below; fp and sp stay 16-byte
        aligned."""
        from ..quadinterp import frame_layout
        _, size = frame_layout(f)
        framed = needs_frame(f, code, RBP, "call ")
        from ..cfg import frame_label
        wrap = frame_label(f)
        start = wrap if any(isinstance(i, LabelI) and i.label == wrap for i in code) else f.name
        inside = False
        out = [globl_line(f, globl), "    .p2align 4"]
        for i in code:
            if isinstance(i, LabelI):
                out.append(f"{i.label}:")
                inside = inside or i.label == start
                if i.label == start and framed:
                    out += ["    push rbp", "    lea rbp, [rsp+16]"]
                    if size > 16:
                        out.append(f"    sub rsp, {size - 16}")
                continue
            if isinstance(i, MoveI):
                if colour.get(i.dst, i.dst) == colour.get(i.src, i.src):
                    continue
                out.append(self.format_instr(i, colour))
                continue
            if i.asm == "ret":
                if framed and inside:
                    out += ["    lea rsp, [rbp-16]", "    pop rbp"]
                out.append("    ret")
                continue
            text = i.asm
            if i.slot is not None:
                text = text.replace("{off}", disp(offsets[i.slot]))
            out.append(self.format_instr(Oper(text, i.dst, i.src), colour))
        return out

    def tools(self) -> tuple[str, str, list[str]]:
        if host_runs("x86_64", "") == []:
            return "as", "ld", []
        return "x86_64-linux-gnu-as", "x86_64-linux-gnu-ld", ["qemu-x86_64"]
