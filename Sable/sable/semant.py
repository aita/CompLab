"""Semantic analysis: scopes, types, constants, and escape analysis (doc/02-semant.md).

Entry points: ``check(prog)`` for a program; ``Checker.unit_interface`` and
``Checker.unit_implementation`` for the two halves of a unit (doc/14-units.md).
Textbook: symbol tables and type checking, Appel, Modern Compiler
Implementation, ch. 5; constant folding of Pascal's arithmetic is in
``constfold.py``.

The result is a set of side tables keyed by AST nodes (``Info``). The AST is
not changed. Errors are collected, not raised one at a time: an expression
with an error gets ``ErrorT``, which is compatible with everything, so that
one mistake does not cascade into a page of messages.

Escape analysis (Appel 6.2, FindEscape) is done on the fly: a variable
escapes, and must live in memory, if it is used from a routine other than
the one that declares it, if its address is taken (``@x`` or passing it to
a ``var`` parameter), or if it is an aggregate. Everything else lives in a
temp and is subject to SSA and register allocation.

Reals (doc/23-real.md): a module that uses Real uses the unit SysReal
without saying so (``Info.reals``), and the real built-ins are folded here
as SysReal computes them at run time.
"""

from __future__ import annotations

import math
from collections.abc import Callable
from dataclasses import dataclass, field, replace
from enum import Enum, auto

from . import ast as A
from . import types as T
from .constfold import compare, fold, real_fold, real_int, real_round, real_trunc, wrap
from .quad import is_check_code
from .source import CompileError, Pos
from .types import PType

# The symbols a name can refer to.


class VarKind(Enum):
    """What declared a variable."""
    LOCAL = auto()                # a var declaration
    PARAM = auto()                # a parameter
    RESULT = auto()               # a function's result, set by assigning to its name
    TYPEDCONST = auto()           # const k: T = ...; an initialised static variable


@dataclass(eq=False, slots=True)
class VarSym:
    """A variable, parameter, function result or typed constant."""
    name: str
    type: PType
    level: int                    # the nesting level of the routine that declares it
    kind: VarKind
    mode: A.ParamMode = "val"     # how a parameter is passed
    escapes: bool = False
    init: A.Init | None = None    # for typed constants
    owner: RoutineSym | None = None

    @property
    def is_ref(self) -> bool:
        """Holds the address of the value rather than the value."""
        return self.kind is VarKind.PARAM and (self.mode == "var" or (
            self.mode == "const" and not T.is_scalar(self.type)))

    @property
    def is_const_param(self) -> bool:
        """A const parameter, which may not be changed."""
        return self.kind is VarKind.PARAM and self.mode == "const"


@dataclass(eq=False, slots=True)
class RoutineSym:
    """A procedure or function, or the main program (level 0)."""
    name: str
    label: str
    level: int
    parent: RoutineSym | None
    params: list[VarSym] = field(default_factory=list)
    result: PType | None = None
    result_var: VarSym | None = None
    locals: list[VarSym] = field(default_factory=list)
    nested: list[RoutineSym] = field(default_factory=list)
    decl: A.Routine | None = None
    body: A.Compound | None = None
    defined: bool = False
    pos: Pos = field(default_factory=lambda: Pos(0, 0))
    unit: str = ""                # the unit it belongs to ("" in the main program)
    iface: A.Routine | None = None  # its heading in the unit's interface
    text: str = ""                # the name as first declared (name is in lower case), for messages

    @property
    def has_link(self) -> bool:
        """Nested in another routine: it receives its parent's frame as a static link."""
        return self.level >= 2

    @property
    def returns_string(self) -> bool:
        """A string function: the caller passes a buffer for the result."""
        return isinstance(self.result, T.StringT)


@dataclass(eq=False, slots=True)
class ConstSym:
    """A constant: an enumeration member, a declared constant, true, maxint..."""
    name: str
    type: PType
    value: ConstValue | A.SetCons    # a set constant is kept as its constructor


@dataclass(eq=False, slots=True)
class TypeSym:
    """A type name."""
    name: str
    type: PType


@dataclass(eq=False, slots=True)
class BuiltinSym:
    """A predefined procedure or function, such as WriteLn or Ord."""
    name: str


@dataclass(eq=False, slots=True)
class WithField:
    """A field name made visible by ``with``: the record's address is in a temp."""
    with_stmt: A.With
    index: int                    # which of the with's records
    offset: int
    type: PType


@dataclass(eq=False, slots=True)
class UnitSym:
    """A unit named in a uses clause: the names its interface declares."""
    name: str                     # as declared in its 'unit' heading
    names: dict[str, Symbol]
    init: str                     # the label of its initialisation, U$.init


# The value of a constant: a Char is a str of one character, a Boolean an int.
type ConstValue = int | str | float

type Symbol = VarSym | RoutineSym | ConstSym | TypeSym | BuiltinSym | WithField | UnitSym

# Finds and reads the interface of the unit a uses clause names; raises a
# CompileError (unit not found, circular reference, ...) if it cannot.
type UnitLoader = Callable[[A.Name], UnitSym]

# Builtins that are procedures; the others are functions.
BUILTIN_PROCEDURES = ("write", "writeln", "read", "readln", "inc", "dec", "str", "halt",
                      "new", "dispose", "break", "continue", "exit", "runerror")

# The builtin functions of a real (an integer argument is converted).
REAL_FUNCTIONS = ("sqrt", "sin", "cos", "arctan", "exp", "ln", "trunc", "round", "int", "frac")

BUILTINS = """write writeln read readln inc dec ord chr succ pred low high length
copy pos str upcase abs sqr odd sizeof halt new dispose break continue exit
sqrt sin cos arctan exp ln trunc round int frac pi""".split()

# The routines of the real-number library (sable/runtime/sysreal.pas), a unit
# that every module that uses Real uses without saying so (doc/23-real.md).
REAL_UNIT = "SysReal"
# Built-ins that only SysReal sees: a real's bits as an integer and back, and a
# run-time error of a constant code.
REAL_UNIT_BUILTINS = ("realbits", "bitsreal", "runerror")

# The predefined type names.
PREDEFINED_TYPES: tuple[tuple[str, PType], ...] = (
    ("integer", T.INTEGER), ("longint", T.INTEGER), ("byte", T.BYTE), ("char", T.CHAR),
    ("boolean", T.BOOLEAN), ("real", T.REAL), ("double", T.REAL), ("string", T.STRING))

# The largest array or record: sizes and offsets stay far from 2^63.
MAX_AGGREGATE_SIZE = 1 << 26


@dataclass(slots=True)
class Info:
    """Everything the analysis learned, keyed by AST node."""
    types: dict[A.Expr, PType] = field(default_factory=dict)
    refs: dict[A.Name, Symbol] = field(default_factory=dict)
    consts: dict[A.Expr, ConstValue] = field(default_factory=dict)
    calls: dict[A.Expr, RoutineSym | BuiltinSym] = field(default_factory=dict)
    set_ctx: dict[A.SetCons, T.SetT] = field(default_factory=dict)
    with_types: dict[A.With, list[T.RecordT]] = field(default_factory=dict)
    for_vars: dict[A.For, VarSym] = field(default_factory=dict)
    routines: list[RoutineSym] = field(default_factory=list)
    main: RoutineSym | None = None
    globals: list[VarSym] = field(default_factory=list)   # in .bss or .data
    alias: dict[A.Expr, A.Name] = field(default_factory=dict)  # U.x read as the name x of unit U
    unit: str = ""                # a unit's name as declared; "" for the main program
    inits: list[str] = field(default_factory=list)        # U$.init of each unit in uses, in order
    exports: list[VarSym | RoutineSym] = field(default_factory=list)  # a unit's interface: .globl
    reals: bool = False           # the module uses Real: it has floating-point registers and uses SysReal

    def share(self) -> Info:
        """A new Info for another unit of the same compilation: the side tables
        keyed by AST node are shared (an imported set constant is lowered from
        its unit's AST), the lists of what the module defines are its own."""
        return Info(self.types, self.refs, self.consts, self.calls, self.set_ctx,
                    self.with_types, self.for_vars, alias=self.alias)


class Scope:
    """The names declared at one level, with a link to the enclosing scope."""

    def __init__(self, parent: Scope | None, routine: RoutineSym | None) -> None:
        self.parent = parent
        self.routine = routine
        self.names: dict[str, Symbol] = {}

    def lookup(self, name: str) -> Symbol | None:
        """The symbol a name refers to here, searching outwards; None if undeclared."""
        s: Scope | None = self
        while s is not None:
            if name in s.names:
                return s.names[name]
            s = s.parent
        return None


def ordinal_value(v: ConstValue) -> int:
    """The ordinal number of a constant: a Char is stored as a one-character str."""
    assert not isinstance(v, float)
    return ord(v) if isinstance(v, str) else v


class Checker:
    """Checks one program or unit, filling in an Info."""

    def __init__(self, info: Info | None = None, load: UnitLoader | None = None) -> None:
        self.info = info if info is not None else Info()
        self.load = load
        self.qual: dict[A.Name, UnitSym] = {}     # the alias of U.x -> U
        self.errors: list[tuple[Pos, str]] = []
        self.routine: RoutineSym | None = None
        self.loops = 0
        top = Scope(None, None)
        for name, t in PREDEFINED_TYPES:
            top.names[name] = TypeSym(name, t)
        top.names["false"] = ConstSym("false", T.BOOLEAN, 0)
        top.names["true"] = ConstSym("true", T.BOOLEAN, 1)
        top.names["maxint"] = ConstSym("maxint", T.INTEGER, T.INT_MAX)
        top.names["maxlongint"] = ConstSym("maxlongint", T.INTEGER, T.INT_MAX)
        for b in BUILTINS:
            top.names[b] = BuiltinSym(b)
        self.scope = top

    def err(self, pos: Pos, msg: str) -> PType:
        """Record an error; the result is the error type, for the caller to return."""
        self.errors.append((pos, msg))
        return T.ERROR

    # Programs, units and declarations.

    def program(self, prog: A.Program) -> Info:
        """Check a whole program; raises CompileError with every error found."""
        main = RoutineSym("main", "sable_main", 0, None, pos=prog.pos)
        self.info.main = main
        self.info.routines.append(main)
        self.routine = main
        self.use_units(prog.uses)
        self.scope = Scope(self.scope, main)
        self.block(prog.block, main)
        main.body = prog.block.body
        self.check_defined(main)
        self.raise_errors()
        return self.info

    def raise_errors(self) -> None:
        """Raise the errors collected so far, sorted by position, if any."""
        if self.errors:
            raise CompileError(sorted(self.errors, key=lambda e: (e[0].line, e[0].col)))

    def check_defined(self, main: RoutineSym) -> None:
        """Every forward or interface heading must have got its body."""
        for r in self.info.routines:
            if not r.defined and r is not main:
                if r.iface is not None:
                    self.err(r.pos, f"'{r.iface.name.text}' is declared in the interface but not implemented")
                else:
                    self.err(r.pos, f"forward routine '{r.text}' is never defined")

    def use_units(self, names: tuple[A.Name, ...]) -> None:
        """uses A, B: a scope for each unit's interface, in order, inside the
        builtins and outside one's own declarations; a later one hides an
        earlier one. The unit's own name is in its scope, as a qualifier."""
        seen: set[str] = set()
        for n in names:
            if n.id in seen:
                self.err(n.pos, f"'{n.text}' is already declared in this scope")
                continue
            seen.add(n.id)
            if self.load is None:
                raise CompileError([(n.pos, f"unit '{n.text}' not found")])
            u = self.load(n)
            layer = Scope(self.scope, None)
            layer.names[n.id] = u
            layer.names.update(u.names)
            self.scope = layer
            self.info.inits.append(u.init)

    def unit_interface(self, u: A.Unit) -> UnitSym:
        """The first half of a unit: its uses and its interface. What the interface
        declares is what a user of the unit sees; raises on an error."""
        name = u.name.text
        if name == REAL_UNIT:
            for b in REAL_UNIT_BUILTINS:
                self.scope.names[b] = BuiltinSym(b)
        init = RoutineSym("init", f"{name}$.init", 0, None, pos=u.pos, unit=name, defined=True)
        self.info.unit = name
        self.info.main = init
        self.info.routines.append(init)
        self.routine = init
        self.use_units(u.uses)
        self.scope = Scope(self.scope, init)
        self.decls(u.iface, init)
        for sym in self.scope.names.values():
            if isinstance(sym, VarSym):
                self.info.exports.append(sym)
            elif isinstance(sym, RoutineSym):
                sym.iface = sym.decl
                self.info.exports.append(sym)
        self.raise_errors()
        return UnitSym(name, dict(self.scope.names), init.label)

    def unit_implementation(self, u: A.Unit) -> Info:
        """The second half, in the scope the interface left: the implementation's
        declarations and the initialisation part."""
        assert u.impl is not None and self.info.main is not None
        init = self.info.main
        self.decls(u.impl, init)
        self.routine = init
        init.body = u.init if u.init is not None else A.Compound(u.pos, ())
        self.compound(init.body)
        self.check_defined(init)
        self.raise_errors()
        return self.info

    def block(self, b: A.Block, r: RoutineSym) -> None:
        """The declarations and statements of routine r."""
        self.decls(b.decls, r)
        self.routine = r
        self.compound(b.body)

    def decls(self, decls: tuple[A.Decl, ...], r: RoutineSym) -> None:
        """Declare each declaration in the current scope, in order."""
        # Pointers to types not declared yet (^Node before Node), resolved
        # at the end of the group or before the next routine.
        pending: list[tuple[T.PointerT, str, Pos]] = []
        for d in decls:
            match d:
                case A.ConstDecl():
                    self.const_decl(d, r)
                case A.TypeDecl():
                    t = self.type_expr(d.type, d.name.text, pending)
                    self.declare(d.name, TypeSym(d.name.id, t))
                case A.VarDecl():
                    t = self.type_expr(d.type, "", pending)
                    # A unit's variables are always in memory: another object may read them.
                    in_unit = r.level == 0 and r.unit != ""
                    for n in d.names:
                        v = VarSym(n.id, t, r.level, VarKind.LOCAL, owner=r,
                                   escapes=not T.is_scalar(t) or in_unit)
                        self.declare(n, v)
                        r.locals.append(v)
                case A.Routine():
                    self.resolve_pointers(pending)
                    self.routine_decl(d, r)
        self.resolve_pointers(pending)

    def resolve_pointers(self, pending: list[tuple[T.PointerT, str, Pos]]) -> None:
        """Fill in the target of each forward pointer type, now that its name must be declared."""
        for p, name, pos in pending:
            sym = self.scope.lookup(name)
            if isinstance(sym, TypeSym):
                p.target = sym.type
            else:
                self.err(pos, f"type '{name}' in '^{name}' is not declared")
                p.target = T.ERROR
        pending.clear()

    def declare(self, name: A.Name, sym: Symbol) -> None:
        """Add a name to the current scope; declaring it twice is an error."""
        prev = self.scope.names.get(name.id)
        r = self.scope.routine
        # A routine may follow its own heading (forward, or in a unit's interface), not a body.
        if prev is not None and not (
                isinstance(sym, RoutineSym) and isinstance(prev, RoutineSym) and not prev.defined):
            self.err(name.pos, f"'{name.text}' is already declared in this scope")
        elif prev is None and r is not None and r.result is not None and name.id == r.name:
            # In a function's own scope its name is the result, as in Turbo Pascal.
            self.err(name.pos, f"'{name.text}' is already declared in this scope")
        self.scope.names[name.id] = sym

    def const_decl(self, d: A.ConstDecl, r: RoutineSym) -> None:
        """A constant, or a typed constant (an initialised variable)."""
        if d.type is None:
            if isinstance(d.value, A.InitList):
                self.err(d.value.pos, "a parenthesised list needs a type: write 'const name: T = (...)'")
                self.declare(d.name, ConstSym(d.name.id, T.ERROR, 0))
                return
            t = self.expr(d.value)
            if isinstance(d.value, A.SetCons) and isinstance(t, T.SetT):
                if not all(x in self.info.consts and (y is None or y in self.info.consts)
                           for x, y in d.value.elems):
                    self.err(d.value.pos, "constant expression expected")
                self.declare(d.name, ConstSym(d.name.id, t, d.value))
                return
            if isinstance(t, T.SetT):
                # L - ['q'], or another set constant's name: folded into a constructor.
                elems = set_value(d.value, self.info)
                if elems is None:
                    self.err(d.value.pos, "constant expression expected")
                    elems = frozenset()
                self.declare(d.name, ConstSym(d.name.id, t, self.set_constructor(d.value.pos, elems, t)))
                return
            v = self.info.consts.get(d.value)
            if v is None:
                self.err(d.value.pos, "constant expression expected")
                v = 0
            self.declare(d.name, ConstSym(d.name.id, t, v))
            return

        t = self.type_expr(d.type, "", [])
        self.check_init(d.value, t)
        v = VarSym(d.name.id, t, 0, VarKind.TYPEDCONST, escapes=True, init=d.value, owner=r)
        self.declare(d.name, v)
        self.info.globals.append(v)

    def check_init(self, init: A.Init, t: PType) -> None:
        """A typed constant's value: a constant of type t, or a list for an array."""
        if isinstance(init, A.InitList):
            if not isinstance(t, T.ArrayT):
                self.err(init.pos, "a parenthesised list initialises only an array")
                return
            lo, hi = T.bounds(t.index)
            if len(init.items) != hi - lo + 1:
                self.err(init.pos, f"{hi - lo + 1} values expected, {len(init.items)} given")
            for it in init.items:
                self.check_init(it, t.elem)
            return
        et = self.expr(init, t if isinstance(t, T.SetT) else None)
        if isinstance(t, T.SetT) and isinstance(et, T.SetT):
            if set_value(init, self.info) is None:
                self.err(init.pos, "constant expression expected")
            elif not T.assignable(t, et):
                self.err(init.pos, f"cannot initialise {T.show(t)} with {T.show(et)}")
            return
        if isinstance(init, A.NilLit) and isinstance(t, T.PointerT):
            return                    # the only constant pointer
        v = self.info.consts.get(init)
        if v is None:
            self.err(init.pos, "constant expression expected")
        elif not T.assignable(t, et):
            self.err(init.pos, f"cannot initialise {T.show(t)} with {T.show(et)}")
        elif T.is_ordinal(t) and not T.bounds(t)[0] <= ordinal_value(v) <= T.bounds(t)[1]:
            self.err(init.pos, "constant out of range")

    def set_constructor(self, pos: Pos, elems: frozenset[int], t: T.SetT) -> A.SetCons:
        """A constructor of a folded set constant: its elements as ranges of literals."""
        ranges: list[tuple[A.Expr, A.Expr | None]] = []
        for lo, hi in int_ranges(elems):
            pair: list[A.Expr] = []
            for v in (lo, hi) if hi > lo else (lo,):
                x = A.IntLit(pos, v)
                self.info.types[x] = t.base
                self.const(x, v)
                pair.append(x)
            ranges.append((pair[0], pair[1] if len(pair) > 1 else None))
        e = A.SetCons(pos, tuple(ranges))
        self.info.set_ctx[e] = t
        self.info.types[e] = t
        return e

    def routine_decl(self, d: A.Routine, parent: RoutineSym) -> None:
        """A routine's heading, and its body if it has one."""
        prev = self.scope.names.get(d.name.id)
        if isinstance(prev, RoutineSym) and not prev.defined and prev.level == parent.level + 1:
            if d.body is None:
                # A second forward heading (or a forward one after the interface's).
                self.err(d.name.pos, f"'{d.name.text}' is already declared in this scope")
                return
            r = prev                  # the body of a forward declaration
            self.check_heading_again(r, d)
        else:
            r = self.new_routine(d, parent)
        if d.body is None:
            return

        # The body, in a scope of its own that holds the parameters.
        r.defined = True
        r.decl = d
        outer_scope, outer_routine = self.scope, self.routine
        self.scope = Scope(self.scope, r)
        self.routine = r
        for v in r.params:
            self.scope.names[v.name] = v
        self.block(d.body, r)
        r.body = d.body.body
        self.scope, self.routine = outer_scope, outer_routine

    def check_heading_again(self, r: RoutineSym, d: A.Routine) -> None:
        """The body of a forward or interface routine must repeat its heading."""
        if r.iface is not None and d.body is not None and not same_heading(r.iface, d):
            self.err(d.pos, f"'{d.name.text}' does not match its heading in the interface")
        elif r.iface is None and d.body is not None and r.decl is not None and not (
                same_heading(r.decl, d) or not d.params and (
                    same_heading(replace(r.decl, params=()), d)
                    or d.function and d.result is None and same_heading(replace(r.decl, params=(), result=None), d))):
            # As in Turbo Pascal, the body may leave out the parameter list and the result type.
            self.err(d.pos, f"'{d.name.text}' does not match its forward declaration")

    def new_routine(self, d: A.Routine, parent: RoutineSym) -> RoutineSym:
        """Declare a routine met for the first time: its label, parameters and result."""
        if parent.level > 0:
            label = f"{parent.label}.{d.name.text}"
        elif parent.unit:
            label = f"{parent.unit}${d.name.text}"
        else:
            label = "P." + d.name.text
        r = RoutineSym(d.name.id, label,
                       parent.level + 1, parent, decl=d, pos=d.pos, unit=parent.unit,
                       text=d.name.text)
        self.declare(d.name, r)
        parent.nested.append(r)
        self.info.routines.append(r)

        seen = {d.name.id} if d.result is not None else set()   # a function's name is its result
        for g in d.params:
            t = self.type_expr(g.type, "", [])
            for n in g.names:
                if n.id in seen:
                    self.err(n.pos, f"'{n.text}' is already declared in this scope")
                seen.add(n.id)
                v = VarSym(n.id, t, r.level, VarKind.PARAM, g.mode, owner=r)
                v.escapes = not v.is_ref and not T.is_scalar(t)   # copied into the frame
                r.params.append(v)

        if d.function and d.result is None:
            self.err(d.name.pos, f"the function '{d.name.text}' needs a result type")
        if d.result is not None:
            rt = self.type_expr(d.result, "", [])
            if not (T.is_scalar(rt) or isinstance(rt, T.StringT)):
                self.err(d.result.pos, "a function returns a scalar, a pointer or a string")
            r.result = rt
            r.result_var = VarSym(d.name.id, rt, r.level, VarKind.RESULT, owner=r,
                                  escapes=isinstance(rt, T.StringT))
        return r

    # Types.

    def type_expr(self, te: A.TypeExpr, name: str, pending: list[tuple[T.PointerT, str, Pos]]) -> PType:
        """The type a type expression denotes; name is the name it is declared
        with ("" if none), and a pointer to a type not declared yet goes on pending."""
        match te:
            case A.TName(name=n, unit=u):
                return self.named_type(te, n, u)
            case A.TString(length=None):
                return T.STRING
            case A.TString():
                return self.string_type(te)
            case A.TEnum(names=names):
                et = T.EnumT(name, [n.text for n in names])
                for k, n in enumerate(names):
                    self.declare(n, ConstSym(n.id, et, k))
                return et
            case A.TSubrange():
                return self.subrange_type(te, name)
            case A.TArray():
                return self.array_type(te, name, pending)
            case A.TRecord(fields=groups):
                return self.record_type(te, name, groups, pending)
            case A.TSet():
                return self.set_type(te, name, pending)
            case A.TPointer():
                return self.pointer_type(te, name, pending)
        return self.err(te.pos, "bad type")

    def named_type(self, te: A.TName, n: str, u: str | None) -> PType:
        """A type name, maybe qualified by its unit (U.T)."""
        sym = self.lookup_in(u, n)
        if isinstance(sym, TypeSym):
            if has_real(sym.type):
                self.info.reals = True
            return sym.type
        return self.err(te.pos, f"'{n if u is None else u + '.' + n}' is not a type")

    def string_type(self, te: A.TString) -> PType:
        """string[n]: n a constant in 1..255."""
        e = te.length
        assert e is not None
        self.expr(e)
        n = self.info.consts.get(e)
        if not isinstance(n, int) or not 1 <= n <= T.MAX_STRING_LENGTH:
            return self.err(te.pos, "string length must be a constant in 1..255")
        return T.StringT(n)

    def subrange_type(self, te: A.TSubrange, name: str) -> PType:
        """lo..hi: constants of one ordinal type, lo <= hi."""
        lo, hi = te.lo, te.hi
        lt, ht = self.expr(lo), self.expr(hi)
        lv, hv = self.info.consts.get(lo), self.info.consts.get(hi)
        if lv is None or hv is None:
            return self.err(te.pos, "subrange bounds must be constants")
        if not T.is_ordinal(lt) or not T.is_ordinal(ht):
            return self.err(te.pos, "subrange bounds must be ordinal")
        if not T.same_ordinal_family(lt, ht):
            return self.err(te.pos, "subrange bounds have different types")
        a, b = ordinal_value(lv), ordinal_value(hv)
        if a > b:
            return self.err(te.pos, "empty subrange")
        return T.SubrangeT(T.base_of(lt), a, b, name)

    def array_type(self, te: A.TArray, name: str, pending: list[tuple[T.PointerT, str, Pos]]) -> PType:
        """array[I] of E: I a bounded ordinal type."""
        it = self.type_expr(te.index, "", pending)
        et = self.type_expr(te.elem, "", pending)
        if isinstance(it, T.ErrorT) or isinstance(et, T.ErrorT):
            return T.ERROR
        if not T.is_ordinal(it) or isinstance(it, T.IntT):
            return self.err(te.index.pos, "array index must be a bounded ordinal type")
        lo, hi = T.bounds(it)
        if (hi - lo + 1) * T.size_of(et) > MAX_AGGREGATE_SIZE:
            return self.err(te.pos, "array is too large")
        return T.ArrayT(it, et, name)

    def set_type(self, te: A.TSet, name: str, pending: list[tuple[T.PointerT, str, Pos]]) -> PType:
        """set of B: B an ordinal type whose values lie in 0..255."""
        bt = self.type_expr(te.base, "", pending)
        if isinstance(bt, T.ErrorT):
            return bt
        if not T.is_ordinal(bt):
            return self.err(te.pos, "set base must be an ordinal type")
        lo, hi = T.bounds(bt)
        if lo < 0 or hi > T.SET_MAX_ELEMENT:
            return self.err(te.pos, "set elements must have ordinal values in 0..255")
        return T.SetT(bt, name)

    def pointer_type(self, te: A.TPointer, name: str, pending: list[tuple[T.PointerT, str, Pos]]) -> PType:
        """^T. A T not declared yet (^Node before Node) is resolved later,
        through pending; a qualified one (^U.T) must be declared."""
        tn, u = te.target, te.unit
        if u is not None:
            sym = self.lookup_in(u, tn)
            if isinstance(sym, TypeSym):
                return T.PointerT(sym.type, name)
            return self.err(te.pos, f"type '{u}.{tn}' in '^{u}.{tn}' is not declared")
        sym = self.scope.lookup(tn)
        if isinstance(sym, TypeSym):
            return T.PointerT(sym.type, name)
        p = T.PointerT(None, name)
        pending.append((p, tn, te.pos))
        return p

    def record_type(self, te: A.TRecord, name: str, groups: tuple[tuple[tuple[A.Name, ...], A.TypeExpr], ...],
                    pending: list[tuple[T.PointerT, str, Pos]]) -> PType:
        """Lay out a record: each field at the next offset aligned for its type."""
        rec = T.RecordT(name=name)
        off = 0
        for names, fte in groups:
            ft = self.type_expr(fte, "", pending)
            if isinstance(ft, T.ErrorT):
                continue
            a = T.align_of(ft)
            for n in names:
                off = align_up(off, a)
                if n.id in rec.fields:
                    self.err(n.pos, f"duplicate field '{n.text}'")
                rec.fields[n.id] = (off, ft)
                off += T.size_of(ft)

        # The record is aligned for its most demanding field, and padded to a multiple of that.
        rec.align = max((T.align_of(ft) for _, ft in rec.fields.values()), default=1)
        rec.size = max(1, align_up(off, rec.align))
        if rec.size > MAX_AGGREGATE_SIZE:
            return self.err(te.pos, "record is too large")
        return rec

    # Statements.

    def compound(self, c: A.Compound) -> None:
        """Check each statement of a compound statement."""
        for s in c.stmts:
            self.stmt(s)

    def stmt(self, s: A.Stmt) -> None:
        """Check one statement."""
        match s:
            case A.Assign(target=tgt, value=val):
                tt = self.lvalue(tgt, s)
                vt = self.expr(val, tt)
                if not T.assignable(tt, vt):
                    self.err(s.pos, f"cannot assign {T.show(vt)} to {T.show(tt)}{trunc_hint(tt, vt)}")
            case A.CallStmt(call=c):
                self.expr(c, stmt=True)
                if c not in self.info.calls:
                    self.err(s.pos, "a statement must be an assignment or a procedure call")
            case A.Compound():
                self.compound(s)
            case A.If(cond=c, then=th, else_=el):
                self.condition(c)
                self.stmt(th)
                if el is not None:
                    self.stmt(el)
            case A.While(cond=c, body=b):
                self.condition(c)
                self.loops += 1
                self.stmt(b)
                self.loops -= 1
            case A.Repeat(body=b, cond=c):
                self.loops += 1
                for x in b:
                    self.stmt(x)
                self.loops -= 1
                self.condition(c)
            case A.For():
                self.for_stmt(s)
            case A.Case():
                self.case_stmt(s)
            case A.With():
                self.with_stmt(s)
            case A.Empty():
                pass

    def for_stmt(self, s: A.For) -> None:
        """The control variable must be a local ordinal variable; the bounds fit its type."""
        v = s.var
        sym = self.scope.lookup(v.id)
        self.info.refs[v] = sym if sym is not None else ConstSym("?", T.ERROR, 0)
        vt = T.ERROR
        if not isinstance(sym, VarSym) or sym.kind is VarKind.TYPEDCONST or sym.is_ref:
            self.err(v.pos, "the control variable must be a simple variable")
        elif sym.is_const_param:
            self.err(v.pos, f"cannot modify the const parameter '{v.text}'")
        elif not T.is_ordinal(sym.type):
            self.err(v.pos, "the control variable must be of an ordinal type")
        else:
            vt = sym.type
            self.info.for_vars[s] = sym
            self.touch(sym, v.pos)

        for e in (s.lo, s.hi):
            et = self.expr(e, vt)
            if not T.assignable(vt, et):
                self.err(e.pos, f"bound of type {T.show(et)} for a {T.show(vt)} variable")

        self.loops += 1
        self.stmt(s.body)
        self.loops -= 1

    def case_stmt(self, s: A.Case) -> None:
        """An ordinal selector, and constant labels that do not overlap."""
        et = self.expr(s.expr)
        if not T.is_ordinal(et) and not isinstance(et, T.ErrorT):
            self.err(s.expr.pos, "case selector must be ordinal")

        seen: list[tuple[int, int]] = []      # the label ranges so far
        for arm in s.arms:
            for lo, hi in arm.labels:
                a = self.case_label(lo, et)
                b = self.case_label(hi, et) if hi is not None else a
                if a is None or b is None:
                    continue
                if a > b:
                    self.err(lo.pos, "empty range in a case label")
                    continue
                for (c, d) in seen:
                    if a <= d and c <= b:
                        self.err(lo.pos, "duplicate case label")
                seen.append((a, b))
            self.stmt(arm.body)

        if s.else_ is not None:
            for x in s.else_:
                self.stmt(x)

    def with_stmt(self, s: A.With) -> None:
        """The body is checked in a scope where each record's fields are names."""
        outer = self.scope
        self.scope = Scope(self.scope, self.routine)
        rts: list[T.RecordT] = []
        for k, r in enumerate(s.records):
            rt = self.expr(r)
            if not isinstance(rt, T.RecordT):
                if not isinstance(rt, T.ErrorT):
                    self.err(r.pos, "with needs a record")
                rts.append(T.RecordT())
                continue
            self.address_taken(r)
            rts.append(rt)
            for fname, (off, ft) in rt.fields.items():
                self.scope.names[fname] = WithField(s, k, off, ft)
        self.info.with_types[s] = rts

        self.stmt(s.body)
        self.scope = outer

    def case_label(self, e: A.Expr, sel: PType) -> int | None:
        """The label's value; None if it has none (the error is reported)."""
        t = self.expr(e)
        v = self.info.consts.get(e)
        if v is None:
            self.err(e.pos, "case label must be a constant")
            return 0
        if not T.same_ordinal_family(t, sel) and not isinstance(sel, T.ErrorT):
            self.err(e.pos, f"case label of type {T.show(t)} for a {T.show(sel)} selector")
        if not T.is_ordinal(t):
            return None
        if T.is_ordinal(sel) and T.same_ordinal_family(t, sel) and not (
                T.bounds(sel)[0] <= ordinal_value(v) <= T.bounds(sel)[1]):
            # As in Turbo Pascal: a label the selector's type cannot hold.
            self.err(e.pos, "constant out of range")
            return None
        return ordinal_value(v)

    def condition(self, e: A.Expr) -> None:
        """An if, while or until condition must be a Boolean."""
        t = self.expr(e)
        if not isinstance(T.base_of(t), (T.BoolT, T.ErrorT)):
            self.err(e.pos, f"Boolean expected, {T.show(t)} found")

    def lvalue(self, e: A.Expr, s: A.Stmt | None = None) -> PType:
        """The type of an assignment's target, which must be a variable that may change."""
        n = self.unalias(e)
        if isinstance(n, A.Name):
            sym = self.lookup_name(n)
            # Assigning to a function's own name sets its result, also from inside nested routines.
            if isinstance(sym, RoutineSym) and sym.result_var is not None and self.inside(sym):
                self.info.refs[n] = sym.result_var
                self.touch(sym.result_var, n.pos)
                self.info.types[n] = self.info.types[e] = sym.result_var.type
                return sym.result_var.type
            if isinstance(sym, ConstSym) or isinstance(sym, RoutineSym) or isinstance(sym, UnitSym):
                return self.err(n.pos, f"cannot assign to '{n.text}'")
            if isinstance(sym, VarSym) and sym.is_const_param:
                return self.err(n.pos, f"cannot assign to the const parameter '{n.text}'")
        t = self.expr(e)
        if not self.is_designator(e):
            return self.err(e.pos, "cannot assign to this expression")
        c = self.const_root(e)
        if c is not None:
            return self.err(c[1], f"cannot assign to the const parameter '{c[0]}'")
        return t

    def const_root(self, e: A.Expr) -> tuple[str, Pos] | None:
        """The const parameter a designator is part of (cs[1], cr.f, a field
        named in ``with cr do``), if any, with the position to report;
        through a pointer (cp^.f) it is not the parameter that changes."""
        at: Pos | None = None             # a with field's position
        while True:
            match self.info.alias.get(e, e):
                case A.Name() as n:
                    sym = self.info.refs.get(n)
                    if isinstance(sym, WithField):
                        at = at or n.pos
                        e = sym.with_stmt.records[sym.index]
                        continue
                    if isinstance(sym, VarSym) and sym.is_const_param:
                        return (n.text, at or n.pos)
                    return None
                case A.Field(base=b) | A.Index(base=b):
                    e = b
                case _:
                    return None

    def no_const(self, e: A.Expr) -> None:
        """e is about to be changed (Inc, Read, a var argument...): not a const parameter."""
        c = self.const_root(e)
        if c is not None:
            self.err(c[1], f"cannot modify the const parameter '{c[0]}'")

    def inside(self, r: RoutineSym) -> bool:
        """Is the routine being checked r, or nested in r?"""
        x = self.routine
        while x is not None:
            if x is r:
                return True
            x = x.parent
        return False

    def is_designator(self, e: A.Expr) -> bool:
        """Does e denote a variable (or part of one), which has an address?"""
        match self.info.alias.get(e, e):
            case A.Name() as n:
                return isinstance(self.info.refs.get(n), (VarSym, WithField))
            case A.Field(base=b) | A.Index(base=b):
                return self.is_designator(b)
            case A.Deref():
                return True
        return False

    def touch(self, v: VarSym, pos: Pos) -> None:
        """A use of a variable: if from another routine, it escapes."""
        if self.routine is not None and v.owner is not None and v.owner is not self.routine \
                and v.kind is not VarKind.TYPEDCONST:
            v.escapes = True

    def address_taken(self, e: A.Expr) -> None:
        """The address of the designator's root variable is needed."""
        while True:
            match self.info.alias.get(e, e):
                case A.Name() as e:
                    sym = self.info.refs.get(e)
                    if isinstance(sym, VarSym) and not sym.is_ref:
                        sym.escapes = True
                    return
                case A.Field(base=b) | A.Index(base=b):
                    if isinstance(self.info.types.get(b), (T.PointerT,)):
                        return
                    e = b
                case _:
                    return

    # Expressions.

    def expr(self, e: A.Expr, want: PType | None = None, stmt: bool = False) -> PType:
        """The type of e, recorded in the side tables. ``want`` is the type
        expected (it gives a set constructor its type); ``stmt`` is true for
        a procedure call statement."""
        a = self.unalias(e)
        t = self.expr_(a, want, stmt)
        if isinstance(t, T.RealT):
            self.info.reals = True
        self.info.types[a] = t
        if a is not e:
            self.info.types[e] = t
            if a in self.info.consts:
                self.info.consts[e] = self.info.consts[a]
            if a in self.info.calls:
                self.info.calls[e] = self.info.calls[a]
        return t

    # Names qualified by a unit, U.x.

    def unalias(self, e: A.Expr) -> A.Expr:
        """``U.x`` where ``U`` names a unit (and no other name hides it) is the
        name ``x`` of that unit's interface: a Name made for it, looked up there."""
        if not isinstance(e, A.Field) or not isinstance(e.base, A.Name):
            return e
        if e in self.info.alias:
            return self.info.alias[e]
        u = self.scope.lookup(e.base.id)
        if not isinstance(u, UnitSym):
            return e
        n = A.Name(e.base.pos, e.name, f"{e.base.text}.{e.text or e.name}")
        self.info.alias[e] = n
        self.qual[n] = u
        return n

    def lookup_name(self, n: A.Name) -> Symbol | None:
        """The symbol a name refers to: in its unit's interface if it was qualified."""
        u = self.qual.get(n)
        if u is not None:
            return u.names.get(n.id)
        return self.scope.lookup(n.id)

    def lookup_in(self, unit: str | None, name: str) -> Symbol | None:
        """A type's name, maybe qualified (U.T)."""
        if unit is None:
            return self.scope.lookup(name)
        u = self.scope.lookup(unit)
        return u.names.get(name) if isinstance(u, UnitSym) else None

    def const(self, e: A.Expr, v: ConstValue) -> None:
        """Record that e is a constant with value v."""
        self.info.consts[e] = v

    def real_const(self, e: A.Expr, v: float) -> None:
        """A real constant expression's value: an infinity (or a NaN) is an error,
        as a literal too large is (lexer.real_value)."""
        if math.isinf(v) or math.isnan(v):
            self.err(e.pos, "real constant out of range")
        else:
            self.const(e, v)

    def expr_(self, e: A.Expr, want: PType | None, stmt: bool) -> PType:
        """The type of e, which is not an alias U.x."""
        match e:
            case A.InitList():
                return self.err(e.pos, "a parenthesised list is only the value of a typed constant")
            case A.IntLit() | A.RealLit() | A.StrLit() | A.NilLit():
                return self.literal(e)
            case A.Name():
                return self.name(e, stmt)
            case A.Field():
                return self.field_type(e)
            case A.Index():
                return self.index_type(e)
            case A.Deref(base=b):
                bt = self.expr(b)
                if isinstance(bt, T.ErrorT):
                    return bt
                if not isinstance(bt, T.PointerT) or bt.target is None:
                    return self.err(e.pos, f"'{T.show(bt)}' is not a pointer")
                return bt.target
            case A.Call():
                return self.call(e, stmt)
            case A.Unary():
                return self.unary(e, want)
            case A.Binary():
                return self.binary(e, want)
            case A.SetCons():
                return self.set_cons(e, want)
            case A.AddrOf(operand=x):
                xt = self.expr(x)
                if not self.is_designator(x):
                    return self.err(e.pos, "'@' needs a variable")
                self.address_taken(x)
                return T.PointerT(xt)
        return self.err(e.pos, "bad expression")

    def literal(self, e: A.IntLit | A.RealLit | A.StrLit | A.NilLit) -> PType:
        """A literal is a constant; a string of one character is a Char."""
        match e:
            case A.IntLit(value=v):
                if v > T.INT_MAX:
                    return self.err(e.pos, "integer constant out of range")
                self.const(e, v)
                return T.INTEGER
            case A.RealLit(value=v):
                self.const(e, v)
                return T.REAL
            case A.StrLit(value=s):
                self.const(e, s)
                if len(s) == 1:
                    return T.CHAR
                return T.StringT(max(len(s), 1))
        return T.NIL

    def field_type(self, e: A.Field) -> PType:
        """r.f: a field of a record."""
        bt = self.expr(e.base)
        if isinstance(bt, T.ErrorT):
            return bt
        if not isinstance(bt, T.RecordT):
            return self.err(e.pos, f"'{T.show(bt)}' has no fields")
        if e.name not in bt.fields:
            return self.err(e.pos, f"no field '{e.text}'")
        return bt.fields[e.name][1]

    def index_type(self, e: A.Index) -> PType:
        """a[i] of an array, or s[i] of a string (a Char); a constant index
        must be in range."""
        bt = self.expr(e.base)
        ix = e.index
        it = self.expr(ix)
        if isinstance(bt, T.ErrorT):
            return bt
        if isinstance(bt, T.StringT):
            sv = self.info.consts.get(ix)
            if not isinstance(T.base_of(it), (T.IntT, T.ErrorT)):
                self.err(ix.pos, "string index must be an integer")
            elif isinstance(sv, int) and not 0 <= sv <= bt.maxlen:
                self.err(ix.pos, "constant index out of range")
            return T.CHAR
        if not isinstance(bt, T.ArrayT):
            return self.err(e.pos, f"'{T.show(bt)}' cannot be indexed")
        if not T.assignable(bt.index, it):
            self.err(ix.pos, f"index of type {T.show(it)} for {T.show(bt.index)}")
        v = self.info.consts.get(ix)
        if v is not None and T.is_ordinal(it):
            lo, hi = T.bounds(bt.index)
            if not lo <= ordinal_value(v) <= hi:
                self.err(ix.pos, "constant index out of range")
        return bt.elem

    def unary(self, e: A.Unary, want: PType | None) -> PType:
        """-x and +x on integers and reals; not on Booleans and (bitwise) on integers."""
        op, x = e.op, e.operand
        xt = self.expr(x, want)
        xv = self.info.consts.get(x)
        if isinstance(xt, T.ErrorT):
            return xt

        if op == "not":
            if isinstance(T.base_of(xt), T.BoolT):
                if xv is not None:
                    self.const(e, 1 - ordinal_value(xv))
                return T.BOOLEAN
            if isinstance(T.base_of(xt), T.IntT):
                if isinstance(xv, int):
                    self.const(e, ~xv)
                return T.INTEGER
            return self.err(e.pos, f"'not' on {T.show(xt)}")

        if isinstance(xt, T.RealT):
            if isinstance(xv, (int, float)):
                self.const(e, -float(xv) if op == "-" else float(xv))
            return T.REAL

        if not isinstance(T.base_of(xt), T.IntT):
            return self.err(e.pos, f"'{op}' on {T.show(xt)}")
        if isinstance(xv, int):
            self.const(e, wrap(-xv if op == "-" else xv))
        return T.INTEGER

    def set_cons(self, e: A.SetCons, want: PType | None) -> PType:
        """A set constructor takes the set type wanted where it stands, if any;
        otherwise the type of its elements decides."""
        # The elements must all be of one ordinal type.
        base: PType | None = None
        mixed = False
        for lo, hi in e.elems:
            for x in (lo, hi):
                if x is None:
                    continue
                xt = self.expr(x)
                if not T.is_ordinal(xt) and not isinstance(xt, T.ErrorT):
                    self.err(x.pos, "set elements must be ordinal")
                elif base is None or isinstance(base, T.ErrorT):
                    base = T.base_of(xt)
                elif not T.same_ordinal_family(base, xt):
                    self.err(x.pos, "set elements of different types")
                    mixed = True

        # Integers and characters make a set of 0..255; an enumeration or
        # Boolean a set of that type. An untyped ``[]`` (on the other side of
        # ``[] = [k]``) wants nothing: its small set would drop k = 255. A set
        # of other elements than the one wanted keeps its own type, so that
        # ``['a']`` is no set of 0..63: where it stands reports the mismatch
        # (unless the elements were reported already).
        if isinstance(want, T.SetT) and not isinstance(want.base, T.ErrorT) and (
                mixed or base is None or isinstance(base, T.ErrorT) or T.same_ordinal_family(base, want.base)):
            st = want
        elif base is not None and not isinstance(base, (T.ErrorT, T.EnumT, T.BoolT)):
            st = T.SetT(T.SubrangeT(base, 0, 255))
        else:
            st = T.SetT(base or T.ERROR)
        self.info.set_ctx[e] = st

        if not isinstance(st.base, T.ErrorT):
            # A constant element must be one of the set's (a variable one is dropped).
            slo, shi = T.bounds(st.base)
            for lo, hi in e.elems:
                for x in (lo, hi):
                    v = self.info.consts.get(x) if x is not None else None
                    if x is not None and v is not None and T.is_ordinal(self.info.types[x]) \
                            and T.same_ordinal_family(self.info.types[x], st.base) \
                            and not slo <= ordinal_value(v) <= shi:
                        msg = "constant set element out of range"
                        if (x.pos, msg) not in self.errors:     # a constructor may be checked twice
                            self.err(x.pos, msg)
        return st

    def binary(self, e: A.Binary, want: PType | None) -> PType:
        """The type of a binary operation, and its value if both sides are constants."""
        op = e.op
        lt, rt = self.binary_operands(e, want)
        lv, rv = self.info.consts.get(e.left), self.info.consts.get(e.right)
        if isinstance(lt, T.ErrorT) or isinstance(rt, T.ErrorT):
            return T.ERROR
        lb, rb = T.base_of(lt), T.base_of(rt)

        if op == "in":
            if not isinstance(rt, T.SetT):
                return self.err(e.pos, "'in' needs a set on the right")
            if not T.same_ordinal_family(lt, rt.base) and not isinstance(rt.base, T.ErrorT):
                return self.err(e.pos, f"{T.show(lt)} is not an element type of {T.show(rt)}")
            return T.BOOLEAN
        if op in ("=", "<>", "<", "<=", ">", ">="):
            if isinstance(lt, T.RealT) or isinstance(rt, T.RealT):
                return self.real_comparison(e, lt, rt, lv, rv)
            return self.comparison(e, lt, rt, lv, rv)

        if op in ("and", "or", "xor") and isinstance(lb, T.BoolT) and isinstance(rb, T.BoolT):
            if lv is not None and rv is not None:
                folded = fold(op, ordinal_value(lv), ordinal_value(rv))
                assert folded is not None
                self.const(e, folded)
            return T.BOOLEAN
        if op == "+" and is_stringish(lt) and is_stringish(rt):
            return self.concatenation(e, lv, rv)
        if isinstance(lt, T.SetT) and isinstance(rt, T.SetT) and op in ("+", "-", "*") and same_set_family(lt, rt):
            # A set in memory on either side makes the result one: no element is lost.
            return rt if T.is_small_set(lt) and not T.is_small_set(rt) else lt
        if op in ("+", "-", "*", "/") and T.is_numeric(lt) and T.is_numeric(rt) and (
                op == "/" or isinstance(lt, T.RealT) or isinstance(rt, T.RealT)):
            return self.real_arithmetic(e, lv, rv)
        if op in ("div", "mod") and (isinstance(lt, T.RealT) or isinstance(rt, T.RealT)):
            return self.err(e.pos, f"'{op}' is integer division; '/' divides reals")
        if isinstance(lb, T.IntT) and isinstance(rb, T.IntT) and op in (
                "+", "-", "*", "div", "mod", "and", "or", "xor", "shl", "shr"):
            return self.integer_arithmetic(e, lv, rv)
        return self.err(e.pos, f"operator '{op}' on {T.show(lt)} and {T.show(rt)}")

    def binary_operands(self, e: A.Binary, want: PType | None) -> tuple[PType, PType]:
        """The types of both operands. A set constructor on one side takes its
        type from the other side (or from ``want``, for + - *)."""
        op = e.op
        lt = self.expr(e.left, want if op in ("+", "-", "*") else None)
        if op == "in":
            return lt, self.expr(e.right)
        rt = self.expr(e.right, lt if isinstance(lt, T.SetT) else None)
        if isinstance(rt, T.SetT) and isinstance(e.left, A.SetCons):
            lt = self.expr(e.left, rt)
        return lt, rt

    def concatenation(self, e: A.Binary, lv: ConstValue | None, rv: ConstValue | None) -> PType:
        """s + t on strings and Chars; two constants make a constant of at most 255 characters."""
        if isinstance(lv, str) and isinstance(rv, str):
            if len(lv) + len(rv) > T.MAX_STRING_LENGTH:
                self.err(e.pos, "string constant longer than 255 characters")
            self.const(e, (lv + rv)[:T.MAX_STRING_LENGTH])
        return T.STRING

    def integer_arithmetic(self, e: A.Binary, lv: ConstValue | None, rv: ConstValue | None) -> PType:
        """An arithmetic or bitwise operator on integers, folded on constants."""
        if isinstance(lv, int) and isinstance(rv, int):
            v = fold(e.op, lv, rv)
            if v is None:
                return self.err(e.pos, "division by zero in a constant expression")
            self.const(e, v)
        return T.INTEGER

    def real_arithmetic(self, e: A.Binary, lv: ConstValue | None, rv: ConstValue | None) -> PType:
        """+ - * / with a real on either side, or / on integers: an integer
        operand is converted to a real first."""
        if isinstance(lv, (int, float)) and isinstance(rv, (int, float)):
            x, y = float(lv), float(rv)
            if e.op == "/" and y == 0:
                return self.err(e.pos, "division by zero in a constant expression")
            self.real_const(e, real_fold(e.op, x, y))
        return T.REAL

    def real_comparison(self, e: A.Binary, lt: PType, rt: PType,
                        lv: ConstValue | None, rv: ConstValue | None) -> PType:
        """A comparison with a real on one side: the other side must be a number."""
        if not (T.is_numeric(lt) and T.is_numeric(rt)):
            return self.err(e.pos, f"cannot compare {T.show(lt)} with {T.show(rt)}")
        if isinstance(lv, (int, float)) and isinstance(rv, (int, float)):
            self.const(e, int(compare(e.op, float(lv), float(rv))))
        return T.BOOLEAN

    def comparison(self, e: A.Binary, lt: PType, rt: PType,
                   lv: ConstValue | None, rv: ConstValue | None) -> PType:
        """=, <>, <, <=, >, >= on ordinals, strings, pointers (= and <> only)
        and sets (no < or >)."""
        op = e.op
        if T.is_ordinal(lt) and T.is_ordinal(rt):
            if not T.same_ordinal_family(lt, rt):
                return self.err(e.pos, f"cannot compare {T.show(lt)} with {T.show(rt)}")
            if lv is not None and rv is not None:
                self.const(e, int(compare(op, ordinal_value(lv), ordinal_value(rv))))
            return T.BOOLEAN
        if is_stringish(lt) and is_stringish(rt):
            return T.BOOLEAN
        if isinstance(lt, (T.PointerT, T.NilT)) and isinstance(rt, (T.PointerT, T.NilT)) and op in ("=", "<>"):
            return T.BOOLEAN
        if isinstance(lt, T.SetT) and isinstance(rt, T.SetT) and op in ("=", "<>", "<=", ">=") \
                and same_set_family(lt, rt):
            return T.BOOLEAN
        return self.err(e.pos, f"cannot compare {T.show(lt)} with {T.show(rt)}")

    def name(self, e: A.Name, stmt: bool) -> PType:
        """The type of a name used as a value; a routine's name alone is a call."""
        sym = self.lookup_name(e)
        if sym is None:
            return self.err(e.pos, f"'{e.text}' is not declared")
        self.info.refs[e] = sym
        match sym:
            case VarSym():
                self.touch(sym, e.pos)
                return sym.type
            case ConstSym(value=v, type=t):
                if not isinstance(v, A.SetCons):
                    self.const(e, v)
                return t
            case WithField(type=t):
                return t
            case TypeSym():
                return self.err(e.pos, f"type '{e.text}' used as a value")
            case UnitSym():
                return self.err(e.pos, f"unit '{e.text}' used as a value")
            case RoutineSym():
                self.info.calls[e] = sym
                return self.check_args(e, sym, (), stmt)
            case BuiltinSym():
                self.info.calls[e] = sym
                return self.builtin(e, sym.name, (), stmt)
        return T.ERROR

    def call(self, e: A.Call, stmt: bool) -> PType:
        """A call with arguments: of a routine, a builtin, or a type (a cast)."""
        fn = self.unalias(e.fn)
        if not isinstance(fn, A.Name):
            return self.err(e.pos, "only a routine can be called")
        sym = self.lookup_name(fn)
        if sym is None:
            return self.err(e.pos, f"'{fn.text}' is not declared")
        self.info.refs[fn] = sym
        if isinstance(sym, RoutineSym):
            self.info.calls[e] = sym
            return self.check_args(e, sym, e.args, stmt)
        if isinstance(sym, BuiltinSym):
            self.info.calls[e] = sym
            return self.builtin(e, sym.name, e.args, stmt)
        if isinstance(sym, TypeSym) and len(e.args) == 1:
            # A type cast between ordinal types, e.g. Char(65) or Color(2).
            at = self.expr(e.args[0].expr)
            if T.is_ordinal(sym.type) and (T.is_ordinal(at) or isinstance(at, T.ErrorT)):
                v = self.info.consts.get(e.args[0].expr)
                if v is not None:
                    # A one-byte type keeps the low byte, as Chr does.
                    n = ordinal_value(v)
                    self.const(e, n & 255 if T.size_of(sym.type) == 1 else n)
                self.info.calls[e] = BuiltinSym("cast")
                return sym.type
        return self.err(e.pos, f"'{fn.text}' is not a routine")

    def check_args(self, e: A.Expr, r: RoutineSym, args: tuple[A.Arg, ...], stmt: bool) -> PType:
        """The arguments of a call of a declared routine, against its parameters."""
        if r.result is None and not stmt:
            return self.err(e.pos, f"procedure '{r.text}' used as a value")
        if len(args) != len(r.params):
            self.err(e.pos, f"'{r.text}' takes {len(r.params)} arguments, {len(args)} given")
        for a, p in zip(args, r.params):
            if a.width is not None:
                self.err(a.pos, "a width is allowed only in Write and Str")
            at = self.expr(a.expr, p.type)
            if p.mode == "var":
                if not self.is_designator(a.expr):
                    self.err(a.pos, "a var argument must be a variable")
                elif not same_for_var(p.type, at):
                    self.err(a.pos, f"var argument of type {T.show(at)} for {T.show(p.type)}")
                else:
                    self.no_const(a.expr)
                self.address_taken(a.expr)
            elif not T.assignable(p.type, at):
                self.err(a.pos, f"argument of type {T.show(at)} for {T.show(p.type)}{trunc_hint(p.type, at)}")
            elif p.mode == "const" and not T.is_scalar(p.type) and self.is_designator(a.expr):
                self.address_taken(a.expr)
        return r.result if r.result is not None else T.ERROR

    def format_args(self, a: A.Arg, t: PType) -> None:
        """``x:w`` and ``x:w:d`` in Write and Str: integers; ``:d`` only for a real."""
        for x in (a.width, a.decimals):
            if x is not None:
                xt = self.expr(x)
                if not isinstance(T.base_of(xt), (T.IntT, T.ErrorT)):
                    self.err(x.pos, "width must be an integer" if x is a.width else "decimals must be an integer")
        if a.decimals is not None and not isinstance(t, (T.RealT, T.ErrorT)):
            self.err(a.decimals.pos, "decimals are allowed only for a real")

    def builtin(self, e: A.Expr, name: str, args: tuple[A.Arg, ...], stmt: bool) -> PType:
        """The type of a call of a builtin, checking its arguments."""
        if name in BUILTIN_PROCEDURES and not stmt:
            return self.err(e.pos, f"'{name}' is a procedure")
        if name not in BUILTIN_PROCEDURES and stmt:
            self.err(e.pos, f"'{name}' is a function; its value is unused")

        if name in ("write", "writeln"):
            self.builtin_write(args)
            return T.ERROR

        # Only Write and Str take a width (Str checks its own).
        if name != "str":
            for a in args:
                if a.width is not None:
                    self.err(a.pos, "a width is allowed only in Write and Str")

        if name in BUILTIN_PROCEDURES:
            self.builtin_procedure(e, name, args)
            return T.ERROR
        if name == "sizeof":
            if self.arity(e, name, args, 1, 1):
                self.builtin_sizeof(e, args[0])
            return T.INTEGER
        if name in ("low", "high"):
            if self.arity(e, name, args, 1, 1):
                return self.builtin_low_high(e, name, args[0])
            return T.ERROR
        return self.builtin_function(e, name, args)

    def arity(self, e: A.Expr, name: str, args: tuple[A.Arg, ...], lo: int, hi: int) -> bool:
        """Does the call have lo..hi arguments? If not, report it."""
        if lo <= len(args) <= hi:
            return True
        if lo != hi:
            self.err(e.pos, f"{name} takes {lo}..{hi} arguments")
        else:
            self.err(e.pos, f"{name} takes {lo} argument(s)")
        return False

    def builtin_write(self, args: tuple[A.Arg, ...]) -> None:
        """Write and WriteLn take ordinals (not enumerations), strings and
        reals, each with a width (and a real with its decimals)."""
        for a in args:
            t = self.expr(a.expr)
            writable = (T.is_ordinal(t) and not isinstance(T.base_of(t), T.EnumT)) or is_stringish(t)
            if not writable and not isinstance(t, (T.ErrorT, T.RealT)):
                self.err(a.pos, f"cannot write a {T.show(t)}")
            self.format_args(a, t)

    def builtin_procedure(self, e: A.Expr, name: str, args: tuple[A.Arg, ...]) -> None:
        """The builtin procedures other than Write."""
        if name in ("read", "readln"):
            self.builtin_read(args)
        elif name in ("break", "continue"):
            self.arity(e, name, args, 0, 0)
            if self.loops == 0:
                self.err(e.pos, f"{name} outside a loop")
        elif name == "exit":
            self.arity(e, name, args, 0, 0)
        elif name == "runerror":
            if self.arity(e, name, args, 1, 1):
                self.expr(args[0].expr)
                if not is_check_code(self.info.consts.get(args[0].expr)):
                    self.err(args[0].pos, "RunError needs the constant code of a run-time error")
        elif name in ("inc", "dec"):
            if self.arity(e, name, args, 1, 2):
                self.builtin_inc_dec(name, args)
        elif name == "halt":
            if self.arity(e, name, args, 0, 1) and args:
                t = self.expr(args[0].expr)
                if isinstance(t, T.RealT):      # the exit code would be the low byte of its bits
                    self.err(args[0].pos, f"argument of type {T.show(t)} for {T.show(T.INTEGER)}"
                                          f"{trunc_hint(T.INTEGER, t)}")
        elif name in ("new", "dispose"):
            if self.arity(e, name, args, 1, 1):
                t = self.expr(args[0].expr)
                if not isinstance(t, (T.PointerT, T.ErrorT)) or not self.is_designator(args[0].expr):
                    self.err(args[0].pos, f"{name} needs a pointer variable")
                elif name == "new":
                    self.no_const(args[0].expr)
        elif name == "str":
            if self.arity(e, name, args, 2, 2):
                self.builtin_str(args)

    def builtin_read(self, args: tuple[A.Arg, ...]) -> None:
        """Read and ReadLn: into integer, Char and string variables."""
        for a in args:
            t = self.expr(a.expr)
            if not self.is_designator(a.expr):
                self.err(a.pos, "Read needs variables")
            elif not isinstance(T.base_of(t), (T.IntT, T.CharT, T.ErrorT)) and not isinstance(t, T.StringT):
                self.err(a.pos, f"cannot read a {T.show(t)}")
            else:
                self.no_const(a.expr)
            self.address_taken(a.expr)

    def builtin_inc_dec(self, name: str, args: tuple[A.Arg, ...]) -> None:
        """Inc(x) and Dec(x), with an optional integer step."""
        t = self.expr(args[0].expr)
        if not self.is_designator(args[0].expr) or not T.is_ordinal(t) and not isinstance(t, T.ErrorT):
            self.err(args[0].pos, f"{name} needs an ordinal variable")
        else:
            self.no_const(args[0].expr)
        if len(args) == 2:
            nt = self.expr(args[1].expr)
            if not isinstance(T.base_of(nt), (T.IntT, T.ErrorT)):
                self.err(args[1].pos, "the step must be an integer")

    def builtin_str(self, args: tuple[A.Arg, ...]) -> None:
        """Str(x[:w[:d]], s): an integer or a real into a string variable."""
        t = self.expr(args[0].expr)
        if not isinstance(T.base_of(t), (T.IntT, T.ErrorT, T.RealT)):
            self.err(args[0].pos, "Str converts an integer or a real")
        self.format_args(args[0], t)
        if args[1].width is not None:
            self.err(args[1].pos, "a width is allowed only in Write and Str")
        st = self.expr(args[1].expr)
        if not isinstance(st, (T.StringT, T.ErrorT)) or not self.is_designator(args[1].expr):
            self.err(args[1].pos, "Str needs a string variable")
        else:
            self.no_const(args[1].expr)
        self.address_taken(args[1].expr)

    def builtin_sizeof(self, e: A.Expr, arg: A.Arg) -> None:
        """SizeOf(T) or SizeOf(x): a constant."""
        self.const(e, T.size_of(self.type_or_expr(arg.expr)))

    def type_or_expr(self, x: A.Expr) -> PType:
        """The argument of SizeOf, Low or High: a type's name, string[n], or an expression."""
        a = self.unalias(x)
        sym = self.lookup_name(a) if isinstance(a, A.Name) else None
        if isinstance(sym, TypeSym):
            return sym.type
        if isinstance(a, A.Index) and isinstance(a.base, A.Name) and a.base.id == "string":
            # string[n]: no identifier is spelt "string", so this is the keyword.
            return self.type_expr(A.TString(a.pos, a.index), "", [])
        return self.expr(a)

    def builtin_low_high(self, e: A.Expr, name: str, arg: A.Arg) -> PType:
        """Low and High of an ordinal type, an array's index type or a string: constants."""
        t = self.type_or_expr(arg.expr)
        if isinstance(t, T.ArrayT):
            t = t.index
        if isinstance(t, T.StringT):
            self.const(e, 0 if name == "low" else t.maxlen)
            return T.INTEGER
        if isinstance(t, T.ErrorT):
            return T.ERROR                  # reported already
        if not T.is_ordinal(t):
            return self.err(e.pos, f"{name} of {T.show(t)}")
        lo, hi = T.bounds(t)
        self.const(e, lo if name == "low" else hi)
        return t

    def builtin_function(self, e: A.Expr, name: str, args: tuple[A.Arg, ...]) -> PType:
        """The builtin functions of one argument (Copy and Pos take more), folded
        when the argument is a constant."""
        if name == "pi":
            self.arity(e, name, args, 0, 0)
            self.const(e, math.pi)
            return T.REAL
        if name in ("realbits", "bitsreal"):
            return self.builtin_bits(e, name, args)

        max_args = 3 if name == "copy" else 2 if name == "pos" else 1
        if not self.arity(e, name, args, 1, max_args):
            return T.ERROR
        t = self.expr(args[0].expr)
        v = self.info.consts.get(args[0].expr)
        if isinstance(t, T.ErrorT):
            return t

        if name in ("ord", "chr", "succ", "pred"):
            return self.ordinal_function(e, name, t, v)
        if name in REAL_FUNCTIONS or (name in ("abs", "sqr") and isinstance(t, T.RealT)):
            return self.real_function(e, name, t, v)
        if name in ("abs", "sqr", "odd"):
            return self.integer_function(e, name, t, v)
        if name in ("upcase", "length", "copy", "pos"):
            return self.string_function(e, name, args, t, v)
        return self.err(e.pos, f"unknown builtin {name}")

    def ordinal_function(self, e: A.Expr, name: str, t: PType, v: ConstValue | None) -> PType:
        """Ord, Chr, Succ and Pred."""
        b = T.base_of(t)
        if name == "ord":
            if not T.is_ordinal(t):
                return self.err(e.pos, "Ord needs an ordinal")
            if v is not None:
                self.const(e, ordinal_value(v))
            return T.INTEGER

        if name == "chr":
            if not isinstance(b, T.IntT):
                return self.err(e.pos, "Chr needs an integer")
            if isinstance(v, int):
                self.const(e, chr(v & 255))
            return T.CHAR

        if not T.is_ordinal(t):
            return self.err(e.pos, f"{name} needs an ordinal")
        if v is not None:
            nv = wrap(ordinal_value(v) + (1 if name == "succ" else -1))
            self.const(e, chr(nv) if isinstance(b, T.CharT) and 0 <= nv <= 255 else nv)
        return t

    def integer_function(self, e: A.Expr, name: str, t: PType, v: ConstValue | None) -> PType:
        """Abs, Sqr and Odd of an integer."""
        if not isinstance(T.base_of(t), T.IntT):
            return self.err(e.pos, "Odd needs an integer" if name == "odd" else f"{name} needs an integer")
        if name == "odd":
            if isinstance(v, int):
                self.const(e, v & 1)
            return T.BOOLEAN
        if isinstance(v, int):
            self.const(e, wrap(abs(v) if name == "abs" else v * v))
        return T.INTEGER

    def string_function(self, e: A.Expr, name: str, args: tuple[A.Arg, ...], t: PType,
                        v: ConstValue | None) -> PType:
        """UpCase of a Char; Length, Copy and Pos of strings."""
        if name == "upcase":
            if not isinstance(T.base_of(t), T.CharT):
                return self.err(e.pos, "UpCase needs a Char")
            if isinstance(v, str):
                self.const(e, v.upper() if "a" <= v <= "z" else v)
            return T.CHAR

        if name == "length":
            if not is_stringish(t):
                return self.err(e.pos, "Length needs a string")
            if isinstance(v, str):
                self.const(e, len(v))
            return T.INTEGER

        if name == "copy":
            if len(args) != 3:
                return self.err(e.pos, "Copy takes 3 arguments")
            if not is_stringish(t):
                self.err(e.pos, "Copy needs a string")
            for a in args[1:]:
                at = self.expr(a.expr)
                if not isinstance(T.base_of(at), (T.IntT, T.ErrorT)):
                    self.err(a.pos, "Copy's position and count are integers")
            return T.STRING

        if len(args) != 2:
            return self.err(e.pos, "Pos takes 2 arguments")
        st = self.expr(args[1].expr)
        if not is_stringish(t) or not is_stringish(st):
            self.err(e.pos, "Pos needs strings")
        return T.INTEGER

    def builtin_bits(self, e: A.Expr, name: str, args: tuple[A.Arg, ...]) -> PType:
        """RealBits(x), a real's bits as an integer, and BitsReal(n), the other
        way round; only SysReal sees them."""
        if self.arity(e, name, args, 1, 1):
            at = self.expr(args[0].expr)
            allowed = (T.RealT, T.IntT) if name == "realbits" else (T.IntT,)
            if not isinstance(T.base_of(at), allowed):
                self.err(args[0].pos, f"{name} of {T.show(at)}")
        self.info.reals = True
        return T.INTEGER if name == "realbits" else T.REAL

    def real_function(self, e: A.Expr, name: str, t: PType, v: ConstValue | None) -> PType:
        """Abs and Sqr of a real, and the functions of reals (Sqrt, Sin, ...,
        Trunc, Round), folded when the argument is a constant."""
        if name in ("abs", "sqr"):
            if isinstance(v, float):
                self.real_const(e, abs(v) if name == "abs" else v * v)
            return T.REAL

        if not T.is_numeric(t):
            return self.err(e.pos, f"{name} needs a real")
        # An integer argument is converted to a real.
        self.info.reals = True
        x = float(v) if isinstance(v, (int, float)) else None

        if name in ("trunc", "round"):
            if x is not None:
                n = real_round(x) if name == "round" else real_trunc(x)
                if n is None:
                    return self.err(e.pos, "integer constant out of range")
                self.const(e, n)
            return T.INTEGER

        if x is not None and name in ("int", "frac"):
            self.real_const(e, real_int(x) if name == "int" else x - real_int(x))
        return T.REAL


def align_up(n: int, a: int) -> int:
    """n rounded up to a multiple of a."""
    return (n + a - 1) // a * a


def has_real(t: PType, seen: dict[int, bool] | None = None) -> bool:
    """Whether a value of type t is or holds a real (the module then uses SysReal).

    A record type is a DAG: ``W1 = record a, b: W0 end`` names W0 twice, so 40
    such levels have 2**40 paths. ``seen`` visits each type once."""
    seen = {} if seen is None else seen
    if id(t) in seen:
        return seen[id(t)]
    match t:
        case T.RealT():
            found = True
        case T.ArrayT(elem=el):
            found = has_real(el, seen)
        case T.RecordT(fields=fs):
            found = any(has_real(ft, seen) for _, ft in fs.values())
        case _:
            found = False
    seen[id(t)] = found
    return found


def trunc_hint(dst: PType, src: PType) -> str:
    """A real is never made an integer without saying how."""
    if isinstance(src, T.RealT) and T.is_ordinal(dst):
        return ": use Trunc or Round"
    return ""


def same_heading(a: A.Routine, b: A.Routine) -> bool:
    """The implementation repeats the interface's heading: the same parameters,
    names, modes and type names, and the same result type."""
    def ref(t: A.TypeExpr | None) -> object:
        match t:
            case A.TName(name=n, unit=u):
                return ("name", n, u)
            case A.TString(length=None):
                return ("string",)
        return t
    def params(r: A.Routine) -> list[object]:
        return [(g.mode, [n.id for n in g.names], ref(g.type)) for g in r.params]
    return params(a) == params(b) and ref(a.result) == ref(b.result) and (a.result is None) == (b.result is None) \
        and a.function == b.function


def same_set_family(a: T.SetT, b: T.SetT) -> bool:
    """Can sets a and b meet in + - * or a comparison? Their elements must
    have the same host type (a set of Char and a set of 0..63 cannot)."""
    return isinstance(a.base, T.ErrorT) or isinstance(b.base, T.ErrorT) \
        or T.same_ordinal_family(a.base, b.base)


def same_for_var(p: PType, a: PType) -> bool:
    """A var argument must have the parameter's type. A string variable passes
    if it is at least as long as the parameter's type: the callee may write that many."""
    if p is a or isinstance(a, T.ErrorT):
        return True
    if isinstance(p, T.StringT) and isinstance(a, T.StringT):
        return a.maxlen >= p.maxlen
    return T.is_ordinal(p) and T.is_ordinal(a) and T.same_ordinal_family(p, a) \
        and T.bounds(p) == T.bounds(a) and T.size_of(p) == T.size_of(a)


def set_value(e: A.Expr, info: Info) -> frozenset[int] | None:
    """The elements of a constant set expression (checked already): a constructor
    of constants, a set constant's name, or + - * of those; None if not constant.
    No set holds an element outside 0..255, so only those are looked at."""
    e = info.alias.get(e, e)
    match e:
        case A.SetCons(elems=elems):
            out: set[int] = set()
            for lo, hi in elems:
                a = info.consts.get(lo)
                b = a if hi is None else info.consts.get(hi)
                if a is None or b is None:
                    return None
                out.update(range(max(ordinal_value(a), 0), min(ordinal_value(b), T.SET_MAX_ELEMENT) + 1))
            return frozenset(out)
        case A.Name():
            sym = info.refs.get(e)
            if isinstance(sym, ConstSym) and isinstance(sym.value, A.SetCons):
                return set_value(sym.value, info)
            return None
        case A.Binary(op="+" | "-" | "*" as op, left=l, right=r):
            a2, b2 = set_value(l, info), set_value(r, info)
            if a2 is None or b2 is None:
                return None
            return a2 | b2 if op == "+" else a2 - b2 if op == "-" else a2 & b2
    return None


def int_ranges(xs: frozenset[int]) -> list[tuple[int, int]]:
    """Sorted integers as runs lo..hi."""
    out: list[tuple[int, int]] = []
    for x in sorted(xs):
        if out and out[-1][1] == x - 1:
            out[-1] = (out[-1][0], x)
        else:
            out.append((x, x))
    return out


def is_stringish(t: PType) -> bool:
    """A string, a Char, or a subrange of Char: what a string operation accepts."""
    return isinstance(t, (T.StringT, T.CharT)) or (isinstance(t, T.SubrangeT) and isinstance(T.base_of(t), T.CharT))


def check(prog: A.Program) -> Info:
    """Check a program; raises CompileError with every error found."""
    return Checker().program(prog)
