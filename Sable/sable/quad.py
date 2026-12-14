"""Quad IR: three-address code in a control-flow graph of basic blocks.

Every operand is an atom, a temp or an immediate. Every block ends in
exactly one terminator, and a Branch names both of its targets, so the
order of the blocks carries no meaning until ``layout`` chooses one.

Run-time checks are instructions of their own (``Check``) rather than
branches to an error label, so that an optimisation that proves a check
can never fail removes it by deleting one instruction.

Arithmetic is that of RV64: 64-bit two's complement, ``DIV`` and ``REM``
are total (division by zero gives -1 and the dividend), and shift
amounts are taken modulo 64.
"""

from __future__ import annotations

from dataclasses import dataclass, field
from enum import Enum
from collections.abc import Callable
from typing import dataclass_transform, Literal

type Temp = int
type BlockId = int
type SlotId = int

MASK = (1 << 64) - 1


@dataclass(frozen=True, slots=True)
class Imm:
    value: int

    def __str__(self) -> str:
        return str(self.value)


type Operand = Temp | Imm


class Op(Enum):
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


RELS = (Op.EQ, Op.NE, Op.LT, Op.LE, Op.GT, Op.GE, Op.LTU, Op.LEU, Op.GTU, Op.GEU)
NEGATE = {Op.EQ: Op.NE, Op.NE: Op.EQ, Op.LT: Op.GE, Op.GE: Op.LT, Op.LE: Op.GT, Op.GT: Op.LE,
          Op.LTU: Op.GEU, Op.GEU: Op.LTU, Op.LEU: Op.GTU, Op.GTU: Op.LEU}
SWAP = {Op.EQ: Op.EQ, Op.NE: Op.NE, Op.LT: Op.GT, Op.GT: Op.LT, Op.LE: Op.GE, Op.GE: Op.LE,
        Op.LTU: Op.GTU, Op.GTU: Op.LTU, Op.LEU: Op.GEU, Op.GEU: Op.LEU}


def signed(v: int) -> int:
    v &= MASK
    return v - (1 << 64) if v >> 63 else v


def evaluate(op: Op, a: int, b: int) -> int:
    """The meaning of every binary operator, as RV64 computes it."""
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


# --------------------------------------------------------------- instructions

@dataclass_transform(eq_default=False)
def ins[C](cls: type[C]) -> type[C]:
    return dataclass(eq=False, slots=True)(cls)


@ins
class Bin:
    dst: Temp
    op: Op
    a: Operand
    b: Operand


@ins
class Copy:
    dst: Temp
    src: Operand


@ins
class Load:
    dst: Temp
    base: Temp
    off: int
    width: Literal[1, 8]


@ins
class Store:
    base: Temp
    off: int
    src: Operand
    width: Literal[1, 8]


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
    dst: Temp
    sym: str


@ins
class Call:
    dst: Temp | None
    fn: str
    args: list[Operand]
    link: Operand | None = None     # the static link, for nested routines


@ins
class Check:
    """Trap with run-time error ``code`` unless ``a rel b``."""
    code: int                       # 200 division by zero, 201 range, 204 nil
    rel: Op
    a: Operand
    b: Operand


@ins
class Phi:
    dst: Temp
    args: dict[BlockId, Operand]


type Quad = Bin | Copy | Load | Store | FrameAddr | Addr | Call | Check | Phi


@ins
class Branch:
    rel: Op
    a: Operand
    b: Operand
    then: BlockId
    else_: BlockId


@ins
class Jump:
    target: BlockId


@ins
class Ret:
    value: Operand | None


type Term = Branch | Jump | Ret


@dataclass(eq=False, slots=True)
class Block:
    id: BlockId
    phis: list[Phi] = field(default_factory=list)
    body: list[Quad] = field(default_factory=list)
    term: Term = field(default_factory=lambda: Ret(None))


@dataclass(slots=True)
class Slot:
    size: int
    align: int
    name: str = ""


@dataclass(eq=False, slots=True)
class Function:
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

    def new_temp(self) -> Temp:
        t = self.next_temp
        self.next_temp += 1
        return t

    def new_block(self) -> Block:
        b = Block(self.next_block)
        self.next_block += 1
        self.blocks[b.id] = b
        return b


@dataclass(slots=True)
class Data:
    label: str
    size: int
    align: int
    init: bytes | None      # None: zero-initialised (.bss)
    readonly: bool = False


@dataclass(slots=True)
class Module:
    functions: list[Function]
    data: list[Data]
    main: str
    exports: list[str] = field(default_factory=list)   # labels made .globl (a unit's interface)


# ---------------------------------------------------------------- utilities

def successors(t: Term) -> list[BlockId]:
    match t:
        case Branch(then=a, else_=b):
            return [a, b] if a != b else [a]
        case Jump(target=a):
            return [a]
        case Ret():
            return []


def predecessors(f: Function) -> dict[BlockId, list[BlockId]]:
    preds: dict[BlockId, list[BlockId]] = {b: [] for b in f.blocks}
    for b in f.blocks.values():
        for s in successors(b.term):
            preds[s].append(b.id)
    return preds


def operands(q: Quad | Term) -> list[Operand]:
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
    return [o for o in operands(q) if isinstance(o, int)]


def defs(q: Quad | Term) -> list[Temp]:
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


# ------------------------------------------------------------------- printing

def show_operand(o: Operand) -> str:
    return str(o.value) if isinstance(o, Imm) else f"%{o}"


def show_quad(q: Quad | Term) -> str:
    s = show_operand
    match q:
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


def show_function(f: Function) -> str:
    lines = [f"function {f.name}({', '.join(f'%{p}' for p in f.params)})"
             + ("" if f.link is None else f" link %{f.link}")]
    for b in f.blocks.values():
        lines.append(f"B{b.id}:")
        for q in [*b.phis, *b.body, b.term]:
            lines.append("    " + show_quad(q))
    return "\n".join(lines)
