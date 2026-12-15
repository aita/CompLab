"""Unit tests of single algorithms, against brute force where there is one."""

from __future__ import annotations

import random

import pytest

from sable import quad as Q
from sable.lexer import lex
from sable.parser import parse
from sable.semant import check
from sable.source import CompileError
from sable.ssa.destruct import sequentialize
from sable.ssa.dom import dominators


# ----------------------------------------------------------------- front end

def test_lexer_comments_strings_and_hex() -> None:
    toks = [t.value for t in lex("{ a } (* b *) 'it''s' #65 $1F x")][:-1]
    assert toks == ["it's", "A", 31, "x"]


@pytest.mark.parametrize("src, msg", [
    ("program p; begin x := 1 end.", "not declared"),
    ("program p; var a: Integer; begin a := 'x' end.", "cannot"),
    ("program p; var a: Integer; begin a := (1, 2) + 3 end.", "parenthesised list"),
    ("program p; const c = 1; begin c := 2 end.", ""),
    ("program p; begin if 1 then end.", ""),
])
def test_semantic_errors(src: str, msg: str) -> None:
    with pytest.raises(CompileError) as e:
        check(parse(src))
    assert msg in str(e.value)


def test_dangling_else_binds_to_nearest_if() -> None:
    from sable import ast as A
    prog = parse("program p; var a: Integer; begin if a = 1 then if a = 2 then a := 3 else a := 4 end.")
    outer = prog.block.body.stmts[0]
    assert isinstance(outer, A.If) and outer.else_ is None
    assert isinstance(outer.then, A.If) and outer.then.else_ is not None


# ------------------------------------------------------------- dominators

def random_function(rng: random.Random, n: int) -> Q.Function:
    blocks: dict[int, Q.Block] = {}
    for b in range(n):
        blk = Q.Block(b)
        k = rng.choice([0, 1, 2, 2])
        if k == 0 or b == n - 1:
            blk.term = Q.Ret(None)
        elif k == 1:
            blk.term = Q.Jump(rng.randrange(n))
        else:
            blk.term = Q.Branch(Q.Op.EQ, 32, Q.Imm(0), rng.randrange(n), rng.randrange(n))
        blocks[b] = blk
    return Q.Function("r", [32], None, 0, blocks, {}, 33, n)


def brute_dominators(f: Q.Function, b: int) -> set[int]:
    """a dominates b iff b is unreachable once a is removed."""
    out = set()
    for a in f.blocks:
        seen, work = set(), [f.entry] if f.entry != a else []
        while work:
            x = work.pop()
            if x in seen:
                continue
            seen.add(x)
            work += [s for s in Q.successors(f.blocks[x].term) if s != a]
        if b not in seen:
            out.add(a)
    return out


@pytest.mark.parametrize("seed", range(60))
def test_dominators_against_brute_force(seed: int) -> None:
    rng = random.Random(seed)
    f = random_function(rng, rng.randrange(2, 14))
    d = dominators(f)
    for b in d.rpo:
        want = brute_dominators(f, b)
        got = {a for a in d.rpo if d.dominates(a, b)}
        assert got == want, (b, got, want)
        # DF(a) = { y | a dominates a predecessor of y, and not strictly y }
    for a in d.rpo:
        df = {y for y in d.rpo for p in d.preds[y] if d.dominates(a, p) and not d.strictly_dominates(a, y)}
        assert d.frontier[a] == df


# ---------------------------------------------------------- parallel copies

@pytest.mark.parametrize("seed", range(200))
def test_sequentialize(seed: int) -> None:
    rng = random.Random(seed)
    temps = list(range(32, 32 + rng.randrange(1, 8)))
    dsts = rng.sample(temps, rng.randrange(1, len(temps) + 1))
    par: list[tuple[int, Q.Operand]] = [(d, rng.choice(temps + [Q.Imm(7)])) for d in dsts]
    fresh = 99
    env = {t: t * 10 for t in temps}

    def val(e: dict[int, int], o: Q.Operand) -> int:
        return o.value if isinstance(o, Q.Imm) else e[o]

    want = dict(env)
    for d, s in par:
        want[d] = val(env, s)
    got = dict(env)
    for d, s in sequentialize(par, fresh):
        got[d] = val(got, s)
    got.pop(fresh, None)
    assert got == want


# ---------------------------------------------------------------- reported bugs

def _errors(src: str) -> str:
    import pytest
    from sable.driver import front
    from sable.source import CompileError
    with pytest.raises(CompileError) as e:
        front(src)
    return str(e.value)


def test_forward_declaration() -> None:
    from sable.driver import front
    front("program a; procedure p; forward; procedure p; begin end; begin p end.")


def test_bad_hex_char() -> None:
    assert "hexadecimal" in _errors("program a; begin writeln(#$) end.")


def test_untyped_aggregate_const() -> None:
    assert "needs a type" in _errors("program a; const P = (1, 2); begin end.")


def test_const_param_not_assignable() -> None:
    assert "const parameter" in _errors(
        "program a; procedure q(const c: Integer); begin c := 1 end; begin q(2) end.")


def test_byte_in_register_wraps() -> None:
    from sable.driver import front
    from sable.quadinterp import run
    src = """program b; {$R-} var x: Byte; i: Integer;
    begin x := 250; for i := 1 to 10 do x := x + 1; writeln(x); inc(x, 300); writeln(x) end."""
    _, m = front(src)
    assert run(m).output == b"4\n48\n"


def test_slash_after_operand() -> None:
    # '/' divides reals (doc/23-real.md): its result does not go into an Integer
    assert "use Trunc or Round" in _errors("program a; var x: Integer; begin x := 1 / 2 end.")


def test_loop_depth_ignores_forward_ifs() -> None:
    """Many if/else in one loop: their backward jumps are not loops (depth stays 1)."""
    from sable.compiler import Options, compile_source
    from sable.regalloc import loop_depth
    body = "\n".join(f"    if i mod {k + 2} = 0 then s := s + {k} else s := s - 1;" for k in range(400))
    src = f"program d; var i, s: Integer;\nbegin\n  i := 0; s := 0;\n  while i < 10 do begin\n{body}\n    i := i + 1\n  end;\n  writeln(s)\nend.\n"
    out = compile_source(src, Options(optimize=False, k=9))
    assert out.asm
    from sable.driver import front
    from sable.select import select
    _, m = front(src)
    code = select(m.functions[-1], [])
    assert max(loop_depth(code)) == 1


def test_byte_constant_in_register_wraps() -> None:
    from sable.driver import front
    from sable.quadinterp import run
    _, m = front("program b; {$R-} var g: Byte; begin g := -1; writeln(g) end.")
    assert run(m).output == b"255\n"


def test_interp_nil_dereference_is_a_fault() -> None:
    from sable.driver import front
    from sable.quadinterp import SIGSEGV, run
    _, m = front("program n; var p: ^Integer; begin writeln(1); p := nil; writeln(p^) end.")
    r = run(m)
    assert (r.output, r.code) == (b"1\n", SIGSEGV) and r.fault


def test_interp_deep_recursion() -> None:
    """Deep Pascal recursion does not raise Python's RecursionError."""
    from sable.driver import front
    from sable.quadinterp import run
    _, m = front("program r; function F(n: Integer): Integer; "
                 "begin if n = 0 then F := 0 else F := F(n - 1) + 1 end; begin writeln(F(20000)) end.")
    r = run(m)
    assert (r.output, r.code) == (b"20000\n", 0)


def test_interp_out_of_fuel() -> None:
    from sable.driver import front
    from sable.quadinterp import OutOfFuel, run
    _, m = front("program l; begin while true do end.")
    with pytest.raises(OutOfFuel):
        run(m, fuel=10_000)
