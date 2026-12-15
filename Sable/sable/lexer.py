"""The lexer: characters to tokens.

Identifiers and reserved words are case-insensitive, so both are folded to
lower case here and the original spelling is kept for messages. A comment
that starts with ``{$`` is a compiler directive and becomes a token of its
own; the parser consumes directives wherever they appear.
"""

from __future__ import annotations

import sys
from dataclasses import dataclass
from enum import Enum, auto

from .source import CompileError, Pos


class K(Enum):
    IDENT = auto()
    INT = auto()
    REAL = auto()        # 1.5, 2e10, 1.0E-3 — the value is the nearest double
    STRING = auto()      # 'abc'#13'x' — the value is the decoded text
    DIRECTIVE = auto()   # {$R+} — the value is "R+"
    KEYWORD = auto()     # the value is the word, lower case
    SYM = auto()         # the value is the symbol
    EOF = auto()


KEYWORDS = frozenset("""
and array begin case const div do downto else end for forward function if
implementation in interface mod nil not of or packed procedure program record
repeat set shl shr string then to type unit until uses var while with xor
""".split())

# The blanks between tokens; a directive's text is trimmed of these alone
# (not of all of Unicode's white space, which str.strip would take).
BLANKS = " \t\r\n\f"

# Longest first, so that maximal munch is a plain scan of this list.
SYMBOLS = (":=", "<=", ">=", "<>", "..", "+", "-", "*", "/", "=", "<", ">",
           "(", ")", "[", "]", ",", ";", ":", ".", "^", "@")


@dataclass(frozen=True, slots=True)
class Token:
    kind: K
    value: str | int | float
    text: str
    pos: Pos

    def is_(self, kind: K, value: str | int | float | None = None) -> bool:
        return self.kind is kind and (value is None or self.value == value)

    def __str__(self) -> str:
        return "end of file" if self.kind is K.EOF else repr(self.text)


class Lexer:
    def __init__(self, text: str) -> None:
        # Universal newlines: CR LF and a lone CR end a line as LF does.
        self.s = text.replace("\r\n", "\n").replace("\r", "\n")
        self.i = 0
        self.line = 1
        self.col = 1

    def pos(self) -> Pos:
        return Pos(self.line, self.col)

    def peek(self, k: int = 0) -> str:
        j = self.i + k
        return self.s[j] if j < len(self.s) else ""

    def advance(self, n: int = 1) -> str:
        out = self.s[self.i:self.i + n]
        for ch in out:
            if ch == "\n":
                self.line += 1
                self.col = 1
            else:
                self.col += 1
        self.i += n
        return out

    def fail(self, pos: Pos, msg: str) -> CompileError:
        return CompileError([(pos, msg)])

    def tokens(self) -> list[Token]:
        out: list[Token] = []
        while True:
            t = self.next()
            out.append(t)
            if t.kind is K.EOF:
                return out

    def next(self) -> Token:
        while True:
            self.skip_space()
            p = self.pos()
            c = self.peek()
            if c == "{" or (c == "(" and self.peek(1) == "*"):
                d = self.comment()
                if d is not None:
                    return Token(K.DIRECTIVE, d, "{$" + d + "}", p)
                continue
            break
        start = self.i
        if c == "":
            return Token(K.EOF, "", "", p)
        if is_letter(c) or c == "_":
            while is_letter(self.peek()) or is_digit(self.peek()) or self.peek() == "_":
                self.advance()
            text = self.s[start:self.i]
            low = text.lower()
            return Token(K.KEYWORD if low in KEYWORDS else K.IDENT, low, text, p)
        if is_digit(c):
            while is_digit(self.peek()):
                self.advance()
            real = False
            # "1..10" must not swallow the first dot: a real has a digit after it
            if self.peek() == "." and is_digit(self.peek(1)):
                real = True
                self.advance()
                while is_digit(self.peek()):
                    self.advance()
            if self.peek() in ("e", "E") and (is_digit(self.peek(1)) or (
                    self.peek(1) in ("+", "-") and is_digit(self.peek(2)))):
                real = True
                self.advance(2)
                while is_digit(self.peek()):
                    self.advance()
            text = self.s[start:self.i]
            if real:
                return Token(K.REAL, real_value(text, p), text, p)
            return Token(K.INT, decimal_int(text), text, p)
        if c == "$":
            self.advance()
            h = self.i
            while self.peek() and self.peek() in "0123456789abcdefABCDEF":
                self.advance()
            if h == self.i:
                raise self.fail(p, "hexadecimal digits expected after '$'")
            return Token(K.INT, int(self.s[h:self.i], 16), self.s[start:self.i], p)
        if c == "'" or c == "#":
            return Token(K.STRING, self.string(p), self.s[start:self.i], p)
        for sym in SYMBOLS:
            if self.s.startswith(sym, self.i):
                self.advance(len(sym))
                return Token(K.SYM, sym, sym, p)
        raise self.fail(p, f"unexpected character {show_char(c)}")

    def skip_space(self) -> None:
        while self.peek() and self.peek() in BLANKS:
            self.advance()

    def comment(self) -> str | None:
        """Skip a comment; return the directive text if it was one."""
        p = self.pos()
        if self.peek() == "{":
            self.advance()
            close = "}"
        else:
            self.advance(2)
            close = "*)"
        body = self.i
        while not self.s.startswith(close, self.i):
            if self.i >= len(self.s):
                raise self.fail(p, "unterminated comment")
            self.advance()
        text = self.s[body:self.i]
        self.advance(len(close))
        if text.startswith("$"):
            return text[1:].strip(BLANKS)
        return None

    def string(self, p: Pos) -> str:
        """'it''s' and #13#10 pieces written next to each other make one string."""
        out: list[str] = []
        while True:
            if self.peek() == "'":
                self.advance()
                while True:
                    ch = self.peek()
                    if ch == "" or ch == "\n":
                        raise self.fail(p, "unterminated string")
                    if ord(ch) > 255:
                        raise self.fail(p, f"character {show_char(ch)} cannot be in a string (codes 0..255 only)")
                    self.advance()
                    if ch == "'":
                        if self.peek() == "'":
                            self.advance()
                            out.append("'")
                            continue
                        break
                    out.append(ch)
            elif self.peek() == "#":
                self.advance()
                d = self.i
                if self.peek() == "$":
                    self.advance()
                    while self.peek() and self.peek() in "0123456789abcdefABCDEF":
                        self.advance()
                    if d + 1 == self.i:
                        raise self.fail(p, "hexadecimal digits expected after '#$'")
                    code = int(self.s[d + 1:self.i], 16)
                else:
                    while is_digit(self.peek()):
                        self.advance()
                    if d == self.i:
                        raise self.fail(p, "character code expected after '#'")
                    code = decimal_int(self.s[d:self.i])
                if code > 255:
                    raise self.fail(p, f"character code {big_str(self.s[d:self.i])} is out of range")
                out.append(chr(code))
            else:
                if len(out) > 255:
                    raise self.fail(p, "string constant longer than 255 characters")
                return "".join(out)


# Python's int() and str() refuse more than 4300 decimal digits; a literal
# that long is out of range, but its value must not be needed.
INT_DIGITS = 4300


def decimal_int(digits: str) -> int:
    """The value of a run of decimal digits; past 4300 significant digits,
    a value above every range (the 64-bit integers included)."""
    sig = digits.lstrip("0") or "0"
    return int(sig) if len(sig) <= INT_DIGITS else 1 << 64


def real_value(text: str, p: Pos) -> float:
    """The double nearest to a decimal literal (ties to even, as IEEE 754 rounds).

    Python's float() rounds correctly; so do OCaml's float_of_string (strtod)
    and Lean's Float.ofScientific, the other two implementations. A literal
    past the largest double is an error rather than an infinity."""
    v = float(text)
    if v == float("inf"):
        raise CompileError([(p, "real constant out of range")])
    return v


def big_str(digits: str) -> str:
    """The digits after '#' or '#$' as a decimal number, of any length."""
    if digits.startswith("$"):
        old = sys.get_int_max_str_digits()
        sys.set_int_max_str_digits(0)
        try:
            return str(int(digits[1:], 16))
        finally:
            sys.set_int_max_str_digits(old)
    return digits.lstrip("0") or "0"


def is_letter(c: str) -> bool:
    """ASCII letters only: identifiers are ASCII."""
    return c != "" and ("a" <= c <= "z" or "A" <= c <= "Z")


def is_digit(c: str) -> bool:
    return c != "" and "0" <= c <= "9"


def show_char(c: str) -> str:
    """A character in a message: Python's repr up to U+00FF, U+XXXX above."""
    return repr(c) if ord(c) <= 255 else f"U+{ord(c):04X}"


def lex(text: str) -> list[Token]:
    return Lexer(text).tokens()
