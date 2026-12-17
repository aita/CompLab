"""The assembler for AArch64 and x86-64: assembly text to a relocatable object.

The RISC-V assembler (assembler.py) knows every instruction's size as soon as it
reads it. Here that is true of AArch64 (four bytes, always) but not of x86-64,
where a jump is two bytes if its target is within 127 bytes and five or six
otherwise. So the passes are:

1. **Read.** Each line becomes an *item* of its section: a label, data, an
   alignment, or an instruction (its operands parsed, its form chosen; GNU-style
   macros are expanded first). Numeric labels (``1:``, ``1f``, ``1b``) get
   unique names, as on RISC-V.
2. **Lay out.** Every item gets an offset, which needs every instruction's size.
   A jump to a label of the same section starts *short*, and passes over the
   items grow the short jumps that do not reach, until a pass grows nothing.
   A jump only ever grows, so this ends. The passes are GNU as's
   (``relax_segment`` in gas/write.c), so that the jumps come out the same size
   as GNU as makes them: one pass walks the items in order, carrying how much the
   items before have grown (the *stretch*); a label already passed has its new
   offset, a label ahead its old one plus the stretch, except that an alignment
   between the jump and the label is assumed to absorb a positive stretch. The
   result is a layout in which every short jump reaches, but not always the
   smallest such layout.
3. **Encode.** Each instruction is encoded in its final form. As on RISC-V,
   every reference to a symbol, even a short jump to the next line, becomes a
   relocation that the linker fills in (``PC8`` for a short jump): the assembler
   only had to know the distance to choose the size.

The machine-specific parts (operands, the encoding tables, code padding, data
directive widths) are an ``ISA``: a64.py and x64.py.

The book's chapter is doc/13-asm.md §8.1. Entry point: ``assemble``; pass 1
is ``Reader``, passes 2 and 3 are ``encode_section`` (with ``relax`` and
``layout``).
"""

from __future__ import annotations

import re
from collections.abc import Callable
from dataclasses import dataclass, field
from typing import Protocol

from .assembler import ALIGNS, LABEL, MAX_BSS, MAX_P2ALIGN, MAX_ZERO, NUM, SECTIONS, AsmError, Object, Reloc, \
    RelocKind, Symbol, number, parse_string, resolve_numeric_labels


@dataclass(frozen=True, slots=True)
class Fixup:
    """A reference to a symbol from inside an instruction: the linker fills it in."""
    offset: int         # from the start of the instruction
    kind: RelocKind
    symbol: str
    addend: int


@dataclass(frozen=True, slots=True)
class Code:
    """An instruction's bytes, and the references in them."""
    data: bytes
    fixups: list[Fixup]


class Insn(Protocol):
    """An instruction, parsed: its size and its bytes, short or long."""


    @property
    def target(self) -> str | None:
        """The label of a jump whose size depends on how far the label is."""
        ...

    def size(self, long: bool) -> int:
        """Its size in bytes, as a long jump or not."""
        ...

    def encode(self, long: bool) -> Code:
        """Its bytes, as a long jump or not."""
        ...


@dataclass(frozen=True, slots=True)
class ISA:
    """What the assembler needs to know of one machine."""
    machine: str
    comment: str                                    # what starts a comment
    split: Callable[[str], list[str]]               # operands
    parse: Callable[[str, list[str]], Insn]         # mnemonic, operands -> instruction
    fill: Callable[[int, bool], bytes]              # n bytes of padding in code, after data or not
    widths: dict[str, int]                          # data directives -> bytes
    align_is_p2: bool                               # .align n means 2**n (else n bytes)
    ignored: frozenset[str] = frozenset()           # directives that change nothing here
    line_comment: str = ""                          # starts a comment at the start of a line only
    short: int = 127                                # a short jump reaches -128..short


def isa(machine: str) -> ISA:
    """The ISA of ``machine`` (aarch64 or x86_64)."""
    from . import a64, x64
    if machine == "aarch64":
        return ISA("aarch64", "//", a64.split, a64.parse, lambda n, _: a64.fill(n),
                   {".byte": 1, ".hword": 2, ".short": 2, ".half": 2, ".2byte": 2, ".word": 4, ".long": 4,
                    ".4byte": 4, ".dword": 8, ".xword": 8, ".quad": 8, ".8byte": 8}, True, line_comment="#")
    if machine == "x86_64":
        return ISA("x86_64", "#", split_plain, x64.parse, x64.pad,
                   {".byte": 1, ".word": 2, ".short": 2, ".value": 2, ".2byte": 2, ".long": 4, ".int": 4,
                    ".4byte": 4, ".quad": 8, ".8byte": 8}, False, frozenset({".intel_syntax"}))
    raise ValueError(f"no assembler for {machine}")


def split_plain(s: str) -> list[str]:
    """Operands, split at commas outside brackets and strings."""
    out, cur, depth, q = [], "", 0, False
    for i, c in enumerate(s):
        if c == '"' and (i == 0 or s[i - 1] != "\\"):
            q = not q
        if not q:
            depth += (c == "[") - (c == "]")
        if c == "," and depth == 0 and not q:
            out.append(cur.strip())
            cur = ""
        else:
            cur += c
    if cur.strip() or out:
        out.append(cur.strip())
    return out


def strip_comment(s: str, start: str) -> str:
    """The line up to the first ``start`` outside a string."""
    q = False
    for i, c in enumerate(s):
        if c == '"' and (i == 0 or s[i - 1] != "\\"):
            q = not q
        if not q and s.startswith(start, i):
            return s[:i]
    return s


# The items a section is made of, in pass 1.

@dataclass(slots=True)
class Label:
    """A label, at the offset of the next item."""
    name: str


@dataclass(slots=True)
class Data:
    """Bytes of data, some of them addresses of symbols."""
    data: bytes
    refs: list[tuple[int, int, str]] = field(default_factory=list)    # (offset, width, symbol)


@dataclass(slots=True)
class Space:
    """``n`` zero bytes."""
    n: int


@dataclass(slots=True)
class Align:
    """Padding up to a multiple of ``n``."""
    n: int


@dataclass(slots=True)
class Line:
    """An instruction: its text, and once the numeric labels are known, its parse."""
    no: int
    op: str
    args: list[str]
    insn: Insn | None = None


Item = Label | Data | Space | Align | Line


@dataclass(slots=True)
class Macro:
    """A ``.macro``: its parameters and the lines of its body."""
    params: list[str]
    body: list[str]


# A recursive macro would expand for ever: give up after this many expansions.
MAX_EXPANSIONS = 10000


def assemble(text: str, machine: str) -> Object:
    """AArch64 or x86-64 assembly text to an object, in the passes of the module docstring."""
    m = isa(machine)
    obj = Object(machine=machine)
    reader = Reader(m, obj)
    reader.read(text)
    for s in SECTIONS:
        encode_section(obj, m, reader.items[s], reader.where, s)
    return obj


class Reader:
    """Pass 1: labels, directives and macros make the items of each section;
    instructions are parsed at the end, once ``1f`` and ``1b`` are known."""

    def __init__(self, m: ISA, obj: Object) -> None:
        self.m = m
        self.obj = obj
        self.items: dict[str, list[Item]] = {s: [] for s in SECTIONS}
        self.where: dict[str, str] = {}                         # label -> its section
        self.sec = ".text"
        self.numeric: dict[str, list[tuple[int, str]]] = {}     # "1" -> [(instruction index, unique name)]
        self.counter = 0
        self.lines: list[Line] = []
        self.refs: list[tuple[int, int, str]] = []              # (lines index, operand index, "1f")
        self.macros: dict[str, Macro] = {}
        self.recording: tuple[str, Macro] | None = None
        self.work: list[tuple[int, str]] = []                   # lines still to read, the next last
        self.expansions = 0

    def read(self, text: str) -> None:
        """Read every line of ``text``, then parse the instructions."""
        self.work = [(no, raw) for no, raw in enumerate(text.splitlines(), 1)]
        self.work.reverse()
        while self.work:
            no, raw = self.work.pop()
            self.line(no, raw)
        if self.recording is not None:
            raise AsmError(len(text.splitlines()), f".macro {self.recording[0]} without .endm")

        resolve_numeric_labels(self.refs, self.numeric, self.lines)
        for ln in self.lines:
            try:
                ln.insn = self.m.parse(ln.op, ln.args)
            except (ValueError, IndexError, KeyError) as e:
                raise AsmError(ln.no, f"{ln.op} {', '.join(ln.args)}: {e}") from None

    def line(self, no: int, raw: str) -> None:
        """One line: its labels, then its directive or instruction."""
        s = strip_comment(raw, self.m.comment).strip()
        if self.m.line_comment and s.startswith(self.m.line_comment):
            return
        if self.recording is not None:
            if s.split(None, 1)[:1] == [".endm"]:
                self.macros[self.recording[0]] = self.recording[1]
                self.recording = None
            else:
                self.recording[1].body.append(s)
            return
        s = self.labels(no, s)
        if not s:
            return

        op, _, rest = s.partition(" ")
        op = op.strip()
        args = self.m.split(rest.strip()) if not op.startswith(".") else split_plain(rest.strip())
        if "" in args:                           # "a,,b" or "a," (GNU as: missing operand)
            raise AsmError(no, f"missing operand: {s}")
        try:
            self.statement(no, op, rest, args)
        except (ValueError, IndexError) as e:
            raise AsmError(no, str(e)) from None

    def labels(self, no: int, s: str) -> str:
        """Define the labels at the start of ``s``; the rest of the line."""
        while (lm := LABEL.match(s)) is not None:
            name = lm.group(1)
            if name.isdigit():
                self.counter += 1
                uniq = f".L{name}.{self.counter}"
                self.numeric.setdefault(name, []).append((len(self.lines), uniq))
                name = uniq
            if name in self.where:
                raise AsmError(no, f"label {name} defined twice")
            self.where[name] = self.sec
            self.items[self.sec].append(Label(name))
            s = s[lm.end():].strip()
        return s

    def statement(self, no: int, op: str, rest: str, args: list[str]) -> None:
        """A macro call, a directive or an instruction."""
        obj, sec, items = self.obj, self.sec, self.items
        if op in self.macros:
            self.expand(op, args, no)
        elif op == ".macro":
            name, *params = re.split(r"[\s,]+", rest.strip())
            if not re.fullmatch(r"[A-Za-z_.][\w.]*", name):
                raise ValueError(f"bad macro name {name}")
            self.recording = (name, Macro([p for p in params if p], []))
        elif op in (".text", ".data", ".bss"):
            self.sec = op
        elif op == ".section":
            name = args[0].split(",")[0].strip()
            if name not in SECTIONS:
                raise AsmError(no, f"unknown section {name}")
            self.sec = name
        elif op in (".globl", ".global"):
            obj.globals.update(args)
        elif op in (".p2align", ".align", ".balign"):
            self.align(op, args)
        elif op in (".zero", ".space"):
            n = number(args[0])
            if not 0 <= n <= (MAX_BSS if sec == ".bss" else MAX_ZERO):
                raise ValueError(f"bad size: {args[0]} (0 to {MAX_BSS} in .bss, to {MAX_ZERO} elsewhere)")
            items[sec].append(Space(n))
        elif op in self.m.widths:
            self.data(no, op, args)
        elif op in (".ascii", ".asciz", ".string"):
            if sec == ".bss":
                raise AsmError(no, "data in .bss")
            for a in args:
                items[sec].append(Data(parse_string(a) + (b"\0" if op != ".ascii" else b"")))
        elif op in self.m.ignored:
            pass
        elif op.startswith("."):
            raise AsmError(no, f"unknown directive {op}")
        else:
            self.instruction(no, op, args)

    def expand(self, op: str, args: list[str], no: int) -> None:
        """A macro's body, its parameters replaced, goes before the next line."""
        self.expansions += 1
        if self.expansions > MAX_EXPANSIONS:
            raise ValueError("too many macro expansions")
        mac = self.macros[op]
        vals = dict(zip(mac.params, args))
        if len(args) != len(mac.params):
            raise ValueError(f"macro {op} takes {len(mac.params)} arguments")
        body = [re.sub(r"\\(\w+)", lambda g: vals.get(g.group(1), g.group(0)), b) for b in mac.body]
        self.work.extend((no, b) for b in reversed(body))

    def align(self, op: str, args: list[str]) -> None:
        """``.p2align``, ``.align`` or ``.balign``."""
        a = number(args[0])
        p2 = op == ".p2align" or op == ".align" and self.m.align_is_p2
        if not (0 <= a <= MAX_P2ALIGN if p2 else a in ALIGNS):
            raise ValueError(f"bad alignment: {args[0]} (a power of two up to {1 << MAX_P2ALIGN})")
        n = 1 << a if p2 else a
        self.obj.align[self.sec] = max(self.obj.align[self.sec], n)
        self.items[self.sec].append(Align(n))

    def data(self, no: int, op: str, args: list[str]) -> None:
        """A data directive of the machine's widths: numbers, or symbols' addresses in 8 bytes."""
        if self.sec == ".bss":
            raise AsmError(no, "data in .bss")
        width = self.m.widths[op]
        d = Data(b"")
        buf = bytearray()
        for a in args:
            if NUM.match(a):
                buf += (number(a) & ((1 << (8 * width)) - 1)).to_bytes(width, "little")
            elif width == 8:
                d.refs.append((len(buf), 8, a))
                buf += bytes(8)
            else:
                raise AsmError(no, f"a symbol needs 8 bytes: {a}")
        d.data = bytes(buf)
        if args:                    # .byte alone is nothing, not even data before an alignment
            self.items[self.sec].append(d)

    def instruction(self, no: int, op: str, args: list[str]) -> None:
        """An instruction, parsed later; its ``1f`` and ``1b`` operands are noted."""
        if self.sec != ".text":
            raise AsmError(no, "instruction outside .text")
        for k, a in enumerate(args):
            if re.fullmatch(r"\d+[fb]", a):
                self.refs.append((len(self.lines), k, a))
        ln = Line(no, op, args)
        self.lines.append(ln)
        self.items[self.sec].append(ln)


def encode_section(obj: Object, m: ISA, its: list[Item], where: dict[str, str], s: str) -> None:
    """Passes 2 and 3 for section ``s``: lay it out (relaxing jumps), then
    encode it into ``obj``."""
    long = relax(its, where, s, m.short)
    pos, size, _ = layout(its, long)
    out = bytearray()
    after_data = False          # the last item that took room was data, not an instruction
    for k, it in enumerate(its):
        assert s == ".bss" or len(out) == pos[k]
        match it:
            case Label(name):
                obj.symbols[name] = Symbol(name, s, pos[k])
            case Data(data, drefs):
                if s != ".bss":
                    out += data
                after_data = True          # even .ascii "", as GNU as
                for off, _, sym in drefs:
                    obj.relocs.append(Reloc(s, pos[k] + off, RelocKind.ABS64, sym))
            case Space(n):
                if s != ".bss":
                    out += bytes(n)
                after_data = True          # even .zero 0
            case Align(n):
                pad = -pos[k] % n
                if s != ".bss":
                    out += m.fill(pad, after_data) if s == ".text" else bytes(pad)
            case Line():
                assert it.insn is not None
                after_data = False
                code = it.insn.encode(long[k])
                out += code.data
                for f in code.fixups:
                    obj.relocs.append(Reloc(s, pos[k] + f.offset, f.kind, f.symbol, f.addend))
    if s == ".bss":
        obj.bss_size = size
    else:
        obj.sections[s] = out


def layout(items: list[Item], long: list[bool]) -> tuple[list[int], int, dict[str, int]]:
    """Every item's offset in its section, the section's size, and the labels' offsets."""
    pos: list[int] = []
    labels: dict[str, int] = {}
    at = 0
    for k, it in enumerate(items):
        pos.append(at)
        match it:
            case Label(name):
                labels[name] = at
            case Data(data):
                at += len(data)
            case Space(n):
                at += n
            case Align(n):
                at += -at % n
            case Line():
                assert it.insn is not None
                at += it.insn.size(long[k])
    return pos, at, labels


def relax(items: list[Item], where: dict[str, str], sec: str, short: int) -> list[bool]:
    """Which jumps are long: those to another section or another file from the start,
    then those found out of reach, pass after pass, as GNU as finds them.

    Each pass walks the items in order with ``stretch``, how much the items before
    have grown in this pass (an alignment can also shrink). A jump measures from
    the end of its one-byte opcode to its label, as gas does, and is short while
    that is in -short..short + 1. A label before the jump has its new offset; a
    label after it its old one, plus the stretch if the stretch is negative or
    no alignment lies between (an alignment may absorb it); and if that leaves a
    forward label behind the jump, the jump keeps its size for this pass."""
    long = [True] * len(items)
    near: dict[int, str] = {}                               # item -> label, for jumps that start short
    for k, it in enumerate(items):
        if isinstance(it, Line) and it.insn is not None and (t := it.insn.target) is not None \
                and where.get(t) == sec:
            long[k] = False
            near[k] = t
    if not near:
        return long
    label_at = {it.name: k for k, it in enumerate(items) if isinstance(it, Label)}
    region, r = [], 0                                       # alignments before each item
    for it in items:
        region.append(r)
        r += isinstance(it, Align)
    old, _, _ = layout(items, long)
    while True:
        new: list[int] = []
        stretch, grown = 0, False
        for k, it in enumerate(items):
            new.append(old[k] + stretch)
            growth = 0
            if isinstance(it, Align):
                growth = -new[k] % it.n - -old[k] % it.n
            elif k in near and not long[k]:
                assert isinstance(it, Line) and it.insn is not None
                j = label_at[near[k]]
                address = new[k] + 1                        # after the opcode
                if j <= k:
                    target = new[j]
                else:
                    target = old[j]
                    if stretch < 0 or (stretch > 0 and region[j] == region[k]):
                        target += stretch
                    elif stretch > 0 and target < address:
                        continue                            # unknown yet: keep the size for this pass
                if not -short <= target - address <= short + 1:
                    long[k] = True
                    growth = it.insn.size(True) - it.insn.size(False)
            if growth:
                stretch += growth
                grown = True
        if not grown:
            return long
        old = new
