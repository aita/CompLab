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

Reals are in the floating-point registers, temps 32..63, with their own
argument registers, as in ``select.py`` (doc/23-real.md §4): ``fclass`` says
which temps hold them, ``arg_places`` where each argument goes, and a temp
used in the other class is moved across (``cross``). A real constant is read
from the module's literal pool (``literal``), which ``pool`` writes after the
code.
"""

from __future__ import annotations

import re
from collections import Counter
from collections.abc import Callable
from typing import TYPE_CHECKING

from .. import quad as Q
from ..assem import Instr, LabelI, MoveI, Oper
from ..quad import Imm, Op, Operand
from ..select import arg_places, uses_reals, wrapped_order

if TYPE_CHECKING:
    from . import Target, Tuning


def block_label(f: Q.Function, b: int) -> str:
    """The assembly label of block ``b`` of ``f``."""
    return f".L{f.name}.B{b}"


class BaseSelector:
    """The machine-independent half of a selector: the routine's shape, calls,
    branches, constants and the classes of registers. A target's subclass
    selects the quads (``quad``) and supplies the instructions this class asks
    for (``li``, ``cross``, ``call_asm``, ...)."""

    def __init__(self, t: Target, f: Q.Function, callee_saved: list[int], tune: Tuning | None = None,
                 fsig: dict[str, Q.FSig] | None = None) -> None:
        from ..fclass import real_temps
        self.t = t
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
        return self.f.fregs and (t in self.f.freal or 32 <= t < 64)

    def fconst_asm(self, v: int) -> tuple[str, list[int]]:
        """The instruction that puts the real whose bits are v in `d0, and its sources."""
        raise NotImplementedError

    def cross(self, to_real: bool) -> str:
        """The instruction that moves 64 bits into the other register file."""
        raise NotImplementedError

    def fbinop(self, d: int, op: Op, a: Operand, b: Operand) -> None:
        """d := a op b for an operator on reals, or between reals and integers."""
        raise NotImplementedError

    def fload(self, d: int, b: int, o: int) -> None:
        """Real d := the 8 bytes at b + o."""
        raise NotImplementedError

    def fstore(self, s: int, b: int, o: int) -> None:
        """The 8 bytes at b + o := real s."""
        raise NotImplementedError

    def freg(self, o: Operand) -> int:
        """An operand in a floating-point register."""
        if isinstance(o, Imm):
            return self.fconst(o.value)
        if self.isf(o):
            return o
        x = self.ftmp()
        self.op(self.cross(True), [x], [o])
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
        self.op(self.cross(not real), [d], [r])

    def move_to(self, d: int, o: Operand) -> None:
        """d := o, whatever the classes of d and o."""
        if not self.f.fregs:
            self.to(d, o)
        elif self.isf(d):
            if isinstance(o, Imm):
                asm, src = self.fconst_asm(o.value)
                self.op(asm, [d], src)
            elif self.isf(o):
                self.mv(d, o)
            else:
                self.op(self.cross(True), [d], [o])
        elif isinstance(o, int) and self.isf(o):
            self.op(self.cross(False), [d], [o])
        else:
            self.to(d, o)

    def real_quad(self, q: Q.Quad) -> bool:
        """The quads whose selection the classes change: done here (True), or left
        to the target's ``quad``."""
        if not self.f.fregs:
            return False
        match q:
            case Q.Bin(dst=d, op=op, a=a, b=b) if op in Q.REAL_RESULT or op in Q.REAL_OPERANDS:
                if op in (Op.F2B, Op.B2F):
                    self.move_to(d, a)          # the same bits, moved across if need be
                else:
                    self.fbinop(d, op, a, b)
            case Q.Bin(dst=d) if self.isf(d):
                self.into(d, False, lambda r: self.quad(Q.Bin(r, q.op, q.a, q.b)))
            case Q.Copy(dst=d, src=s):
                self.move_to(d, s)
            case Q.Load(dst=d, base=b, off=o, width=w) if self.isf(d):
                if w == 8:
                    self.fload(d, b, o)
                else:
                    self.into(d, False, lambda r: self.quad(Q.Load(r, q.base, q.off, q.width)))
            case Q.Store(base=b, off=o, src=s, width=8) if isinstance(s, int) and self.isf(s):
                self.fstore(s, b, o)
            case _:
                return False
        return True

    def op(self, asm: str, dst: list[int], src: list[int], jumps: list[str] | None = None,
           slot: int | None = None) -> None:
        """Append an instruction."""
        self.out.append(Oper(asm, dst, src, jumps, slot))

    def mv(self, d: int, s: int) -> None:
        """Append a move d := s of their class, unless d is s."""
        if d != s:
            self.out.append(MoveI(self.t.fmove_asm if self.isf(d) else self.t.move_asm, d, s))

    def li(self, d: int, v: int) -> None:
        """Integer d := the constant v."""
        raise NotImplementedError

    def reg(self, o: Operand) -> int:
        """An operand in a register: the zero register for 0 if there is one,
        otherwise a fresh temp."""
        if isinstance(o, int):
            if self.isf(o):
                x = self.tmp()
                self.op(self.cross(False), [x], [o])
                return x
            return o
        if o.value == 0 and self.t.zero is not None:
            return self.t.zero
        return self.const(o.value)

    def const(self, v: int) -> int:
        """A register that holds ``v``: in a loop at -O, one built in the preheader
        (inserted there by ``run`` at the end); otherwise a fresh temp."""
        pre = self.hoist_to(v, self.consts)
        if pre is None:
            r = self.tmp()
            self.li(r, v)
            return r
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
            self.li(d, o.value)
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
        from ..cfg import layout, rotated_layout
        f = self.f
        if self.tune is None:
            return layout(f)
        order, self.flip = rotated_layout(f) if self.tune.rotate else (layout(f), set())
        if self.tune.hoist:
            from ..cfg import hoist_homes
            self.homes, self.room = hoist_homes(f, self.tune.saved)
        return order

    def entry(self, wrap: int | None) -> None:
        """The entry: callee-saved registers into temps (at the frame's label
        instead, when the frame is shrink-wrapped), then the parameters and the
        static link."""
        f, t = self.f, self.t
        self.out.append(LabelI(f"{f.name}:", f.name))
        for s in self.callee_saved:
            x = self.ftmp() if s >= 32 else self.tmp()
            self.saves.append((s, x))
            if wrap is None:
                self.mv(x, s)
        sig = self.fsig.get(f.name)
        reals = sig[0] if sig is not None else (False,) * len(f.params)
        for p, r, (stack, k) in zip(f.params, reals, arg_places(reals)):
            if not stack:
                self.move_to(p, (t.fargs if r else t.args)[k])
        for p, r, (stack, k) in zip(f.params, reals, arg_places(reals)):
            if stack:                               # the caller stored them at its sp: our fp
                self.quad(Q.Load(p, t.fp, 8 * k, 8))
        if f.link is not None:
            self.mv(f.link, t.link)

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
                from ..cfg import frame_label
                self.out.append(LabelI(f"{frame_label(f)}:", frame_label(f)))
                self.framed = True
                for s_, x_ in self.saves:
                    self.mv(x_, s_)
            self.cur = b
            self.start_block(blk)
            for q in blk.body:
                self.quad(q)
            if b in pres:
                at[b] = len(self.out)
            self.term(blk.term, nxt, b)
        return at

    def place_hoisted(self, at: dict[int, int]) -> None:
        """(-O) The hoisted constants, before each preheader's jump (from the last,
        so that the positions of the earlier ones stay right). They are selected
        into an empty ``out`` and spliced in."""
        for p in sorted(at, key=lambda p: -at[p]):
            out, self.out = self.out, []
            for v, x in self.pending.get(p, []):
                if x in self.f.freal:
                    asm, src = self.fconst_asm(v)
                    self.op(asm, [x], src)
                else:
                    self.li(x, v)
            out[at[p]:at[p]] = self.out
            self.out = out

    def start_block(self, blk: Q.Block) -> None:
        """Called before the quads of each block are selected."""

    def call(self, d: int | None, fn: str, args: list[Operand], lk: Operand | None) -> None:
        """d := fn(args), with the static link ``lk`` for a nested routine."""
        t = self.t
        used = []
        sig = self.fsig.get(fn)
        reals = sig[0] if sig is not None else (False,) * len(args)
        places = arg_places(reals)
        for a, (stack, k) in zip(args, places):    # past the eighth of a class: at sp, sp+8, ...
            if stack:
                self.store_arg(8 * k, a)
        for a, r, (stack, k) in zip(args, reals, places):
            if not stack:
                reg = (t.fargs if r else t.args)[k]
                self.move_to(reg, a)
                used.append(reg)
        if lk is not None:
            self.to(t.link, lk)
            used.append(t.link)
        self.op(self.call_asm(fn), list(t.caller) + (t.fcaller if self.fp else []), used)
        if d is not None:
            self.move_to(d, t.fret if sig is not None and sig[1] else t.ret)

    def store_arg(self, off: int, a: Operand) -> None:
        """An argument past the eighth into the outgoing area, at sp + ``off``."""
        raise NotImplementedError

    def call_asm(self, fn: str) -> str:
        """The call instruction."""
        raise NotImplementedError

    def quad(self, q: Q.Quad) -> None:
        """Select one quad."""
        raise NotImplementedError

    def branch(self, r: Op, a: Operand, b: Operand, target: str, jumps: list[str]) -> None:
        """A conditional branch to ``target`` when ``a r b``; ``jumps`` are both successors."""
        raise NotImplementedError

    def jump_asm(self, label: str) -> str:
        """The unconditional jump."""
        raise NotImplementedError

    def term(self, term: Q.Term, nxt: int | None, here: int = -1) -> None:
        """Select the terminator of block ``here``; ``nxt`` is the block laid out after it."""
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
                sig = self.fsig.get(f.name)
                ret = t.fret if sig is not None and sig[1] else t.ret
                if v is not None:
                    self.move_to(ret, v)
                for s, x in self.saves if self.framed else []:
                    self.mv(s, x)
                src = ([ret] if v is not None else []) + [s for s, _ in self.saves]
                self.op("ret", [], src, [])


def truth_temps(f: Q.Function) -> set[int]:
    """The temps that are only ever compared with 0 for (in)equality, by a
    branch or a check: a real comparison into one may leave all ones for
    true, as ``cmpltsd`` does, rather than 1."""
    tested: set[int] = set()
    other: set[int] = set()
    for b in f.blocks.values():
        for q in [*b.phis, *b.body, b.term]:
            us = Q.uses(q)
            if isinstance(q, (Q.Branch, Q.Check)) and q.rel in (Op.EQ, Op.NE) and q.b == Imm(0) \
                    and isinstance(q.a, int) and us.count(q.a) == 1:
                tested.add(q.a)
                us = [u for u in us if u != q.a]
            other.update(us)
    return tested - other


def use_counts(f: Q.Function) -> Counter[int]:
    """How many times each temp of f is read."""
    return Counter(u for b in f.blocks.values() for q in [*b.phis, *b.body, b.term] for u in Q.uses(q))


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


POOL = "__sable_real_"          # the prefix of the literal pool's labels


def literal(v: int) -> str:
    """The label of real constant v (its bits) in the module's literal pool."""
    return f"{POOL}{v & ((1 << 64) - 1):016x}"


def pool(lines: list[str]) -> list[str]:
    """The literal pool of the real constants that ``lines`` read, in .rodata. Its
    labels are local to the module, as the module's own data is not."""
    seen = sorted(set(re.findall(POOL + r"([0-9a-f]{16})", "\n".join(lines))))
    if not seen:
        return []
    out = ["    .section .rodata", "    .p2align 4"]
    for h in seen:          # 16 bytes each, aligned: x86-64's andpd and xorpd read 16
        out += [f"{POOL}{h}:", f"    .quad 0x{h}, 0"]
    return out
