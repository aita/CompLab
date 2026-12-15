"""The abstract syntax tree.

Nodes carry syntax and a position and nothing else. What the semantic
analysis learns about a node (its type, the symbol a name refers to) goes
into side tables keyed by the node, so every node class is ``eq=False``:
two nodes are the same key only if they are the same object.
"""

from __future__ import annotations

from typing import dataclass_transform
from dataclasses import dataclass, field

from .source import Pos

@dataclass_transform(frozen_default=True, eq_default=False)
def node[C](cls: type[C]) -> type[C]:
    return dataclass(frozen=True, slots=True, eq=False)(cls)


# ---------------------------------------------------------------- expressions

@node
class IntLit:
    pos: Pos
    value: int


@node
class RealLit:
    pos: Pos
    value: float        # the double nearest to the literal


@node
class StrLit:
    pos: Pos
    value: str          # a one-character literal is a Char where one is wanted


@node
class NilLit:
    pos: Pos


@node
class Name:
    pos: Pos
    id: str             # lower case
    text: str           # as written


@node
class Field:
    pos: Pos
    base: Expr
    name: str           # lower case
    text: str = ""      # as written (for a qualified name U.x, in messages)


@node
class Index:
    pos: Pos
    base: Expr
    index: Expr         # a[i, j] is parsed as Index(Index(a, i), j)
    rcheck: bool        # {$R+} was in force here


@node
class Deref:
    pos: Pos
    base: Expr
    rcheck: bool


@node
class Call:
    pos: Pos
    fn: Expr
    args: tuple[Arg, ...]


@node
class Arg:
    pos: Pos
    expr: Expr
    width: Expr | None  # Write(x:5)
    decimals: Expr | None = None    # Write(x:8:3), fixed notation for a real


@node
class Unary:
    pos: Pos
    op: str             # "-", "+", "not"
    operand: Expr


@node
class Binary:
    pos: Pos
    op: str             # "+", "-", "*", "div", "mod", "and", "or", "xor", "shl", "shr", "=", ... "in"
    left: Expr
    right: Expr


@node
class SetCons:
    pos: Pos
    elems: tuple[tuple[Expr, Expr | None], ...]


@node
class AddrOf:
    pos: Pos
    operand: Expr


type Expr = IntLit | RealLit | StrLit | NilLit | Name | Field | Index | Deref | Call | Unary | Binary | SetCons | AddrOf | InitList


# ----------------------------------------------------------------- statements

@node
class Assign:
    pos: Pos
    target: Expr
    value: Expr
    rcheck: bool


@node
class CallStmt:
    pos: Pos
    call: Expr          # a Name (no arguments) or a Call


@node
class Compound:
    pos: Pos
    stmts: tuple[Stmt, ...]


@node
class If:
    pos: Pos
    cond: Expr
    then: Stmt
    else_: Stmt | None


@node
class CaseArm:
    pos: Pos
    labels: tuple[tuple[Expr, Expr | None], ...]
    body: Stmt


@node
class Case:
    pos: Pos
    expr: Expr
    arms: tuple[CaseArm, ...]
    else_: tuple[Stmt, ...] | None


@node
class While:
    pos: Pos
    cond: Expr
    body: Stmt


@node
class Repeat:
    pos: Pos
    body: tuple[Stmt, ...]
    cond: Expr


@node
class For:
    pos: Pos
    var: Name
    lo: Expr
    hi: Expr
    down: bool
    body: Stmt


@node
class With:
    pos: Pos
    records: tuple[Expr, ...]
    body: Stmt


@node
class Empty:
    pos: Pos


type Stmt = Assign | CallStmt | Compound | If | Case | While | Repeat | For | With | Empty


# ---------------------------------------------------------------------- types

@node
class TName:
    pos: Pos
    name: str
    unit: str | None = None     # U.T: the unit's name, lower case


@node
class TString:
    pos: Pos
    length: Expr | None


@node
class TEnum:
    pos: Pos
    names: tuple[Name, ...]


@node
class TSubrange:
    pos: Pos
    lo: Expr
    hi: Expr


@node
class TArray:
    pos: Pos
    index: TypeExpr     # multi-dimensional arrays nest
    elem: TypeExpr


@node
class TRecord:
    pos: Pos
    fields: tuple[tuple[tuple[Name, ...], TypeExpr], ...]


@node
class TSet:
    pos: Pos
    base: TypeExpr


@node
class TPointer:
    pos: Pos
    target: str
    unit: str | None = None     # ^U.T


type TypeExpr = TName | TString | TEnum | TSubrange | TArray | TRecord | TSet | TPointer


# --------------------------------------------------------------- declarations

@node
class ConstDecl:
    pos: Pos
    name: Name
    type: TypeExpr | None   # a typed constant is an initialised variable
    value: Init


@node
class InitList:
    pos: Pos
    items: tuple[Init, ...]


type Init = Expr | InitList


@node
class TypeDecl:
    pos: Pos
    name: Name
    type: TypeExpr


@node
class VarDecl:
    pos: Pos
    names: tuple[Name, ...]
    type: TypeExpr


@node
class Param:
    pos: Pos
    mode: str               # "val", "var", "const"
    names: tuple[Name, ...]
    type: TypeExpr          # a TName or TString without a length


@node
class Routine:
    pos: Pos
    name: Name
    params: tuple[Param, ...]
    result: TypeExpr | None  # None for a procedure
    body: Block | None       # None for a forward declaration


type Decl = ConstDecl | TypeDecl | VarDecl | Routine


@node
class Block:
    pos: Pos
    decls: tuple[Decl, ...]
    body: Compound


@node
class Program:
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
