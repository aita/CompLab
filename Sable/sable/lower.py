"""Lowering: the checked AST to Quad IR, one Function per routine (doc/03-quad.md).

Entry point: ``lower(info)``, which makes a ``Q.Module``; ``FnLower`` lowers
one routine. Textbook: translation to intermediate code, Appel, Modern
Compiler Implementation, ch. 7 (with static links, ch. 6), and the
short-circuit code for conditions of the Dragon book (Aho et al., §6.6).

This is Appel's chapter 7 without the trees: a condition is never turned
into a value unless a value is wanted; ``cond(e, t, f)`` emits branches
to the two blocks it is given, and ``and``/``or``/``not`` only rearrange
those targets, which is short-circuit evaluation.

Where a variable lives was decided by the escape analysis:

  * in a temp (``Reg``)            — scalars used only by their own routine;
  * in a frame slot (``Frame``)    — everything else declared in a routine;
  * in static data (``Global``)    — everything else declared in the main
                                     program, every variable declared at the
                                     top of a unit, and typed constants;
  * behind a pointer (``Ref``)     — var parameters, const aggregates and the
                                     hidden result of a string function.

A routine nested at level ≥ 2 receives the frame pointer of its parent as
the static link, and finds the frame of any enclosing routine by following
links saved in each frame's link slot.

Strings and sets in memory are built in frame temporaries and copied by
run-time routines; -O later updates them in place (opt/inplace.py). Reals
are bit patterns in temps; the real functions are calls of SysReal
(doc/23-real.md).
"""

from __future__ import annotations

import struct
from dataclasses import dataclass, field
from typing import Literal, TypeIs

from . import ast as A
from . import quad as Q
from . import types as T
from .constfold import TWO_TO_63
from .quad import DIVISION_BY_ZERO, INVALID_FLOAT_OP, NIL_POINTER, RANGE_CHECK, Imm, Op, Operand, Temp
from .semant import (REAL_UNIT, BuiltinSym, ConstSym, Info, RoutineSym, VarKind, VarSym, WithField, ordinal_value,
                     set_value)
from .source import Pos, error
from .types import PType


@dataclass(frozen=True, slots=True)
class Reg:
    """A variable kept in a temp."""
    temp: Temp


@dataclass(frozen=True, slots=True)
class Frame:
    """A variable in a frame slot of the routine at this nesting level."""
    slot: int
    level: int


@dataclass(frozen=True, slots=True)
class Global:
    """A variable in static data."""
    label: str


@dataclass(frozen=True, slots=True)
class Ref:
    """A variable reached through a pointer, kept in a temp or a frame slot."""
    ptr: Reg | Frame


type Loc = Reg | Frame | Global | Ref

# The Quad operator of each Pascal relational and arithmetic operator.
REL: dict[A.BinaryOp, Op] = {"=": Op.EQ, "<>": Op.NE, "<": Op.LT, "<=": Op.LE, ">": Op.GT, ">=": Op.GE}
ARITH: dict[A.BinaryOp, Op] = {"+": Op.ADD, "-": Op.SUB, "*": Op.MUL, "and": Op.AND, "or": Op.OR,
                               "xor": Op.XOR, "shl": Op.SHL, "shr": Op.SHR}


REAL_ARITH: dict[A.BinaryOp, Op] = {"+": Op.FADD, "-": Op.FSUB, "*": Op.FMUL, "/": Op.FDIV}


def is_relational(op: A.BinaryOp) -> TypeIs[A.RelOp]:
    """=, <>, <, <=, > or >=."""
    return op in REL


@dataclass(slots=True)
class ModuleState:
    """What the routines of one module share: data, string literals and frame slots.

    Slots are numbered across the whole module, so that a nested routine can
    name a slot in the frame of the routine that encloses it."""
    info: Info
    data: list[Q.Data] = field(default_factory=list)
    strings: dict[tuple[str, int], str] = field(default_factory=dict)
    slots: dict[int, Q.Slot] = field(default_factory=dict)
    slot_owner: dict[int, RoutineSym] = field(default_factory=dict)
    var_slot: dict[VarSym, int] = field(default_factory=dict)
    link_slot: dict[RoutineSym, int] = field(default_factory=dict)
    next_slot: int = 1
    prefix: str = ""              # "U$" in unit U
    fsig: dict[str, Q.FSig] = field(default_factory=dict)

    def sign(self, label: str, args: list[bool], result: bool) -> None:
        """Note a routine with a real argument or result (Module.fsig)."""
        if any(args) or result:
            self.fsig[label] = (tuple(args), result)

    def new_slot(self, owner: RoutineSym, size: int, align: int, name: str = "") -> int:
        """A new frame slot of routine owner."""
        s = self.next_slot
        self.next_slot += 1
        self.slots[s] = Q.Slot(size, align, name)
        self.slot_owner[s] = owner
        return s

    def string(self, s: str, size: int = 0) -> str:
        """The label of a string literal, added to the read-only data once;
        padded with zeros to size bytes if that is more than it needs."""
        size = max(size, len(s) + 1)
        if (s, size) not in self.strings:
            label = f"{self.prefix}S.{len(self.strings)}"
            self.strings[(s, size)] = label
            raw = s.encode("latin-1")
            self.data.append(Q.Data(label, size, 1, bytes([len(raw)]) + raw, readonly=True))
        return self.strings[(s, size)]


def global_label(v: VarSym) -> str:
    """G.x and C.k in the main program; U$x and U$.C.k in unit U."""
    unit = v.owner.unit if v.owner is not None else ""
    pre = f"{unit}$" if unit else ""
    if v.kind is not VarKind.TYPEDCONST:
        return f"{pre}{v.name}" if unit else "G." + v.name
    # A typed constant belongs to its routine: two routines may each have their own `k`.
    # In a unit, under the compiler's own U$. names, apart from every routine's U$R.
    cpre = f"{pre}.C." if unit else "C."
    if v.owner is None or v.owner.level == 0:
        return f"{cpre}{v.name}"
    return f"{cpre}{v.owner.label[len(pre) if unit else 2:]}.{v.name}"


def encode_init(init: A.Init, t: PType, info: Info) -> bytes:
    """The bytes of a typed constant's initial value."""
    if isinstance(init, A.InitList):
        assert isinstance(t, T.ArrayT)
        return b"".join(encode_init(x, t.elem, info) for x in init.items)
    if isinstance(t, T.SetT):
        # The bits of the elements a set of this size holds (as on assignment).
        elems = set_value(init, info)
        assert elems is not None
        n = T.size_of(t)
        return sum(1 << x for x in elems if 0 <= x < 8 * n).to_bytes(n, "little")
    if isinstance(t, T.PointerT):
        return bytes(8)                         # nil
    v = info.consts[init]
    if isinstance(t, T.RealT):
        assert not isinstance(v, str)
        return struct.pack("<d", float(v))
    if isinstance(t, T.StringT):
        assert not isinstance(v, float)
        s = v if isinstance(v, str) else chr(v)
        raw = s.encode("latin-1")[:t.maxlen]
        return (bytes([len(raw)]) + raw).ljust(t.maxlen + 1, b"\0")
    n = ordinal_value(v)
    if T.size_of(t) == 1:
        return bytes([n & 255])
    return struct.pack("<q", n)


def lower(info: Info) -> Q.Module:
    """Lower a checked program or unit to a Quad module."""
    ms = ModuleState(info, prefix=f"{info.unit}$" if info.unit else "")
    # Every escaping variable gets its storage before any routine is lowered,
    # because nested routines must know the slots of their parents.
    allocate_storage(ms)

    exports: list[str] = []
    if info.unit:
        # The one-byte flag that makes U$.init run once (appendix B §1.6).
        ms.data.append(Q.Data(f"{info.unit}$.inited", 1, 1, None))
        assert info.main is not None
        exports.append(info.main.label)
        for s in info.exports:
            exports.append(s.label if isinstance(s, RoutineSym) else global_label(s))
    for r in info.routines:
        ms.sign(r.label, *signature(r))

    funcs = [FnLower(ms, r).run() for r in info.routines]
    assert info.main is not None
    return Q.Module(funcs, ms.data, info.main.label, exports, ms.fsig)


def signature(r: RoutineSym) -> tuple[list[bool], bool]:
    """Which of r's arguments are reals (the hidden result buffer of a string
    function first), and whether its result is one."""
    args = [False] * r.returns_string + [isinstance(p.type, T.RealT) and not p.is_ref for p in r.params]
    return args, isinstance(r.result, T.RealT)


# The routines of SysReal (sable/runtime/sysreal.pas) that compiled code calls,
# and their signatures.
type RealLibRoutine = Literal["Sin", "Cos", "ArcTan", "Exp", "Ln", "Round", "Int", "Frac",
                              "WriteReal", "StrReal"]
REAL_LIB: dict[RealLibRoutine, Q.FSig] = {
    "Sin": ((True,), True), "Cos": ((True,), True), "ArcTan": ((True,), True),
    "Exp": ((True,), True), "Ln": ((True,), True), "Round": ((True,), False),
    "Int": ((True,), True), "Frac": ((True,), True),
    "WriteReal": ((True, False, False), False), "StrReal": ((True, False, False, False, False), False),
}

# The builtins that are procedures, lowered as statements.
BUILTIN_STATEMENTS = ("write", "writeln", "read", "readln", "inc", "dec", "break", "continue", "exit",
                      "runerror", "halt", "new", "dispose", "str")

# The builtin functions of reals that are SysReal's routines.
REAL_FUNCTIONS: dict[str, RealLibRoutine] = {
    "sin": "Sin", "cos": "Cos", "arctan": "ArcTan", "exp": "Exp", "ln": "Ln",
    "round": "Round", "int": "Int", "frac": "Frac",
}

# Write and Str of a real without a width use 17 columns (` 1.0000000000E+00`),
# and without decimals, scientific notation.
REAL_DEFAULT_WIDTH = 17
REAL_SCIENTIFIC = -1

# With reals, temps 32..63 are the floating-point registers (doc/23-real.md).
INT_REGISTERS = 32
INT_AND_REAL_REGISTERS = 64

# A one-byte value kept in a register is truncated with this mask.
BYTE_MASK = 255


def allocate_storage(ms: ModuleState) -> None:
    """A frame slot or a data label for every variable that lives in memory,
    and a slot for the static link of each routine that has nested ones."""
    info = ms.info
    for r in info.routines:
        for v in [*r.locals, *r.params, *([r.result_var] if r.result_var else [])]:
            if v.kind is VarKind.PARAM and v.is_ref:
                if v.escapes:
                    ms.var_slot[v] = ms.new_slot(r, 8, 8, v.name)
            elif r.level == 0:
                if v.escapes:
                    ms.data.append(Q.Data(global_label(v), T.size_of(v.type), max(T.align_of(v.type), 8), None))
            elif v.escapes or (v.kind is VarKind.RESULT and r.returns_string):
                if v.kind is VarKind.RESULT and r.returns_string:
                    ms.var_slot[v] = ms.new_slot(r, 8, 8, "result")
                else:
                    ms.var_slot[v] = ms.new_slot(r, T.size_of(v.type), T.align_of(v.type), v.name)
        if r.has_link and r.nested:
            ms.link_slot[r] = ms.new_slot(r, 8, 8, "link")

    # Typed constants are initialised data.
    for v in info.globals:
        assert v.init is not None
        ms.data.append(Q.Data(global_label(v), T.size_of(v.type), max(T.align_of(v.type), 8),
                              encode_init(v.init, v.type, info)))


class FnLower:
    """Lowers one routine to a Quad function.

    ``cur`` is the block being filled. Statements append to it; control flow
    ends it with a terminator and moves on to another block."""

    def __init__(self, ms: ModuleState, r: RoutineSym) -> None:
        self.ms = ms
        self.info = ms.info
        self.r = r
        first_temp = INT_AND_REAL_REGISTERS if ms.info.reals else INT_REGISTERS
        self.f = Q.Function(r.label, [], None, 0, {}, {}, first_temp, 0, fregs=ms.info.reals)
        self.cur = self.f.new_block()
        self.f.entry = self.cur.id
        self.loc: dict[VarSym, Loc] = {}
        self.loops: list[tuple[int, int]] = []        # (break target, continue target)
        self.exit = self.f.new_block()
        self.withs: dict[tuple[A.With, int], Temp] = {}
        self.result_ptr: Temp | None = None

    # Emitting instructions and blocks.

    def emit(self, q: Q.Quad) -> None:
        """Append an instruction to the current block."""
        self.cur.body.append(q)

    def tmp(self) -> Temp:
        """A new temp."""
        return self.f.new_temp()

    def end(self, t: Q.Term) -> None:
        """Terminate the current block; code after it goes into a fresh, unreachable one."""
        self.cur.term = t
        self.cur = self.f.new_block()

    def start(self, b: Q.Block) -> None:
        """Continue in block b."""
        self.cur = b

    def jump_to(self, b: Q.Block) -> None:
        """End the current block with a jump to b, and continue in b."""
        self.cur.term = Q.Jump(b.id)
        self.cur = b

    def bin(self, op: Op, a: Operand, b: Operand) -> Temp:
        """A new temp holding a op b."""
        d = self.tmp()
        self.emit(Q.Bin(d, op, a, b))
        return d

    def as_temp(self, o: Operand) -> Temp:
        """The operand in a temp: an immediate is copied into one."""
        if isinstance(o, int):
            return o
        d = self.tmp()
        self.emit(Q.Copy(d, o))
        return d

    def call(self, fn: str, args: list[Operand], result: bool = True, link: Operand | None = None) -> Temp | None:
        """Call fn; the result's temp, or None for a procedure."""
        d = self.tmp() if result else None
        self.emit(Q.Call(d, fn, args, link))
        self.f.has_calls = True
        return d

    def rt(self, fn: str, *args: Operand) -> Temp:
        """Call a runtime function; its result."""
        d = self.call("__rt_" + fn, list(args))
        assert d is not None
        return d

    def rt_proc(self, fn: str, *args: Operand) -> None:
        """Call a runtime procedure."""
        self.call("__rt_" + fn, list(args), result=False)

    def lib(self, fn: RealLibRoutine, *args: Operand) -> Temp | None:
        """A call of SysReal's ``fn``: the result, if it has one."""
        label = f"{REAL_UNIT}${fn}"
        real_args, real_result = REAL_LIB[fn]
        self.ms.sign(label, list(real_args), real_result)
        is_function = fn not in ("WriteReal", "StrReal")
        return self.call(label, list(args), result=is_function)

    def lib_function(self, fn: RealLibRoutine, x: Operand) -> Temp:
        """The result of SysReal's function ``fn`` of x."""
        d = self.lib(fn, x)
        assert d is not None
        return d

    def fbin(self, op: Op, a: Operand, b: Operand = Imm(0)) -> Temp:
        """An operation on reals; an operator of one operand has Imm(0) as the second."""
        return self.bin(op, a, b)

    def real_value(self, e: A.Expr) -> Operand:
        """The value of e as a real: an integer is converted (Turbo Pascal's rule
        for mixed arithmetic, assignments to a real and value arguments)."""
        if isinstance(self.ty(e), T.RealT):
            return self.value(e)

        v = self.info.consts.get(e)
        if isinstance(v, int):
            return Imm(Q.real_bits(float(v)))
        return self.fbin(Op.I2F, self.value(e))

    def real_compare(self, op: A.RelOp, l: A.Expr, r: A.Expr) -> Temp:
        """0 or 1, for a comparison with a real on either side. A NaN compares
        false with everything (and <> true): ``f==``, ``f<`` and ``f<=`` are all
        false then, and > and >= swap the operands rather than negate."""
        a, b = self.real_value(l), self.real_value(r)
        match op:
            case "=":
                return self.fbin(Op.FEQ, a, b)
            case "<>":
                return self.bin(Op.XOR, self.fbin(Op.FEQ, a, b), Imm(1))
            case "<":
                return self.fbin(Op.FLT, a, b)
            case "<=":
                return self.fbin(Op.FLE, a, b)
            case ">":
                return self.fbin(Op.FLT, b, a)
        return self.fbin(Op.FLE, b, a)

    def real_format(self, a: A.Arg) -> list[Operand]:
        """x, its width and its decimals for SysReal's WriteReal and StrReal."""
        w = self.value(a.width) if a.width is not None else Imm(REAL_DEFAULT_WIDTH)
        d = self.value(a.decimals) if a.decimals is not None else Imm(REAL_SCIENTIFIC)
        return [self.real_value(a.expr), w, d]

    def trunc(self, x: Operand) -> Temp:
        """Trunc: run-time error 207 unless -2^63 <= x < 2^63 (a NaN fails both)."""
        lo = self.fbin(Op.FLE, Imm(Q.real_bits(-TWO_TO_63)), x)
        self.emit(Q.Check(INVALID_FLOAT_OP, Op.NE, lo, Imm(0)))

        hi = self.fbin(Op.FLT, x, Imm(Q.real_bits(TWO_TO_63)))
        self.emit(Q.Check(INVALID_FLOAT_OP, Op.NE, hi, Imm(0)))
        return self.fbin(Op.F2I, x)

    def sqrt(self, x: Operand) -> Temp:
        """Sqrt: run-time error 207 for a negative x or a NaN; Sqrt(-0.0) is -0.0."""
        ok = self.fbin(Op.FLE, Imm(0), x)
        self.emit(Q.Check(INVALID_FLOAT_OP, Op.NE, ok, Imm(0)))
        return self.fbin(Op.FSQRT, x)

    def slot_addr(self, slot: int, base: Temp | None = None) -> Temp:
        """The address of a frame slot (of the frame at base, if given)."""
        d = self.tmp()
        self.emit(Q.FrameAddr(d, slot, base))
        return d

    def temp_slot(self, size: int, align: int = 8, name: str = "tmp") -> Temp:
        """The address of a new slot for a temporary value in memory."""
        s = self.ms.new_slot(self.r, size, align, name)
        self.f.slots[s] = self.ms.slots[s]
        return self.slot_addr(s)

    # The routine as a whole.

    def run(self) -> Q.Function:
        """Lower the routine: its prologue, its body, and the exit block that returns."""
        r, f = self.r, self.f
        for s, owner in self.ms.slot_owner.items():
            if owner is r:
                f.slots[s] = self.ms.slots[s]

        if r.has_link:
            f.link = self.tmp()
            if r in self.ms.link_slot:
                self.emit(Q.Store(self.slot_addr(self.ms.link_slot[r]), 0, f.link, 8))
        if r.returns_string:
            self.result_ptr = self.tmp()
            f.params.append(self.result_ptr)

        self.bind_params()
        self.init_locals()
        for g in self.info.globals:
            self.loc[g] = Global(global_label(g))
        if r is self.info.main:
            self.init_units()

        assert r.body is not None
        self.compound(r.body)
        self.jump_to(self.exit)
        if r.result_var is not None and not r.returns_string:
            self.exit.term = Q.Ret(self.read_var(r.result_var))
        else:
            self.exit.term = Q.Ret(None)
        return f

    def bind_params(self) -> None:
        """A temp for each parameter; one that lives in memory is copied into its slot."""
        r, f = self.r, self.f
        for p in r.params:
            pt = self.tmp()
            f.params.append(pt)
            if p.is_ref:
                if p in self.ms.var_slot:
                    s = self.ms.var_slot[p]
                    self.emit(Q.Store(self.slot_addr(s), 0, pt, 8))
                    self.loc[p] = Ref(Frame(s, r.level))
                else:
                    self.loc[p] = Ref(Reg(pt))
            elif p in self.ms.var_slot:
                s = self.ms.var_slot[p]
                self.loc[p] = Frame(s, r.level)
                dst = self.slot_addr(s)
                if T.is_scalar(p.type):
                    self.emit(Q.Store(dst, 0, pt, width(p.type)))
                elif isinstance(p.type, T.StringT):
                    self.rt_proc("str_assign", dst, Imm(p.type.maxlen), pt)
                else:
                    self.copy_block(dst, pt, p.type)
            else:
                self.loc[p] = Reg(pt)

    def init_locals(self) -> None:
        """Locals start as zero (a Sable rule); a string function's result is
        the caller's buffer, which starts as the empty string."""
        r = self.r
        locals_ = list(r.locals)
        if r.result_var is not None:
            locals_.append(r.result_var)
        for v in locals_:
            if v.kind is VarKind.RESULT and r.returns_string:
                s = self.ms.var_slot[v]
                assert self.result_ptr is not None
                self.emit(Q.Store(self.slot_addr(s), 0, self.result_ptr, 8))
                self.loc[v] = Ref(Frame(s, r.level))
                # The caller's buffer starts as the empty string.
                self.emit(Q.Store(self.result_ptr, 0, Imm(0), 1))
            elif r.level == 0 and v.escapes:
                self.loc[v] = Global(global_label(v))
            elif v in self.ms.var_slot:
                s = self.ms.var_slot[v]
                self.loc[v] = Frame(s, r.level)
                a = self.slot_addr(s)
                if T.size_of(v.type) <= 8 and T.is_scalar(v.type):
                    self.emit(Q.Store(a, 0, Imm(0), width(v.type)))
                elif (n := inline_words(v.type)) is not None:
                    for k in range(n):
                        self.emit(Q.Store(a, 8 * k, Imm(0), 8))
                else:
                    self.rt_proc("memzero", a, Imm(T.size_of(v.type)))
            else:
                t = self.tmp()
                self.loc[v] = Reg(t)
                self.emit(Q.Copy(t, Imm(0)))

    def init_units(self) -> None:
        """The start of sable_main or U$.init (appendix B §1.6):

            if U$.inited <> 0 then return;  U$.inited := 1;   (U$.init only)
            V$.init for each unit V in uses, in the order written
        """
        if self.info.unit:
            flag = self.tmp()
            self.emit(Q.Addr(flag, f"{self.info.unit}$.inited"))
            done = self.tmp()
            self.emit(Q.Load(done, flag, 0, 1))
            first = self.f.new_block()
            self.cur.term = Q.Branch(Op.NE, done, Imm(0), self.exit.id, first.id)
            self.start(first)
            self.emit(Q.Store(flag, 0, Imm(1), 1))
        for label in self.info.inits:
            self.call(label, [], result=False)

    # Where variables live, and reading them.

    def var_loc(self, v: VarSym) -> Loc:
        """Where variable v lives, as seen from this routine."""
        if v in self.loc:
            return self.loc[v]
        if v.kind is VarKind.TYPEDCONST or (v.owner is not None and v.owner.level == 0):
            return Global(global_label(v))
        if v in self.ms.var_slot:
            s = self.ms.var_slot[v]
            assert v.owner is not None
            if v.is_ref or (v.kind is VarKind.RESULT and v.owner.returns_string):
                return Ref(Frame(s, v.owner.level))
            return Frame(s, v.owner.level)
        raise AssertionError(f"no location for {v.name}")

    def frame_of(self, level: int) -> Temp | None:
        """The frame pointer of the enclosing routine at ``level`` (None: our own)."""
        if level == self.r.level:
            return None
        assert self.f.link is not None
        fp = self.f.link
        r = self.r.parent
        assert r is not None
        while r.level > level:
            d = self.tmp()
            self.emit(Q.Load(d, self.slot_addr(self.ms.link_slot[r], fp), 0, 8))
            fp = d
            r = r.parent
            assert r is not None
        return fp

    def loc_addr(self, loc: Frame | Global) -> Temp:
        """The address of a variable in a frame slot or in static data."""
        if isinstance(loc, Global):
            d = self.tmp()
            self.emit(Q.Addr(d, loc.label))
            return d
        return self.slot_addr(loc.slot, self.frame_of(loc.level))

    def ref_ptr(self, loc: Ref) -> Temp:
        """The pointer held by a Ref."""
        if isinstance(loc.ptr, Reg):
            return loc.ptr.temp
        d = self.tmp()
        self.emit(Q.Load(d, self.loc_addr(loc.ptr), 0, 8))
        return d

    def var_place(self, v: VarSym) -> tuple[Temp, int]:
        """The address of a variable in memory, as base + offset."""
        loc = self.var_loc(v)
        if isinstance(loc, Ref):
            return (self.ref_ptr(loc), 0)
        if isinstance(loc, Reg):
            raise AssertionError(f"{v.name} lives in a register and has no address")
        return (self.loc_addr(loc), 0)

    def read_var(self, v: VarSym) -> Operand:
        """A scalar variable's value, or an aggregate's address."""
        loc = self.var_loc(v)
        if isinstance(loc, Reg):
            return loc.temp
        b, o = self.var_place(v)
        if not T.is_scalar(v.type):
            return b
        d = self.tmp()
        self.emit(Q.Load(d, b, o, width(v.type)))
        return d

    # Designators: the address of a variable or a part of one.

    def ty(self, e: A.Expr) -> PType:
        """The type the semantic analysis gave e."""
        return self.info.types[e]

    def place(self, e: A.Expr) -> tuple[Temp, int]:
        """A memory-resident designator: its address as base + constant offset."""
        e = self.info.alias.get(e, e)          # U.x is the name x
        match e:
            case A.Name():
                sym = self.info.refs[e]
                if isinstance(sym, WithField):
                    return (self.withs[(sym.with_stmt, sym.index)], sym.offset)
                if isinstance(sym, VarSym):
                    return self.var_place(sym)
                # a string constant or a parameterless function: a value (below)
            case A.Field(base=b, name=n):
                bt = self.ty(b)
                assert isinstance(bt, T.RecordT)
                base, off = self.place(b)
                return (base, Q.signed(off + bt.fields[n][0]))
            case A.Index(base=b, index=ix, rcheck=rc):
                bt = self.ty(b)
                base, off = self.place(b)
                if isinstance(bt, T.StringT):
                    lo, hi, es = 0, bt.maxlen, 1
                else:
                    assert isinstance(bt, T.ArrayT)
                    (lo, hi), es = T.bounds(bt.index), T.size_of(bt.elem)
                v = self.info.consts.get(ix)
                if v is not None:
                    return (base, Q.signed(off + (ordinal_value(v) - lo) * es))
                i = self.value(ix)
                if rc:
                    k = self.bin(Op.SUB, i, Imm(lo)) if lo else i
                    self.emit(Q.Check(RANGE_CHECK, Op.LEU, k, Imm(Q.signed(hi - lo))))
                    lo_off = 0
                else:
                    k, lo_off = i, lo * es
                scaled = self.scale(k, es)
                # an address is 64 bits: lo * es past 2^63 wraps (doc/03-quad.md)
                return (self.bin(Op.ADD, base, scaled), Q.signed(off - lo_off))
            case A.Deref(base=b, rcheck=rc):
                p = self.as_temp(self.value(b))
                if rc:
                    self.emit(Q.Check(NIL_POINTER, Op.NE, p, Imm(0)))
                return (p, 0)
        # An aggregate value that is not a variable (a string function's result, a literal).
        return (self.as_temp(self.value(e)), 0)

    def scale(self, k: Operand, es: int) -> Operand:
        """k times the element size es, with a shift for a power of two."""
        if es == 1:
            return k
        if es & (es - 1) == 0:
            return self.bin(Op.SHL, k, Imm(es.bit_length() - 1))
        return self.bin(Op.MUL, k, Imm(es))

    def address(self, e: A.Expr) -> Temp:
        """The address of a designator, in one temp."""
        b, o = self.place(e)
        return b if o == 0 else self.bin(Op.ADD, b, Imm(o))

    def is_reg(self, e: A.Expr) -> Temp | None:
        """The temp a designator lives in, if it is a variable kept in a temp."""
        e = self.info.alias.get(e, e)
        if isinstance(e, A.Name):
            sym = self.info.refs.get(e)
            if isinstance(sym, VarSym):
                loc = self.var_loc(sym)
                if isinstance(loc, Reg):
                    return loc.temp
        return None

    def store(self, target: A.Expr, v: Operand, t: PType) -> None:
        """Assign a scalar value to a designator."""
        r = self.is_reg(target)
        if r is not None:
            # A one-byte variable kept in a register wraps like the byte in memory would.
            if width(t) == 1 and isinstance(v, Imm):
                self.emit(Q.Copy(r, Imm(v.value & BYTE_MASK)))
            elif width(t) == 1:
                self.emit(Q.Bin(r, Op.AND, v, Imm(BYTE_MASK)))
            else:
                self.emit(Q.Copy(r, v))
            return
        b, o = self.place(target)
        self.emit(Q.Store(b, o, v, width(t)))

    def range_check(self, v: Operand, t: PType) -> None:
        """Check that v is in the range of subrange or enumeration t (error 201)."""
        if isinstance(t, T.SubrangeT) or isinstance(t, T.EnumT):
            lo, hi = T.bounds(t)
            k = self.bin(Op.SUB, v, Imm(lo)) if lo else v
            self.emit(Q.Check(RANGE_CHECK, Op.LEU, k, Imm(Q.signed(hi - lo))))   # unsigned: 2^64 - 1 at most

    # Statements.

    def compound(self, c: A.Compound) -> None:
        """Lower each statement in turn."""
        for s in c.stmts:
            self.stmt(s)

    def stmt(self, s: A.Stmt) -> None:
        """Lower one statement."""
        match s:
            case A.Assign(target=tgt, value=val, rcheck=rc):
                self.assign(tgt, val, rc)
            case A.CallStmt(call=c):
                self.value(c, want_result=False)
            case A.Compound():
                self.compound(s)
            case A.If():
                self.if_(s)
            case A.While():
                self.while_(s)
            case A.Repeat():
                self.repeat(s)
            case A.For():
                self.for_(s)
            case A.Case():
                self.case(s)
            case A.With(records=recs, body=b):
                for k, rec in enumerate(recs):
                    # The record is found once: in `with p^ do`, p may change in the body.
                    self.withs[(s, k)] = self.copy_of(self.address(rec))
                self.stmt(b)
            case A.Empty():
                pass

    def if_(self, s: A.If) -> None:
        """if c then s1 [else s2]: the condition jumps to one of the branches."""
        bt, join = self.f.new_block(), self.f.new_block()
        bf = self.f.new_block() if s.else_ is not None else join
        self.cond(s.cond, bt.id, bf.id)
        self.start(bt)
        self.stmt(s.then)
        if s.else_ is None:
            self.jump_to(join)
            return
        self.end_to(join)
        self.start(bf)
        self.stmt(s.else_)
        self.jump_to(join)

    def while_(self, s: A.While) -> None:
        """while c do body: the test at the top; continue goes back to it."""
        test, body, done = self.f.new_block(), self.f.new_block(), self.f.new_block()
        self.jump_to(test)
        self.cond(s.cond, body.id, done.id)
        self.start(body)
        self.loops.append((done.id, test.id))
        self.stmt(s.body)
        self.loops.pop()
        self.jump_to(test)
        self.start(done)

    def repeat(self, s: A.Repeat) -> None:
        """repeat body until c: the test at the bottom; continue goes to it."""
        body, test, done = self.f.new_block(), self.f.new_block(), self.f.new_block()
        self.jump_to(body)
        self.loops.append((done.id, test.id))
        for x in s.body:
            self.stmt(x)
        self.loops.pop()
        self.jump_to(test)
        self.cond(s.cond, done.id, body.id)
        self.start(done)

    def end_to(self, b: Q.Block) -> None:
        """End the current block with a jump to b; what follows is unreachable until a start()."""
        self.cur.term = Q.Jump(b.id)
        self.cur = self.f.new_block()

    def assign(self, tgt: A.Expr, val: A.Expr, rc: bool) -> None:
        """target := value: a string copy, a scalar store, or a block copy."""
        tt = self.ty(tgt)
        if isinstance(tt, T.StringT):
            src = self.string_addr(val)
            self.rt_proc("str_assign", self.address(tgt), Imm(tt.maxlen), src)
        elif T.is_scalar(tt):
            if isinstance(tt, T.SetT):
                v = self.set_value(val, tt)
            elif isinstance(tt, T.RealT):
                v = self.real_value(val)
            else:
                v = self.value(val)
            if rc:
                self.range_check(v, tt)
            self.store(tgt, v, tt)
        else:
            src = self.as_temp(self.set_value(val, tt) if isinstance(tt, T.SetT) else self.value(val))
            self.copy_block(self.address(tgt), src, tt)

    def copy_block(self, dst: Temp, src: Temp, t: PType) -> None:
        """Copy a value of type t, not a scalar, from address src to dst: word
        by word if it is small (``inline_words``), otherwise with ``__rt_memcpy``."""
        n = inline_words(t)
        if n is None:
            self.rt_proc("memcpy", dst, src, Imm(T.size_of(t)))
            return
        for k in range(n):
            w = self.tmp()
            self.emit(Q.Load(w, src, 8 * k, 8))
            self.emit(Q.Store(dst, 8 * k, w, 8))

    def set_value(self, e: A.Expr, st: T.SetT) -> Operand:
        """A set in st's representation: the bits in a register, or the address of 32 bytes."""
        v = self.value(e)
        et = self.ty(e)
        if not isinstance(et, T.SetT) or T.is_small_set(et) == T.is_small_set(st):
            return v
        if T.is_small_set(st):
            # 32 bytes to a register: elements 0..63 are the first 8 bytes.
            d = self.tmp()
            self.emit(Q.Load(d, self.as_temp(v), 0, 8))
            return d
        # A register to 32 bytes: the bits are bytes 0..7, little-endian; the rest are empty.
        m = self.temp_slot(T.SET_SIZE, 8, "set")
        self.rt_proc("memzero", m, Imm(T.SET_SIZE))
        self.emit(Q.Store(m, 0, v, 8))
        return m

    def for_(self, s: A.For) -> None:
        """for v := lo to hi do body. The loop stops when v equals hi, before
        stepping, so that v never steps past the end of its type."""
        v = self.info.for_vars[s]
        lo = self.value(s.lo)
        hi = self.value(s.hi)
        if width(v.type) == 1 and T.size_of(self.ty(s.hi)) != 1:
            # The bound is converted to the control variable's type, as Turbo Pascal does.
            hi = self.to_byte(hi)
        elif isinstance(hi, int):
            hi = self.copy_of(hi)          # the bound is evaluated once

        # v := lo; if v > hi (v < hi for downto) the body is not run at all.
        var = s.var
        self.store(var, lo, v.type)
        body, step, incr, done = (self.f.new_block() for _ in range(4))
        i = self.value(var)
        self.cur.term = Q.Branch(Op.LT if s.down else Op.GT, i, hi, done.id, body.id)

        self.start(body)
        self.loops.append((done.id, step.id))
        self.stmt(s.body)
        self.loops.pop()

        # continue comes here: stop at hi, otherwise step and go round again.
        self.jump_to(step)
        i = self.value(var)
        self.cur.term = Q.Branch(Op.EQ, i, hi, done.id, incr.id)
        self.start(incr)
        self.store(var, self.bin(Op.SUB if s.down else Op.ADD, i, Imm(1)), v.type)
        self.cur.term = Q.Jump(body.id)
        self.start(done)

    def copy_of(self, t: Temp) -> Temp:
        """A copy of t in a new temp."""
        d = self.tmp()
        self.emit(Q.Copy(d, t))
        return d

    def to_byte(self, v: Operand) -> Operand:
        """v wrapped to one byte, as an assignment to a one-byte variable does."""
        return Imm(v.value & BYTE_MASK) if isinstance(v, Imm) else self.bin(Op.AND, v, Imm(BYTE_MASK))

    def case(self, s: A.Case) -> None:
        """A chain of comparisons, one per label; a range is one unsigned comparison."""
        sel = self.as_temp(self.value(s.expr))
        done = self.f.new_block()
        # Each arm tests its labels in turn; a miss goes on to the next arm.
        for arm in s.arms:
            body, nxt = self.f.new_block(), self.f.new_block()
            for k, (lo, hi) in enumerate(arm.labels):
                last = k == len(arm.labels) - 1
                miss = nxt if last else self.f.new_block()
                a = ordinal_value(self.info.consts[lo])
                if hi is None:
                    self.cur.term = Q.Branch(Op.EQ, sel, Imm(a), body.id, miss.id)
                else:
                    b = ordinal_value(self.info.consts[hi])
                    t = self.bin(Op.SUB, sel, Imm(a)) if a else sel
                    self.cur.term = Q.Branch(Op.LEU, t, Imm(Q.signed(b - a)), body.id, miss.id)
                self.start(miss)
            self.start(body)
            self.stmt(arm.body)
            self.cur.term = Q.Jump(done.id)
            self.start(nxt)
        if s.else_ is not None:
            for x in s.else_:
                self.stmt(x)
        self.jump_to(done)

    # Conditions: jumps to a true and a false block, never a Boolean value.

    def cond(self, e: A.Expr, t: int, f: int) -> None:
        """Jump to t if e is true, to f if it is false."""
        v = self.info.consts.get(e)
        if v is not None:
            self.end(Q.Jump(t if ordinal_value(v) else f))
            return
        match e:
            case A.Unary(op="not", operand=x) if isinstance(T.base_of(self.ty(x)), T.BoolT):
                self.cond(x, f, t)
                return
            case A.Binary(op="and", left=l, right=r) if isinstance(T.base_of(self.ty(l)), T.BoolT):
                mid = self.f.new_block()
                self.cond(l, mid.id, f)
                self.start(mid)
                self.cond(r, t, f)
                return
            case A.Binary(op="or", left=l, right=r) if isinstance(T.base_of(self.ty(l)), T.BoolT):
                mid = self.f.new_block()
                self.cond(l, t, mid.id)
                self.start(mid)
                self.cond(r, t, f)
                return
            case A.Binary(op=op, left=l, right=r) if is_relational(op):
                lt, rt = self.ty(l), self.ty(r)
                if isinstance(lt, T.RealT) or isinstance(rt, T.RealT):
                    self.end(Q.Branch(Op.NE, self.real_compare(op, l, r), Imm(0), t, f))
                    return
                if T.is_scalar(lt) and T.is_scalar(rt) and not isinstance(lt, T.SetT):
                    a, b = self.value(l), self.value(r)
                    self.end(Q.Branch(REL[op], a, b, t, f))
                    return
                if isinstance(lt, T.SetT) and isinstance(rt, T.SetT):
                    self.set_compare(op, l, r, t, f)
                    return
                # Strings (a Char on either side becomes a one-character string).
                c = self.rt("str_cmp", self.string_addr(l), self.string_addr(r))
                self.end(Q.Branch(REL[op], c, Imm(0), t, f))
                return
            case A.Binary(op="in", left=l, right=r):
                self.in_(l, r, t, f)
                return
        x = self.value(e)
        self.end(Q.Branch(Op.NE, x, Imm(0), t, f))

    def set_compare(self, op: A.RelOp, l: A.Expr, r: A.Expr, t: int, f: int) -> None:
        """=, <>, <= (subset) and >= (superset) on sets."""
        if op == ">=":
            op, l, r = "<=", r, l
        st, rt = self.ty(l), self.ty(r)
        assert isinstance(st, T.SetT) and isinstance(rt, T.SetT)
        if T.is_small_set(st) and not T.is_small_set(rt):
            st = rt                  # a set in memory on either side: compare in memory
        a, b = self.set_value(l, st), self.set_value(r, st)
        if T.is_small_set(st):
            if op == "<=":           # a ⊆ b  ⇔  a and not b = 0
                a = self.bin(Op.AND, a, self.bin(Op.XOR, b, Imm(-1)))
                b = Imm(0)
            self.end(Q.Branch(Op.NE if op == "<>" else Op.EQ, a, b, t, f))
            return
        k = self.rt("set_le" if op == "<=" else "set_eq", a, b)
        self.end(Q.Branch(Op.EQ if op == "<>" else Op.NE, k, Imm(0), t, f))

    def in_(self, l: A.Expr, r: A.Expr, t: int, f: int) -> None:
        """x in s: jump to t if it is, to f if not."""
        st = self.ty(r)
        assert isinstance(st, T.SetT)
        r = self.info.alias.get(r, r)
        if isinstance(r, A.Name):
            sym = self.info.refs.get(r)
            if isinstance(sym, ConstSym) and isinstance(sym.value, A.SetCons):
                r = sym.value
        if isinstance(r, A.SetCons) and all(x in self.info.consts and (y is None or y in self.info.consts)
                                           for x, y in r.elems):
            # A constant constructor: a chain of comparisons, as Turbo Pascal does it.
            x = self.as_temp(self.value(l))
            for lo, hi in r.elems:
                nxt = self.f.new_block()
                a = ordinal_value(self.info.consts[lo])
                if hi is None:
                    self.cur.term = Q.Branch(Op.EQ, x, Imm(a), t, nxt.id)
                else:
                    b = ordinal_value(self.info.consts[hi])
                    k = self.bin(Op.SUB, x, Imm(a)) if a else x
                    self.cur.term = Q.Branch(Op.LEU, k, Imm(Q.signed(b - a)), t, nxt.id) if b >= a else Q.Jump(nxt.id)
                self.start(nxt)
            self.end(Q.Jump(f))
            return
        if T.is_small_set(st):
            s = self.value(r)
            x = self.as_temp(self.value(l))
            inrange = self.f.new_block()
            self.end(Q.Branch(Op.LTU, x, Imm(T.SMALL_SET_BITS), inrange.id, f))
            self.start(inrange)
            bit = self.bin(Op.AND, self.bin(Op.SHR, s, x), Imm(1))
            self.end(Q.Branch(Op.NE, bit, Imm(0), t, f))
            return
        s = self.value(r)
        x = self.value(l)
        self.end(Q.Branch(Op.NE, self.rt("set_in", x, s), Imm(0), t, f))

    # Expressions.

    def value(self, e: A.Expr, want_result: bool = True) -> Operand:
        """A scalar's value, or an aggregate's address."""
        v = self.info.consts.get(e)
        t = self.info.types.get(e)
        if v is not None and t is not None:
            if isinstance(v, float):
                return Imm(Q.real_bits(v))
            if isinstance(t, T.StringT) or (isinstance(v, str) and len(v) != 1):
                a = self.tmp()
                self.emit(Q.Addr(a, self.ms.string(v if isinstance(v, str) else chr(v))))
                return a
            return Imm(ordinal_value(v))
        e = self.info.alias.get(e, e)
        match e:
            case A.Name():
                sym = self.info.refs[e]
                if e in self.info.calls:
                    return self.call_expr(e, (), want_result)
                if isinstance(sym, VarSym):
                    return self.read_var(sym)
                if isinstance(sym, WithField):
                    return self.load_place(e)
                if isinstance(sym, ConstSym) and isinstance(sym.value, A.SetCons):
                    return self.set_cons(sym.value)
                raise AssertionError(f"unexpected name {e.id}")
            case A.Field() | A.Index() | A.Deref():
                return self.load_place(e)
            case A.Call(args=args):
                return self.call_expr(e, args, want_result)
            case A.NilLit():
                return Imm(0)
            case A.Unary(op=op, operand=x):
                xv = self.value(x)
                if op == "-" and isinstance(self.ty(x), T.RealT):
                    return self.fbin(Op.FNEG, xv)      # -0.0 for 0.0: not 0 - x
                if op == "-":
                    return self.bin(Op.SUB, Imm(0), xv)
                if op == "+":
                    return xv
                if isinstance(T.base_of(self.ty(x)), T.BoolT):
                    return self.bin(Op.XOR, xv, Imm(1))
                return self.bin(Op.XOR, xv, Imm(-1))
            case A.Binary():
                return self.binary(e)
            case A.SetCons():
                return self.set_cons(e)
            case A.AddrOf(operand=x):
                return self.address(x)
        raise AssertionError(f"cannot lower {e}")

    def load_place(self, e: A.Expr) -> Operand:
        """A designator's value: loaded if scalar, otherwise its address."""
        t = self.ty(e)
        b, o = self.place(e)
        if not T.is_scalar(t):
            return b if o == 0 else self.bin(Op.ADD, b, Imm(o))
        d = self.tmp()
        self.emit(Q.Load(d, b, o, width(t)))
        return d

    def as_bool(self, e: A.Expr) -> Temp:
        """A condition as a value, 0 or 1."""
        d = self.tmp()
        bt, bf, join = self.f.new_block(), self.f.new_block(), self.f.new_block()
        self.cond(e, bt.id, bf.id)
        self.start(bt)
        self.emit(Q.Copy(d, Imm(1)))
        self.end_to(join)
        self.start(bf)
        self.emit(Q.Copy(d, Imm(0)))
        self.jump_to(join)
        return d

    def binary(self, e: A.Binary) -> Operand:
        """The value of a binary operation that is not a condition."""
        op, l, r = e.op, e.left, e.right
        lt, rt = self.ty(l), self.ty(r)
        rest = self.ty(e)
        if isinstance(T.base_of(rest), T.BoolT) and (op in ("and", "or", "in") or (
                op in REL and not (T.is_scalar(lt) and T.is_scalar(rt) and not isinstance(lt, T.SetT)))):
            return self.as_bool(e)
        if is_relational(op) and (isinstance(lt, T.RealT) or isinstance(rt, T.RealT)):
            return self.real_compare(op, l, r)
        if is_relational(op):
            return self.bin(REL[op], self.value(l), self.value(r))
        if isinstance(rest, T.RealT):
            return self.fbin(REAL_ARITH[op], self.real_value(l), self.real_value(r))
        if isinstance(rest, T.StringT):
            a, b = self.string_addr(l), self.string_addr(r)
            dst = self.temp_slot(T.STRING_BUFFER_SIZE, 1, "concat")
            self.rt_proc("str_concat", dst, a, b)
            return dst
        if isinstance(rest, T.SetT):
            a, b = self.set_value(l, rest), self.set_value(r, rest)
            if T.is_small_set(rest):
                if op == "+":
                    return self.bin(Op.OR, a, b)
                if op == "*":
                    return self.bin(Op.AND, a, b)
                return self.bin(Op.AND, a, self.bin(Op.XOR, b, Imm(-1)))
            dst = self.temp_slot(T.SET_SIZE, 8, "set")
            self.rt_proc({"+": "set_union", "*": "set_inter", "-": "set_diff"}[op], dst, a, b)
            return dst
        a, b = self.value(l), self.value(r)
        if op in ("div", "mod"):
            self.emit(Q.Check(DIVISION_BY_ZERO, Op.NE, b, Imm(0)))
            return self.bin(Op.DIV if op == "div" else Op.REM, a, b)
        return self.bin(ARITH[op], a, b)

    def set_cons(self, e: A.SetCons) -> Operand:
        """A set constructor: the bits in a register, or 32 bytes in a temporary slot."""
        st = self.info.set_ctx[e]
        if T.is_small_set(st):
            acc: Operand = Imm(0)
            # An element outside 0..63 adds nothing, as rt_set_range clamps a set
            # in memory to 0..255. A constant one is in range (the semantic analysis).
            for lo, hi in e.elems:
                a = self.value(lo)
                if hi is None:
                    m = self.bin(Op.SHL, Imm(1) if isinstance(a, Imm) else self.bin(Op.LTU, a, Imm(T.SMALL_SET_BITS)), a)
                else:
                    b = self.value(hi)
                    if isinstance(a, Imm) and isinstance(b, Imm):
                        m = self.bin(Op.AND, self.bin(Op.SHL, Imm(-1), a),
                                     self.bin(Op.SHR, Imm(-1), self.bin(Op.SUB, Imm(63), b)))
                    else:
                        m = self.small_range(a, b)
                acc = self.bin(Op.OR, acc, m)
            return acc
        dst = self.temp_slot(T.SET_SIZE, 8, "set")
        self.rt_proc("memzero", dst, Imm(T.SET_SIZE))
        for lo, hi in e.elems:
            a = self.value(lo)
            if hi is None:
                self.rt_proc("set_range", dst, a, a)
            else:
                self.rt_proc("set_range", dst, a, self.value(hi))
        return dst

    def small_range(self, a: Operand, b: Operand) -> Temp:
        """The bits of a..b clamped to 0..63:
            a2 := a; if a2 < 0 then a2 := 0;  b2 := b; if b2 > 63 then b2 := 63;
            m := 0; if a2 <= b2 then m := (-1 shl a2) and (-1 shr (63 - b2))"""
        def clamp(x: Operand, rel: Op, edge: int) -> Temp:
            d = self.tmp()
            self.emit(Q.Copy(d, x))
            fix, join = self.f.new_block(), self.f.new_block()
            self.cur.term = Q.Branch(rel, d, Imm(edge), fix.id, join.id)
            self.start(fix)
            self.emit(Q.Copy(d, Imm(edge)))
            self.jump_to(join)
            return d
        a2, b2 = clamp(a, Op.LT, 0), clamp(b, Op.GT, 63)
        m = self.tmp()
        self.emit(Q.Copy(m, Imm(0)))
        some, join = self.f.new_block(), self.f.new_block()
        self.cur.term = Q.Branch(Op.LE, a2, b2, some.id, join.id)
        self.start(some)
        self.emit(Q.Bin(m, Op.AND, self.bin(Op.SHL, Imm(-1), a2),
                        self.bin(Op.SHR, Imm(-1), self.bin(Op.SUB, Imm(63), b2))))
        self.jump_to(join)
        return m

    def string_addr(self, e: A.Expr) -> Temp:
        """The address of a string value; a Char is made a one-character string."""
        t = self.ty(e)
        if isinstance(t, T.StringT):
            return self.as_temp(self.value(e))
        # A Char where a string is wanted: a one-character string in the frame.
        c = self.value(e)
        d = self.temp_slot(2, 1, "char")
        self.emit(Q.Store(d, 0, Imm(1), 1))
        self.emit(Q.Store(d, 1, c, 1))
        return d

    # Calls of routines and builtins.

    def call_expr(self, e: A.Expr, args: tuple[A.Arg, ...], want_result: bool) -> Operand:
        """A call of a routine or a builtin; its value (Imm(0) for a procedure)."""
        target = self.info.calls[e]
        if isinstance(target, BuiltinSym):
            return self.builtin(e, target.name, args)
        r = target
        argv: list[Operand] = []
        result: Temp | None = None
        if r.returns_string:
            # The caller provides the buffer for a string result, as a hidden first argument.
            result = self.temp_slot(T.STRING_BUFFER_SIZE, 1, "result")
            argv.append(result)
        rc = isinstance(e, A.Call) and e.rcheck
        for a, p in zip(args, r.params):
            argv.append(self.argument(a, p, rc))

        # A nested routine gets the frame of its parent as the static link.
        link: Operand | None = None
        if r.has_link:
            assert r.parent is not None
            fp = self.frame_of(r.parent.level)
            if fp is None:
                fp = self.tmp()
                self.emit(Q.FrameAddr(fp, None))
            link = fp

        self.ms.sign(r.label, *signature(r))
        if result is not None:
            self.call(r.label, argv, result=False, link=link)
            return result
        d = self.call(r.label, argv, result=r.result is not None, link=link)
        return d if d is not None else Imm(0)

    def argument(self, a: A.Arg, p: VarSym, rc: bool) -> Operand:
        """The operand passed for parameter p: an address for a var parameter
        or an aggregate, a value otherwise. Under {$R+} (rc) a value for a
        subrange or enumeration is checked, as in an assignment."""
        if p.mode == "var":
            return self.address(a.expr)
        if isinstance(p.type, T.StringT) and p.mode == "const":
            return self.const_string(a.expr, p.type.maxlen)
        if isinstance(p.type, T.StringT):
            return self.string_addr(a.expr)
        if isinstance(p.type, T.SetT):
            v = self.set_value(a.expr, p.type)
            return v if T.is_small_set(p.type) else self.as_temp(v)
        if not T.is_scalar(p.type):
            return self.as_temp(self.value(a.expr))
        if isinstance(p.type, T.RealT):
            return self.real_value(a.expr)
        v = self.value(a.expr)
        if rc:
            self.range_check(v, p.type)
        if width(p.type) == 1 and T.size_of(self.ty(a.expr)) != 1:
            # Passing a value parameter is an assignment: a wider value wraps to the byte.
            return self.to_byte(v)
        return v

    def const_string(self, e: A.Expr, n: int) -> Temp:
        """The address passed for a const string parameter of maximum length n.
        const means a value parameter, so the callee must see n + 1 bytes of
        its own, cut to n characters and defined up to s[n]: a constant is
        put in the read-only data padded with zeros; a string variable of
        maximum length n is passed by address; any other is copied into a
        zeroed slot. A var string parameter is copied too: its type's maximum
        length is only a lower bound, as a longer string may be passed for it."""
        v = self.info.consts.get(e)
        if isinstance(v, (str, int)) and not isinstance(v, bool):
            text = v if isinstance(v, str) else chr(v)
            a = self.tmp()
            self.emit(Q.Addr(a, self.ms.string(text[:n], n + 1)))
            return a
        src = self.string_addr(e)
        t = self.ty(e)
        if (t.maxlen if isinstance(t, T.StringT) else 1) == n and not self.var_string_param(e):
            return src
        d = self.temp_slot(n + 1, 1, "const")
        self.rt_proc("memzero", d, Imm(n + 1))
        self.rt_proc("str_assign", d, Imm(n), src)
        return d

    def var_string_param(self, e: A.Expr) -> bool:
        """Is e a var string parameter? It may hold more characters than its
        type's maximum length (semant.same_for_var lets a longer string pass)."""
        e = self.info.alias.get(e, e)
        sym = self.info.refs.get(e) if isinstance(e, A.Name) else None
        return isinstance(sym, VarSym) and sym.kind is VarKind.PARAM and sym.mode == "var"

    def builtin(self, e: A.Expr, name: str, args: tuple[A.Arg, ...]) -> Operand:
        """A call of a builtin: inline code or a call of the runtime. A procedure gives Imm(0)."""
        x = args[0].expr if args else None
        if name in BUILTIN_STATEMENTS:
            self.builtin_statement(name, args, isinstance(e, A.Call) and e.rcheck)
            return Imm(0)
        if x is None:
            raise error(e.pos if hasattr(e, "pos") else Pos(0, 0), f"builtin {name} not lowered")
        if name in ("ord", "chr", "cast", "succ", "pred"):
            return self.ordinal_builtin(e, name, x)
        if name in ("realbits", "bitsreal", "sqrt", "trunc") or name in REAL_FUNCTIONS or (
                name in ("abs", "sqr") and isinstance(self.ty(x), T.RealT)):
            return self.real_builtin(name, x)
        if name in ("abs", "sqr", "odd"):
            return self.integer_builtin(name, x)
        if name in ("upcase", "length", "copy", "pos"):
            return self.string_builtin(name, args, x)
        raise error(e.pos if hasattr(e, "pos") else Pos(0, 0), f"builtin {name} not lowered")

    def builtin_statement(self, name: str, args: tuple[A.Arg, ...], rc: bool) -> None:
        """The builtin procedures: input and output, Inc and Dec, the jumps
        (Break, Continue, Exit), the run-time errors and the heap. rc: {$R+}
        was in force at the call."""
        x = args[0].expr if args else None
        match name:
            case "write" | "writeln":
                self.write(args)
                if name == "writeln":
                    self.rt_proc("writeln")
            case "read" | "readln":
                self.read(args, rc)
                if name == "readln":
                    self.rt_proc("readln")
            case "inc" | "dec":
                assert x is not None
                step = self.value(args[1].expr) if len(args) == 2 else Imm(1)
                self.increment(x, Op.ADD if name == "inc" else Op.SUB, step)
            case "break" | "continue":
                brk, cont = self.loops[-1]
                self.end(Q.Jump(brk if name == "break" else cont))
            case "exit":
                self.end(Q.Jump(self.exit.id))
            case "runerror":
                # A check that always fails; semant made sure the code is a constant.
                assert x is not None
                code = self.info.consts[x]
                assert Q.is_check_code(code)
                self.emit(Q.Check(code, Op.NE, Imm(0), Imm(0)))
            case "halt":
                self.rt_proc("halt", self.value(x) if x is not None else Imm(0))
            case "new":
                assert x is not None
                pt = self.ty(x)
                assert isinstance(pt, T.PointerT) and pt.target is not None
                self.store(x, self.rt("new", Imm(T.size_of(pt.target))), pt)
            case "dispose":
                pass
            case "str":
                assert x is not None
                st = self.ty(args[1].expr)
                assert isinstance(st, T.StringT)
                if isinstance(self.ty(x), T.RealT):
                    self.lib("StrReal", *self.real_format(args[0]), self.address(args[1].expr), Imm(st.maxlen))
                else:
                    w = self.value(args[0].width) if args[0].width is not None else Imm(0)
                    v = self.value(x)
                    self.rt_proc("int_str", v, self.address(args[1].expr), Imm(st.maxlen), w)

    def ordinal_builtin(self, e: A.Expr, name: str, x: A.Expr) -> Operand:
        """Ord, Chr, a cast and Succ, Pred: no code but the step, or the
        wrap of a wider value to a byte (as when folded)."""
        if name in ("succ", "pred"):
            return self.bin(Op.ADD if name == "succ" else Op.SUB, self.value(x), Imm(1))
        if name in ("chr", "cast") and T.size_of(self.ty(e)) == 1 and T.size_of(self.ty(x)) != 1:
            return self.to_byte(self.value(x))
        return self.value(x)

    def real_builtin(self, name: str, x: A.Expr) -> Operand:
        """The builtins of reals: inline (Abs, Sqr, Sqrt, Trunc, the bits) or a
        call of SysReal."""
        match name:
            case "realbits":
                return self.fbin(Op.F2B, self.real_value(x))
            case "bitsreal":
                return self.fbin(Op.B2F, self.value(x))
            case "abs":
                return self.fbin(Op.FABS, self.value(x))
            case "sqr":
                v = self.as_temp(self.value(x))
                return self.fbin(Op.FMUL, v, v)
            case "sqrt":
                return self.sqrt(self.real_value(x))
            case "trunc":
                return self.trunc(self.real_value(x))
        return self.lib_function(REAL_FUNCTIONS[name], self.real_value(x))

    def integer_builtin(self, name: str, x: A.Expr) -> Operand:
        """Abs, Sqr and Odd of an integer."""
        if name == "abs":
            # (x xor s) - s with s the sign of x, all ones or zero: no branch.
            v = self.value(x)
            s = self.bin(Op.SAR, v, Imm(63))
            return self.bin(Op.SUB, self.bin(Op.XOR, v, s), s)
        if name == "sqr":
            v = self.as_temp(self.value(x))
            return self.bin(Op.MUL, v, v)
        return self.bin(Op.AND, self.value(x), Imm(1))

    def string_builtin(self, name: str, args: tuple[A.Arg, ...], x: A.Expr) -> Operand:
        """UpCase, Length, Copy and Pos."""
        match name:
            case "upcase":
                return self.rt("upcase", self.value(x))
            case "length":
                if not isinstance(self.ty(x), T.StringT):
                    return Imm(1)
                d = self.tmp()
                self.emit(Q.Load(d, self.string_addr(x), 0, 1))
                return d
            case "copy":
                dst = self.temp_slot(T.STRING_BUFFER_SIZE, 1, "copy")
                self.rt_proc("str_copy", dst, self.string_addr(x), self.value(args[1].expr),
                             self.value(args[2].expr))
                return dst
        return self.rt("str_pos", self.string_addr(x), self.string_addr(args[1].expr))

    def write(self, args: tuple[A.Arg, ...]) -> None:
        """Write each argument with the runtime routine for its type."""
        for a in args:
            t = self.ty(a.expr)
            if isinstance(t, T.RealT):
                self.lib("WriteReal", *self.real_format(a))
                continue

            w = self.value(a.width) if a.width is not None else Imm(0)
            if isinstance(t, T.StringT):
                self.rt_proc("write_str", self.string_addr(a.expr), w)
            elif isinstance(T.base_of(t), T.CharT):
                self.rt_proc("write_char", self.value(a.expr), w)
            elif isinstance(T.base_of(t), T.BoolT):
                self.rt_proc("write_bool", self.value(a.expr), w)
            else:
                self.rt_proc("write_int", self.value(a.expr), w)

    def read(self, args: tuple[A.Arg, ...], rc: bool) -> None:
        """Read each argument: a string, a Char or an integer; under {$R+} (rc)
        a value for a subrange is checked, as in an assignment."""
        for a in args:
            t = self.ty(a.expr)
            if isinstance(t, T.StringT):
                self.rt_proc("read_str", self.address(a.expr), Imm(t.maxlen))
            else:
                v = self.rt("read_char" if isinstance(T.base_of(t), T.CharT) else "read_int")
                if rc:
                    self.range_check(v, t)
                self.store(a.expr, v, t)

    def increment(self, x: A.Expr, op: Op, step: Operand) -> None:
        """Inc and Dec: x := x op step, loading and storing x once if it is in memory."""
        t = self.ty(x)
        r = self.is_reg(x)
        if r is not None:
            self.store(x, self.bin(op, r, step), t)
            return
        b, o = self.place(x)
        old = self.tmp()
        self.emit(Q.Load(old, b, o, width(t)))
        self.emit(Q.Store(b, o, self.bin(op, old, step), width(t)))


INLINE_WORDS = 8        # a record or array of at most this many words is copied and zeroed inline


def inline_words(t: PType) -> int | None:
    """The number of 8-byte words of a record or array value that is copied
    and zeroed by loads and stores of whole words rather than by
    ``__rt_memcpy`` and ``__rt_memzero``: one 8-byte aligned, of a size a
    multiple of 8 and at most ``INLINE_WORDS`` words. Otherwise None.

    Any two values of one type are the same place or do not overlap, so
    copying word by word is the byte copy. Sets and strings keep their
    calls, which -O rewrites as whole statements (opt/inplace.py)."""
    if not isinstance(t, (T.RecordT, T.ArrayT)) or T.align_of(t) < 8:
        return None
    n = T.size_of(t)
    return n // 8 if n % 8 == 0 and 0 < n <= 8 * INLINE_WORDS else None


def width(t: PType) -> Q.Width:
    """The width of a scalar in memory: one byte or eight."""
    return 1 if T.size_of(t) == 1 else 8
