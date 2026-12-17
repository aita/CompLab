"""The pipeline, stage by stage, so that tests and the command line share it.

A program that uses units is compiled into one Quad module per unit and one
for the program (appendix B §1.4). ``front_file`` finds the units, reads
each unit's interface once, checks every unit's implementation, and lowers
each into its own module; ``merge`` puts the modules together for the
interpreter, which runs one module.

The book's chapters are doc/00-pipeline.md and doc/14-units.md. Entry
points: ``front`` (a program as text), ``front_file`` (a file and its
units) and ``merge``.
"""

from __future__ import annotations

import copy
from collections.abc import Sequence
from importlib import resources
from dataclasses import dataclass, field
from pathlib import Path

from . import ast as A
from . import quad as Q
from .lower import lower
from .parser import parse, parse_comp_unit
from .semant import REAL_UNIT, Checker, Info, UnitLoader, UnitSym, check
from .source import CompileError, read_source


def front(text: str) -> tuple[Info, Q.Module]:
    """Parse, check and lower a program given as text (without units).

    A program that uses Real comes with SysReal, merged into its module."""
    prog = parse(text)
    info = check(prog)
    m = lower(info)

    if info.reals:
        units = Units()
        m = merge([m, real_unit(units).module])
    return info, m


def real_unit_source() -> str:
    """The text of SysReal, the unit of Real routines shipped with the compiler."""
    return resources.files("sable").joinpath("runtime", "sysreal.pas").read_text()


def real_unit(units: Units) -> Part:
    """SysReal (runtime/sysreal.pas), checked and lowered as a unit of this
    compilation: the routines that every module using Real calls."""
    ast = parse_comp_unit(real_unit_source())
    assert isinstance(ast, A.Unit)

    u = units.interface(ast, Path("sysreal.pas"))
    p = units.implementation(u)
    p.module = lower(p.info)
    return p


# Compilations with units.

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
    """A unit whose interface has been read: its AST, file, and the checker
    that goes on to its implementation."""
    ast: A.Unit
    path: Path
    checker: Checker
    sym: UnitSym


def _is_file(path: Path) -> bool:
    """Path.is_file, False where the name cannot be a file (too long for the
    file system: ENAMETOOLONG), as the OCaml and Lean compilers read it."""
    try:
        return path.is_file()
    except OSError:
        return False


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
        """The loader for a uses clause in a file in directory ``where``."""
        return lambda n: self.load(n, where)

    def load(self, n: A.Name, where: Path) -> UnitSym:
        """The interface of the unit named n, read from its file the first time."""
        ids = [u.id for u in self.stack]
        if n.id in ids:
            cycle = self.stack[ids.index(n.id):]
            names = " -> ".join([u.text for u in cycle] + [cycle[0].text])
            raise CompileError([(n.pos, f"circular unit reference: {names}")])
        if n.id in self.loaded:
            return self.loaded[n.id].sym

        # The first file named <unit>.pas: next to the source, then in each -I directory.
        fname = n.id + ".pas"
        for d in [where, *self.include]:
            path = d / fname
            if _is_file(path):
                break
        else:
            raise CompileError([(n.pos, f"unit '{n.text}' not found")])

        try:
            text = read_source(path)
        except (OSError, UnicodeDecodeError):
            raise CompileError([(n.pos, f"cannot read {fname}: not a UTF-8 text file")])
        try:
            ast = parse_comp_unit(text, iface_only=not self.full)
        except CompileError as e:
            raise _at(e, path)
        if not isinstance(ast, A.Unit):
            raise CompileError([(n.pos, f"{fname} is a program, not unit '{n.text}'")])
        if ast.name.id != n.id:
            raise CompileError([(n.pos, f"{fname} declares unit '{ast.name.text}', not '{n.text}'")])
        return self.interface(ast, path).sym

    def interface(self, ast: A.Unit, path: Path) -> _Unit:
        """Check a unit's interface (reading the units it uses first) and record the unit."""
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
        """The declared names of the units in a uses clause."""
        return [self.loaded[n.id].sym.name for n in names if n.id in self.loaded]

    def implementation(self, u: _Unit) -> Part:
        """Check a unit's implementation; the unit as a Part, not lowered yet."""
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
        ast = parse_comp_unit(read_source(path))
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

    if full:
        add_real_unit(parts, units)
    return parts


def add_real_unit(parts: list[Part], units: Units) -> None:
    """Add SysReal to a compilation in which some module uses Real.

    SysReal uses no unit, so it goes right after the root: units come after
    the units they use (``link_dynamic``)."""
    uses_real = [p for p in parts if p.info.reals]
    has_real_unit = any(p.name == REAL_UNIT for p in parts)
    if not uses_real or has_real_unit:
        return

    for p in uses_real:
        p.uses.append(REAL_UNIT)
    parts.insert(1, real_unit(units))


def merge(modules: Sequence[Q.Module], main: str = "sable_main") -> Q.Module:
    """One module from several, for the interpreter. Labels are already
    distinct (a unit's all begin with U$); frame slots are numbered per
    module, so each module's are moved past the previous ones'. The
    modules' floating-point signatures (``fsig``) are pooled."""
    funcs: list[Q.Function] = []
    data: list[Q.Data] = []
    fsig: dict[str, Q.FSig] = {}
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
        fsig.update(m.fsig)
        base += top
    return Q.Module(funcs, data, main, fsig=fsig)

