"""Quad IR: three-address code in a control-flow graph of basic blocks (doc/03-quad.md).

Entry points: the instructions (``Bin`` ... ``Phi``, ``Branch``, ``Jump``,
``Ret``), ``Block``, ``Function`` and ``Module``; ``evaluate`` (the meaning
of every operator, shared by the interpreter and constant folding); ``uses``,
``defs``, ``map_operands``, ``successors``, ``predecessors``; and
``show_function`` for --dump. Textbook: quadruples in basic blocks, Aho,
Lam, Sethi and Ullman, Compilers, §6.2 and §8.4; Appel, ch. 7-8.

Every operand is an atom, a temp or an immediate. Every block ends in
exactly one terminator, and a Branch names both of its targets, so the
order of the blocks carries no meaning until ``layout`` chooses one.

Run-time checks are instructions of their own (``Check``) rather than
branches to an error label, so that an optimisation that proves a check
can never fail removes it by deleting one instruction.

Arithmetic is that of RV64: 64-bit two's complement, ``DIV`` and ``REM``
are total (division by zero gives -1 and the dividend), and shift
amounts are taken modulo 64.

A temp holds 64 bits and has no type. A real is the bit pattern of an IEEE
754 double, and the operators whose names begin with ``f`` read their
operands, and write their result, as doubles: ``f+ f- f* f/`` and ``fsqrt``
round to nearest, ties to even, as the hardware of every target does, and
never trap (1/0 is an infinity, 0/0 a NaN); ``f== f< f<=`` give 0 or 1 and
are false when either side is a NaN; ``i2f`` converts an integer, rounding;
``f2i`` truncates (only after a ``Check`` has made sure the value fits);
``fbits`` and ``bitsf`` change nothing but the register class. A NaN they
make is always 0x7FF8000000000000: no output shows one but as ``NaN``, and
then constant folding gives the same bits everywhere. The back end finds
which temps are reals from these operators (``fclass.py``).
"""

from __future__ import annotations

import math
import struct
from dataclasses import dataclass, field
from enum import Enum
from collections.abc import Callable
from typing import Literal, TypeIs, dataclass_transform

type Temp = int
type BlockId = int
type SlotId = int

# A memory access is one byte or eight.
type Width = Literal[1, 8]

# The run-time error a Check raises: 200 division by zero, 201 range check,
# 204 nil pointer, 207 invalid floating-point operation; RunError also raises
# 106 (invalid numeric format) and 203 (heap overflow). They are Turbo
# Pascal's codes, printed by the runtime.
type CheckCode = Literal[106, 200, 201, 203, 204, 207]
CHECK_CODES: tuple[CheckCode, ...] = (106, 200, 201, 203, 204, 207)
DIVISION_BY_ZERO: CheckCode = 200
RANGE_CHECK: CheckCode = 201
NIL_POINTER: CheckCode = 204
INVALID_FLOAT_OP: CheckCode = 207


def is_check_code(v: object) -> TypeIs[CheckCode]:
    """Is v the code of a run-time error that a Check can raise?"""
    return v in CHECK_CODES

MASK = (1 << 64) - 1        # the low 64 bits: a value as unsigned


@dataclass(frozen=True, slots=True)
class Imm:
    """An immediate operand: a 64-bit signed constant."""
    value: int

    def __str__(self) -> str:
        return str(self.value)


type Operand = Temp | Imm


class Op(Enum):
    """The binary operators and relations. Each value is how it is printed in dumps."""
    ADD = "+"
    SUB = "-"
    MUL = "*"
    DIV = "div"
    REM = "rem"
    AND = "and"
    OR = "or"
    XOR = "xor"
    SHL = "shl"
    SHR = "shr"      # logical
    SAR = "sar"      # arithmetic
    EQ = "=="
    NE = "!="
    LT = "<"
    LE = "<="
    GT = ">"
    GE = ">="
    LTU = "<u"
    LEU = "<=u"
    GTU = ">u"
    GEU = ">=u"
    # reals (the operands and the result are bit patterns of doubles)
    FADD = "f+"
    FSUB = "f-"
    FMUL = "f*"
    FDIV = "f/"
    FEQ = "f=="      # 0 or 1
    FLT = "f<"
    FLE = "f<="
    FNEG = "fneg"    # one operand: b is 0
    FABS = "fabs"
    FSQRT = "fsqrt"
    I2F = "i2f"      # integer to real
    F2I = "f2i"      # real to integer, truncated
    F2B = "fbits"    # a real's bits, as an integer
    B2F = "bitsf"    # an integer's bits, as a real


# The operators that take one operand (the second is Imm(0)), the ones whose
# result is a real, and the ones whose operands are reals.
UNARY = frozenset({Op.FNEG, Op.FABS, Op.FSQRT, Op.I2F, Op.F2I, Op.F2B, Op.B2F})
REAL_RESULT = frozenset({Op.FADD, Op.FSUB, Op.FMUL, Op.FDIV, Op.FNEG, Op.FABS, Op.FSQRT, Op.I2F, Op.B2F})
REAL_OPERANDS = frozenset({Op.FADD, Op.FSUB, Op.FMUL, Op.FDIV, Op.FEQ, Op.FLT, Op.FLE, Op.FNEG, Op.FABS,
                           Op.FSQRT, Op.F2I, Op.F2B})

# The one NaN that Sable makes (the quiet NaN with no payload).
NAN_BITS = 0x7FF8000000000000


def to_real(v: int) -> float:
    """The double whose bits are v (a signed 64-bit integer)."""
    return float(struct.unpack("<d", struct.pack("<q", signed(v)))[0])


def real_bits(x: float) -> int:
    """The bits of x as a signed 64-bit integer; every NaN is NAN_BITS."""
    if math.isnan(x):
        return NAN_BITS
    return int(struct.unpack("<q", struct.pack("<d", x))[0])


def real_div(x: float, y: float) -> float:
    """x / y as IEEE 754 divides (Python raises on a zero divisor)."""
    if y == 0:
        if x == 0 or math.isnan(x):
            return math.nan
        return math.copysign(math.inf, x) * math.copysign(1.0, y)
    return x / y


def real_to_int(x: float) -> int:
    """f2i: x truncated; outside the 64-bit integers (or NaN), the smallest
    integer. Compiled code checks the range first (run-time error 207), so
    which value this is does not matter, only that it is the same everywhere."""
    if not -9223372036854775808.0 <= x < 9223372036854775808.0:
        return -(1 << 63)
    return math.trunc(x)


def evaluate_real(op: Op, a: int, b: int) -> int:
    """The meaning of an operator on reals, on the operands' bits."""
    x, y = to_real(a), to_real(b)
    match op:
        case Op.FADD:
            return real_bits(x + y)
        case Op.FSUB:
            return real_bits(x - y)
        case Op.FMUL:
            return real_bits(x * y)
        case Op.FDIV:
            return real_bits(real_div(x, y))
        case Op.FEQ:
            return int(x == y)
        case Op.FLT:
            return int(x < y)
        case Op.FLE:
            return int(x <= y)
        case Op.FNEG:
            return real_bits(-x) if not math.isnan(x) else NAN_BITS
        case Op.FABS:
            return real_bits(abs(x))
        case Op.FSQRT:
            return real_bits(math.sqrt(x)) if x >= 0 or x == 0 else NAN_BITS
        case Op.I2F:
            return real_bits(float(signed(a)))
        case Op.F2I:
            return real_to_int(x)
        case Op.F2B | Op.B2F:
            return signed(a)
    raise AssertionError(op)


def show_real(v: int) -> str:
    """A real operand in a dump: as Python's repr writes the double."""
    x = to_real(v)
    return "nan" if math.isnan(x) else repr(x)


# The relations; NEGATE gives the opposite one, SWAP the one with operands exchanged.
RELS = (Op.EQ, Op.NE, Op.LT, Op.LE, Op.GT, Op.GE, Op.LTU, Op.LEU, Op.GTU, Op.GEU)
NEGATE = {Op.EQ: Op.NE, Op.NE: Op.EQ, Op.LT: Op.GE, Op.GE: Op.LT, Op.LE: Op.GT, Op.GT: Op.LE,
          Op.LTU: Op.GEU, Op.GEU: Op.LTU, Op.LEU: Op.GTU, Op.GTU: Op.LEU}
SWAP = {Op.EQ: Op.EQ, Op.NE: Op.NE, Op.LT: Op.GT, Op.GT: Op.LT, Op.LE: Op.GE, Op.GE: Op.LE,
        Op.LTU: Op.GTU, Op.GTU: Op.LTU, Op.LEU: Op.GEU, Op.GEU: Op.LEU}


def signed(v: int) -> int:
    """v as a 64-bit two's-complement integer."""
    v &= MASK
    return v - (1 << 64) if v >> 63 else v


def evaluate(op: Op, a: int, b: int) -> int:
    """The meaning of every binary operator, as RV64 computes it."""
    if op in REAL_RESULT or op in REAL_OPERANDS:
        return evaluate_real(op, a, b)
    return evaluate_int(op, a, b)


def evaluate_int(op: Op, a: int, b: int) -> int:
    """The meaning of an operator on integers (64-bit two's complement)."""
    ua, ub = a & MASK, b & MASK
    match op:
        case Op.ADD:
            return signed(a + b)
        case Op.SUB:
            return signed(a - b)
        case Op.MUL:
            return signed(a * b)
        case Op.DIV:
            if b == 0:
                return -1
            if a == -(1 << 63) and b == -1:
                return a
            q = abs(a) // abs(b)
            return q if (a < 0) == (b < 0) else -q
        case Op.REM:
            if b == 0:
                return a
            if a == -(1 << 63) and b == -1:
                return 0
            r = abs(a) % abs(b)
            return r if a >= 0 else -r
        case Op.AND:
            return a & b
        case Op.OR:
            return a | b
        case Op.XOR:
            return a ^ b
        case Op.SHL:
            return signed(ua << (ub & 63))
        case Op.SHR:
            return signed(ua >> (ub & 63))
        case Op.SAR:
            return a >> (ub & 63)
        case Op.EQ:
            return int(a == b)
        case Op.NE:
            return int(a != b)
        case Op.LT:
            return int(a < b)
        case Op.LE:
            return int(a <= b)
        case Op.GT:
            return int(a > b)
        case Op.GE:
            return int(a >= b)
        case Op.LTU:
            return int(ua < ub)
        case Op.LEU:
            return int(ua <= ub)
        case Op.GTU:
            return int(ua > ub)
        case Op.GEU:
            return int(ua >= ub)
    raise AssertionError(op)


# The instructions. They are mutable, compared by identity, and every
# operand is a temp or an immediate.

@dataclass_transform(eq_default=False)
def ins[C](cls: type[C]) -> type[C]:
    """Make an instruction class: a mutable dataclass compared by identity."""
    return dataclass(eq=False, slots=True)(cls)


@ins
class Bin:
    """dst := a op b."""
    dst: Temp
    op: Op
    a: Operand
    b: Operand


@ins
class Copy:
    """dst := src."""
    dst: Temp
    src: Operand


@ins
class Load:
    """dst := the width bytes at base + off (one byte is zero-extended)."""
    dst: Temp
    base: Temp
    off: int
    width: Width


@ins
class Store:
    """The width bytes at base + off := src (one byte: its low byte)."""
    base: Temp
    off: int
    src: Operand
    width: Width


@ins
class FrameAddr:
    """The address of a frame slot. With ``base`` None, of the current frame;
    otherwise ``base`` holds the frame pointer of an enclosing routine.
    With ``slot`` None, the frame pointer itself."""
    dst: Temp
    slot: SlotId | None
    base: Temp | None = None


@ins
class Addr:
    """dst := the address of a global symbol."""
    dst: Temp
    sym: str


@ins
class Call:
    """dst := fn(args); dst is None for a procedure."""
    dst: Temp | None
    fn: str
    args: list[Operand]
    link: Operand | None = None     # the static link, for nested routines


@ins
class Check:
    """Trap with run-time error ``code`` unless ``a rel b``."""
    code: CheckCode
    rel: Op
    a: Operand
    b: Operand


@ins
class Phi:
    """dst := the operand for the predecessor control came from (SSA only)."""
    dst: Temp
    args: dict[BlockId, Operand]


type Quad = Bin | Copy | Load | Store | FrameAddr | Addr | Call | Check | Phi


@ins
class Branch:
    """if a rel b goto then else goto else_."""
    rel: Op
    a: Operand
    b: Operand
    then: BlockId
    else_: BlockId


@ins
class Jump:
    """goto target."""
    target: BlockId


@ins
class Ret:
    """Return, with a value for a function."""
    value: Operand | None


type Term = Branch | Jump | Ret


@dataclass(eq=False, slots=True)
class Block:
    """A basic block: φ-functions, then straight-line code, then one terminator."""
    id: BlockId
    phis: list[Phi] = field(default_factory=list)
    body: list[Quad] = field(default_factory=list)
    term: Term = field(default_factory=lambda: Ret(None))


@dataclass(slots=True)
class Slot:
    """A piece of memory in a routine's frame."""
    size: int
    align: int
    name: str = ""


@dataclass(eq=False, slots=True)
class Function:
    """A routine in Quad IR: its parameters, frame slots and blocks."""
    name: str
    params: list[Temp]
    link: Temp | None
    entry: BlockId
    blocks: dict[BlockId, Block]
    slots: dict[SlotId, Slot]
    next_temp: int
    next_block: int
    has_calls: bool = False
    loop_depth: dict[BlockId, int] = field(default_factory=dict)
    # the module uses reals: temps 32..63 are the floating-point registers, and
    # virtual temps start at 64 instead of 32 (doc/23-real.md)
    fregs: bool = False
    # the virtual temps that selection put in floating-point registers (fclass)
    freal: set[Temp] = field(default_factory=set)

    @property
    def phys(self) -> int:
        """The temps below this are machine registers."""
        return 64 if self.fregs else 32

    def new_temp(self) -> Temp:
        """A temp not used anywhere yet."""
        t = self.next_temp
        self.next_temp += 1
        return t

    def new_block(self) -> Block:
        """A new, empty block, added to the function."""
        b = Block(self.next_block)
        self.next_block += 1
        self.blocks[b.id] = b
        return b


@dataclass(slots=True)
class Data:
    """A global variable, typed constant or string literal."""
    label: str
    size: int
    align: int
    init: bytes | None      # None: zero-initialised (.bss)
    readonly: bool = False


@dataclass(slots=True)
class Module:
    """A whole program or unit: its functions and its static data."""
    functions: list[Function]
    data: list[Data]
    main: str
    exports: list[str] = field(default_factory=list)   # labels made .globl (a unit's interface)
    # The routines with a real parameter or result, defined here or called from
    # here: which of the arguments (in the order of Call.args, as Function.params)
    # are reals, and whether the result is one. The calling convention passes
    # those in floating-point registers.
    fsig: dict[str, FSig] = field(default_factory=dict)


# Which arguments of a routine are reals, and whether its result is one.
type FSig = tuple[tuple[bool, ...], bool]


# What an instruction reads, writes and jumps to.

def successors(t: Term) -> list[BlockId]:
    """The blocks a terminator can go to, without repeats."""
    match t:
        case Branch(then=a, else_=b):
            return [a, b] if a != b else [a]
        case Jump(target=a):
            return [a]
        case Ret():
            return []


def predecessors(f: Function) -> dict[BlockId, list[BlockId]]:
    """For each block, the blocks that jump or branch to it."""
    preds: dict[BlockId, list[BlockId]] = {b: [] for b in f.blocks}
    for b in f.blocks.values():
        for s in successors(b.term):
            preds[s].append(b.id)
    return preds


def operands(q: Quad | Term) -> list[Operand]:
    """The operands an instruction reads, in order."""
    match q:
        case Bin(a=a, b=b) | Check(a=a, b=b) | Branch(a=a, b=b):
            return [a, b]
        case Copy(src=s):
            return [s]
        case Load(base=b):
            return [b]
        case Store(base=b, src=s):
            return [b, s]
        case FrameAddr(base=b):
            return [] if b is None else [b]
        case Addr():
            return []
        case Call(args=args, link=l):
            return list(args) + ([l] if l is not None else [])
        case Phi(args=args):
            return list(args.values())
        case Jump():
            return []
        case Ret(value=v):
            return [] if v is None else [v]


def uses(q: Quad | Term) -> list[Temp]:
    """The temps an instruction reads."""
    return [o for o in operands(q) if isinstance(o, int)]


def defs(q: Quad | Term) -> list[Temp]:
    """The temps an instruction writes (at most one)."""
    match q:
        case Bin(dst=d) | Copy(dst=d) | Load(dst=d) | FrameAddr(dst=d) | Addr(dst=d) | Phi(dst=d):
            return [d]
        case Call(dst=d):
            return [] if d is None else [d]
    return []


def map_operands(q: Quad | Term, f: Callable[[Operand], Operand]) -> None:
    """Replace every operand x by f(x), in place.

    A base address must stay a temp: where f gives an immediate for one,
    the base is left as it was (its definition then stays live).
    """
    def base(t: Temp) -> Temp:
        r = f(t)
        return r if isinstance(r, int) else t

    match q:
        case Bin() | Check() | Branch():
            q.a, q.b = f(q.a), f(q.b)
        case Copy():
            q.src = f(q.src)
        case Load():
            q.base = base(q.base)
        case Store():
            q.base, q.src = base(q.base), f(q.src)
        case FrameAddr() if q.base is not None:
            q.base = base(q.base)
        case Call():
            q.args = [f(a) for a in q.args]
            if q.link is not None:
                q.link = f(q.link)
        case Phi():
            q.args = {k: f(v) for k, v in q.args.items()}
        case Ret() if q.value is not None:
            q.value = f(q.value)


def is_pure(q: Quad) -> bool:
    """No effect but defining its destination: may be removed if unused, moved if invariant."""
    return isinstance(q, (Bin, Copy, FrameAddr, Addr, Phi))


# Printing, for --dump.

def show_operand(o: Operand) -> str:
    """%7 for a temp, the number for an immediate."""
    return str(o.value) if isinstance(o, Imm) else f"%{o}"


def show_value(o: Operand) -> str:
    """Like ``show_operand``, but an immediate is the bits of a real."""
    return show_real(o.value) if isinstance(o, Imm) else f"%{o}"


def show_real_quad(q: Quad | Term, reals: set[Temp], fsig: dict[str, FSig] | None,
                   real_ret: bool) -> str | None:
    """``q`` when one of its constants is a real (``show_quad``), else None."""
    match q:
        case Copy(dst=d, src=Imm() as x) if d in reals:
            return f"%{d} = {show_value(x)}"
        case Call(dst=d, fn=fn, args=args, link=l) if fsig is not None and fn in fsig:
            lk = "" if l is None else f" link {show_operand(l)}"
            real_args = fsig[fn][0]
            shown = [show_value(a) if real else show_operand(a) for a, real in zip(args, real_args)]
            call = f"call {fn}({', '.join(shown)}){lk}"
            return call if d is None else f"%{d} = {call}"
        case Ret(value=Imm() as v) if real_ret:
            return f"ret {show_value(v)}"
        case Phi(dst=d, args=args) if d in reals:
            return f"%{d} = φ(" + ", ".join(f"B{k}: {show_value(v)}" for k, v in args.items()) + ")"
    return None


def show_quad(q: Quad | Term, reals: set[Temp] | None = None, fsig: dict[str, FSig] | None = None,
              real_ret: bool = False) -> str:
    """One instruction as a line of a dump.

    ``reals`` (the temps that hold reals, ``fclass``) and ``fsig`` show the
    constants that are reals as reals: copied into a real temp, passed as a
    real argument, returned as a real result."""
    s = show_operand
    if reals is not None:
        shown = show_real_quad(q, reals, fsig, real_ret)
        if shown is not None:
            return shown

    match q:
        case Bin(dst=d, op=op, a=a) if op in UNARY:
            operand = show_value(a) if op in REAL_OPERANDS else s(a)
            return f"%{d} = {op.value} {operand}"
        case Bin(dst=d, op=op, a=a, b=b) if op in REAL_OPERANDS:
            return f"%{d} = {show_value(a)} {op.value} {show_value(b)}"
        case Bin(dst=d, op=op, a=a, b=b):
            return f"%{d} = {s(a)} {op.value} {s(b)}"
        case Copy(dst=d, src=x):
            return f"%{d} = {s(x)}"
        case Load(dst=d, base=b, off=o, width=w):
            return f"%{d} = load{w} [%{b} + {o}]"
        case Store(base=b, off=o, src=x, width=w):
            return f"store{w} [%{b} + {o}] = {s(x)}"
        case FrameAddr(dst=d, slot=sl, base=b):
            where = "fp" if b is None else f"%{b}"
            return f"%{d} = frameaddr {where}" + ("" if sl is None else f" slot{sl}")
        case Addr(dst=d, sym=n):
            return f"%{d} = addr {n}"
        case Call(dst=d, fn=fn, args=args, link=l):
            lk = "" if l is None else f" link {s(l)}"
            call = f"call {fn}({', '.join(s(a) for a in args)}){lk}"
            return call if d is None else f"%{d} = {call}"
        case Check(code=c, rel=r, a=a, b=b):
            return f"check{c} {s(a)} {r.value} {s(b)}"
        case Phi(dst=d, args=args):
            return f"%{d} = φ(" + ", ".join(f"B{k}: {s(v)}" for k, v in args.items()) + ")"
        case Branch(rel=r, a=a, b=b, then=t, else_=e):
            return f"if {s(a)} {r.value} {s(b)} goto B{t} else B{e}"
        case Jump(target=t):
            return f"jump B{t}"
        case Ret(value=v):
            return "ret" if v is None else f"ret {s(v)}"


def show_function(f: Function, fsig: dict[str, FSig] | None = None) -> str:
    """A function as printed by --dump: a heading, then each block.

    With the module's ``fsig``, a routine of a module with reals shows its
    real constants as reals (``show_quad``)."""
    reals: set[Temp] | None = None
    if fsig is not None and f.fregs:
        from .fclass import real_temps
        reals = real_temps(f, fsig)
    real_ret = fsig is not None and f.name in fsig and fsig[f.name][1]

    lines = [f"function {f.name}({', '.join(f'%{p}' for p in f.params)})"
             + ("" if f.link is None else f" link %{f.link}")]
    for b in f.blocks.values():
        lines.append(f"B{b.id}:")
        for q in [*b.phis, *b.body, b.term]:
            lines.append("    " + show_quad(q, reals, fsig, real_ret))
    return "\n".join(lines)
