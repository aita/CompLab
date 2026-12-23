"""Partial redundancy elimination (opt/pre.py, doc/24-pre.md): the data-flow
problems on small graphs, and the pass on small programs, whose meaning the
interpreter checks before and after."""

from __future__ import annotations

from sable import quad as Q
from sable.cfg import tidy
from sable.driver import front
from sable.opt.pre import Local, lazy_code_motion, pre
from sable.opt.simple import copyprop, dce, dvnt
from sable.opt.sccp import sccp
from sable.quadinterp import run
from sable.ssa.build import build, check_ssa


def ssa(src: str) -> Q.Module:
    """A program in SSA, after the passes that run before pre in the scalar fixpoint."""
    _, m = front(src)
    for f in m.functions:
        tidy(f)
        build(f)
        for p in (sccp, copyprop, dvnt, copyprop, dce):
            p(f)
    return m


def routine(m: Q.Module, name: str) -> Q.Function:
    return next(f for f in m.functions if f.name == name)


def count(f: Q.Function, pred: type) -> dict[int, int]:
    """How many quads of a kind each block has (the blocks with any)."""
    out = {b.id: sum(isinstance(q, pred) for q in b.body) for b in f.blocks.values()}
    return {b: n for b, n in out.items() if n}


def bins(f: Q.Function, op: Q.Op) -> list[int]:
    """The blocks with a Bin of ``op``, once per Bin."""
    return [b.id for b in f.blocks.values() for q in b.body if isinstance(q, Q.Bin) and q.op == op]


def same_meaning(src: str) -> None:
    """pre (to its fixpoint, with copy propagation and DCE) keeps what the program prints."""
    _, m0 = front(src)
    want = run(m0, b"")
    m = ssa(src)
    for f in m.functions:
        for _ in range(5):
            pre(f)
            check_ssa(f)
            copyprop(f)
            dce(f)
    got = run(m, b"")
    assert (got.output, got.code) == (want.output, want.code)


DIAMOND = """
program D;
function F(a, b: Integer; c: Boolean): Integer;
var x, y: Integer;
begin
  if c then x := a * b else x := 1;
  y := a * b;
  F := x + y
end;
begin
  WriteLn(F(6, 7, True), ' ', F(6, 7, False))
end.
"""


def test_partial_redundancy_at_a_join() -> None:
    m = ssa(DIAMOND)
    f = routine(m, "P.F")
    before = bins(f, Q.Op.MUL)
    assert len(before) == 2
    assert pre(f)
    check_ssa(f)
    copyprop(f)
    dce(f)
    after = bins(f, Q.Op.MUL)
    # one product on each side of the branch, none after the join
    assert len(after) == 2 and before[0] in after and before[1] not in after
    joins = [b for b in f.blocks.values() if b.phis]
    assert any(isinstance(q, Q.Bin) and q.op == Q.Op.ADD for b in joins for q in b.body)
    assert not pre(f)
    same_meaning(DIAMOND)


REPEAT = """
program R;
function G(a, b, n: Integer): Integer;
var s, i: Integer;
begin
  s := 0;
  i := 0;
  repeat
    s := s + a * b;
    i := i + 1
  until i >= n;
  G := s
end;
begin
  WriteLn(G(2, 3, 4), ' ', G(2, 3, 0))
end.
"""


def test_invariant_of_a_repeat_loop_leaves_it() -> None:
    m = ssa(REPEAT)
    f = routine(m, "P.G")
    assert pre(f)
    copyprop(f)
    dce(f)
    assert bins(f, Q.Op.MUL) == [f.entry]
    same_meaning(REPEAT)


WHILE = """
program W;
function G(a, b, n: Integer): Integer;
var s, i: Integer;
begin
  s := 0;
  i := 0;
  while i < n do begin
    s := s + a * b;
    i := i + 1
  end;
  G := s
end;
begin
  WriteLn(G(2, 3, 4), ' ', G(2, 3, 0))
end.
"""


def test_invariant_of_a_while_loop_stays() -> None:
    """The body of a while loop may run zero times: a * b is not anticipated
    before it, so lazy code motion leaves it (licm moves it, speculatively)."""
    m = ssa(WHILE)
    f = routine(m, "P.G")
    where = bins(f, Q.Op.MUL)
    pre(f)
    assert bins(f, Q.Op.MUL) == where != [f.entry]


AFTER_A_CALL = """
program C;
function F(a, b: Integer; c: Boolean): Integer;
var x, y: Integer;
begin
  if c then x := a div b else x := 0;
  WriteLn('between');
  y := a div b;
  F := x + y
end;
begin
  WriteLn(F(7, 2, True));
  WriteLn(F(7, 0, False))
end.
"""


def test_a_check_does_not_move_above_a_call() -> None:
    """The division moves to the else edge, but its check stays after the
    call: moved before it, the error would come before the output."""
    m = ssa(AFTER_A_CALL)
    f = routine(m, "P.F")
    checks = count(f, Q.Check)
    assert pre(f)
    assert count(f, Q.Check) == checks
    same_meaning(AFTER_A_CALL)


TWO_CHECKS = """
program T;
{$R+}
var t: array[0..9] of Integer;
function H(i: Integer; c: Boolean): Integer;
begin
  if c then t[i] := 1;
  H := t[i]
end;
begin
  WriteLn(H(3, True), ' ', H(4, False));
  WriteLn(H(12, False))
end.
"""


def test_a_check_partly_made_before_moves_to_the_other_edge() -> None:
    m = ssa(TWO_CHECKS)
    f = routine(m, "P.H")
    assert sum(count(f, Q.Check).values()) == 2
    assert pre(f)
    check_ssa(f)
    # one check on each path: the one in the then-branch, one inserted on the else edge
    checks = count(f, Q.Check)
    assert sum(checks.values()) == 2 and all(n == 1 for n in checks.values())
    same_meaning(TWO_CHECKS)


def test_nothing_is_anticipated_before_a_loop_that_may_not_end() -> None:
    """entry -> H; H -> B -> H; H -> X, and only X computes e (bit 0). The
    greatest solution would make e anticipated at H, and insert it before
    the loop; the least one does not."""
    rpo = [0, 1, 2, 3]
    succs = {0: [1], 1: [2, 3], 2: [1], 3: []}
    preds = {0: [], 1: [0, 2], 2: [1], 3: [1]}
    loc = {0: Local(), 1: Local(), 2: Local(), 3: Local(ue=1, de=1)}
    m = lazy_code_motion(rpo, succs, preds, loc, 1)
    assert m.insert == {} and m.delete == {}


def test_a_redundancy_around_a_loop() -> None:
    """entry computes e and enters a loop that computes it again: the second is
    fully redundant (available on both edges into the loop's block)."""
    rpo = [0, 1, 2]
    succs = {0: [1], 1: [1, 2], 2: []}
    preds = {0: [], 1: [0, 1], 2: [1]}
    loc = {0: Local(ue=1, de=1), 1: Local(ue=1, de=1), 2: Local()}
    m = lazy_code_motion(rpo, succs, preds, loc, 1)
    assert m.insert == {} and m.delete == {1: 1}
