"""The pipeline, stage by stage, so that tests and the command line share it.

A program that uses units is compiled into one Quad module per unit and one
for the program (appendix B §1.4). ``front_file`` finds the units, reads
each unit's interface once, checks every unit's implementation, and lowers
each into its own module; ``merge`` puts the modules together for the
interpreter, which runs one module.
"""

from __future__ import annotations

import copy
from collections.abc import Sequence
from dataclasses import dataclass, field
from pathlib import Path

from . import ast as A
from . import quad as Q
from .lower import lower
from .parser import parse, parse_comp_unit
from .semant import Checker, Info, UnitLoader, UnitSym, check
from .source import CompileError


def front(text: str) -> tuple[Info, Q.Module]:
    prog = parse(text)
    info = check(prog)
    return info, lower(info)


# ------------------------------------------------------------------- units

@dataclass(slots=True)
class Part:
    """One module of a compilation: the program, or one unit."""
    name: str                     # as declared in its 'program' or 'unit' heading
    path: Path
    is_unit: bool
    uses: list[str]               # the units it uses (a unit: its interface's uses), in order
    info: Info
    module: Q.Module = field(default_factory=lambda: Q.Module([], [], ""))


@dataclass(slots=True)
class _Unit:
    ast: A.Unit
    path: Path
    checker: Checker
    sym: UnitSym


def _at(e: CompileError, path: Path) -> CompileError:
    """The positions of a diagnostic that has no file yet are in ``path``."""
    if e.path is None:
        e.path = str(path)
    return e


class Units:
    """The units of one compilation, each read once (appendix B §1.2-1.3).

    ``uses Stack`` reads ``stack.pas`` from the directory of the source that
    says it, then from each ``-I`` directory in turn. With ``full`` false the
    file is parsed only up to ``implementation``: a user needs no more."""

    def __init__(self, include: Sequence[Path] = (), full: bool = True) -> None:
        self.include = list(include)
        self.full = full
        self.tables = Info()                      # the side tables all modules share
        self.loaded: dict[str, _Unit] = {}
        self.order: list[_Unit] = []              # each after the units it uses
        self.stack: list[A.Name] = []             # the units whose interfaces are being read

    def loader(self, where: Path) -> UnitLoader:
        return lambda n: self.load(n, where)

    def load(self, n: A.Name, where: Path) -> UnitSym:
        ids = [u.id for u in self.stack]
        if n.id in ids:
            cycle = self.stack[ids.index(n.id):]
            names = " -> ".join([u.text for u in cycle] + [cycle[0].text])
            raise CompileError([(n.pos, f"circular unit reference: {names}")])
        if n.id in self.loaded:
            return self.loaded[n.id].sym
        fname = n.id + ".pas"
        for d in [where, *self.include]:
            path = d / fname
            if path.is_file():
                break
        else:
            raise CompileError([(n.pos, f"unit '{n.text}' not found")])
        try:
            ast = parse_comp_unit(path.read_text(), iface_only=not self.full)
        except CompileError as e:
            raise _at(e, path)
        if not isinstance(ast, A.Unit):
            raise CompileError([(n.pos, f"{fname} is a program, not unit '{n.text}'")])
        if ast.name.id != n.id:
            raise CompileError([(n.pos, f"{fname} declares unit '{ast.name.text}', not '{n.text}'")])
        return self.interface(ast, path).sym

    def interface(self, ast: A.Unit, path: Path) -> _Unit:
        self.stack.append(ast.name)
        ch = Checker(self.tables.share(), self.loader(path.parent))
        try:
            sym = ch.unit_interface(ast)
        except CompileError as e:
            raise _at(e, path)
        finally:
            self.stack.pop()
        u = _Unit(ast, path, ch, sym)
        self.loaded[ast.name.id] = u
        self.order.append(u)
        return u

    def uses(self, names: tuple[A.Name, ...]) -> list[str]:
        return [self.loaded[n.id].sym.name for n in names if n.id in self.loaded]

    def implementation(self, u: _Unit) -> Part:
        try:
            info = u.checker.unit_implementation(u.ast)
        except CompileError as e:
            raise _at(e, u.path)
        return Part(u.ast.name.text, u.path, True, self.uses(u.ast.uses), info)


def front_file(path: Path, include: Sequence[Path] = (), full: bool = True) -> list[Part]:
    """Check and lower a source file: a program, with every unit it uses
    directly or not (``full``), or a unit, or (not ``full``) the program
    alone. The first part is the file's own; the units follow, each after
    the units it uses. A CompileError carries the file its positions are in."""
    units = Units(include, full)
    try:
        ast = parse_comp_unit(path.read_text())
    except CompileError as e:
        raise _at(e, path)
    if isinstance(ast, A.Unit):
        root = units.implementation(units.interface(ast, path))
        parts = [root]
        rest = [u for u in units.order if u.ast is not ast] if full else []
    else:
        ch = Checker(units.tables.share(), units.loader(path.parent))
        try:
            info = ch.program(ast)
        except CompileError as e:
            raise _at(e, path)
        parts = [Part(ast.name, path, False, units.uses(ast.uses), info)]
        rest = units.order if full else []
    parts += [units.implementation(u) for u in rest]
    for p in parts:
        p.module = lower(p.info)
    return parts


def merge(modules: Sequence[Q.Module], main: str = "sable_main") -> Q.Module:
    """One module from several, for the interpreter. Labels are already
    distinct (a unit's all begin with U$); frame slots are numbered per
    module, so each module's are moved past the previous ones'."""
    funcs: list[Q.Function] = []
    data: list[Q.Data] = []
    base = 0
    for m in copy.deepcopy(list(modules)):
        top = 0
        for f in m.functions:
            top = max(top, *f.slots, 0)
            if base:
                f.slots = {s + base: v for s, v in f.slots.items()}
                for b in f.blocks.values():
                    for q in b.body:
                        if isinstance(q, Q.FrameAddr) and q.slot is not None:
                            q.slot += base
            funcs.append(f)
        data += m.data
        base += top
    return Q.Module(funcs, data, main)


def back_naive(m: Q.Module) -> str:
    """Every temp in memory: the simplest back end that can be right."""
    from . import naive
    from .cfg import tidy
    from .emit import emit_module
    from .select import select
    code = {}
    for f in m.functions:
        tidy(f)
        code[f.name] = naive.allocate(f, select(f, []))
    return emit_module(m, code, {})


def back_irc(m: Q.Module, k: int = 25) -> str:
    from . import assem as R
    from .cfg import tidy
    from .emit import emit_module
    from .regalloc import allocate
    from .select import select
    code, colours = {}, {}
    for f in m.functions:
        tidy(f)
        r = allocate(f, select(f, [r for r in R.CALLEE if r in R.colours(k)]), k)
        code[f.name], colours[f.name] = r.code, r.colour
    return emit_module(m, code, colours)
