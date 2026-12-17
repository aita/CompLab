"""Positions in the source text, and the one exception every stage raises (doc/01-syntax.md).

Entry points: ``Pos``, ``CompileError`` (a list of positioned messages),
``error`` and ``read_source``.
"""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path


@dataclass(frozen=True, slots=True)
class Pos:
    """A line and column in the source, both counted from 1."""
    line: int
    col: int

    def __str__(self) -> str:
        return f"{self.line}:{self.col}"


# The position of something that has no place in the source.
NOWHERE = Pos(0, 0)


class CompileError(Exception):
    """One or more diagnostics. The front end collects; later stages raise one."""

    def __init__(self, diags: list[tuple[Pos, str]], path: str | None = None) -> None:
        self.diags = diags
        self.path = path            # the file the positions are in, if not the one compiled
        super().__init__("\n".join(f"{p}: {m}" for p, m in diags))


def read_source(path: Path) -> str:
    """A source file is UTF-8; the lexer takes CR LF and a lone CR as line ends.
    Raises OSError or UnicodeDecodeError."""
    return path.read_bytes().decode("utf-8")


def error(pos: Pos, msg: str) -> CompileError:
    """A CompileError with a single diagnostic, ready to raise."""
    return CompileError([(pos, msg)])
