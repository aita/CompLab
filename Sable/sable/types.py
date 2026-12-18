"""Pascal types, their sizes, and assignment compatibility (doc/02-semant.md).

Types are compared by identity (``eq=False``), which is Turbo Pascal's name
equivalence: two array types declared separately are different types even if
they look the same. The predefined scalar types are singletons.

Main entry points: the type classes (``IntT`` ... ``ErrorT``, ``PType``),
``size_of``/``align_of`` (the data layout, doc/A-language.md), ``bounds``,
``assignable`` (assignment compatibility) and ``show`` (types in messages).
Textbook background: type checking with name equivalence, Appel, Modern
Compiler Implementation, ch. 5.
"""

from __future__ import annotations

from typing import dataclass_transform
from dataclasses import dataclass, field

# Integer is 64-bit two's complement.
INT_MIN = -(1 << 63)
INT_MAX = (1 << 63) - 1

# A string's length is kept in its first byte, so it holds at most 255 characters.
MAX_STRING_LENGTH = 255
# A whole string buffer: the length byte and the longest string.
STRING_BUFFER_SIZE = MAX_STRING_LENGTH + 1
# A set's elements have ordinal values in 0..255; one bit each is 32 bytes.
SET_MAX_ELEMENT = 255
SET_SIZE = 32
# A set of elements numbered 0..63 is the 64 bits of one register.
SMALL_SET_BITS = 64


@dataclass_transform(eq_default=False)
def tdef[C](cls: type[C]) -> type[C]:
    """Make a type class: a mutable dataclass compared by identity."""
    return dataclass(eq=False, slots=True)(cls)


@tdef
class IntT:
    """Integer (and LongInt): 64-bit signed."""
    name: str = "Integer"


@tdef
class BoolT:
    """Boolean: one byte, 0 or 1."""
    name: str = "Boolean"


@tdef
class CharT:
    """Char: one byte, codes 0..255."""
    name: str = "Char"


@tdef
class RealT:
    """IEEE 754 binary64: 8 bytes, a register of the floating-point class."""
    name: str = "Real"


@tdef
class EnumT:
    """An enumeration; its values are 0, 1, ... in the order of members."""
    name: str
    members: list[str]


@tdef
class SubrangeT:
    """lo..hi of a host ordinal type."""
    base: PType          # IntT, CharT, BoolT or an EnumT
    lo: int
    hi: int
    name: str = ""


@tdef
class ArrayT:
    """An array indexed by an ordinal type."""
    index: PType         # an ordinal type
    elem: PType
    name: str = ""


@tdef
class RecordT:
    """A record: each field's offset and type, by name."""
    fields: dict[str, tuple[int, PType]] = field(default_factory=dict)
    size: int = 0
    name: str = ""
    # the largest alignment of a field, kept: computed from the fields at each
    # use, records of records took time exponential in their nesting
    align: int = 1


@tdef
class SetT:
    """A set of a small ordinal type: one register for 0..63, 32 bytes otherwise."""
    base: PType          # an ordinal type whose values lie in 0..255
    name: str = ""


@tdef
class PointerT:
    """^T."""
    target: PType | None  # None until a forward ^Name is resolved
    name: str = ""


@tdef
class StringT:
    """string[maxlen]: a length byte, then up to maxlen characters."""
    maxlen: int = MAX_STRING_LENGTH


@tdef
class NilT:
    """The type of nil, assignable to every pointer type."""
    pass


@tdef
class ErrorT:
    """The type of an expression that already had an error: compatible with anything."""


type PType = IntT | BoolT | CharT | RealT | EnumT | SubrangeT | ArrayT | RecordT | SetT | PointerT | StringT | NilT | ErrorT
type Ordinal = IntT | BoolT | CharT | EnumT | SubrangeT

# The predefined types. Byte is the subrange 0..255 of Integer.
INTEGER = IntT()
BOOLEAN = BoolT()
CHAR = CharT()
REAL = RealT()
STRING = StringT(MAX_STRING_LENGTH)
NIL = NilT()
ERROR = ErrorT()
BYTE = SubrangeT(INTEGER, 0, 255, "Byte")


def is_ordinal(t: PType) -> bool:
    """Integer, Boolean, Char, an enumeration or a subrange."""
    return isinstance(t, (IntT, BoolT, CharT, EnumT, SubrangeT))


def base_of(t: PType) -> PType:
    """A subrange's host type; any other type is its own."""
    while isinstance(t, SubrangeT):
        t = t.base
    return t


def bounds(t: PType) -> tuple[int, int]:
    """The smallest and largest value of an ordinal type."""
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
    return lo >= 0 and hi < SMALL_SET_BITS


def is_scalar(t: PType) -> bool:
    """A value that fits one register and is copied as one."""
    if isinstance(t, SetT):
        return is_small_set(t)
    return is_ordinal(t) or isinstance(t, (RealT, PointerT, NilT, ErrorT))


def is_numeric(t: PType) -> bool:
    """An integer (or a subrange of one) or a real: an operand of + - * /."""
    return isinstance(base_of(t), (IntT, RealT))


def size_of(t: PType) -> int:
    """The size in bytes of a value of type t."""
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
            return 8 if is_small_set(t) else SET_SIZE
        case StringT(maxlen=n):
            return n + 1
        case ArrayT(index=ix, elem=el):
            lo, hi = bounds(ix)
            length = hi - lo + 1
            return length * size_of(el)
        case RecordT(size=n):
            return n
    raise TypeError(f"no size for {show(t)}")


def align_of(t: PType) -> int:
    """The alignment in bytes of a value of type t."""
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
    """A type as written in error messages."""
    match t:
        case IntT() | BoolT() | CharT() | RealT():
            return t.name
        case EnumT(name=n) | SubrangeT(name=n) | ArrayT(name=n) | RecordT(name=n) | SetT(name=n) | PointerT(name=n) if n:
            return n
        case SubrangeT(base=CharT(), lo=0, hi=255):
            return "Char"                       # what ['a'] and ['a'..'z'] are sets of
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
            return "string" if n == MAX_STRING_LENGTH else f"string[{n}]"
        case NilT():
            return "nil"
        case ErrorT():
            return "<error>"
    return "?"


def same_ordinal_family(a: PType, b: PType) -> bool:
    """Do a and b have the same host type (two enumerations: the same one)?"""
    base_a, base_b = base_of(a), base_of(b)
    if type(base_a) is not type(base_b):
        return False
    return not isinstance(base_a, EnumT) or base_a is base_b


def assignable(dst: PType, src: PType) -> bool:
    """Can a value of type src be assigned to a variable of type dst?"""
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
