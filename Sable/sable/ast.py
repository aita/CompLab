"""The abstract syntax tree (doc/01-syntax.md).

The parser makes it, the semantic analysis (semant.py) reads it, lowering
(lower.py) walks it. Textbook: abstract syntax, Appel, Modern Compiler
Implementation, ch. 4.

Nodes carry syntax and a position and nothing else. What the semantic
analysis learns about a node (its type, the symbol a name refers to) goes
into side tables keyed by the node, so every node class is ``eq=False``:
two nodes are the same key only if they are the same object.
"""

from __future__ import annotations

from typing import Literal, dataclass_transform
from dataclasses import dataclass, field

from .source import Pos

# The operators as written (lower case). They appear in error messages, so
# they are the source text itself rather than an Enum.
type UnaryOp = Literal["-", "+", "not"]
type RelOp = Literal["=", "<>", "<", "<=", ">", ">="]
type BinaryOp = Literal["+", "-", "*", "/", "div", "mod", "and", "or", "xor", "shl", "shr",
                        "=", "<>", "<", "<=", ">", ">=", "in"]

# How a parameter is passed: by value, by reference (var), or read-only (const).
type ParamMode = Literal["val", "var", "const"]


@dataclass_transform(frozen_default=True, eq_default=False)
def node[C](cls: type[C]) -> type[C]:
    """Make an AST node class: a frozen dataclass compared by identity."""
    return dataclass(frozen=True, slots=True, eq=False)(cls)


# Expressions. Each has a position; its type is found by the semantic analysis.

@node
class IntLit:
    """An integer literal."""
    pos: Pos
    value: int


@node
class RealLit:
    """A real literal, such as 1.5 or 2e10."""
    pos: Pos
    value: float        # the double nearest to the literal


@node
class StrLit:
    """A string literal; one character long, it is also a Char literal."""
    pos: Pos
    value: str          # a one-character literal is a Char where one is wanted


@node
class NilLit:
    """The literal nil."""
    pos: Pos


@node
class Name:
    """An identifier used as an expression."""
    pos: Pos
    id: str             # lower case
    text: str           # as written


@node
class Field:
    """A record field selection, base.name."""
    pos: Pos
    base: Expr
    name: str           # lower case
    text: str = ""      # as written (for a qualified name U.x, in messages)


@node
class Index:
    """An array or string element, base[index]."""
    pos: Pos
    base: Expr
    index: Expr         # a[i, j] is parsed as Index(Index(a, i), j)
    rcheck: bool        # {$R+} was in force here


@node
class Deref:
    """A pointer dereference, base^."""
    pos: Pos
    base: Expr
    rcheck: bool


@node
class Call:
    """A call with arguments: fn(args)."""
    pos: Pos
    fn: Expr
    args: tuple[Arg, ...]
    rcheck: bool        # {$R+} was in force at "(": value arguments and Read are checked


@node
class Arg:
    """One argument of a call, with Write's optional field width."""
    pos: Pos
    expr: Expr
    width: Expr | None  # Write(x:5)
    decimals: Expr | None = None    # Write(x:8:3), fixed notation for a real


@node
class Unary:
    """A unary operation: -x, +x or not x."""
    pos: Pos
    op: UnaryOp
    operand: Expr


@node
class Binary:
    """A binary operation, left op right."""
    pos: Pos
    op: BinaryOp
    left: Expr
    right: Expr


@node
class SetCons:
    """A set constructor such as [1, 3..5]; each element is a value or a range."""
    pos: Pos
    elems: tuple[tuple[Expr, Expr | None], ...]


@node
class AddrOf:
    """The address of a variable, @x."""
    pos: Pos
    operand: Expr


type Expr = IntLit | RealLit | StrLit | NilLit | Name | Field | Index | Deref | Call | Unary | Binary | SetCons | AddrOf | InitList


# Statements.

@node
class Assign:
    """An assignment, target := value."""
    pos: Pos
    target: Expr
    value: Expr
    rcheck: bool


@node
class CallStmt:
    """A procedure call used as a statement."""
    pos: Pos
    call: Expr          # a Name (no arguments) or a Call


@node
class Compound:
    """begin ... end."""
    pos: Pos
    stmts: tuple[Stmt, ...]


@node
class If:
    """if cond then ... [else ...]."""
    pos: Pos
    cond: Expr
    then: Stmt
    else_: Stmt | None


@node
class CaseArm:
    """One arm of a case statement: its labels (values or ranges) and its statement."""
    pos: Pos
    labels: tuple[tuple[Expr, Expr | None], ...]
    body: Stmt


@node
class Case:
    """case expr of arms [else ...] end."""
    pos: Pos
    expr: Expr
    arms: tuple[CaseArm, ...]
    else_: tuple[Stmt, ...] | None


@node
class While:
    """while cond do body."""
    pos: Pos
    cond: Expr
    body: Stmt


@node
class Repeat:
    """repeat body until cond."""
    pos: Pos
    body: tuple[Stmt, ...]
    cond: Expr


@node
class For:
    """for var := lo to/downto hi do body."""
    pos: Pos
    var: Name
    lo: Expr
    hi: Expr
    down: bool
    body: Stmt


@node
class With:
    """with records do body: the records' fields become visible as names."""
    pos: Pos
    records: tuple[Expr, ...]
    body: Stmt


@node
class Empty:
    """The empty statement."""
    pos: Pos


type Stmt = Assign | CallStmt | Compound | If | Case | While | Repeat | For | With | Empty


# Type expressions, as written in declarations.

@node
class TName:
    """A type named by an identifier, maybe qualified by a unit."""
    pos: Pos
    name: str
    unit: str | None = None     # U.T: the unit's name, lower case


@node
class TString:
    """string or string[length]."""
    pos: Pos
    length: Expr | None


@node
class TEnum:
    """An enumeration, (a, b, c)."""
    pos: Pos
    names: tuple[Name, ...]


@node
class TSubrange:
    """A subrange, lo..hi."""
    pos: Pos
    lo: Expr
    hi: Expr


@node
class TArray:
    """array[index] of elem."""
    pos: Pos
    index: TypeExpr     # multi-dimensional arrays nest
    elem: TypeExpr


@node
class TRecord:
    """record ... end: groups of field names with their type."""
    pos: Pos
    fields: tuple[tuple[tuple[Name, ...], TypeExpr], ...]


@node
class TSet:
    """set of base."""
    pos: Pos
    base: TypeExpr


@node
class TPointer:
    """^T, a pointer to a named type (maybe declared later)."""
    pos: Pos
    target: str
    unit: str | None = None     # ^U.T


type TypeExpr = TName | TString | TEnum | TSubrange | TArray | TRecord | TSet | TPointer


# Declarations, blocks, and the two kinds of compilation unit.

@node
class ConstDecl:
    """const name = value, or a typed constant name: type = value."""
    pos: Pos
    name: Name
    type: TypeExpr | None   # a typed constant is an initialised variable
    value: Init


@node
class InitList:
    """A parenthesised list of values, (1, 2, 3), that initialises an array."""
    pos: Pos
    items: tuple[Init, ...]


type Init = Expr | InitList


@node
class TypeDecl:
    """type name = type."""
    pos: Pos
    name: Name
    type: TypeExpr


@node
class VarDecl:
    """var names: type."""
    pos: Pos
    names: tuple[Name, ...]
    type: TypeExpr


@node
class Param:
    """A group of parameters that share a mode and a type."""
    pos: Pos
    mode: ParamMode
    names: tuple[Name, ...]
    type: TypeExpr          # a TName or TString without a length


@node
class Routine:
    """A procedure or function: its heading, and its body unless it is forward."""
    pos: Pos
    name: Name
    params: tuple[Param, ...]
    result: TypeExpr | None  # None for a procedure, or a function's body that leaves it out
    body: Block | None       # None for a forward declaration
    function: bool = False


type Decl = ConstDecl | TypeDecl | VarDecl | Routine


@node
class Block:
    """The declarations and the statement part of a program or routine."""
    pos: Pos
    decls: tuple[Decl, ...]
    body: Compound


@node
class Program:
    """program name; [uses ...] block."""
    pos: Pos
    name: str
    block: Block
    directives: dict[str, bool] = field(default_factory=dict)
    uses: tuple[Name, ...] = ()


@node
class Unit:
    """``unit U; interface ... implementation ... [begin ... end].``

    ``iface`` holds the interface's declarations, its routines as headings
    (``body`` None). ``impl`` is None when only the interface was parsed,
    which is all a user of the unit needs (appendix B §1.4)."""
    pos: Pos
    name: Name
    uses: tuple[Name, ...]          # the interface's uses clause
    iface: tuple[Decl, ...]
    impl: tuple[Decl, ...] | None
    init: Compound | None           # the initialisation part, if any


type CompUnit = Program | Unit
