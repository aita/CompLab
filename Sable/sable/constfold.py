"""Constant folding: Pascal's arithmetic on constants, as the machine does it
(doc/02-semant.md §9, doc/23-real.md).

The semantic analysis folds every operator whose operands are constants
(``semant.py``); these functions give the value. Integers wrap as 64-bit
two's complement (``wrap``, ``fold``); reals are IEEE 754 doubles, and the
real built-ins Int, Trunc and Round compute what SysReal computes at run
time. Textbook: constant folding, Appel, Modern Compiler Implementation,
ch. 17 (and the Dragon book, Aho et al., §8.5).
"""

from __future__ import annotations

import math

# Every double of magnitude 2^52 or more is a whole number.
TWO_TO_52 = 4503599627370496.0
# The reals that Trunc takes lie in [-2^63, 2^63).
TWO_TO_63 = 9223372036854775808.0


def wrap(v: int) -> int:
    """v as a 64-bit two's-complement integer."""
    v &= (1 << 64) - 1
    return v - (1 << 64) if v >> 63 else v


def compare(op: str, a: float, b: float) -> bool:
    """a op b for a relational operator, on integers or reals."""
    match op:
        case "=":
            return a == b
        case "<>":
            return a != b
        case "<":
            return a < b
        case "<=":
            return a <= b
        case ">":
            return a > b
        case ">=":
            return a >= b
    raise ValueError(f"not a relational operator: {op}")


def real_fold(op: str, x: float, y: float) -> float:
    """x op y for + - * / on reals; the caller has ruled out a zero divisor."""
    match op:
        case "+":
            return x + y
        case "-":
            return x - y
        case "*":
            return x * y
        case "/":
            return x / y
    raise ValueError(f"not an operator on reals: {op}")


def fold(op: str, a: int, b: int) -> int | None:
    """The value of a op b on 64-bit integers, wrapping as the machine does;
    None for a division by zero (or an operator that is not arithmetic)."""
    match op:
        case "+":
            return wrap(a + b)
        case "-":
            return wrap(a - b)
        case "*":
            return wrap(a * b)
        case "div":
            if b == 0:
                return None
            q = abs(a) // abs(b)
            return wrap(q if (a < 0) == (b < 0) else -q)
        case "mod":
            if b == 0:
                return None
            r = abs(a) % abs(b)
            return wrap(r if a >= 0 else -r)
        case "and":
            return a & b
        case "or":
            return a | b
        case "xor":
            return a ^ b
        case "shl":
            return wrap(a << (b & 63))
        case "shr":
            return wrap((a & ((1 << 64) - 1)) >> (b & 63))
    return None


def real_int(x: float) -> float:
    """Int(x): x with its fraction cut off, as a real; the sign of a zero stays
    (Int(-0.5) is -0.0), and NaN, the infinities and every x of 2^52 or more,
    which have no fraction, are themselves. SysReal's Int computes the same."""
    if not abs(x) < TWO_TO_52:
        return x
    r = float(math.trunc(x))
    return r if r != 0 else math.copysign(0.0, x)


def real_trunc(x: float) -> int | None:
    """Trunc(x); None outside the Integer range (or for a NaN): run-time error 207."""
    if not -TWO_TO_63 <= x < TWO_TO_63:
        return None
    return math.trunc(x)


def real_round(x: float) -> int | None:
    """Round(x): to the nearest integer, a half away from zero (Turbo Pascal's);
    None outside the Integer range. Exact: x - Int(x) has no rounding error."""
    t = real_int(x)
    if x - t >= 0.5:
        t += 1.0
    elif x - t <= -0.5:
        t -= 1.0
    return real_trunc(t)
