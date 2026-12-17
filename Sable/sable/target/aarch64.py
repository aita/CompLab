"""AArch64 (ARMv8-A, Linux): registers, instruction selection, frames.

Registers. Temp 0 is ``xzr`` and temp n is x(n-1), for n = 1..31, so that 0
is the zero register as on RISC-V and is never a colour (the Lean checker
wants colours in 1..31). ``sp`` is not a temp: only the emitter writes it.

The convention is AAPCS64's, simplified the way RISC-V's is:

* arguments in x0..x7, the result in x0; the ninth and later on the stack,
  at [sp], [sp, #8], ... before the call and [x29], [x29, #8], ... in the
  callee (``common``);
* the static link in x18. GCC passes a nested function's static chain in
  x18 too. On Linux x18 is an ordinary caller-saved register (it is the
  "platform register" only on Darwin and Windows), so, like t2 on RISC-V,
  it is also a colour; it is the last of the temps, so that it is rarely
  live when a nested routine is called;
* x8..x15 and x18 are caller-saved temps, x19..x28 callee-saved;
* x16 and x17 (IP0 and IP1, which a linker veneer may overwrite) are never
  colours: the emitter builds large frame offsets in x16;
* x29 is the frame pointer, x30 the link register, sp 16-byte aligned.

That gives 27 colours (9 temps, 8 arguments, 10 callee-saved), K = 9..27.

Reals (doc/23-real.md) are in d0..d31, temps 32..63, as AAPCS64 has them:
arguments and the result in d0..d7, d8..d15 callee-saved (their low 64 bits,
all that a double uses), d16..d31 caller-saved temps: 32 colours. A real
constant is read from the literal pool (``adrp`` and ``ldr`` through x16);
``fcmp`` and ``cset`` compare, with the conditions that are false when the
operands are unordered (eq, mi, ls).

Instruction selection is RISC-V's, with AArch64's immediates:

* ``add``/``sub``/``cmp`` take 12 bits unsigned (``sub``/``cmn`` for negative
  ones); ``and``/``orr``/``eor`` take a *bitmask* immediate (a rotated run of
  ones, repeated); anything else is built with ``mov`` or ``movz``/``movn``
  and ``movk``, 16 bits at a time;
* loads and stores take a scaled unsigned offset (``ldr x, [b, #8k]``) or an
  unscaled signed 9-bit one (``ldur``); otherwise the offset goes into a
  register, and AArch64, unlike RISC-V, has the [base, index] form;
* a compare is ``cmp`` and ``cset``, a branch ``cmp`` and ``b.cond``, fused in
  one ``Oper`` as on RISC-V;
* ``sdiv`` gives 0 for a division by zero, where RV64 gives -1, so ``div``
  is ``cmp``/``sdiv``/``csinv``; ``rem`` is ``sdiv`` and ``msub``, which gives
  the dividend for a zero divisor and 0 for INT_MIN rem -1, exactly as RV64;
* shifts by a register take the amount modulo 64, as Quad requires.

The book's chapter is doc/18-targets.md §2. Entry points: ``AArch64`` and
its ``Selector``.
"""

from __future__ import annotations

from collections import Counter

from .. import quad as Q
from ..assem import Instr, LabelI, MoveI, Oper
from ..quad import Imm, Op, Operand
from . import Target, Tuning, host_runs
from .common import BaseSelector, globl_line, literal, needs_frame, use_counts

MASK = (1 << 64) - 1            # the low 64 bits


def X(n: int) -> int:
    """The temp of register xn."""
    return n + 1


REGS = ["xzr"] + [f"x{n}" for n in range(31)]
WREGS = ["wzr"] + [f"w{n}" for n in range(31)]
FP, LR = X(29), X(30)

# The condition codes of the comparisons, and the mnemonics of the operators.
COND = {Op.EQ: "eq", Op.NE: "ne", Op.LT: "lt", Op.GE: "ge", Op.LE: "le", Op.GT: "gt",
        Op.LTU: "lo", Op.GEU: "hs", Op.LEU: "ls", Op.GTU: "hi"}
ALU = {Op.ADD: "add", Op.SUB: "sub", Op.MUL: "mul", Op.AND: "and", Op.OR: "orr", Op.XOR: "eor",
       Op.SHL: "lsl", Op.SHR: "lsr", Op.SAR: "asr"}
LOGICAL = (Op.AND, Op.OR, Op.XOR)
SHIFTS = (Op.SHL, Op.SHR, Op.SAR)
FALU = {Op.FADD: "fadd", Op.FSUB: "fsub", Op.FMUL: "fmul", Op.FDIV: "fdiv"}
FCOND = {Op.FEQ: "eq", Op.FLT: "mi", Op.FLE: "ls"}
# their negations, true when the operands are unordered: not (a < b) is pl
NOT_FCOND = {Op.FEQ: "ne", Op.FLT: "pl", Op.FLE: "hi"}
FUN = {Op.FNEG: "fneg", Op.FABS: "fabs", Op.FSQRT: "fsqrt"}


def D(n: int) -> int:
    """The temp of register dn."""
    return 32 + n


def fits_arith(v: int) -> bool:
    """An add/sub/cmp immediate: 12 bits, unsigned."""
    return 0 <= v < 4096


def logical_imm(v: int) -> bool:
    """Whether ``v`` is an AArch64 bitmask immediate: a pattern of 2, 4, ..., 64
    bits repeated across the register, each a rotated run of ones (neither
    all zeros nor all ones)."""
    u = v & MASK
    if u == 0 or u == MASK:
        return False
    size = 2
    while size <= 64:
        m = (1 << size) - 1
        e = u & m
        if all((u >> i) & m == e for i in range(0, 64, size)):
            for r in range(size):
                rot = ((e >> r) | (e << (size - r))) & m
                if rot & (rot + 1) == 0:      # 0..01..1
                    return True
            return False
        size *= 2
    return False


def mov_imm(v: int, d: str = "`d0") -> list[str]:
    """``v`` into register ``d``: one ``mov`` if one instruction does it, else
    ``movz`` (or ``movn`` when most of the 16-bit halves are all ones) and a
    ``movk`` for each half that is left."""
    u = v & MASK
    halves = [(u >> (16 * i)) & 0xFFFF for i in range(4)]
    nz = [i for i in range(4) if halves[i] != 0]
    nf = [i for i in range(4) if halves[i] != 0xFFFF]
    if len(nz) <= 1 and 0 <= v < 1 << 16 or len(nf) <= 1 and -(1 << 16) <= v < 0:
        return [f"mov {d}, #{v}"]
    if len(nf) < len(nz):
        first = nf[0]
        out = [f"movn {d}, #{~halves[first] & 0xFFFF}" + (f", lsl #{16 * first}" if first else "")]
        rest = nf[1:]
    else:
        first = nz[0]
        out = [f"movz {d}, #{halves[first]}" + (f", lsl #{16 * first}" if first else "")]
        rest = nz[1:]
    for i in rest:
        out.append(f"movk {d}, #{halves[i]}" + (f", lsl #{16 * i}" if i else ""))
    return out


def fused_compares(blk: Q.Block, counts: Counter[int]) -> set[int]:
    """The real comparisons of blk whose one use is a test against 0 right
    after them: by the check that follows, or by the block's branch when the
    comparison is its last quad. Each is selected with its test, ``fcmp`` and
    ``b.cond`` on the flags, without ``cset`` and ``cmp``."""
    out: set[int] = set()
    body = blk.body
    for k, q in enumerate(body):
        if not (isinstance(q, Q.Bin) and q.op in FCOND and counts[q.dst] == 1):
            continue
        nxt: Q.Quad | Q.Term = body[k + 1] if k + 1 < len(body) else blk.term
        if isinstance(nxt, (Q.Check, Q.Branch)) and nxt.rel in (Op.EQ, Op.NE) and nxt.a == q.dst \
                and nxt.b == Imm(0):
            out.add(q.dst)
    return out


class Selector(BaseSelector):
    """AArch64's instruction selection (see the module docstring)."""

    def __init__(self, t: Target, f: Q.Function, callee_saved: list[int], tune: Tuning | None = None,
                 fsig: dict[str, Q.FSig] | None = None) -> None:
        super().__init__(t, f, callee_saved, tune, fsig)
        self.counts = use_counts(f)
        self.fusable: set[int] = set()
        self.fused: dict[int, tuple[Op, Operand, Operand]] = {}    # a comparison left to its test

    def start_block(self, blk: Q.Block) -> None:
        """Find the real comparisons of ``blk`` selected with their test (``fused_compares``)."""
        self.fusable = set() if not self.f.fregs else {t for t in fused_compares(blk, self.counts) if not self.isf(t)}

    def test(self, r: Op, a: Operand, b: Operand) -> tuple[str, list[int]] | None:
        """For ``a r b`` that tests a fused comparison against 0: ``fcmp`` and the
        condition under which ``a r b`` holds."""
        if not (isinstance(a, int) and a in self.fused and b == Imm(0) and r in (Op.EQ, Op.NE)):
            return None
        op, x, y = self.fused.pop(a)
        cond = FCOND[op] if r == Op.NE else NOT_FCOND[op]
        return f"fcmp `s0, `s1\n    b.{cond}", [self.freg(x), self.freg(y)]

    def li(self, d: int, v: int) -> None:
        """d := v with mov, or movz/movn and movk."""
        self.op("\n    ".join(mov_imm(v)), [d], [])

    def store_arg(self, off: int, a: Operand) -> None:
        """An argument into the outgoing area; sp is not a temp, so it is written
        into the template, and a large offset is built in x16."""
        if off < 32768:
            self.op(f"str `s0, [sp, #{off}]", [], [self.reg(a)])
        else:
            self.op("\n    ".join(mov_imm(off, "x16")) + "\n    add x16, sp, x16\n    str `s0, [x16]",
                    [], [self.reg(a)])

    def call_asm(self, fn: str) -> str:
        """``bl``."""
        return f"bl {fn}"

    def jump_asm(self, label: str) -> str:
        """``b``."""
        return f"b {label}"

    def fconst_asm(self, v: int) -> tuple[str, list[int]]:
        """0.0 from xzr; any other real from the literal pool, through x16."""
        if v == 0:
            return "fmov `d0, xzr", []
        n = literal(v)
        return f"adrp x16, {n}\n    ldr `d0, [x16, :lo12:{n}]", []

    def cross(self, to_real: bool) -> str:
        """``fmov``, in either direction."""
        return "fmov `d0, `s0"

    def fbinop(self, d: int, op: Op, a: Operand, b: Operand) -> None:
        """The scalar double instructions; a compare is fcmp and cset."""
        match op:
            case Op.FADD | Op.FSUB | Op.FMUL | Op.FDIV:
                self.into(d, True, lambda r: self.op(f"{FALU[op]} `d0, `s0, `s1", [r], [self.freg(a), self.freg(b)]))
            case Op.FEQ | Op.FLT | Op.FLE if d in self.fusable:
                self.fused[d] = (op, a, b)          # selected with the test that follows (``test``)
            case Op.FEQ | Op.FLT | Op.FLE:
                self.into(d, False, lambda r: self.op(f"fcmp `s0, `s1\n    cset `d0, {FCOND[op]}", [r],
                                                      [self.freg(a), self.freg(b)]))
            case Op.FNEG | Op.FABS | Op.FSQRT:
                self.into(d, True, lambda r: self.op(f"{FUN[op]} `d0, `s0", [r], [self.freg(a)]))
            case Op.I2F:
                self.into(d, True, lambda r: self.op("scvtf `d0, `s0", [r], [self.reg(a)]))
            case Op.F2I:
                self.into(d, False, lambda r: self.op("fcvtzs `d0, `s0", [r], [self.freg(a)]))

    def fload(self, d: int, b: int, o: int) -> None:
        """ldr (or ldur) of a d register, or [base, index] for an offset that fits neither."""
        mem = self.address(o, 8)
        if mem is not None:
            self.op(f"{mem[0]} `d0, [`s0, #{o}]", [d], [b])
        else:
            self.op("ldr `d0, [`s0, `s1]", [d], [b, self.reg(Imm(o))])

    def fstore(self, s: int, b: int, o: int) -> None:
        """str (or stur) of a d register, or [base, index] for an offset that fits neither."""
        mem = self.address(o, 8)
        if mem is not None:
            self.op(f"{mem[1]} `s0, [`s1, #{o}]", [], [s, b])
        else:
            self.op("str `s0, [`s1, `s2]", [], [s, b, self.reg(Imm(o))])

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
                ins, r = ("ldrb", "`d0.w") if w == 1 else ("ldr", "`d0")
                mem = self.address(o, w)
                if mem is not None:
                    self.op(f"{ins.replace('ldr', mem[0])} {r}, [`s0, #{o}]", [d], [b])
                else:
                    t = self.reg(Imm(o))
                    self.op(f"{ins} {r}, [`s0, `s1]", [d], [b, t])
            case Q.Store(base=b, off=o, src=s, width=w):
                ins, r = ("strb", "`s0.w") if w == 1 else ("str", "`s0")
                sr = self.reg(s)
                mem = self.address(o, w)
                if mem is not None:
                    self.op(f"{ins.replace('str', mem[1])} {r}, [`s1, #{o}]", [], [sr, b])
                else:
                    t = self.reg(Imm(o))
                    self.op(f"{ins} {r}, [`s1, `s2]", [], [sr, b, t])
            case Q.FrameAddr(dst=d, slot=s, base=b):
                base = FP if b is None else b
                if s is None:
                    self.op("add `d0, `s0, #0", [d], [base])
                else:
                    self.op("add `d0, `s0, {off}", [d], [base], slot=s)
            case Q.Addr(dst=d, sym=n):
                self.op(f"adrp `d0, {n}\n    add `d0, `d0, :lo12:{n}", [d], [])
            case Q.Call(dst=d, fn=fn, args=args, link=lk):
                self.call(d, fn, list(args), lk)
            case Q.Check(code=c, rel=r, a=a, b=b):
                # the check holds: over the `b`; it fails: to the runtime, never to return.
                # `b` (±128 MiB), not `b.cond` (±1 MiB): the runtime is after all the text
                fused = self.test(r, a, b)
                if fused is not None:
                    self.op(f"{fused[0]} 1f\n    b __rt_error{c}\n1:", [], fused[1])
                    return
                text, src, r = self.cmp(r, a, b)
                self.op(f"{text}\n    b.{COND[r]} 1f\n    b __rt_error{c}\n1:", [], src)
            case Q.Phi():
                raise AssertionError("φ reached instruction selection")

    def rn(self, o: Operand) -> int:
        """An operand as the first register of an immediate form, where
        register 31 means sp, not xzr: so never the zero register."""
        if isinstance(o, Imm):
            return self.const(o.value)
        return o

    @staticmethod
    def address(o: int, w: int) -> tuple[str, str] | None:
        """The load and store mnemonics that take offset ``o`` as an immediate."""
        if 0 <= o < 4096 * w and o % w == 0:
            return ("ldr", "str")
        if -256 <= o < 256:
            return ("ldur", "stur")
        return None

    def cmp(self, r: Op, a: Operand, b: Operand) -> tuple[str, list[int], Op]:
        """``cmp a, b``, with an immediate on the right when there is one."""
        if isinstance(a, Imm) and not isinstance(b, Imm):
            r, a, b = Q.SWAP[r], b, a
        if isinstance(b, Imm) and (fits_arith(b.value) or fits_arith(-b.value)):
            ra = self.rn(a)
        else:
            ra = self.reg(a)
        if isinstance(b, Imm) and fits_arith(b.value):
            return f"cmp `s0, #{b.value}", [ra], r
        if isinstance(b, Imm) and fits_arith(-b.value):
            return f"cmn `s0, #{-b.value}", [ra], r
        return "cmp `s0, `s1", [ra, self.reg(b)], r

    def branch(self, r: Op, a: Operand, b: Operand, target: str, jumps: list[str]) -> None:
        """cmp and b.cond (fcmp and b.cond for a fused real comparison)."""
        fused = self.test(r, a, b)
        if fused is not None:
            self.op(f"{fused[0]} {target}", [], fused[1], jumps)
            return
        text, src, r = self.cmp(r, a, b)
        self.op(f"{text}\n    b.{COND[r]} {target}", [], src, jumps)

    def binop(self, d: int, op: Op, a: Operand, b: Operand) -> None:
        """d := a op b on integers, with an immediate form where one fits."""
        if isinstance(a, Imm) and isinstance(b, int) and op in (Op.ADD, Op.AND, Op.OR, Op.XOR, Op.MUL, Op.EQ, Op.NE):
            a, b = b, a
        if op in Q.RELS:
            text, src, r = self.cmp(op, a, b)
            self.op(f"{text}\n    cset `d0, {COND[r]}", [d], src)
            return
        if op == Op.DIV:
            self.div(d, a, b)
            return
        if op == Op.REM:
            self.rem(d, a, b)
            return
        if isinstance(b, Imm):
            v = b.value
            if op in (Op.ADD, Op.SUB):
                if op == Op.SUB:
                    v = -v
                if fits_arith(v):
                    self.op(f"add `d0, `s0, #{v}", [d], [self.rn(a)])
                    return
                if fits_arith(-v):
                    self.op(f"sub `d0, `s0, #{-v}", [d], [self.rn(a)])
                    return
            if op in SHIFTS:
                self.op(f"{ALU[op]} `d0, `s0, #{v & 63}", [d], [self.reg(a)])
                return
            if op in LOGICAL and logical_imm(v):
                self.op(f"{ALU[op]} `d0, `s0, #{v & MASK:#x}", [d], [self.reg(a)])
                return
        self.op(f"{ALU[op]} `d0, `s0, `s1", [d], [self.reg(a), self.reg(b)])

    def div(self, d: int, a: Operand, b: Operand) -> None:
        """RV64's division: x div 0 = -1, INT_MIN div -1 = INT_MIN (sdiv's own)."""
        if isinstance(b, Imm) and b.value == 0:
            self.li(d, -1)
        elif isinstance(b, Imm):
            self.op("sdiv `d0, `s0, `s1", [d], [self.reg(a), self.reg(b)])
        else:
            # cmp first: d0 may share a register with s1, which sdiv overwrites
            self.op("cmp `s1, #0\n    sdiv `d0, `s0, `s1\n    csinv `d0, `d0, xzr, ne", [d], [self.reg(a), b])

    def rem(self, d: int, a: Operand, b: Operand) -> None:
        """RV64's remainder: x rem 0 = x, INT_MIN rem -1 = 0. ``sdiv`` gives 0 for
        a zero divisor and INT_MIN for INT_MIN div -1, and then a - q*b is right
        in both cases without a test."""
        if isinstance(b, Imm) and b.value == 0:
            self.to(d, a)
            return
        ra, rb = self.reg(a), self.reg(b)
        q = self.tmp()
        self.op("sdiv `d0, `s0, `s1", [q], [ra, rb])
        self.op("msub `d0, `s0, `s1, `s2", [d], [q, rb, ra])


class AArch64(Target):
    """ARMv8-A, Linux (see the module docstring)."""

    name = "aarch64"
    regs = REGS
    wide = {"w": WREGS}
    zero = 0
    fp = FP
    args = [X(i) for i in range(8)]
    ret = X(0)
    link = X(18)
    temps = [X(i) for i in range(8, 16)] + [X(18)]
    callee = [X(i) for i in range(19, 29)]
    k_reason = "x0..x7 are needed for every call"
    naive_scratch = [X(9), X(10), X(11)]
    move_asm = "mov `d0, `s0"
    remat_ops = frozenset({"mov", "movz", "movn", "adrp"})
    frame_ops = frozenset({"add"})
    comment = "//"
    fnames = [f"d{n}" for n in range(32)]
    fargs = [D(i) for i in range(8)]
    ftemps = [D(i) for i in range(16, 32)]
    fcallee = [D(i) for i in range(8, 16)]
    fmove_asm = "fmov `d0, `s0"
    fnaive_scratch = [D(16), D(17), D(18)]

    def select(self, f: Q.Function, callee_saved: list[int], long_branches: bool = False,
               tune: Tuning | None = None, fsig: dict[str, Q.FSig] | None = None) -> list[Instr]:
        return Selector(self, f, callee_saved, tune, fsig).run()

    def spill_load(self, r: int, slot: int, real: bool = False) -> Oper:
        """One ldr for both register files (``frame_offset`` fills in the offset)."""
        return Oper("ldr `d0, [`s0, {off}]", [r], [FP], slot=slot)

    def spill_store(self, r: int, slot: int, real: bool = False) -> Oper:
        """One str for both register files."""
        return Oper("str `s0, [`s1, {off}]", [], [r, FP], slot=slot)

    def emit_function(self, f: Q.Function, code: list[Instr], colour: dict[int, int],
                      offsets: dict[int, int], globl: bool = False, light: bool = False) -> list[str]:
        """Frame as on RISC-V: x29 is the stack pointer at entry, the return
        address at fp-8, the caller's fp at fp-16, the slots below."""
        from ..cfg import frame_label
        from ..quadinterp import frame_layout
        _, size = frame_layout(f)
        framed = needs_frame(f, code, FP, "bl ")
        wrap = frame_label(f)
        start = wrap if any(isinstance(i, LabelI) and i.label == wrap for i in code) else f.name
        inside = False                  # past the label where the frame is set up
        out = [globl_line(f, globl), "    .p2align 2"]
        for i in code:
            if isinstance(i, LabelI):
                out.append(f"{i.label}:")
                inside = inside or i.label == start
                if i.label == start and framed:
                    out += self.prologue(size)
                continue
            if isinstance(i, MoveI):
                if colour.get(i.dst, i.dst) == colour.get(i.src, i.src):
                    continue
                out.append(self.format_instr(i, colour, f.phys))
                continue
            if i.asm == "ret":
                if framed and inside:
                    out += ["    sub sp, x29, #16", "    ldp x29, x30, [sp], #16"]
                out.append("    ret")
                continue
            text = i.asm
            if i.slot is not None:
                text = self.frame_offset(text, offsets[i.slot])
            out.append(self.format_instr(Oper(text, i.dst, i.src), colour, f.phys))
        return out

    @staticmethod
    def prologue(size: int) -> list[str]:
        """Push fp and lr, point fp at the frame, and make room for the slots."""
        out = ["    stp x29, x30, [sp, #-16]!", "    add x29, sp, #16"]
        if size > 16:
            if fits_arith(size - 16):
                out.append(f"    sub sp, sp, #{size - 16}")
            else:
                out += [f"    {x}" for x in mov_imm(size - 16, "x16")] + ["    sub sp, sp, x16"]
        return out

    @staticmethod
    def frame_offset(text: str, off: int) -> str:
        """Fill in a frame slot's offset (negative: slots are below fp)."""
        if text.startswith("add "):
            assert text == "add `d0, `s0, {off}", text
            if fits_arith(off):
                return f"add `d0, `s0, #{off}"
            if fits_arith(-off):
                return f"sub `d0, `s0, #{-off}"
            return "\n    ".join(mov_imm(off, "x16")) + "\n    add `d0, `s0, x16"
        ins, rest = text.split(" ", 1)
        if 0 <= off and (off < 4096 if ins in ("ldrb", "strb") else off < 32768 and off % 8 == 0):
            return text.replace("{off}", f"#{off}")
        if -256 <= off < 256:
            return text.replace(ins, ins.replace("ldr", "ldur").replace("str", "stur"), 1).replace("{off}", f"#{off}")
        return "\n    ".join(mov_imm(off, "x16")) + "\n    " + text.replace("{off}", "x16")

    prelude = ["    .text"]

    def tools(self) -> tuple[str, str, list[str]]:
        """GNU's cross tools; qemu-aarch64 unless this is an AArch64 host."""
        return "aarch64-linux-gnu-as", "aarch64-linux-gnu-ld", host_runs("aarch64", "qemu-aarch64")
