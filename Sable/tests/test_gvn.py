"""Reassociation (opt/reassoc.py) and optimistic global value numbering
(opt/gvn.py): what each finds, what each leaves alone, and that both stop
changing a function they have already changed (doc/26-gvn.md)."""

from __future__ import annotations

from pathlib import Path

from sable import quad as Q
from sable.compiler import Options, compile_source
from sable.opt.gvn import gvn, number
from sable.opt.reassoc import reassoc
from sable.opt.simple import copyprop, dce, dvnt
from sable.quad import Imm, Op
from sable.ssa.build import check_ssa
from sable.ssa.dom import dominators

EX = Path(__file__).resolve().parent.parent / "examples"


def function(blocks: list[Q.Block], params: list[int], next_temp: int = 100) -> Q.Function:
    """A function in SSA made of these blocks, the first the entry."""
    return Q.Function("t", params, None, blocks[0].id, {b.id: b for b in blocks}, {}, next_temp,
                      max(b.id for b in blocks) + 1)


def lock_step() -> Q.Function:
    """i and j start at 0 and go up by 1 together; the function returns i - j."""
    return function([
        Q.Block(0, [], [], Q.Jump(1)),
        Q.Block(1, [Q.Phi(1, {0: Imm(0), 2: 3}), Q.Phi(2, {0: Imm(0), 2: 4})], [],
                Q.Branch(Op.LT, 1, 10, 2, 3)),
        Q.Block(2, [], [Q.Bin(3, Op.ADD, 1, Imm(1)), Q.Bin(4, Op.ADD, 2, Imm(1))], Q.Jump(1)),
        Q.Block(3, [], [Q.Bin(5, Op.SUB, 1, 2)], Q.Ret(5)),
    ], [10])


def body(f: Q.Function, b: int) -> list[str]:
    return [Q.show_quad(q) for q in [*f.blocks[b].phis, *f.blocks[b].body]]


def test_gvn_finds_variables_in_lock_step() -> None:
    f = lock_step()
    vn = number(f, dominators(f).rpo)
    assert vn[1] == vn[2] == 1 and vn[3] == vn[4] == 3
    assert not dvnt(lock_step())            # a φ is a value of its own to dvnt
    assert gvn(f)
    check_ssa(f)
    assert body(f, 1) == ["%1 = φ(B0: 0, B2: %3)", "%2 = %1"]
    assert body(f, 2) == ["%3 = %1 + 1", "%4 = %3"]


def test_gvn_then_reassoc_cancel_the_difference() -> None:
    f = lock_step()
    gvn(f)
    copyprop(f)
    assert reassoc(f)                       # %1 - %1
    assert body(f, 3) == ["%5 = 0"]


def test_gvn_keeps_apart_what_differs() -> None:
    f = lock_step()
    f.blocks[2].body[1] = Q.Bin(4, Op.ADD, 2, Imm(2))      # j goes up by 2
    vn = number(f, dominators(f).rpo)
    assert vn[1] != vn[2] and vn[3] != vn[4]
    assert not gvn(f)


def test_gvn_does_what_dvnt_does() -> None:
    def straight() -> Q.Function:
        return function([Q.Block(0, [], [
            Q.Bin(3, Op.ADD, 1, 2), Q.Bin(4, Op.ADD, 2, 1), Q.Check(200, Op.NE, 4, Imm(0)),
            Q.Check(200, Op.NE, 3, Imm(0)), Q.Bin(5, Op.MUL, 3, 4)], Q.Ret(5))], [1, 2])
    a, b = straight(), straight()
    assert dvnt(a) and gvn(b)
    assert body(b, 0) == ["%3 = %1 + %2", "%4 = %3", "check200 %4 != 0", "%5 = %3 * %4"]
    assert not gvn(b)


def test_gvn_folds_and_numbers_constants() -> None:
    f = function([Q.Block(0, [], [Q.Copy(3, Imm(6)), Q.Bin(4, Op.MUL, 3, Imm(7))], Q.Ret(4))], [])
    assert gvn(f)
    assert body(f, 0) == ["%3 = 6", "%4 = 42"]


def test_gvn_leaves_loads_and_calls_apart() -> None:
    f = function([Q.Block(0, [], [Q.Load(2, 1, 0, 8), Q.Load(3, 1, 0, 8), Q.Bin(4, Op.SUB, 2, 3)],
                          Q.Ret(4))], [1])
    assert not gvn(f)


def chain(f: Q.Function) -> list[str]:
    return body(f, f.entry)


def test_reassoc_folds_the_constants() -> None:
    # ((1 + a) + 2) + (b - 3)  =  a + b  (the constants add up to 0)
    f = function([Q.Block(0, [], [Q.Bin(3, Op.ADD, Imm(1), 1), Q.Bin(4, Op.ADD, 3, Imm(2)),
                                  Q.Bin(5, Op.SUB, 2, Imm(3)), Q.Bin(6, Op.ADD, 4, 5)], Q.Ret(6))], [1, 2])
    assert reassoc(f)
    dce(f)
    assert chain(f) == ["%6 = %1 + %2"]
    assert not reassoc(f)


def test_reassoc_subtracts_a_negative_constant() -> None:
    f = function([Q.Block(0, [], [Q.Bin(3, Op.ADD, Imm(-5), 1), Q.Bin(4, Op.SUB, 3, 2)], Q.Ret(4))],
                 [1, 2])
    assert reassoc(f)
    assert chain(f) == ["%100 = %1 - %2", "%4 = %100 - 5"]
    assert not reassoc(f)


def test_reassoc_starts_from_the_constant_when_nothing_is_added() -> None:
    # 7 - (a + b)
    f = function([Q.Block(0, [], [Q.Bin(3, Op.ADD, 1, 2), Q.Bin(4, Op.SUB, Imm(7), 3)], Q.Ret(4))], [1, 2])
    assert reassoc(f)
    assert chain(f) == ["%100 = 7 - %1", "%4 = %100 - %2"]


def test_reassoc_multiplies() -> None:
    # (3 * a) * (b * 5): the constant 15 last; a product with 0 is 0
    f = function([Q.Block(0, [], [Q.Bin(3, Op.MUL, Imm(3), 1), Q.Bin(4, Op.MUL, 2, Imm(5)),
                                  Q.Bin(5, Op.MUL, 3, 4), Q.Bin(6, Op.MUL, 5, Imm(0))], Q.Ret(6))], [1, 2])
    assert reassoc(f)
    assert chain(f) == ["%6 = 0"]
    g = function([Q.Block(0, [], [Q.Bin(3, Op.MUL, Imm(3), 1), Q.Bin(4, Op.MUL, 2, Imm(5)),
                                  Q.Bin(5, Op.MUL, 3, 4)], Q.Ret(5))], [1, 2])
    assert reassoc(g)
    assert chain(g) == ["%100 = %1 * %2", "%5 = %100 * 15"]


def test_reassoc_wraps_like_the_machine() -> None:
    big = (1 << 63) - 1
    f = function([Q.Block(0, [], [Q.Bin(2, Op.ADD, 1, Imm(big)), Q.Bin(3, Op.ADD, 2, Imm(1))], Q.Ret(3))],
                 [1])
    assert reassoc(f)
    assert chain(f) == [f"%3 = %1 + {-(1 << 63)}"]


def test_reassoc_leaves_shared_values_and_reals_alone() -> None:
    # a + b is used twice: each use is a tree of its own
    f = function([Q.Block(0, [], [Q.Bin(3, Op.ADD, 1, 2), Q.Bin(4, Op.ADD, 3, Imm(1)),
                                  Q.Bin(5, Op.ADD, 3, Imm(2)), Q.Bin(6, Op.MUL, 4, 5),
                                  Q.Bin(7, Op.FADD, 1, 2), Q.Bin(8, Op.FADD, 7, 1)], Q.Ret(6))], [1, 2])
    assert not reassoc(f)


def test_reassoc_puts_invariants_first() -> None:
    # In the loop, ((i + n) + m) + 1 becomes ((n + m) + 1) + i: (n + m) + 1 can leave the loop.
    f = function([
        Q.Block(0, [], [], Q.Jump(1)),
        Q.Block(1, [Q.Phi(3, {0: Imm(0), 2: 6})], [], Q.Branch(Op.LT, 3, Imm(10), 2, 3)),
        Q.Block(2, [], [Q.Bin(4, Op.ADD, 3, 1), Q.Bin(5, Op.ADD, 4, 2), Q.Bin(6, Op.ADD, 5, Imm(1))],
                Q.Jump(1)),
        Q.Block(3, [], [], Q.Ret(3)),
    ], [1, 2])
    assert reassoc(f)
    check_ssa(f)
    assert body(f, 2) == ["%100 = %1 + %2", "%101 = %100 + 1", "%6 = %101 + %3"]


def test_the_lock_step_example_at_O() -> None:
    out = compile_source((EX / "lockstep.pas").read_text(), Options(dumps={"opt"}))
    opt = out.dumps["opt"]
    assert opt.count("load8") == 2 and "write_int(0, 0)" in opt     # a[i], a[j] one load; i - j is 0
    skipped = compile_source((EX / "lockstep.pas").read_text(), Options(dumps={"opt"}, skip=frozenset({"gvn"})))
    assert skipped.dumps["opt"].count("load8") == 3
