"""Instruction selection: Quad IR to RISC-V instructions over temps.

Quad IR already has the shape of RISC-V — atoms for operands, base plus
offset for memory, a compare fused with its branch — so the tiling that
Maximal Munch does over trees reduces to one ``match`` per quad. What is
left is choosing immediate forms where the operand fits in 12 bits and
materialising it with ``li`` where it does not.

The procedure-entry and -exit conventions are also made explicit here, as
Appel does: parameters are moved out of a0..a7 into temps (the ninth and
later are loaded from the caller's outgoing area, at fp, fp+8, ...; the
caller stores them at its sp, sp+8, ... before it fills a0..a7), the callee-saved
registers are moved into temps at entry and back at exit (so that the
allocator decides whether to keep them or save them), and a call is one
instruction that reads the argument registers and writes every caller-saved
register.

Reals (doc/23-real.md §4) are in the D extension's registers, temps 32..63:
``fclass`` says which temps hold them. Each register class has its own eight
argument registers (a0..a7, fa0..fa7), taken in the order of the arguments
of that class; an argument that finds its class's eight taken goes on the
stack with the ninth and later as above, in the order of the arguments. A
real result is in fa0. A temp used in the other class's register is moved
across with ``fmv.x.d`` or ``fmv.d.x``; a real constant is built in t6 and
moved across.

The book's chapter is doc/07-select.md (reals: doc/23-real.md §4). Entry
point: ``select``; the work is ``Selector.run``. The -O parts (rotated
loops, constants built before a loop, ``jal``, shrink-wrapping) are those
that look at ``tune`` (doc/21-backopt.md §1–§3).
"""

from __future__ import annotations

from collections.abc import Callable, Sequence
from typing import TYPE_CHECKING

from . import assem as R
from . import quad as Q
from .assem import Instr, LabelI, MoveI, Oper
from .quad import Imm, Op, Operand

if TYPE_CHECKING:
    from .target import Tuning

def short_li(v: int) -> bool:
    """Whether ``li`` of the 64 bits v is at most two instructions (``lui`` and
    ``addiw``, or ``addi`` and ``slli``, as ``asm.isa.li_sequence`` expands it).
    A real constant is then ``li t6`` and ``fmv.d.x``; any other is read from
    the literal pool with ``la t6`` and ``fld``, three instructions where ``li``
    takes up to eight."""
    v = (v + (1 << 63)) % (1 << 64) - (1 << 63)
    if -(1 << 31) <= v < 1 << 31:
        return True
    s = (v & -v).bit_length() - 1          # v ≠ 0: its trailing zeros
    return s >= 12 and -2048 <= v >> s < 2048


# The mnemonics of the D extension's operations, and of the integer ones below.
FALU = {Op.FADD: "fadd.d", Op.FSUB: "fsub.d", Op.FMUL: "fmul.d", Op.FDIV: "fdiv.d"}
FCMP = {Op.FEQ: "feq.d", Op.FLT: "flt.d", Op.FLE: "fle.d"}
FUN = {Op.FNEG: "fneg.d", Op.FABS: "fabs.d", Op.FSQRT: "fsqrt.d"}


def arg_places(reals: Sequence[bool]) -> list[tuple[bool, int]]:
    """Where each argument goes, on every target: (False, k) the k-th argument
    register of its class, (True, k) the stack at sp + 8k (doc/23-real.md §4)."""
    n = [0, 0]
    out: list[tuple[bool, int]] = []
    stack = 0
    for r in reals:
        c = int(r)
        if n[c] < 8:
            out.append((False, n[c]))
            n[c] += 1
        else:
            out.append((True, stack))
            stack += 1
    return out


def uses_reals(f: Q.Function, fsig: dict[str, Q.FSig], freal: set[int]) -> bool:
    """Whether a routine touches the floating-point registers: it has a real
    temp, a real parameter or result, or calls a routine that has one. Only
    such a routine saves the callee-saved ones and has its calls clobber the
    caller-saved ones."""
    if not f.fregs:
        return False
    if freal or f.name in fsig:
        return True
    return any(isinstance(q, Q.Call) and q.fn in fsig for b in f.blocks.values() for q in b.body)


BRANCH = {Op.EQ: "beq", Op.NE: "bne", Op.LT: "blt", Op.GE: "bge", Op.LE: "ble", Op.GT: "bgt",
          Op.LTU: "bltu", Op.GEU: "bgeu", Op.LEU: "bleu", Op.GTU: "bgtu"}
ALU = {Op.ADD: "add", Op.SUB: "sub", Op.MUL: "mul", Op.DIV: "div", Op.REM: "rem",
       Op.AND: "and", Op.OR: "or", Op.XOR: "xor", Op.SHL: "sll", Op.SHR: "srl", Op.SAR: "sra"}
ALU_IMM = {Op.ADD: "addi", Op.AND: "andi", Op.OR: "ori", Op.XOR: "xori",
           Op.SHL: "slli", Op.SHR: "srli", Op.SAR: "srai"}


def fits12(v: int) -> bool:
    """Whether ``v`` fits a 12-bit signed immediate."""
    return -2048 <= v < 2048


def block_label(f: Q.Function, b: int) -> str:
    """The assembly label of block ``b`` of ``f``."""
    return f".L{f.name}.B{b}"


class Selector:
    """Selects one routine: ``run`` returns its instructions over temps.

    ``long_branches`` makes every conditional branch a short branch over a
    ``j``, for routines too long for a branch's ±4 KiB; ``tune`` is -O's
    (``target.Tuning``), None at -O0."""

    def __init__(self, f: Q.Function, callee_saved: list[int], long_branches: bool,
                 tune: Tuning | None = None, fsig: dict[str, Q.FSig] | None = None) -> None:
        from .fclass import real_temps
        self.f = f
        self.fsig = fsig or {}
        f.freal = real_temps(f, self.fsig) if f.fregs else set()
        self.fp = uses_reals(f, self.fsig, f.freal)
        if not self.fp:
            callee_saved = [r for r in callee_saved if r < 32]
        self.tune = tune
        self.flip: set[int] = set()
        self.framed = tune is None or tune.wrap is None     # False before a shrink-wrapped frame
        self.homes: dict[int, int] = {}                     # loop block -> preheader (-O)
        self.room: dict[int, int | None] = {}               # preheader -> how many constants
        self.cur = -1                                       # the block being selected
        self.consts: dict[tuple[int, int], int] = {}        # (preheader, value) -> temp
        self.fconsts: dict[tuple[int, int], int] = {}       # the same for real constants
        self.pending: dict[int, list[tuple[int, int]]] = {}  # preheader -> [(value, temp)]
        self.out: list[Instr] = []
        self.callee_saved = callee_saved
        self.saves: list[tuple[int, int]] = []
        self.long = long_branches

    def tmp(self) -> int:
        """A fresh integer temp."""
        return self.f.new_temp()

    def ftmp(self) -> int:
        """A fresh temp for a real."""
        t = self.f.new_temp()
        self.f.freal.add(t)
        return t

    def isf(self, t: int) -> bool:
        """Whether temp t is in a floating-point register."""
        return t in self.f.freal or (self.f.fregs and 32 <= t < 64)

    def fconst_asm(self, v: int) -> tuple[str, list[int]]:
        """The instruction that puts the real whose bits are v in `d0, and its sources."""
        if v == 0:
            return "fmv.d.x `d0, `s0", [R.ZERO]
        if short_li(v):
            return f"li t6, {v}\n    fmv.d.x `d0, t6", []
        from .target.common import literal
        return f"la t6, {literal(v)}\n    fld `d0, 0(t6)", []        # doc/23-real.md §6

    def freg(self, o: Operand) -> int:
        """An operand in a floating-point register."""
        if isinstance(o, Imm):
            return self.fconst(o.value)
        if self.isf(o):
            return o
        x = self.ftmp()
        self.op("fmv.d.x `d0, `s0", [x], [o])
        return x

    def fconst(self, v: int) -> int:
        """A floating-point register that holds the real whose bits are v: like
        ``const``, built before the loop at -O."""
        pre = self.hoist_to(v, self.fconsts)
        if pre is None:
            t = self.ftmp()
            asm, src = self.fconst_asm(v)
            self.op(asm, [t], src)
            return t
        if (pre, v) not in self.fconsts:
            self.fconsts[pre, v] = self.ftmp()
            self.pending.setdefault(pre, []).append((v, self.fconsts[pre, v]))
        return self.fconsts[pre, v]

    def into(self, d: int, real: bool, make: Callable[[int], None]) -> None:
        """``make(r)`` writes a register of the class ``real``; d gets its value,
        moved across if d is of the other class."""
        if self.isf(d) == real:
            make(d)
            return
        r = self.ftmp() if real else self.tmp()
        make(r)
        self.op("fmv.x.d `d0, `s0" if real else "fmv.d.x `d0, `s0", [d], [r])

    def move_to(self, d: int, o: Operand) -> None:
        """d := o, whatever the classes of d and o."""
        if not self.f.fregs:
            self.to(d, o)
        elif self.isf(d):
            if isinstance(o, Imm):
                asm, src = self.fconst_asm(o.value)
                self.op(asm, [d], src)
            elif self.isf(o):
                if d != o:
                    self.out.append(MoveI("fmv.d `d0, `s0", d, o))
            else:
                self.op("fmv.d.x `d0, `s0", [d], [o])
        elif isinstance(o, int) and self.isf(o):
            self.op("fmv.x.d `d0, `s0", [d], [o])
        else:
            self.to(d, o)

    def op(self, asm: str, dst: list[int], src: list[int], jumps: list[str] | None = None,
           slot: int | None = None) -> None:
        """Append an instruction."""
        self.out.append(Oper(asm, dst, src, jumps, slot))

    def mv(self, d: int, s: int) -> None:
        """Append a move d := s of their class, unless d is s."""
        if d != s:
            self.out.append(MoveI("fmv.d `d0, `s0" if self.f.fregs and self.isf(d) else "mv `d0, `s0", d, s))

    def reg(self, o: Operand) -> int:
        """An operand in a register: zero for 0, otherwise li into a fresh temp."""
        if isinstance(o, int):
            if self.f.fregs and self.isf(o):
                x = self.tmp()
                self.op("fmv.x.d `d0, `s0", [x], [o])
                return x
            return o
        if o.value == 0:
            return R.ZERO
        return self.const(o.value)

    def const(self, v: int) -> int:
        """A register that holds ``v``: in a loop at -O, one built in the preheader
        (inserted there by ``run`` at the end); otherwise li into a fresh temp."""
        pre = self.hoist_to(v, self.consts)
        if pre is None:
            t = self.tmp()
            self.op(f"li `d0, {v}", [t], [])
            return t
        if (pre, v) not in self.consts:
            self.consts[pre, v] = self.tmp()
            self.pending.setdefault(pre, []).append((v, self.consts[pre, v]))
        return self.consts[pre, v]

    def hoist_to(self, v: int, built: dict[tuple[int, int], int]) -> int | None:
        """The preheader in which to build constant ``v`` for the current block,
        or None to build it in place: outside a loop, or when the preheader has
        no room left for another (``built`` has the constants it already has)."""
        pre = self.homes.get(self.cur)
        if pre is not None and (pre, v) not in built:
            room = self.room[pre]
            if room is not None and len(self.pending.get(pre, [])) >= room:
                pre = None
        return pre

    def to(self, d: int, o: Operand) -> None:
        """d := o, for an integer d."""
        if isinstance(o, Imm):
            self.op(f"li `d0, {o.value}", [d], [])
        else:
            self.mv(d, o)

    def run(self) -> list[Instr]:
        """The routine's instructions: its entry, then its blocks in layout order."""
        order = self.block_order()
        wrap = None if self.tune is None else self.tune.wrap
        self.entry(wrap)
        if wrap is not None:
            order = wrapped_order(self.f, order, wrap)
        at = self.select_blocks(order, wrap)
        self.place_hoisted(at)
        return self.out

    def block_order(self) -> list[int]:
        """The order of the blocks; at -O the loops rotated (doc/21-backopt.md §1),
        and the preheaders found that the constants of each loop are built in (§2)."""
        f = self.f
        if self.tune is None:
            return layout_order(f)
        from .cfg import rotated_layout
        order, self.flip = rotated_layout(f) if self.tune.rotate else (layout_order(f), set())
        if self.tune.hoist:
            from .cfg import hoist_homes
            self.homes, self.room = hoist_homes(f, self.tune.saved)
        return order

    def entry(self, wrap: int | None) -> None:
        """The entry: callee-saved registers into temps (at the frame's label
        instead, when the frame is shrink-wrapped), then the parameters and the
        static link."""
        f = self.f
        self.out.append(LabelI(f"{f.name}:", f.name))
        for s in self.callee_saved:
            t = self.ftmp() if s >= 32 else self.tmp()
            self.saves.append((s, t))
            if wrap is None:
                self.mv(t, s)
        sig = self.fsig.get(f.name)
        reals = sig[0] if sig is not None else (False,) * len(f.params)
        for p, r, (stack, k) in zip(f.params, reals, arg_places(reals)):
            if not stack:
                self.move_to(p, (R.FARGS if r else R.ARGS)[k])
        for p, r, (stack, k) in zip(f.params, reals, arg_places(reals)):
            if stack:                               # the caller stored them at its sp: our fp
                self.quad(Q.Load(p, R.FP, 8 * k, 8))
        if f.link is not None:
            self.mv(f.link, R.T2)

    def select_blocks(self, order: list[int], wrap: int | None) -> dict[int, int]:
        """Select the blocks in ``order``. Returns, for each preheader, where its
        jump goes in ``out``: the hoisted constants go before it."""
        f = self.f
        pres = set(self.homes.values())
        at: dict[int, int] = {}
        for k, b in enumerate(order):
            nxt = order[k + 1] if k + 1 < len(order) else None
            blk = f.blocks[b]
            lab = block_label(f, b)
            self.out.append(LabelI(f"{lab}:", lab))
            if b == wrap:                               # the frame is set up here (emit)
                from .cfg import frame_label
                self.out.append(LabelI(f"{frame_label(f)}:", frame_label(f)))
                self.framed = True
                for s_, x_ in self.saves:
                    self.mv(x_, s_)
            self.cur = b
            for q in blk.body:
                self.quad(q)
            if b in pres:
                at[b] = len(self.out)
            self.term(blk.term, nxt, b)
        return at

    def place_hoisted(self, at: dict[int, int]) -> None:
        """(-O) The hoisted constants, before each preheader's jump (from the last,
        so that the positions of the earlier ones stay right)."""
        for p in sorted(at, key=lambda p: -at[p]):
            self.out[at[p]:at[p]] = [self.built(v, t) for v, t in self.pending.get(p, [])]

    def load(self, ins: str, d: int, b: int, o: int) -> None:
        """d := memory at b + o, with load instruction ``ins``."""
        if fits12(o):
            self.op(f"{ins} `d0, {o}(`s0)", [d], [b])
        elif self.tune is not None:                 # the offset may be a hoisted constant
            c = self.const(o)
            t = self.tmp()
            self.op("add `d0, `s0, `s1", [t], [b, c])
            self.op(f"{ins} `d0, 0(`s0)", [d], [t])
        else:
            t = self.tmp()
            self.op(f"li `d0, {o}", [t], [])
            self.op("add `d0, `s0, `s1", [t], [b, t])
            self.op(f"{ins} `d0, 0(`s0)", [d], [t])

    def store(self, ins: str, sr: int, b: int, o: int) -> None:
        """Memory at b + o := sr, with store instruction ``ins``."""
        if fits12(o):
            self.op(f"{ins} `s0, {o}(`s1)", [], [sr, b])
        elif self.tune is not None:
            c = self.const(o)
            t = self.tmp()
            self.op("add `d0, `s0, `s1", [t], [b, c])
            self.op(f"{ins} `s0, 0(`s1)", [], [sr, t])
        else:
            t = self.tmp()
            self.op(f"li `d0, {o}", [t], [])
            self.op("add `d0, `s0, `s1", [t], [b, t])
            self.op(f"{ins} `s0, 0(`s1)", [], [sr, t])

    def built(self, v: int, t: int) -> Oper:
        """The instruction that builds constant v in t, before a loop."""
        if t in self.f.freal:
            asm, src = self.fconst_asm(v)
            return Oper(asm, [t], src)
        return Oper(f"li `d0, {v}", [t], [])

    def quad(self, q: Q.Quad) -> None:
        """Select one quad."""
        match q:
            case Q.Bin(dst=d, op=op, a=a, b=b) if op in Q.REAL_RESULT or op in Q.REAL_OPERANDS:
                self.fbinop(d, op, a, b)
            case Q.Bin(dst=d, op=op, a=a, b=b):
                if self.f.fregs and self.isf(d):
                    self.into(d, False, lambda r: self.quad(Q.Bin(r, q.op, q.a, q.b)))
                else:
                    self.binop(d, op, a, b)
            case Q.Copy(dst=d, src=s):
                self.move_to(d, s)
            case Q.Load(dst=d, base=b, off=o, width=w) if self.f.fregs and w == 8 and self.isf(d):
                self.load("fld", d, b, o)
            case Q.Store(base=b, off=o, src=s, width=w) if self.f.fregs and isinstance(s, int) and self.isf(s):
                assert w == 8
                self.store("fsd", s, b, o)
            case Q.Load(dst=d, base=b, off=o, width=w):
                if self.f.fregs and self.isf(d):
                    self.into(d, False, lambda r: self.quad(Q.Load(r, q.base, q.off, q.width)))
                    return
                self.load("lbu" if w == 1 else "ld", d, b, o)
            case Q.Store(base=b, off=o, src=s, width=w):
                self.store("sb" if w == 1 else "sd", self.reg(s), b, o)
            case Q.FrameAddr(dst=d, slot=s, base=b):
                base = R.FP if b is None else b
                if s is None:
                    self.op("addi `d0, `s0, 0", [d], [base])
                else:
                    self.op("addi `d0, `s0, {off}", [d], [base], slot=s)
            case Q.Addr(dst=d, sym=n):
                self.op(f"la `d0, {n}", [d], [])
            case Q.Call(dst=d, fn=fn, args=args, link=lk):
                self.call(d, fn, args, lk)
            case Q.Check(code=c, rel=r, a=a, b=b):
                ra, rb = self.reg(a), self.reg(b)
                # `call`, not `j`: the runtime is after all the program's text, which may be
                # more than the ±1 MiB of `j`; `__rt_error` never returns, so `ra` may go
                self.op(f"{BRANCH[r]} `s0, `s1, 1f\n    call __rt_error{c}\n1:", [], [ra, rb])
            case Q.Phi():
                raise AssertionError("φ reached instruction selection")

    def call(self, d: int | None, fn: str, args: Sequence[Operand], lk: Operand | None) -> None:
        """d := fn(args), with the static link ``lk`` for a nested routine."""
        used = []
        sig = self.fsig.get(fn)
        reals = sig[0] if sig is not None else (False,) * len(args)
        places = arg_places(reals)
        for a, (stack, k) in zip(args, places):   # past the eighth: at sp, sp+8, ...
            if stack:
                self.quad(Q.Store(R.SP, 8 * k, a, 8))
        for a, r, (stack, k) in zip(args, reals, places):
            if not stack:
                reg = (R.FARGS if r else R.ARGS)[k]
                self.move_to(reg, a)
                used.append(reg)
        if lk is not None:
            self.to(R.T2, lk)
            used.append(R.T2)

        # -O: jal (±1 MiB) to a routine of this module that is not exported
        near = self.tune is not None and fn in self.tune.near
        clobber = list(R.CALLER) + (R.FTEMPS + R.FARGS if self.fp else [])
        self.op(f"{'jal' if near else 'call'} {fn}", clobber, used)
        if d is not None:
            self.move_to(d, R.FARGS[0] if sig is not None and sig[1] else R.ARGS[0])

    def fbinop(self, d: int, op: Op, a: Operand, b: Operand) -> None:
        """An operator on reals, or between reals and integers."""
        match op:
            case Op.FADD | Op.FSUB | Op.FMUL | Op.FDIV:
                self.into(d, True, lambda r: self.op(f"{FALU[op]} `d0, `s0, `s1", [r], [self.freg(a), self.freg(b)]))
            case Op.FEQ | Op.FLT | Op.FLE:
                self.into(d, False, lambda r: self.op(f"{FCMP[op]} `d0, `s0, `s1", [r], [self.freg(a), self.freg(b)]))
            case Op.FNEG | Op.FABS | Op.FSQRT:
                self.into(d, True, lambda r: self.op(f"{FUN[op]} `d0, `s0", [r], [self.freg(a)]))
            case Op.I2F:
                self.into(d, True, lambda r: self.op("fcvt.d.l `d0, `s0", [r], [self.reg(a)]))
            case Op.F2I:
                self.into(d, False, lambda r: self.op("fcvt.l.d `d0, `s0, rtz", [r], [self.freg(a)]))
            case Op.F2B:
                self.move_to(d, a)      # the bits, moved across if d is an integer temp
            case Op.B2F:
                self.move_to(d, a)

    def binop(self, d: int, op: Op, a: Operand, b: Operand) -> None:
        """d := a op b on integers, with an immediate form where one fits."""
        if isinstance(a, Imm) and isinstance(b, int) and op in (Op.ADD, Op.AND, Op.OR, Op.XOR, Op.MUL, Op.EQ, Op.NE):
            a, b = b, a
        if op in Q.RELS:
            self.compare(d, op, a, b)
            return
        if isinstance(b, Imm):
            v = b.value
            if op == Op.SUB and fits12(-v):
                self.op(f"addi `d0, `s0, {-v}", [d], [self.reg(a)])
                return
            if op in ALU_IMM and (op in (Op.SHL, Op.SHR, Op.SAR) or fits12(v)):
                if op in (Op.SHL, Op.SHR, Op.SAR):
                    v &= 63
                self.op(f"{ALU_IMM[op]} `d0, `s0, {v}", [d], [self.reg(a)])
                return
        self.op(f"{ALU[op]} `d0, `s0, `s1", [d], [self.reg(a), self.reg(b)])

    def compare(self, d: int, op: Op, a: Operand, b: Operand) -> None:
        """d := (a op b) as 0 or 1, from slt, sltu and the zero tests."""
        if op in (Op.GT, Op.GTU, Op.LE, Op.LEU):
            op, a, b = Q.SWAP[op], b, a
        if op in (Op.EQ, Op.NE):
            ra = self.reg(a)
            if isinstance(b, Imm) and b.value == 0:
                x = ra
            else:
                x = self.tmp()
                if isinstance(b, Imm) and fits12(b.value):
                    self.op(f"xori `d0, `s0, {b.value}", [x], [ra])
                else:
                    self.op("xor `d0, `s0, `s1", [x], [ra, self.reg(b)])
            self.op("seqz `d0, `s0" if op == Op.EQ else "snez `d0, `s0", [d], [x])
            return
        unsigned = op in (Op.LTU, Op.GEU)
        ins = "sltu" if unsigned else "slt"
        less = d if op in (Op.LT, Op.LTU) else self.tmp()
        if isinstance(b, Imm) and fits12(b.value):
            self.op(f"{'sltiu' if unsigned else 'slti'} `d0, `s0, {b.value}", [less], [self.reg(a)])
        else:
            self.op(f"{ins} `d0, `s0, `s1", [less], [self.reg(a), self.reg(b)])
        if less != d:                                     # GE: not LT
            self.op("xori `d0, `s0, 1", [d], [less])

    def term(self, t: Q.Term, nxt: int | None, here: int = -1) -> None:
        """Select the terminator of block ``here``; ``nxt`` is the block laid out after it."""
        f = self.f
        match t:
            case Q.Jump(target=tg):
                if tg != nxt:
                    self.op(f"j {block_label(f, tg)}", [], [], [block_label(f, tg)])
            case Q.Branch(rel=r, a=a, b=b, then=th, else_=el):
                if th == nxt or (el != nxt and here in self.flip):
                    # fall into then, or (-O) jump to the colder then: branch on the negation
                    r, th, el = Q.NEGATE[r], el, th
                ra, rb = self.reg(a), self.reg(b)
                lt, le = block_label(f, th), block_label(f, el)
                # The fall-through successor must be a label: the else block if it
                # comes next, otherwise a label in front of the 'j else' below.
                fall = le if el == nxt else lt + ".f" + str(len(self.out))
                if self.long:
                    self.op(f"{BRANCH[Q.NEGATE[r]]} `s0, `s1, 1f\n    j {lt}\n1:", [], [ra, rb], [lt, fall])
                else:
                    self.op(f"{BRANCH[r]} `s0, `s1, {lt}", [], [ra, rb], [lt, fall])
                if el != nxt:
                    self.out.append(LabelI(f"{fall}:", fall))
                    self.op(f"j {le}", [], [], [le])
            case Q.Ret(value=v):
                sig = self.fsig.get(f.name)
                ret = R.FARGS[0] if sig is not None and sig[1] else R.ARGS[0]
                if v is not None:
                    self.move_to(ret, v)
                for s, kept in self.saves if self.framed else []:
                    self.mv(s, kept)
                src = ([ret] if v is not None else []) + [s for s, _ in self.saves]
                self.op("ret", [], src, [])


def wrapped_order(f: Q.Function, order: list[int], wrap: int) -> list[int]:
    """The block order of a shrink-wrapped routine (doc/21-backopt.md §3): the
    entry, the frameless return, then the rest."""
    entry_branch = f.blocks[f.entry].term
    assert isinstance(entry_branch, Q.Branch)
    x = entry_branch.then if entry_branch.else_ == wrap else entry_branch.else_
    return [f.entry, x] + [b for b in order if b not in (f.entry, x)]


def layout_order(f: Q.Function) -> list[int]:
    """The order of the blocks in the output, at -O0."""
    from .cfg import layout
    return layout(f)


# A conditional branch reaches only ±4 KiB (1024 instructions); past this many
# instructions over temps, which spill code and long templates make longer, a
# routine is selected again with long branches.
LONG_ROUTINE = 900


def select(f: Q.Function, callee_saved: list[int], tune: Tuning | None = None,
           fsig: dict[str, Q.FSig] | None = None) -> list[Instr]:
    """Select ``f``, with long branches if it may be too long for short ones."""
    out = Selector(f, callee_saved, False, tune, fsig).run()
    if len(out) > LONG_ROUTINE:
        out = Selector(f, callee_saved, True, tune, fsig).run()
    return out
