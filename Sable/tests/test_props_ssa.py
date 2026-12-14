"""Dominators, SSA and parallel copies on random control-flow graphs.

* ``dominators``: idom against the definition (brute force: a dominates b iff
  b is unreachable without a), and the dominance frontier against its
  definition;
* SSA construction on small random Quad functions over those graphs gives
  strict SSA (``check_ssa``), and so does every pass of the middle end after
  it; leaving SSA removes every φ; and none of it changes what the function
  computes;
* ``sequentialize`` implements the parallel copy, with one move per copy
  plus one per cycle, and the spare temp only when there is a cycle.

The random functions may loop forever, so the interpreter here runs for a
bounded number of blocks and the observation is the sequence of values
the function passes to ``print``: the transformed function's sequence must
equal the original's when the original returned, and extend it otherwise.
"""

from __future__ import annotations

from hypothesis import given, settings
from hypothesis import strategies as st

from sable import quad as Q
from sable.cfg import tidy
from sable.ssa.build import build, check_ssa
from sable.ssa.destruct import destruct, sequentialize
from sable.ssa.dom import dominators
from tests.props import examples
from tests.props.certs import brute_dominators
from tests.props.oracle import PASSES

VARS = list(range(32, 37))         # the variables of the random functions; 32 and 33 are parameters
ARITH = [Q.Op.ADD, Q.Op.SUB, Q.Op.MUL, Q.Op.AND, Q.Op.XOR, Q.Op.SHL, Q.Op.SAR, Q.Op.LT, Q.Op.EQ]


@st.composite
def cfgs(draw: st.DrawFn, with_code: bool = False) -> Q.Function:
    n = draw(st.integers(1, 10))
    blocks: dict[int, Q.Block] = {}
    operand = st.one_of(st.sampled_from(VARS), st.integers(-3, 3).map(Q.Imm))
    for b in range(n):
        blk = Q.Block(b)
        if with_code:
            for _ in range(draw(st.integers(0, 3))):
                k = draw(st.integers(0, 4))
                if k <= 2:
                    blk.body.append(Q.Bin(draw(st.sampled_from(VARS)), draw(st.sampled_from(ARITH)),
                                          draw(operand), draw(operand)))
                elif k == 3:
                    blk.body.append(Q.Copy(draw(st.sampled_from(VARS)), draw(operand)))
                else:
                    blk.body.append(Q.Call(None, "print", [draw(operand)]))
        k = draw(st.integers(0, 3))
        if k == 0:
            blk.term = Q.Ret(draw(operand) if with_code else None)
        elif k == 1:
            blk.term = Q.Jump(draw(st.integers(0, n - 1)))
        else:
            blk.term = Q.Branch(draw(st.sampled_from(list(Q.RELS))), draw(operand), draw(operand),
                                draw(st.integers(0, n - 1)), draw(st.integers(0, n - 1)))
        blocks[b] = blk
    return Q.Function("r", [32, 33], None, 0, blocks, {}, 40, n)


@settings(max_examples=examples(300))
@given(cfgs())
def test_idom_and_frontier_by_definition(f: Q.Function) -> None:
    d = dominators(f)
    succ = {b: Q.successors(f.blocks[b].term) for b in d.rpo}
    dom = brute_dominators(f.entry, succ)
    for b in d.rpo:
        assert {a for a in d.rpo if d.dominates(a, b)} == dom[b]
        if b != f.entry:
            strict = dom[b] - {b}
            assert d.idom[b] in strict and all(x in dom[d.idom[b]] for x in strict)
    # DF(a) = { y | a dominates a predecessor of y, and does not strictly dominate y }
    for a in d.rpo:
        df = {y for y in d.rpo for p in d.preds[y] if a in dom[p] and not (a in dom[y] and a != y)}
        assert d.frontier[a] == df, (a, d.frontier[a], df)


def trace(f: Q.Function, args: list[int], blocks: int) -> tuple[list[int], int | None]:
    """Run at most ``blocks`` blocks: the printed values, and the result if it returned.
    A temp read before any definition reads 0 (what SSA construction makes of it)."""
    env: dict[int, int] = dict(zip(f.params, args))
    out: list[int] = []

    def val(o: Q.Operand) -> int:
        return o.value if isinstance(o, Q.Imm) else env.get(o, 0)

    prev: int | None = None
    b = f.blocks[f.entry]
    for _ in range(blocks):
        if b.phis:
            assert prev is not None
            new = {p.dst: val(p.args[prev]) for p in b.phis}
            env.update(new)
        for q in b.body:
            match q:
                case Q.Bin(dst=d, op=op, a=x, b=y):
                    env[d] = Q.evaluate(op, val(x), val(y))
                case Q.Copy(dst=d, src=x):
                    env[d] = val(x)
                case Q.Call(fn="print", args=[x]):
                    out.append(val(x))
                case _:
                    raise AssertionError(Q.show_quad(q))
        match b.term:
            case Q.Ret(value=v):
                return out, (0 if v is None else val(v))
            case Q.Jump(target=t):
                nxt = t
            case Q.Branch(rel=r, a=x, b=y, then=t, else_=e):
                nxt = t if Q.evaluate(r, val(x), val(y)) else e
        prev, b = b.id, f.blocks[nxt]
    return out, None


def agrees(want: tuple[list[int], int | None], got: tuple[list[int], int | None]) -> bool:
    if want[1] is not None:
        return got == want
    return got[0][:len(want[0])] == want[0]


BUDGET = 60


@settings(max_examples=examples(300))
@given(cfgs(with_code=True), st.integers(-5, 5), st.integers(-5, 5))
def test_ssa_is_strict_and_keeps_meaning(f: Q.Function, x: int, y: int) -> None:
    want = trace(f, [x, y], BUDGET)
    tidy(f)
    build(f)
    check_ssa(f)
    # each pass may shorten or lengthen the path by a few blocks (a new entry, a split edge)
    assert agrees(want, trace(f, [x, y], BUDGET + 10)), Q.show_function(f)
    for p in PASSES:
        p(f)
        check_ssa(f)
        assert agrees(want, trace(f, [x, y], 3 * BUDGET)), (getattr(p, "__name__", p), Q.show_function(f))
    destruct(f)
    tidy(f)
    assert all(not b.phis for b in f.blocks.values())
    assert agrees(want, trace(f, [x, y], 6 * BUDGET)), Q.show_function(f)


# ------------------------------------------------------------- parallel copies

@st.composite
def parallel_copies(draw: st.DrawFn) -> list[tuple[int, Q.Operand]]:
    temps = list(range(32, 32 + draw(st.integers(1, 9))))
    dsts = draw(st.lists(st.sampled_from(temps), min_size=1, max_size=len(temps), unique=True))
    src = st.one_of(st.sampled_from(temps), st.integers(0, 3).map(Q.Imm))
    return [(d, draw(src)) for d in dsts]


def cycles(par: list[tuple[int, Q.Operand]]) -> int:
    """The cycles of length ≥ 2 of the copy graph s → d (each d has one source)."""
    src = {d: s for d, s in par if d != s and isinstance(s, int)}
    seen: set[int] = set()
    n = 0
    for start in src:
        path: list[int] = []
        x: int | None = start
        while x is not None and x not in seen and x not in path:
            path.append(x)
            nx = src.get(x)
            x = nx if isinstance(nx, int) else None
        if x is not None and x in path:
            n += 1
        seen |= set(path)
    return n


@settings(max_examples=examples(1000))
@given(parallel_copies())
def test_sequentialize(par: list[tuple[int, Q.Operand]]) -> None:
    fresh = 99
    env: dict[int, object] = {t: ("old", t) for t in range(32, 41)}
    env[fresh] = ("junk",)

    def val(e: dict[int, object], o: Q.Operand) -> object:
        return ("imm", o.value) if isinstance(o, Q.Imm) else e[o]

    want = dict(env)
    for d, s in par:
        want[d] = val(env, s)
    seq = sequentialize(par, fresh)
    got = dict(env)
    for d, s in seq:
        assert d == fresh or d in dict(par), f"%{d} is written but is no destination"
        got[d] = val(got, s)
    got.pop(fresh)
    want.pop(fresh)
    assert got == want
    # the fewest moves with one spare temp: one per real copy, one more per cycle
    k = cycles(par)
    assert len(seq) == len([1 for d, s in par if d != s]) + k
    assert any(d == fresh for d, _ in seq) == (k > 0)
