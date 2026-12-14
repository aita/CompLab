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
"""

from __future__ import annotations

from typing import TYPE_CHECKING

from . import assem as R
from . import quad as Q
from .assem import Instr, LabelI, MoveI, Oper
from .quad import Imm, Op, Operand

if TYPE_CHECKING:
    from .target import Tuning

BRANCH = {Op.EQ: "beq", Op.NE: "bne", Op.LT: "blt", Op.GE: "bge", Op.LE: "ble", Op.GT: "bgt",
          Op.LTU: "bltu", Op.GEU: "bgeu", Op.LEU: "bleu", Op.GTU: "bgtu"}
ALU = {Op.ADD: "add", Op.SUB: "sub", Op.MUL: "mul", Op.DIV: "div", Op.REM: "rem",
       Op.AND: "and", Op.OR: "or", Op.XOR: "xor", Op.SHL: "sll", Op.SHR: "srl", Op.SAR: "sra"}
ALU_IMM = {Op.ADD: "addi", Op.AND: "andi", Op.OR: "ori", Op.XOR: "xori",
           Op.SHL: "slli", Op.SHR: "srli", Op.SAR: "srai"}


def fits12(v: int) -> bool:
    return -2048 <= v < 2048


def block_label(f: Q.Function, b: int) -> str:
    return f".L{f.name}.B{b}"


class Selector:
    def __init__(self, f: Q.Function, callee_saved: list[int], long_branches: bool,
                 tune: Tuning | None = None) -> None:
        self.f = f
        self.tune = tune
        self.flip: set[int] = set()
        self.framed = tune is None or tune.wrap is None     # False before a shrink-wrapped frame
        self.homes: dict[int, int] = {}                     # loop block -> preheader (-O)
        self.room: dict[int, int | None] = {}               # preheader -> how many constants
        self.cur = -1                                       # the block being selected
        self.consts: dict[tuple[int, int], int] = {}        # (preheader, value) -> temp
        self.pending: dict[int, list[tuple[int, int]]] = {}  # preheader -> [(value, temp)]
        self.out: list[Instr] = []
        self.callee_saved = callee_saved
        self.saves: list[tuple[int, int]] = []
        self.long = long_branches

    def tmp(self) -> int:
        return self.f.new_temp()

    def op(self, asm: str, dst: list[int], src: list[int], jumps: list[str] | None = None,
           slot: int | None = None) -> None:
        self.out.append(Oper(asm, dst, src, jumps, slot))

    def mv(self, d: int, s: int) -> None:
        if d != s:
            self.out.append(MoveI("mv `d0, `s0", d, s))

    def reg(self, o: Operand) -> int:
        """An operand in a register: zero for 0, otherwise li into a fresh temp."""
        if isinstance(o, int):
            return o
        if o.value == 0:
            return R.ZERO
        return self.const(o.value)

    def const(self, v: int) -> int:
        """A register that holds ``v``: in a loop at -O, one built in the preheader
        (inserted there by ``run`` at the end); otherwise li into a fresh temp."""
        pre = self.homes.get(self.cur)
        if pre is not None and (pre, v) not in self.consts:
            room = self.room[pre]
            if room is not None and len(self.pending.get(pre, [])) >= room:
                pre = None
        if pre is None:
            t = self.tmp()
            self.op(f"li `d0, {v}", [t], [])
            return t
        if (pre, v) not in self.consts:
            self.consts[pre, v] = self.tmp()
            self.pending.setdefault(pre, []).append((v, self.consts[pre, v]))
        return self.consts[pre, v]

    def to(self, d: int, o: Operand) -> None:
        if isinstance(o, Imm):
            self.op(f"li `d0, {o.value}", [d], [])
        else:
            self.mv(d, o)

    # -------------------------------------------------------------- function

    def run(self) -> list[Instr]:
        f = self.f
        if self.tune is None:
            order = layout_order(f)
        else:
            from .cfg import rotated_layout
            order, self.flip = rotated_layout(f)
            if self.tune.hoist:
                from .cfg import hoist_homes
                self.homes, self.room = hoist_homes(f, self.tune.saved)
        self.out.append(LabelI(f"{f.name}:", f.name))
        wrap = None if self.tune is None else self.tune.wrap
        for s in self.callee_saved:
            t = self.tmp()
            self.saves.append((s, t))
            if wrap is None:
                self.mv(t, s)
        for i, p in enumerate(f.params[:8]):
            self.mv(p, R.ARGS[i])
        for i, p in enumerate(f.params[8:]):       # the caller stored them at its sp: our fp
            self.quad(Q.Load(p, R.FP, 8 * i, 8))
        if f.link is not None:
            self.mv(f.link, R.T2)
        if wrap is not None:                        # shrink-wrapped: the entry, the frameless return, the rest
            t0 = f.blocks[f.entry].term
            assert isinstance(t0, Q.Branch)
            x = t0.then if t0.else_ == wrap else t0.else_
            order = [f.entry, x] + [b for b in order if b not in (f.entry, x)]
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
        for p in sorted(at, key=lambda p: -at[p]):          # the constants, before each preheader's jump
            self.out[at[p]:at[p]] = [Oper(f"li `d0, {v}", [t], []) for v, t in self.pending.get(p, [])]
        return self.out

    def quad(self, q: Q.Quad) -> None:
        match q:
            case Q.Bin(dst=d, op=op, a=a, b=b):
                self.binop(d, op, a, b)
            case Q.Copy(dst=d, src=s):
                self.to(d, s)
            case Q.Load(dst=d, base=b, off=o, width=w):
                ins = "lbu" if w == 1 else "ld"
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
            case Q.Store(base=b, off=o, src=s, width=w):
                ins = "sb" if w == 1 else "sd"
                sr = self.reg(s)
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
            case Q.FrameAddr(dst=d, slot=s, base=b):
                base = R.FP if b is None else b
                if s is None:
                    self.op("addi `d0, `s0, 0", [d], [base])
                else:
                    self.op("addi `d0, `s0, {off}", [d], [base], slot=s)
            case Q.Addr(dst=d, sym=n):
                self.op(f"la `d0, {n}", [d], [])
            case Q.Call(dst=d, fn=fn, args=args, link=lk):
                used = []
                for i, a in enumerate(args[8:]):   # past the eighth: at sp, sp+8, ...
                    self.quad(Q.Store(R.SP, 8 * i, a, 8))
                for i, a in enumerate(args[:8]):
                    self.to(R.ARGS[i], a)
                    used.append(R.ARGS[i])
                if lk is not None:
                    self.to(R.T2, lk)
                    used.append(R.T2)
                # -O: jal (±1 MiB) to a routine of this module that is not exported
                near = self.tune is not None and fn in self.tune.near
                self.op(f"{'jal' if near else 'call'} {fn}", list(R.CALLER), used)
                if d is not None:
                    self.mv(d, R.ARGS[0])
            case Q.Check(code=c, rel=r, a=a, b=b):
                ra, rb = self.reg(a), self.reg(b)
                # `call`, not `j`: the runtime is after all the program's text, which may be
                # more than the ±1 MiB of `j`; `__rt_error` never returns, so `ra` may go
                self.op(f"{BRANCH[r]} `s0, `s1, 1f\n    call __rt_error{c}\n1:", [], [ra, rb])
            case Q.Phi():
                raise AssertionError("φ reached instruction selection")

    def binop(self, d: int, op: Op, a: Operand, b: Operand) -> None:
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
        target = d if op in (Op.LT, Op.LTU) else self.tmp()
        if isinstance(b, Imm) and fits12(b.value):
            self.op(f"{'sltiu' if unsigned else 'slti'} `d0, `s0, {b.value}", [target], [self.reg(a)])
        else:
            self.op(f"{ins} `d0, `s0, `s1", [target], [self.reg(a), self.reg(b)])
        if target != d:                                   # GE: not LT
            self.op("xori `d0, `s0, 1", [d], [target])

    def term(self, t: Q.Term, nxt: int | None, here: int = -1) -> None:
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
                if v is not None:
                    self.to(R.ARGS[0], v)
                for s, t_ in self.saves if self.framed else []:
                    self.mv(s, t_)
                src = ([R.ARGS[0]] if v is not None else []) + [s for s, _ in self.saves]
                self.op("ret", [], src, [])


def layout_order(f: Q.Function) -> list[int]:
    from .cfg import layout
    return layout(f)


def select(f: Q.Function, callee_saved: list[int], tune: Tuning | None = None) -> list[Instr]:
    out = Selector(f, callee_saved, False, tune).run()
    if len(out) > 900:        # a conditional branch reaches only ±4 KiB
        out = Selector(f, callee_saved, True, tune).run()
    return out
