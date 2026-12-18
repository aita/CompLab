"""The parser: one function per grammar rule, recursive descent, LL(1) (doc/01-syntax.md).

Entry points: ``parse(text)`` for a program and ``parse_comp_unit(text)`` for
a program or a unit (doc/14-units.md). Textbook: predictive parsing,
Appel, Modern Compiler Implementation, ch. 3.3; the grammar is in
doc/A-language.md.

The grammar has exactly two LL(1) conflicts and both are resolved here the
way Turbo Pascal resolves them:

  1. at the end of ``if e then s`` an ``else`` always belongs to that ``if``
     (the innermost one), also inside a ``case`` arm;
  2. at the start of a type a ``(`` always begins an enumeration.

Whether a name is a variable, a function or a type is not decided here: the
designator rule reads all of them and the semantic analysis looks them up.
"""

from __future__ import annotations

import sys
from typing import cast

from . import ast as A
from .lexer import BLANKS, K, Token, lex
from .source import CompileError, Pos

REL_OPS = ("=", "<>", "<", "<=", ">", ">=")
ADD_OPS = ("+", "-")
ADD_WORDS = ("or", "xor")
MUL_OPS = ("*", "/")
MUL_WORDS = ("div", "mod", "and", "shl", "shr")

# Limits that keep every recursive pass (here, in the semantic analysis, in
# lowering, and in the Lean and OCaml front ends) well inside its stack:
# MAX_DEPTH counts the nesting of statements, expressions, types and routines
# while parsing; MAX_HEIGHT is the height of an expression's tree, so that a
# long chain like 1 + x + x + ... (a tree as deep as it is long) is bounded too.
MAX_DEPTH = 256
MAX_HEIGHT = 1000
# Python frames the later passes need for a tree of MAX_DEPTH and MAX_HEIGHT.
RECURSION_LIMIT = 20000


class Parser:
    """A recursive-descent parser over the token list of one source text."""

    def __init__(self, text: str) -> None:
        self.toks = [t for t in lex(text)]
        self.i = 0
        self.rcheck = False
        self.depth = 0              # the nesting now (MAX_DEPTH)
        self.h = 0                  # the height of the expression parsed last (MAX_HEIGHT)
        # The passes recurse on the tree: room for MAX_DEPTH and MAX_HEIGHT.
        sys.setrecursionlimit(max(sys.getrecursionlimit(), RECURSION_LIMIT))
        self.skip_directives()

    # Looking at and consuming tokens.

    @property
    def tok(self) -> Token:
        """The token at the cursor."""
        return self.toks[self.i]

    def skip_directives(self) -> None:
        """Consume the directives at the cursor; {$R+} and {$R-} switch range checks."""
        while self.toks[self.i].kind is K.DIRECTIVE:
            text = str(self.toks[self.i].value).upper()
            for part in text.split(","):
                part = part.strip(BLANKS)
                if part in ("R+", "R-"):
                    self.rcheck = part == "R+"
            self.i += 1

    def advance(self) -> Token:
        """Consume the token at the cursor (never the EOF) and return it."""
        t = self.toks[self.i]
        if t.kind is not K.EOF:
            self.i += 1
        self.skip_directives()
        return t

    def fail(self, msg: str, pos: Pos | None = None) -> CompileError:
        """A syntax error at pos (default: the cursor), for the caller to raise."""
        return CompileError([(pos or self.tok.pos, msg)])

    def enter(self) -> None:
        """One level deeper; too deep is an error."""
        self.depth += 1
        if self.depth > MAX_DEPTH:
            raise self.fail("too deeply nested")

    def grow(self, h: int, pos: Pos) -> int:
        """The height of a new node; too high is an error at the node."""
        if h > MAX_HEIGHT:
            raise self.fail("expression too complex", pos)
        return h

    def at_kw(self, *words: str) -> bool:
        """Is the cursor at one of these keywords?"""
        return self.tok.kind is K.KEYWORD and self.tok.value in words

    def at_sym(self, *syms: str) -> bool:
        """Is the cursor at one of these symbols?"""
        return self.tok.kind is K.SYM and self.tok.value in syms

    def kw(self, word: str) -> Token:
        """Consume this keyword, or fail."""
        if not self.at_kw(word):
            raise self.fail(f"'{word}' expected but {self.tok} found")
        return self.advance()

    def sym(self, s: str) -> Token:
        """Consume this symbol, or fail."""
        if not self.at_sym(s):
            raise self.fail(f"'{s}' expected but {self.tok} found")
        return self.advance()

    def ident(self) -> A.Name:
        """Consume an identifier, or fail."""
        t = self.tok
        if t.kind is not K.IDENT:
            raise self.fail(f"identifier expected but {t} found")
        self.advance()
        return A.Name(t.pos, str(t.value), t.text)

    def ident_list(self) -> tuple[A.Name, ...]:
        """identList = ident { "," ident }."""
        names = [self.ident()]
        while self.at_sym(","):
            self.advance()
            names.append(self.ident())
        return tuple(names)

    # Programs, units and declarations.

    def comp_unit(self, iface_only: bool = False) -> A.CompUnit:
        """compUnit = program | unit ."""
        if self.at_kw("unit"):
            return self.unit(iface_only)
        return self.program()

    def program(self) -> A.Program:
        """program = "program" ident [ "(" identList ")" ] ";" [ usesClause ] block "."."""
        p = self.kw("program").pos
        name = self.ident()
        if self.at_sym("("):            # program P(input, output): the names are ignored
            self.advance()
            self.ident_list()
            self.sym(")")
        self.sym(";")

        uses: tuple[A.Name, ...] = ()
        if self.at_kw("uses"):
            uses = self.uses_clause()

        block = self.block()
        self.sym(".")
        self.eof()
        return A.Program(p, name.text, block, uses=uses)

    def eof(self) -> None:
        """Nothing may follow the final '.'."""
        if self.tok.kind is not K.EOF:
            raise self.fail(f"end of file expected but {self.tok} found")

    def uses_clause(self) -> tuple[A.Name, ...]:
        """usesClause = "uses" ident { "," ident } ";" ."""
        self.kw("uses")
        names = self.ident_list()
        self.sym(";")
        return names

    def unit(self, iface_only: bool = False) -> A.Unit:
        """unit = "unit" ident ";" "interface" [ usesClause ]
                  { constDecl | typeDecl | varDecl | heading ";" }
                  "implementation" { decl } ( "begin" stmtSeq "end" | "end" ) "." .

        With ``iface_only`` the parse stops at ``implementation``: a user of
        the unit reads no further."""
        p = self.kw("unit").pos
        name = self.ident()
        self.sym(";")

        self.kw("interface")
        uses: tuple[A.Name, ...] = ()
        if self.at_kw("uses"):
            uses = self.uses_clause()
        iface = self.decls(headings=True)

        self.kw("implementation")
        if iface_only:
            return A.Unit(p, name, uses, tuple(iface), None, None)
        impl = self.decls()


        init: A.Compound | None = None
        if self.at_kw("begin"):
            init = self.compound()
        else:
            self.kw("end")
        self.sym(".")
        self.eof()
        return A.Unit(p, name, uses, tuple(iface), tuple(impl), init)

    def block(self) -> A.Block:
        """block = { decl } compound."""
        p = self.tok.pos
        decls = self.decls()
        return A.Block(p, tuple(decls), self.compound())

    def decls(self, headings: bool = False) -> list[A.Decl]:
        """The declarations of a block; with ``headings``, of an interface,
        where a routine is its heading alone."""
        decls: list[A.Decl] = []
        while True:
            if self.at_kw("const"):
                self.advance()
                decls.append(self.const_decl())
                while self.tok.kind is K.IDENT:
                    decls.append(self.const_decl())
            elif self.at_kw("type"):
                self.advance()
                decls.append(self.type_decl())
                while self.tok.kind is K.IDENT:
                    decls.append(self.type_decl())
            elif self.at_kw("var"):
                self.advance()
                decls.append(self.var_decl())
                while self.tok.kind is K.IDENT:
                    decls.append(self.var_decl())
            elif self.at_kw("procedure", "function"):
                decls.append(self.heading() if headings else self.routine())
            else:
                return decls

    def const_decl(self) -> A.ConstDecl:
        """constDecl = ident "=" expr ";" | ident ":" type "=" typedConst ";"."""
        name = self.ident()
        if self.at_sym(":"):
            self.advance()
            ty = self.type_()
            self.sym("=")
            init = self.typed_const()
            self.sym(";")
            return A.ConstDecl(name.pos, name, ty, init)
        self.sym("=")
        value = self.expr()
        self.sym(";")
        return A.ConstDecl(name.pos, name, None, value)

    def typed_const(self) -> A.Init:
        """The value of a typed constant."""
        # typedConst = expr. An aggregate (1, 2, 3) is a factor: a
        # parenthesised list of expressions, which semantic analysis reads
        # by the type it is expected to have. Written as the design first had
        # it — typedConst = expr | "(" typedConst {"," typedConst} ")" — the
        # grammar is not LL(1): both alternatives can begin with "(".
        return self.expr()

    def type_decl(self) -> A.TypeDecl:
        """typeDecl = ident "=" type ";"."""
        name = self.ident()
        self.sym("=")
        ty = self.type_()
        self.sym(";")
        return A.TypeDecl(name.pos, name, ty)

    def var_decl(self) -> A.VarDecl:
        """varDecl = identList ":" type ";"."""
        names = self.ident_list()
        self.sym(":")
        ty = self.type_()
        self.sym(";")
        return A.VarDecl(names[0].pos, names, ty)

    # Types.

    def type_(self) -> A.TypeExpr:
        """A type, one level of nesting deeper."""
        self.enter()
        t = self.type_inner()
        self.depth -= 1
        return t

    def type_inner(self) -> A.TypeExpr:
        """type = string type | array | record | set | pointer | simpleType."""
        p = self.tok.pos
        if self.at_kw("string"):
            return self.string_type()
        if self.at_kw("packed"):
            self.advance()
            if not self.at_kw("array"):
                raise self.fail("'array' expected after 'packed'")
        if self.at_kw("array"):
            return self.array_type(p)
        if self.at_kw("record"):
            return self.record_type()
        if self.at_kw("set"):
            self.advance()
            self.kw("of")
            return A.TSet(p, self.simple_type())
        if self.at_sym("^"):
            self.advance()
            if self.at_kw("string"):             # ^string
                self.advance()
                return A.TPointer(p, "string")
            n = self.ident()
            if self.at_sym("."):                 # ^U.T
                self.advance()
                return A.TPointer(p, self.ident().id, n.id)
            return A.TPointer(p, n.id)
        return self.simple_type()

    def string_type(self) -> A.TString:
        """string [ "[" expr "]" ]."""
        p = self.tok.pos
        self.advance()
        if self.at_sym("["):
            self.advance()
            n = self.expr()
            self.sym("]")
            return A.TString(p, n)
        return A.TString(p, None)

    def array_type(self, p: Pos) -> A.TypeExpr:
        """array "[" simpleType { "," simpleType } "]" of type, at p
        (where 'packed' is, if it was written).

        array[A, B] of T is array[A] of array[B] of T."""
        self.advance()
        self.sym("[")
        dims = [self.simple_type()]
        while self.at_sym(","):
            self.advance()
            dims.append(self.simple_type())
        self.sym("]")
        self.kw("of")

        elem = self.type_()
        for d in reversed(dims):
            elem = A.TArray(p, d, elem)
        return elem

    def record_type(self) -> A.TRecord:
        """record [ fieldGroup { ";" [ fieldGroup ] } ] end."""
        p = self.tok.pos
        self.advance()
        fields: list[tuple[tuple[A.Name, ...], A.TypeExpr]] = []
        if self.tok.kind is K.IDENT:
            fields.append(self.field_group())
            while self.at_sym(";"):
                self.advance()
                if self.tok.kind is K.IDENT:
                    fields.append(self.field_group())
        self.kw("end")
        return A.TRecord(p, tuple(fields))

    def field_group(self) -> tuple[tuple[A.Name, ...], A.TypeExpr]:
        """fieldGroup = identList ":" type."""
        names = self.ident_list()
        self.sym(":")
        return (names, self.type_())

    def simple_type(self) -> A.TypeExpr:
        """simpleType = enumeration | constant ".." constant | typeName."""
        p = self.tok.pos
        if self.at_sym("("):                     # conflict 2: always an enumeration
            self.advance()
            names = self.ident_list()
            self.sym(")")
            return A.TEnum(p, names)
        lo = self.simple_expr()
        if self.at_sym(".."):
            self.advance()
            return A.TSubrange(p, lo, self.simple_expr())
        if isinstance(lo, A.Name):
            return A.TName(p, lo.id)
        if isinstance(lo, A.Field) and isinstance(lo.base, A.Name):
            return A.TName(p, lo.name, lo.base.id)          # U.T
        raise self.fail("type expected", p)

    # Procedure and function declarations.

    def routine(self) -> A.Routine:
        """routine = heading ( "forward" | block ) ";"."""
        h = self.heading()
        body: A.Block | None
        if self.at_kw("forward"):
            self.advance()
            body = None
        else:
            self.enter()
            body = self.block()
            self.depth -= 1
        self.sym(";")
        return A.Routine(h.pos, h.name, h.params, h.result, body, h.function)

    def heading(self) -> A.Routine:
        """heading ";" — a routine without a body."""
        is_fn = self.advance().value == "function"
        name = self.ident()
        params: list[A.Param] = []
        if self.at_sym("("):
            self.advance()
            params.append(self.param_group())
            while self.at_sym(";"):
                self.advance()
                params.append(self.param_group())
            self.sym(")")
        result: A.TypeExpr | None = None
        if is_fn and not self.at_sym(";"):      # the body of a forward function may leave it out
            self.sym(":")
            result = self.type_ref()
        self.sym(";")
        return A.Routine(name.pos, name, tuple(params), result, None, is_fn)

    def param_group(self) -> A.Param:
        """paramGroup = [ "var" | "const" ] identList ":" typeRef."""
        p = self.tok.pos
        mode: A.ParamMode = "val"
        if self.at_kw("var", "const"):
            mode = cast(A.ParamMode, self.advance().value)
        names = self.ident_list()
        self.sym(":")
        return A.Param(p, mode, names, self.type_ref())

    def type_ref(self) -> A.TypeExpr:
        """typeRef = "string" | [ ident "." ] ident: the type of a parameter or result."""
        p = self.tok.pos
        if self.at_kw("string"):
            self.advance()
            return A.TString(p, None)
        n = self.ident()
        if self.at_sym("."):                     # U.T
            self.advance()
            return A.TName(p, self.ident().id, n.id)
        return A.TName(p, n.id)

    # Statements.

    def compound(self) -> A.Compound:
        """compound = "begin" stmtSeq "end"."""
        p = self.kw("begin").pos
        stmts = self.stmt_seq()
        self.kw("end")
        return A.Compound(p, stmts)

    def stmt_seq(self) -> tuple[A.Stmt, ...]:
        """stmtSeq = stmt { ";" stmt }; empty statements are dropped."""
        stmts = [self.stmt()]
        while self.at_sym(";"):
            self.advance()
            stmts.append(self.stmt())
        return tuple(s for s in stmts if not isinstance(s, A.Empty))

    def stmt(self) -> A.Stmt:
        """A statement, one level of nesting deeper."""
        self.enter()
        s = self.stmt_inner()
        self.depth -= 1
        return s

    def stmt_inner(self) -> A.Stmt:
        """stmt = assignment | call | compound | if | case | while | repeat | for | with | empty."""
        t = self.tok
        p = t.pos
        if t.kind is K.IDENT:
            target = self.designator()
            if self.at_sym(":="):
                rc = self.rcheck
                self.advance()
                return A.Assign(p, target, self.expr(), rc)
            return A.CallStmt(p, target)
        if self.at_kw("begin"):
            return self.compound()
        if self.at_kw("if"):
            return self.if_stmt()
        if self.at_kw("case"):
            return self.case()
        if self.at_kw("while"):
            self.advance()
            cond = self.expr()
            self.kw("do")
            return A.While(p, cond, self.stmt())
        if self.at_kw("repeat"):
            self.advance()
            body = self.stmt_seq()
            self.kw("until")
            return A.Repeat(p, body, self.expr())
        if self.at_kw("for"):
            return self.for_stmt()
        if self.at_kw("with"):
            return self.with_stmt()
        return A.Empty(p)

    def if_stmt(self) -> A.If:
        """if expr then stmt [ else stmt ]."""
        p = self.kw("if").pos
        cond = self.expr()
        self.kw("then")
        then = self.stmt()
        else_: A.Stmt | None = None
        if self.at_kw("else"):                # conflict 1: the innermost if takes it
            self.advance()
            else_ = self.stmt()
        return A.If(p, cond, then, else_)

    def for_stmt(self) -> A.For:
        """for ident := expr ( to | downto ) expr do stmt."""
        p = self.kw("for").pos
        var = self.ident()
        self.sym(":=")
        lo = self.expr()
        if self.at_kw("to", "downto"):
            down = self.advance().value == "downto"
        else:
            raise self.fail("'to' or 'downto' expected")
        hi = self.expr()
        self.kw("do")
        return A.For(p, var, lo, hi, down, self.stmt())

    def with_stmt(self) -> A.With:
        """with designator { "," designator } do stmt."""
        p = self.kw("with").pos
        recs = [self.designator()]
        while self.at_sym(","):
            self.advance()
            recs.append(self.designator())
        self.kw("do")
        return A.With(p, tuple(recs), self.stmt())

    def case(self) -> A.Case:
        """case = "case" expr "of" caseArm { ";" caseArm } [ ";" ] [ "else" stmtSeq ] "end"."""
        p = self.kw("case").pos
        e = self.expr()
        self.kw("of")
        arms = [self.case_arm()]
        while self.at_sym(";"):
            self.advance()
            if not self.at_kw("else", "end"):
                arms.append(self.case_arm())
        else_: tuple[A.Stmt, ...] | None = None
        if self.at_kw("else"):
            self.advance()
            else_ = self.stmt_seq()
        self.kw("end")
        return A.Case(p, e, tuple(arms), else_)

    def case_arm(self) -> A.CaseArm:
        """caseArm = caseLabel { "," caseLabel } ":" stmt."""
        p = self.tok.pos
        labels = [self.case_label()]
        while self.at_sym(","):
            self.advance()
            labels.append(self.case_label())
        self.sym(":")
        return A.CaseArm(p, tuple(labels), self.stmt())

    def case_label(self) -> tuple[A.Expr, A.Expr | None]:
        """caseLabel = expr [ ".." expr ]."""
        lo = self.expr()
        if self.at_sym(".."):
            self.advance()
            return (lo, self.expr())
        return (lo, None)

    # Expressions. Each sets self.h to the height of the tree it returns.

    def expr(self) -> A.Expr:
        """expr = simpleExpr [ relOp simpleExpr ]."""
        self.enter()
        left = self.simple_expr()
        if self.at_sym(*REL_OPS) or self.at_kw("in"):
            t = self.advance()
            h = self.h
            left = A.Binary(t.pos, binary_op(t), left, self.simple_expr())
            self.h = self.grow(max(h, self.h) + 1, t.pos)
        self.depth -= 1
        return left

    def simple_expr(self) -> A.Expr:
        """simpleExpr = [ "+" | "-" ] term { addOp term }."""
        p = self.tok.pos
        sign: A.UnaryOp | None = None
        if self.at_sym("+", "-"):
            sign = cast(A.UnaryOp, self.advance().value)

        e = self.term()
        if sign is not None:
            e = A.Unary(p, sign, e)
            self.h = self.grow(self.h + 1, p)
        while self.at_sym(*ADD_OPS) or self.at_kw(*ADD_WORDS):
            t = self.advance()
            h = self.h
            e = A.Binary(t.pos, binary_op(t), e, self.term())
            self.h = self.grow(max(h, self.h) + 1, t.pos)
        return e

    def term(self) -> A.Expr:
        """term = factor { mulOp factor }."""
        e = self.factor()
        while self.at_sym(*MUL_OPS) or self.at_kw(*MUL_WORDS):
            t = self.advance()
            h = self.h
            e = A.Binary(t.pos, binary_op(t), e, self.factor())
            self.h = self.grow(max(h, self.h) + 1, t.pos)
        return e

    def factor(self) -> A.Expr:
        """factor = literal | designator | "(" ... ")" | "not" factor | "@" designator | setCons."""
        t = self.tok
        p = t.pos
        if t.kind is K.INT:
            self.advance()
            assert isinstance(t.value, int)
            self.h = 1
            return A.IntLit(p, t.value)
        if t.kind is K.REAL:
            self.advance()
            assert isinstance(t.value, float)
            self.h = 1
            return A.RealLit(p, t.value)
        if t.kind is K.STRING:
            self.advance()
            self.h = 1
            return A.StrLit(p, str(t.value))
        if self.at_kw("nil"):
            self.advance()
            self.h = 1
            return A.NilLit(p)
        if t.kind is K.IDENT or self.at_kw("string"):     # string names its type, as in SizeOf(string)
            return self.designator()
        if self.at_sym("("):
            return self.paren()
        if self.at_kw("not"):
            self.advance()
            self.enter()
            x = self.factor()
            self.depth -= 1
            self.h = self.grow(self.h + 1, p)
            return A.Unary(p, "not", x)
        if self.at_sym("@"):
            self.advance()
            d = self.designator()
            self.h = self.grow(self.h + 1, p)
            return A.AddrOf(p, d)
        if self.at_sym("["):
            return self.set_cons()
        raise self.fail(f"expression expected but {t} found")

    def paren(self) -> A.Expr:
        """factor = "(" expr {"," expr} ")": one expression is a
        parenthesised expression, several are an aggregate."""
        p = self.sym("(").pos
        e = self.expr()
        if not self.at_sym(","):
            self.sym(")")
            return e

        items: list[A.Init] = [e]
        h = self.h
        while self.at_sym(","):
            self.advance()
            items.append(self.expr())
            h = max(h, self.h)
        self.sym(")")
        self.h = self.grow(h + 1, p)
        return A.InitList(p, tuple(items))

    def set_cons(self) -> A.SetCons:
        """setCons = "[" [ setElem { "," setElem } ] "]"."""
        p = self.sym("[").pos
        elems: list[tuple[A.Expr, A.Expr | None]] = []
        h = 0
        if not self.at_sym("]"):
            elems.append(self.set_elem())
            h = self.h
            while self.at_sym(","):
                self.advance()
                elems.append(self.set_elem())
                h = max(h, self.h)
        self.sym("]")
        self.h = self.grow(h + 1, p)
        return A.SetCons(p, tuple(elems))

    def set_elem(self) -> tuple[A.Expr, A.Expr | None]:
        """Sets self.h to the higher of the two expressions."""
        lo = self.expr()
        if self.at_sym(".."):
            self.advance()
            h = self.h
            hi = self.expr()
            self.h = max(h, self.h)
            return (lo, hi)
        return (lo, None)

    def designator(self) -> A.Expr:
        """designator = ( ident | "string" ) { "." ident | "[" expr { "," expr } "]" | "^" | "(" args ")" }."""
        e: A.Expr
        if self.at_kw("string"):
            t = self.advance()
            e = A.Name(t.pos, "string", t.text)
        else:
            e = self.ident()
        h = 1
        while True:
            p = self.tok.pos
            if self.at_sym("."):
                self.advance()
                f = self.ident()
                e = A.Field(p, e, f.id, f.text)
                h = self.grow(h + 1, p)
            elif self.at_sym("["):
                rc = self.rcheck
                self.advance()
                e = A.Index(p, e, self.expr(), rc)
                h = self.grow(max(h, self.h) + 1, p)
                while self.at_sym(","):
                    self.advance()
                    e = A.Index(p, e, self.expr(), rc)
                    h = self.grow(max(h, self.h) + 1, p)
                self.sym("]")
            elif self.at_sym("^"):
                self.advance()
                e = A.Deref(p, e, self.rcheck)
                h = self.grow(h + 1, p)
            elif self.at_sym("("):
                rc = self.rcheck
                self.advance()
                args = [self.arg()]
                ha = self.h
                while self.at_sym(","):
                    self.advance()
                    args.append(self.arg())
                    ha = max(ha, self.h)
                self.sym(")")
                e = A.Call(p, e, tuple(args), rc)
                h = self.grow(max(h, ha) + 1, p)
            else:
                self.h = h
                return e

    def arg(self) -> A.Arg:
        """arg = expr [":" width [":" decimals]], an argument of Write; the
        decimals ask for a real in fixed notation. Sets self.h to the highest
        of the expression, its width and its decimals."""
        p = self.tok.pos
        e = self.expr()
        width: A.Expr | None = None
        decimals: A.Expr | None = None

        if self.at_sym(":"):
            self.advance()
            h = self.h
            width = self.expr()
            h = max(h, self.h)

            if self.at_sym(":"):
                self.advance()
                decimals = self.expr()
                h = max(h, self.h)
            self.h = h
        return A.Arg(p, e, width, decimals)


def binary_op(t: Token) -> A.BinaryOp:
    """The operator a token spells; the caller has checked that it is one."""
    return cast(A.BinaryOp, t.value)


def parse(text: str) -> A.Program:
    """Parse a program (not a unit); raises CompileError on the first error."""
    return Parser(text).program()


def parse_comp_unit(text: str, iface_only: bool = False) -> A.CompUnit:
    """A program or a unit; of a unit, with ``iface_only``, the interface alone."""
    return Parser(text).comp_unit(iface_only)
