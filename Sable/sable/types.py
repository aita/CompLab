"""Pascal types, their sizes, and assignment compatibility.

Types are compared by identity (``eq=False``), which is Turbo Pascal's name
equivalence: two array types declared separately are different types even if
they look the same. The predefined scalar types are singletons.
"""

from __future__ import annotations

from typing import dataclass_transform
from dataclasses import dataclass, field

INT_MIN = -(1 << 63)
INT_MAX = (1 << 63) - 1

@dataclass_transform(eq_default=False)
def tdef[C](cls: type[C]) -> type[C]:
    return dataclass(eq=False, slots=True)(cls)


@tdef
class IntT:
    name: str = "Integer"


@tdef
class BoolT:
    name: str = "Boolean"


@tdef
class CharT:
    name: str = "Char"


@tdef
class RealT:
    """IEEE 754 binary64: 8 bytes, a register of the floating-point class."""
    name: str = "Real"


@tdef
class EnumT:
    name: str
    members: list[str]


@tdef
class SubrangeT:
    base: PType          # IntT, CharT, BoolT or an EnumT
    lo: int
    hi: int
    name: str = ""


@tdef
class ArrayT:
    index: PType         # an ordinal type
    elem: PType
    name: str = ""


@tdef
class RecordT:
    fields: dict[str, tuple[int, PType]] = field(default_factory=dict)
    size: int = 0
    name: str = ""
    # the largest alignment of a field, kept: computed from the fields at each
    # use, records of records took time exponential in their nesting
    align: int = 1


@tdef
class SetT:
    base: PType          # an ordinal type whose values lie in 0..255
    name: str = ""


@tdef
class PointerT:
    target: PType | None  # None until a forward ^Name is resolved
    name: str = ""


@tdef
class StringT:
    maxlen: int = 255


@tdef
class NilT:
    pass


@tdef
class ErrorT:
    """The type of an expression that already had an error: compatible with anything."""


type PType = IntT | BoolT | CharT | RealT | EnumT | SubrangeT | ArrayT | RecordT | SetT | PointerT | StringT | NilT | ErrorT
type Ordinal = IntT | BoolT | CharT | EnumT | SubrangeT

INTEGER = IntT()
BOOLEAN = BoolT()
CHAR = CharT()
REAL = RealT()
STRING = StringT(255)
NIL = NilT()
ERROR = ErrorT()
BYTE = SubrangeT(INTEGER, 0, 255, "Byte")


def is_ordinal(t: PType) -> bool:
    return isinstance(t, (IntT, BoolT, CharT, EnumT, SubrangeT))


def base_of(t: PType) -> PType:
    """A subrange's host type; any other type is its own."""
    while isinstance(t, SubrangeT):
        t = t.base
    return t


def bounds(t: PType) -> tuple[int, int]:
    match t:
        case IntT():
            return (INT_MIN, INT_MAX)
        case BoolT():
            return (0, 1)
        case CharT():
            return (0, 255)
        case EnumT(members=m):
            return (0, len(m) - 1)
        case SubrangeT(lo=lo, hi=hi):
            return (lo, hi)
    raise TypeError(f"not an ordinal type: {show(t)}")


def is_small_set(t: SetT) -> bool:
    """A set of at most 64 elements numbered from 0 lives in one register.

    ``[]`` compared with ``[]`` has no element type at all; it is the empty small set."""
    if isinstance(t.base, ErrorT):
        return True
    lo, hi = bounds(t.base)
    return lo >= 0 and hi <= 63


def is_scalar(t: PType) -> bool:
    """A value that fits one register and is copied as one."""
    if isinstance(t, SetT):
        return is_small_set(t)
    return is_ordinal(t) or isinstance(t, (RealT, PointerT, NilT, ErrorT))


def is_real(t: PType) -> bool:
    return isinstance(t, RealT)


def is_numeric(t: PType) -> bool:
    """An integer (or a subrange of one) or a real: an operand of + - * /."""
    return isinstance(base_of(t), (IntT, RealT))


def size_of(t: PType) -> int:
    match t:
        case IntT() | RealT() | PointerT() | NilT() | ErrorT():
            return 8
        case BoolT() | CharT():
            return 1
        case EnumT(members=m):
            return 1 if len(m) <= 256 else 8
        case SubrangeT(lo=lo, hi=hi):
            return 1 if 0 <= lo and hi <= 255 else 8
        case SetT():
            return 8 if is_small_set(t) else 32
        case StringT(maxlen=n):
            return n + 1
        case ArrayT(index=ix, elem=el):
            lo, hi = bounds(ix)
            return (hi - lo + 1) * size_of(el)
        case RecordT(size=n):
            return n
    raise TypeError(f"no size for {show(t)}")


def align_of(t: PType) -> int:
    match t:
        case ArrayT(elem=el):
            return align_of(el)
        case RecordT(align=a):
            return a
        case StringT():
            return 1
        case SetT():
            return 8
    return size_of(t)


def show(t: PType) -> str:
    match t:
        case IntT() | BoolT() | CharT() | RealT():
            return t.name
        case EnumT(name=n) | SubrangeT(name=n) | ArrayT(name=n) | RecordT(name=n) | SetT(name=n) | PointerT(name=n) if n:
            return n
        case SubrangeT(lo=lo, hi=hi):
            return f"{lo}..{hi}"
        case ArrayT(index=ix, elem=el):
            return f"array[{show(ix)}] of {show(el)}"
        case RecordT():
            return "record"
        case SetT(base=b):
            return f"set of {show(b)}"
        case PointerT(target=tt):
            return f"^{show(tt) if tt else '?'}"
        case StringT(maxlen=n):
            return "string" if n == 255 else f"string[{n}]"
        case NilT():
            return "nil"
        case ErrorT():
            return "<error>"
    return "?"


def same_ordinal_family(a: PType, b: PType) -> bool:
    return type(base_of(a)) is type(base_of(b)) and (
        not isinstance(base_of(a), EnumT) or base_of(a) is base_of(b))


def assignable(dst: PType, src: PType) -> bool:
    if isinstance(dst, ErrorT) or isinstance(src, ErrorT):
        return True
    if dst is src:
        return True
    if is_ordinal(dst) and is_ordinal(src):
        return same_ordinal_family(dst, src)
    if isinstance(dst, RealT):
        # an integer becomes a real where a real is wanted; never the other way round
        return isinstance(base_of(src), (RealT, IntT))
    if isinstance(dst, StringT):
        return isinstance(src, (StringT, CharT)) or (
            isinstance(src, SubrangeT) and isinstance(base_of(src), CharT))
    if isinstance(dst, PointerT):
        return isinstance(src, NilT) or (isinstance(src, PointerT) and (
            src.target is None or dst.target is None or src.target is dst.target))
    if isinstance(dst, SetT) and isinstance(src, SetT):
        return src.base is ERROR or same_ordinal_family(dst.base, src.base)
    return False
