"""The lexer: characters to tokens (doc/01-syntax.md).

Entry point: ``lex(text)``, the list of ``Token``s of a source text. Textbook:
a hand-written scanner, Appel, Modern Compiler Implementation, ch. 2.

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
    """The kind of a token."""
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

HEX_DIGITS = "0123456789abcdefABCDEF"

# A Char is one byte: the codes of Latin-1.
MAX_CHAR_CODE = 255
# A string's length is kept in one byte (types.MAX_STRING_LENGTH).
MAX_STRING_LENGTH = 255

# Longest first, so that maximal munch is a plain scan of this list.
SYMBOLS = (":=", "<=", ">=", "<>", "..", "+", "-", "*", "/", "=", "<", ">",
           "(", ")", "[", "]", ",", ";", ":", ".", "^", "@")


@dataclass(frozen=True, slots=True)
class Token:
    """One token: its kind, its value, the text it was read from, and where."""
    kind: K
    value: str | int | float
    text: str
    pos: Pos

    def __str__(self) -> str:
        return "end of file" if self.kind is K.EOF else repr(self.text)


class Lexer:
    """Reads the source text one character at a time, tracking line and column."""

    def __init__(self, text: str) -> None:
        # Universal newlines: CR LF and a lone CR end a line as LF does.
        self.s = text.replace("\r\n", "\n").replace("\r", "\n")
        self.i = 0
        self.line = 1
        self.col = 1

    def pos(self) -> Pos:
        """The position of the next character."""
        return Pos(self.line, self.col)

    def peek(self, k: int = 0) -> str:
        """The character k places ahead, or "" past the end."""
        j = self.i + k
        return self.s[j] if j < len(self.s) else ""

    def advance(self, n: int = 1) -> str:
        """Consume n characters and return them, keeping line and column up to date."""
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
        """An error at pos, for the caller to raise."""
        return CompileError([(pos, msg)])

    def tokens(self) -> list[Token]:
        """Every token of the text, ending with one EOF token."""
        out: list[Token] = []
        while True:
            t = self.next()
            out.append(t)
            if t.kind is K.EOF:
                return out

    def next(self) -> Token:
        """The next token, after any blanks and comments."""
        # Skip blanks and comments; a directive comment is a token itself.
        while True:
            self.skip_space()
            p = self.pos()
            c = self.peek()
            if c == "{" or (c == "(" and self.peek(1) == "*"):
                directive = self.comment()
                if directive is not None:
                    return Token(K.DIRECTIVE, directive, "{$" + directive + "}", p)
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
            kind = K.KEYWORD if low in KEYWORDS else K.IDENT
            return Token(kind, low, text, p)

        if is_digit(c):
            return self.number(start, p)

        if c == "$":
            self.advance()
            hex_start = self.i
            while self.peek() and self.peek() in HEX_DIGITS:
                self.advance()
            if hex_start == self.i:
                raise self.fail(p, "hexadecimal digits expected after '$'")
            return Token(K.INT, int(self.s[hex_start:self.i], 16), self.s[start:self.i], p)

        if c == "'" or c == "#":
            return Token(K.STRING, self.string(p), self.s[start:self.i], p)

        for sym in SYMBOLS:
            if self.s.startswith(sym, self.i):
                self.advance(len(sym))
                return Token(K.SYM, sym, sym, p)
        raise self.fail(p, f"unexpected character {show_char(c)}")

    def number(self, start: int, p: Pos) -> Token:
        """An integer or a real literal; ``start`` is the index of its first digit."""
        while is_digit(self.peek()):
            self.advance()
        real = False

        # "1..10" must not swallow the first dot: a real has a digit after it.
        if self.peek() == "." and is_digit(self.peek(1)):
            real = True
            self.advance()
            while is_digit(self.peek()):
                self.advance()

        # An exponent needs a digit, after an optional sign.
        if self.peek() in ("e", "E") and self.exponent_follows():
            real = True
            self.advance(2)
            while is_digit(self.peek()):
                self.advance()

        text = self.s[start:self.i]
        if real:
            return Token(K.REAL, real_value(text, p), text, p)
        return Token(K.INT, decimal_int(text), text, p)

    def exponent_follows(self) -> bool:
        """Does an exponent's digit (after an optional sign) follow the 'e'?"""
        if is_digit(self.peek(1)):
            return True
        return self.peek(1) in ("+", "-") and is_digit(self.peek(2))

    def skip_space(self) -> None:
        """Skip blanks and line ends."""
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
                # A quoted piece; '' inside it is one quote.
                self.advance()
                while True:
                    ch = self.peek()
                    if ch == "" or ch == "\n":
                        raise self.fail(p, "unterminated string")
                    if ord(ch) > MAX_CHAR_CODE:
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
                out.append(self.char_code(p))
            else:
                if len(out) > MAX_STRING_LENGTH:
                    raise self.fail(p, "string constant longer than 255 characters")
                return "".join(out)

    def char_code(self, p: Pos) -> str:
        """#65 or #$41: one character given by its code."""
        self.advance()
        digits = self.i
        if self.peek() == "$":
            self.advance()
            while self.peek() and self.peek() in HEX_DIGITS:
                self.advance()
            if digits + 1 == self.i:
                raise self.fail(p, "hexadecimal digits expected after '#$'")
            code = int(self.s[digits + 1:self.i], 16)
        else:
            while is_digit(self.peek()):
                self.advance()
            if digits == self.i:
                raise self.fail(p, "character code expected after '#'")
            code = decimal_int(self.s[digits:self.i])

        if code > MAX_CHAR_CODE:
            raise self.fail(p, f"character code {big_str(self.s[digits:self.i])} is out of range")
        return chr(code)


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

    Python's float() rounds correctly; so does OCaml's float_of_string (strtod).
    The Lean sablec does not rely on Float.ofScientific, which need not round
    correctly: it rounds with exact arithmetic on naturals (lean/SableC/Real.lean,
    ofDecimal). A literal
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
    """An ASCII decimal digit."""
    return c != "" and "0" <= c <= "9"


def show_char(c: str) -> str:
    """A character in a message: Python's repr up to U+00FF, U+XXXX above."""
    return repr(c) if ord(c) <= MAX_CHAR_CODE else f"U+{ord(c):04X}"


def lex(text: str) -> list[Token]:
    """The tokens of a source text, ending with EOF."""
    return Lexer(text).tokens()
