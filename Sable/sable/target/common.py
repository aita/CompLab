"""What the selectors of AArch64 and x86-64 share with each other (and with
``select.py`` for RISC-V, which keeps its own copy so that its output stays
exactly what it was).

The shape of a routine is the same on every target, Appel's: at entry the
callee-saved registers are moved into temps (the allocator decides whether
that becomes a save or vanishes), then the parameters out of the argument
registers and the static link out of its register; the blocks follow in the
order of ``cfg.layout``; at a return the result goes to the result register
and the callee-saved temps go back. A call is one instruction that reads the
argument registers it uses and defines every caller-saved register.

Arguments past the eighth go on the stack, the same way on every target: the
caller stores the ninth at its sp, the tenth at sp+8, ... (the outgoing area
at the bottom of its frame, ``quadinterp.outgoing_size``) before it fills the
argument registers, and the callee, whose fp is that sp, loads them at entry
from fp, fp+8, ...

A conditional branch lists both of its successors in ``jumps``; when neither
is the next block, the fall-through gets a label of its own (``.f``), as in
``select.py``.
"""

from __future__ import annotations

from typing import TYPE_CHECKING

from .. import quad as Q
from ..assem import Instr, LabelI, MoveI, Oper
from ..quad import Imm, Op, Operand

if TYPE_CHECKING:
    from . import Target, Tuning


def block_label(f: Q.Function, b: int) -> str:
    return f".L{f.name}.B{b}"


class BaseSelector:
    def __init__(self, t: Target, f: Q.Function, callee_saved: list[int], tune: Tuning | None = None) -> None:
        self.t = t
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

    def tmp(self) -> int:
        return self.f.new_temp()

    def op(self, asm: str, dst: list[int], src: list[int], jumps: list[str] | None = None,
           slot: int | None = None) -> None:
        self.out.append(Oper(asm, dst, src, jumps, slot))

    def mv(self, d: int, s: int) -> None:
        if d != s:
            self.out.append(MoveI(self.t.move_asm, d, s))

    def li(self, d: int, v: int) -> None:
        raise NotImplementedError

    def reg(self, o: Operand) -> int:
        """An operand in a register: the zero register for 0 if there is one,
        otherwise a fresh temp."""
        if isinstance(o, int):
            return o
        if o.value == 0 and self.t.zero is not None:
            return self.t.zero
        return self.const(o.value)

    def const(self, v: int) -> int:
        """A register that holds ``v``: in a loop at -O, one built in the preheader
        (inserted there by ``run`` at the end); otherwise a fresh temp."""
        pre = self.homes.get(self.cur)
        if pre is not None and (pre, v) not in self.consts:
            room = self.room[pre]
            if room is not None and len(self.pending.get(pre, [])) >= room:
                pre = None
        if pre is None:
            r = self.tmp()
            self.li(r, v)
            return r
        if (pre, v) not in self.consts:
            self.consts[pre, v] = self.tmp()
            self.pending.setdefault(pre, []).append((v, self.consts[pre, v]))
        return self.consts[pre, v]

    def to(self, d: int, o: Operand) -> None:
        if isinstance(o, Imm):
            self.li(d, o.value)
        else:
            self.mv(d, o)

    # ---------------------------------------------------------------- routine

    def run(self) -> list[Instr]:
        from ..cfg import layout, rotated_layout
        f, t = self.f, self.t
        if self.tune is None:
            order = layout(f)
        else:
            order, self.flip = rotated_layout(f)
            if self.tune.hoist:
                from ..cfg import hoist_homes
                self.homes, self.room = hoist_homes(f, self.tune.saved)
        self.out.append(LabelI(f"{f.name}:", f.name))
        wrap = None if self.tune is None else self.tune.wrap
        for s in self.callee_saved:
            x = self.tmp()
            self.saves.append((s, x))
            if wrap is None:
                self.mv(x, s)
        for i, p in enumerate(f.params[:8]):
            self.mv(p, t.args[i])
        for i, p in enumerate(f.params[8:]):       # the caller stored them at its sp: our fp
            self.quad(Q.Load(p, t.fp, 8 * i, 8))
        if f.link is not None:
            self.mv(f.link, t.link)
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
                from ..cfg import frame_label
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
            out, self.out = self.out, []
            for v, x in self.pending.get(p, []):
                self.li(x, v)
            out[at[p]:at[p]] = self.out
            self.out = out
        return self.out

    def call(self, d: int | None, fn: str, args: list[Operand], lk: Operand | None) -> None:
        t = self.t
        used = []
        for i, a in enumerate(args[8:]):           # past the eighth: at sp, sp+8, ...
            self.store_arg(8 * i, a)
        for i, a in enumerate(args[:8]):
            self.to(t.args[i], a)
            used.append(t.args[i])
        if lk is not None:
            self.to(t.link, lk)
            used.append(t.link)
        self.op(self.call_asm(fn), list(t.caller), used)
        if d is not None:
            self.mv(d, t.ret)

    def store_arg(self, off: int, a: Operand) -> None:
        """An argument past the eighth into the outgoing area, at sp + ``off``."""
        raise NotImplementedError

    def call_asm(self, fn: str) -> str:
        raise NotImplementedError

    def quad(self, q: Q.Quad) -> None:
        raise NotImplementedError

    def branch(self, r: Op, a: Operand, b: Operand, target: str, jumps: list[str]) -> None:
        """A conditional branch to ``target`` when ``a r b``; ``jumps`` are both successors."""
        raise NotImplementedError

    def jump_asm(self, label: str) -> str:
        raise NotImplementedError

    def term(self, term: Q.Term, nxt: int | None, here: int = -1) -> None:
        f, t = self.f, self.t
        match term:
            case Q.Jump(target=tg):
                if tg != nxt:
                    self.op(self.jump_asm(block_label(f, tg)), [], [], [block_label(f, tg)])
            case Q.Branch(rel=r, a=a, b=b, then=th, else_=el):
                if th == nxt or (el != nxt and here in self.flip):
                    # fall into then, or (-O) jump to the colder then: branch on the negation
                    r, th, el = Q.NEGATE[r], el, th
                lt, le = block_label(f, th), block_label(f, el)
                fall = le if el == nxt else lt + ".f" + str(len(self.out))
                self.branch(r, a, b, lt, [lt, fall])
                if el != nxt:
                    self.out.append(LabelI(f"{fall}:", fall))
                    self.op(self.jump_asm(le), [], [], [le])
            case Q.Ret(value=v):
                if v is not None:
                    self.to(t.ret, v)
                for s, x in self.saves if self.framed else []:
                    self.mv(s, x)
                src = ([t.ret] if v is not None else []) + [s for s, _ in self.saves]
                self.op("ret", [], src, [])


def needs_frame(f: Q.Function, code: list[Instr], fp: int, call: str) -> bool:
    """A frame is needed for slots, for a call (it overwrites the return
    address), and wherever the frame pointer is used."""
    if f.slots:
        return True
    for i in code:
        if isinstance(i, Oper) and (i.asm.startswith(call) or fp in i.src or fp in i.dst):
            return True
        if isinstance(i, MoveI) and fp in (i.src, i.dst):
            return True
    return False


def globl_line(f: Q.Function, globl: bool) -> str:
    """As emit.emit_function: sable_main and the exported routines are global."""
    return f"    .globl {f.name}" if globl or f.name == "sable_main" else ""
