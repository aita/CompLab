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

Reals (doc/23-real.md) are in xmm0..xmm15, temps 32..47, with SSE2's scalar
double instructions: arguments and the result in xmm0..xmm7 as in System V,
and all sixteen caller-saved (System V has no callee-saved xmm register).
They are two-address too (``movapd t, a ; addsd t, b``). A compare is
``cmpeqsd``/``cmpltsd``/``cmplesd``, which give all ones or all zeros and
false for unordered operands, moved across and masked to 0 or 1: no flags,
so no parity test for a NaN. A real constant is read from the literal pool;
so are the masks of ``xorpd`` (negation) and ``andpd`` (absolute value).

The book's chapter is doc/18-targets.md §3. Entry points: ``X86_64`` and
its ``Selector``.
"""

from __future__ import annotations

from collections import Counter
from collections.abc import Callable

from .. import quad as Q
from ..assem import Instr, LabelI, MoveI, Oper
from ..quad import Imm, Op, Operand
from . import Target, Tuning, host_runs
from .common import BaseSelector, globl_line, literal, needs_frame, truth_temps, use_counts

HW = ["rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi"] + [f"r{n}" for n in range(8, 16)]
REGS = ["-"] + HW + [f"-{n}" for n in range(17, 32)]
BYTE = ["-", "al", "cl", "dl", "bl", "spl", "bpl", "sil", "dil"] + [f"r{n}b" for n in range(8, 16)] \
    + [f"-{n}" for n in range(17, 32)]
DWORD = ["-", "eax", "ecx", "edx", "ebx", "esp", "ebp", "esi", "edi"] + [f"r{n}d" for n in range(8, 16)] \
    + [f"-{n}" for n in range(17, 32)]
NUM = {n: i for i, n in enumerate(REGS)}
RAX, RCX, RDX, RBX, RSP, RBP = (NUM[n] for n in ("rax", "rcx", "rdx", "rbx", "rsp", "rbp"))

# The condition codes of the comparisons, and the mnemonics of the operators.
CC = {Op.EQ: "e", Op.NE: "ne", Op.LT: "l", Op.GE: "ge", Op.LE: "le", Op.GT: "g",
      Op.LTU: "b", Op.GEU: "ae", Op.LEU: "be", Op.GTU: "a"}
ALU = {Op.ADD: "add", Op.SUB: "sub", Op.MUL: "imul", Op.AND: "and", Op.OR: "or", Op.XOR: "xor",
       Op.SHL: "shl", Op.SHR: "shr", Op.SAR: "sar"}
SHIFTS = (Op.SHL, Op.SHR, Op.SAR)
XMM = [f"xmm{n}" for n in range(16)] + [f"-x{n}" for n in range(16, 32)]
FALU = {Op.FADD: "addsd", Op.FSUB: "subsd", Op.FMUL: "mulsd", Op.FDIV: "divsd"}
FCMP = {Op.FEQ: "cmpeqsd", Op.FLT: "cmpltsd", Op.FLE: "cmplesd"}
SIGN = 0x8000000000000000       # a double's sign bit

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
    """Whether ``v`` fits a sign-extended 32-bit immediate or displacement."""
    return -(1 << 31) <= v < 1 << 31


def disp(o: int) -> str:
    """A displacement as it follows a register in an address: "", "+8" or "-16"."""
    return "" if o == 0 else f"{o:+d}"


class Selector(BaseSelector):
    """x86-64's instruction selection (see the module docstring)."""

    def __init__(self, t: Target, f: Q.Function, callee_saved: list[int], tune: Tuning | None = None,
                 fsig: dict[str, Q.FSig] | None = None) -> None:
        super().__init__(t, f, callee_saved, tune, fsig)
        self.truths = truth_temps(f)
        self.counts = use_counts(f)
        self.folded: dict[int, tuple[int, int]] = {}       # a real load's dst -> its base and offset

    def start_block(self, blk: Q.Block) -> None:
        """Find the real loads of ``blk`` that its SSE2 arithmetic or comparisons
        read as their memory operand (``foldable``)."""
        self.folded = foldable(blk, self.counts, self.isf)

    def operand(self, b: Operand) -> tuple[str, list[int]]:
        """The second operand of an SSE2 instruction, as `s1 and what follows
        it: a register, a constant in the literal pool, or a folded load."""
        if self.pooled(b):
            assert isinstance(b, Imm)
            return f"qword ptr [rip + {literal(b.value)}]", []
        if isinstance(b, int) and b in self.folded:
            base, o = self.folded[b]
            return f"qword ptr [`s1{disp(o)}]", [base]
        return "`s1", [self.freg(b)]

    def pooled(self, o: Operand) -> bool:
        """Is o a real constant that an SSE2 instruction reads from the literal
        pool as its memory operand: not 0.0 (``xorpd``), and not one that -O
        builds in a register before the loop (``hoist_to``)?"""
        return isinstance(o, Imm) and o.value != 0 and self.hoist_to(o.value, self.fconsts) is None

    def li(self, d: int, v: int) -> None:
        """d := v in the shortest form: xor for 0, mov of 32 bits, movabs."""
        if v == 0:
            self.op("xor `d0.d, `d0.d", [d], [])
        elif fits32(v):
            self.op(f"mov `d0, {v}", [d], [])
        elif 0 <= v < 1 << 32:
            self.op(f"mov `d0.d, {v}", [d], [])     # writing the low half clears the high half
        else:
            self.op(f"movabs `d0, {v}", [d], [])

    def store_arg(self, off: int, a: Operand) -> None:
        """An argument into the outgoing area: rsp is a temp here, so an ordinary store."""
        self.quad(Q.Store(RSP, off, a, 8))

    def call_asm(self, fn: str) -> str:
        """``call``."""
        return f"call {fn}"

    def jump_asm(self, label: str) -> str:
        """``jmp``."""
        return f"jmp {label}"

    def fconst_asm(self, v: int) -> tuple[str, list[int]]:
        """0.0 by xorpd; any other real from the literal pool."""
        if v == 0:
            return "xorpd `d0, `d0", []
        return f"movsd `d0, qword ptr [rip + {literal(v)}]", []

    def cross(self, to_real: bool) -> str:
        """``movq``, in either direction."""
        return "movq `d0, `s0"

    def fbinop(self, d: int, op: Op, a: Operand, b: Operand) -> None:
        """SSE2's two-address scalar double instructions."""
        match op:
            case Op.FADD | Op.FSUB | Op.FMUL | Op.FDIV:
                if op in (Op.FADD, Op.FMUL) and self.pooled(a) and isinstance(b, int) and b not in self.folded \
                        and not is_nan(a):
                    a, b = b, a         # c + x is x + c, to the bit (doc/23-real.md §6)

                def alu(r: int) -> None:
                    text, src = self.operand(b)
                    t = self.ftmp() if src and src[0] == r else r     # movapd t, a must not overwrite b
                    self.move_to(t, a)
                    self.op(f"{FALU[op]} `d0, {text}", [t], [t, *src])
                    self.mv(r, t)
                self.into(d, True, alu)
            case Op.FEQ | Op.FLT | Op.FLE:
                t = self.ftmp()
                text, src = self.operand(b)
                self.move_to(t, a)
                self.op(f"{FCMP[op]} `d0, {text}", [t], [t, *src])
                # all ones or all zeros; masked to 1 or 0 unless only tested against 0
                mask = "" if d in self.truths else "\n    and `d0, 1"
                self.into(d, False, lambda r: self.op(f"movq `d0, `s0{mask}", [r], [t]))
            case Op.FNEG | Op.FABS:
                mask = literal(SIGN if op == Op.FNEG else SIGN - 1)
                ins = "xorpd" if op == Op.FNEG else "andpd"

                def sign(r: int) -> None:
                    self.move_to(r, a)
                    self.op(f"{ins} `d0, xmmword ptr [rip + {mask}]", [r], [r])
                self.into(d, True, sign)
            case Op.FSQRT:
                self.into(d, True, lambda r: self.op("sqrtsd `d0, `s0", [r], [self.freg(a)]))
            case Op.I2F:
                self.into(d, True, lambda r: self.op("cvtsi2sd `d0, `s0", [r], [self.reg(a)]))
            case Op.F2I:
                self.into(d, False, lambda r: self.op("cvttsd2si `d0, `s0", [r], [self.freg(a)]))

    def fload(self, d: int, b: int, o: int) -> None:
        """movsd from memory, with the offset in a register if it does not fit 32 bits;
        nothing for a load that its one user reads from memory itself."""
        if d in self.folded:
            return
        if fits32(o):
            self.op(f"movsd `d0, qword ptr [`s0{disp(o)}]", [d], [b])
        else:
            self.op("movsd `d0, qword ptr [`s0 + `s1]", [d], [b, self.reg(Imm(o))])

    def fstore(self, s: int, b: int, o: int) -> None:
        """movsd to memory, with the address computed first if the offset does not fit 32 bits."""
        if not fits32(o):
            t = self.tmp()
            self.li(t, o)
            self.op("add `d0, `s1", [t], [t, b])
            b, o = t, 0
        self.op(f"movsd qword ptr [`s1{disp(o)}], `s0", [], [s, b])

    def quad(self, q: Q.Quad) -> None:
        """Select one quad."""
        if self.real_quad(q):
            return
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
        """``cmp a, b``, with an immediate on the right when there is one; the
        relation, swapped if the operands were."""
        if isinstance(a, Imm) and not isinstance(b, Imm):
            r, a, b = Q.SWAP[r], b, a
        ra = self.reg(a)
        if isinstance(b, Imm) and fits32(b.value):
            return f"cmp `s0, {b.value}", [ra], r
        return "cmp `s0, `s1", [ra, self.reg(b)], r

    def branch(self, r: Op, a: Operand, b: Operand, target: str, jumps: list[str]) -> None:
        """cmp and jcc."""
        text, src, r = self.cmp(r, a, b)
        self.op(f"{text}\n    j{CC[r]} {target}", [], src, jumps)

    def binop(self, d: int, op: Op, a: Operand, b: Operand) -> None:
        """d := a op b on integers: mov acc, a ; op acc, b ; mov d, acc."""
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
        acc = self.tmp() if b == d else d        # mov acc, a must not overwrite b
        if op in SHIFTS:
            if isinstance(b, Imm):
                self.to(acc, a)
                self.op(f"{ALU[op]} `d0, {b.value & 63}", [acc], [acc])
            else:
                self.to(acc, a)
                self.mv(RCX, b)
                self.op(f"{ALU[op]} `d0, cl", [acc], [acc, RCX])
        elif isinstance(b, Imm) and fits32(b.value):
            self.to(acc, a)
            self.op(f"{ALU[op]} `d0, {b.value}", [acc], [acc])
        else:
            rb = self.reg(b)
            self.to(acc, a)
            self.op(f"{ALU[op]} `d0, `s1", [acc], [acc, rb])
        self.mv(d, acc)

    def divide(self, d: int, op: Op, a: Operand, b: Operand) -> None:
        """d := a div b or a rem b, with RV64's results where idiv would trap."""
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


def is_nan(o: Operand) -> bool:
    """Is o a constant NaN?"""
    return isinstance(o, Imm) and (o.value >> 52) & 0x7FF == 0x7FF and o.value & ((1 << 52) - 1) != 0


def foldable(blk: Q.Block, counts: Counter[int], isf: Callable[[int], bool]) -> dict[int, tuple[int, int]]:
    """The real loads of blk that an SSE2 instruction later in the block can
    read as its memory operand instead: ``x := load8 [b + o]`` whose x is
    used once in the routine, as the right operand of a real arithmetic or
    comparison quad, with nothing between them that stores, calls, or
    assigns b. The load then happens at that quad, and reads the same.
    Returns each such x with its b and o."""
    out: dict[int, tuple[int, int]] = {}
    pending: dict[int, tuple[int, int]] = {}            # loads not yet used
    for q in blk.body:
        if isinstance(q, Q.Bin) and (q.op in FALU or q.op in FCMP) and isinstance(q.b, int) \
                and q.b in pending and q.a != q.b:
            out[q.b] = pending[q.b]
        if isinstance(q, (Q.Store, Q.Call)):
            pending.clear()
        for t in Q.defs(q):
            pending = {x: p for x, p in pending.items() if p[0] != t and x != t}
        if isinstance(q, Q.Load) and q.width == 8 and isf(q.dst) and counts[q.dst] == 1 \
                and fits32(q.off) and q.base != q.dst:
            pending[q.dst] = (q.base, q.off)
    return out


class X86_64(Target):
    """x86-64, Linux (see the module docstring)."""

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
    remat_ops = frozenset({"mov", "xor", "movabs", "lea", "xorpd"})
    frame_ops = frozenset({"lea"})
    prelude = ["    .intel_syntax noprefix", "    .text"]
    fnames = XMM
    fargs = [32 + i for i in range(8)]
    ftemps = [32 + i for i in range(8, 16)]
    fcallee: list[int] = []
    fmove_asm = "movapd `d0, `s0"
    fnaive_scratch = [32 + 13, 32 + 14, 32 + 15]

    def select(self, f: Q.Function, callee_saved: list[int], long_branches: bool = False,
               tune: Tuning | None = None, fsig: dict[str, Q.FSig] | None = None) -> list[Instr]:
        return Selector(self, f, callee_saved, tune, fsig).run()

    def remat(self, i: Instr, phys: int = 32) -> bool:
        """As every target's, and a real constant read from the literal pool."""
        if isinstance(i, Oper) and not i.src and i.jumps is None and len(i.dst) == 1 and i.dst[0] >= phys \
                and i.asm.startswith("movsd `d0, qword ptr [rip + __sable_real_"):
            return True
        return super().remat(i, phys)

    def spill_load(self, r: int, slot: int, real: bool = False) -> Oper:
        """mov, or movsd for an xmm register, from [rbp + offset]."""
        if real:
            return Oper("movsd `d0, qword ptr [`s0{off}]", [r], [RBP], slot=slot)
        return Oper("mov `d0, qword ptr [`s0{off}]", [r], [RBP], slot=slot)

    def spill_store(self, r: int, slot: int, real: bool = False) -> Oper:
        """mov, or movsd for an xmm register, to [rbp + offset]."""
        if real:
            return Oper("movsd qword ptr [`s1{off}], `s0", [], [r, RBP], slot=slot)
        return Oper("mov qword ptr [`s1{off}], `s0", [], [r, RBP], slot=slot)

    def emit_function(self, f: Q.Function, code: list[Instr], colour: dict[int, int],
                      offsets: dict[int, int], globl: bool = False, light: bool = False) -> list[str]:
        """The frame has RISC-V's shape: rbp is the stack pointer at entry plus 8
        (call pushed the return address), so the return address is at fp-8,
        the caller's rbp at fp-16 and the slots below; fp and sp stay 16-byte
        aligned."""
        from ..cfg import frame_label
        from ..quadinterp import frame_layout
        _, size = frame_layout(f)
        framed = needs_frame(f, code, RBP, "call ")
        wrap = frame_label(f)
        start = wrap if any(isinstance(i, LabelI) and i.label == wrap for i in code) else f.name
        inside = False                  # past the label where the frame is set up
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
                out.append(self.format_instr(i, colour, f.phys))
                continue
            if i.asm == "ret":
                if framed and inside:
                    out += ["    lea rsp, [rbp-16]", "    pop rbp"]
                out.append("    ret")
                continue
            text = i.asm
            if i.slot is not None:
                text = text.replace("{off}", disp(offsets[i.slot]))
            out.append(self.format_instr(Oper(text, i.dst, i.src), colour, f.phys))
        return out

    def tools(self) -> tuple[str, str, list[str]]:
        """The host's as and ld on an x86-64 host; elsewhere GNU's cross tools and qemu."""
        if host_runs("x86_64", "") == []:
            return "as", "ld", []
        return "x86_64-linux-gnu-as", "x86_64-linux-gnu-ld", ["qemu-x86_64"]
