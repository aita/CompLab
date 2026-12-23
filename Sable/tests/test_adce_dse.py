"""Aggressive dead-code elimination and dead-store elimination
(sable/opt/adce.py, sable/opt/dse.py; doc/05-scalar.md §8, §9): what each
removes, what each must keep, and that the program still prints what the
interpreter of the unoptimised code prints (and still runs for ever when
that one does)."""

from __future__ import annotations

from pathlib import Path

import pytest

from sable import quad as Q
from sable.cfg import tidy
from sable.driver import front
from sable.opt.adce import adce, postdominators
from sable.opt.dse import dse
from sable.passes import Runner
from sable.pipeline import optimize
from sable.quadinterp import OutOfFuel, run
from sable.ssa.build import build, check_ssa
from sable.ssa.destruct import destruct
from sable.ssa.dom import dominators
from tests.props.oracle import optimise

FUEL = 200_000


def optimised(src: str) -> Q.Module:
    """The module as -O leaves it before instruction selection."""
    _, m = front(src)
    optimise(m)
    return m


def function(m: Q.Module, name: str) -> Q.Function:
    return next(f for f in m.functions if f.name == name)


def has_cycle(f: Q.Function) -> bool:
    """Does any edge go back to a block that dominates its source?"""
    d = dominators(f)
    return any(d.dominates(s, b) for b in d.rpo for s in Q.successors(f.blocks[b].term))


def stores(f: Q.Function) -> list[Q.Store]:
    return [q for b in f.blocks.values() for q in b.body if isinstance(q, Q.Store)]


def same_output(src: str) -> None:
    """-O prints and exits as the interpreter of the unoptimised code does."""
    _, m0 = front(src)
    want = run(m0, fuel=FUEL)
    got = run(optimised(src), fuel=4 * FUEL)
    assert (got.output, got.code) == (want.output, want.code)


def runs_for_ever(src: str) -> None:
    """Neither the unoptimised nor the optimised program ends."""
    _, m0 = front(src)
    with pytest.raises(OutOfFuel):
        run(m0, fuel=FUEL)
    with pytest.raises(OutOfFuel):
        run(optimised(src), fuel=FUEL)


COUNTED = """
program P;
function F(n: Integer): Integer;
var i, k: Integer;
begin
  k := 0;
  for i := 1 to n do k := k + i * i;
  F := n
end;
begin WriteLn(F(10)) end.
"""


def test_a_counted_loop_with_no_effect_goes() -> None:
    m = optimised(COUNTED)
    f = function(m, "P.F")
    assert not has_cycle(f)
    assert sum(len(b.body) for b in f.blocks.values()) == 0
    same_output(COUNTED)


def test_without_adce_the_loop_stays() -> None:
    _, m = front(COUNTED)
    f = function(m, "P.F")
    tidy(f)
    build(f)
    optimize(f, runner=Runner(frozenset({"adce"})))
    assert has_cycle(f)


@pytest.mark.parametrize("loop", [
    "n := 1; while n <> 0 do n := n + 2",            # an even step: may never meet 0
    "while True do",                                  # no way out
    "n := 3; while n > 0 do n := n + 0",              # no step at all
    "n := 0; repeat n := n + 1 until n < -9223372036854775807 - 1",   # x < MIN never holds
])
def test_a_loop_that_may_not_end_stays(loop: str) -> None:
    src = f"program P; var n: Integer; begin {loop}; WriteLn('end') end."
    runs_for_ever(src)
    assert has_cycle(function(optimised(src), "sable_main"))


def test_an_endless_inner_loop_keeps_the_outer_one() -> None:
    src = """
program P;
var n, m: Integer;
begin
  n := 0; m := 3;
  while n < 10 do
  begin
    n := n + 1;
    while m > 0 do m := m + 0
  end;
  WriteLn('end')
end.
"""
    runs_for_ever(src)


def counting(cond: str) -> str:
    return f"""
program P;
function F(n: Integer): Integer;
var i, k: Integer;
begin
  i := 0; k := 0;
  while {cond} do begin k := k + 2; i := i + 1 end;
  F := n
end;
begin WriteLn(F(7)) end.
"""


@pytest.mark.parametrize("cond", ["i <> n", "i < n", "n > i", "i <= 6"])
def test_while_loops_counted_by_one_go(cond: str) -> None:
    src = counting(cond)
    same_output(src)
    assert not has_cycle(function(optimised(src), "P.F"))


def test_a_test_that_may_never_hold_keeps_the_loop() -> None:
    """The loop leaves when i > n - 1, which no i satisfies if n - 1 is the largest integer."""
    src = counting("i <= n - 1")
    same_output(src)
    assert has_cycle(function(optimised(src), "P.F"))


def test_a_dead_test_in_a_live_loop_goes() -> None:
    src = """
program P;
function F(n: Integer): Integer;
var i, s, odd: Integer;
begin
  s := 0; odd := 0;
  for i := 1 to n do
  begin
    s := s + i;
    if i mod 2 = 1 then odd := odd + 1 else odd := odd - 1
  end;
  F := s
end;
begin WriteLn(F(10)) end.
"""
    f = function(optimised(src), "P.F")
    assert not any(isinstance(q, Q.Bin) and q.op == Q.Op.REM for b in f.blocks.values() for q in b.body)
    assert has_cycle(f)
    same_output(src)


def test_a_branch_a_live_phi_depends_on_stays() -> None:
    src = """
program P;
function F(n: Integer): Integer;
var r: Integer;
begin
  if n > 3 then r := 1 else r := 2;
  F := r
end;
begin WriteLn(F(5)); WriteLn(F(1)) end.
"""
    f = function(optimised(src), "P.F")
    assert any(isinstance(b.term, Q.Branch) for b in f.blocks.values())
    same_output(src)


def test_a_write_in_a_branch_keeps_it() -> None:
    src = """
program P;
var i: Integer;
begin
  for i := 1 to 5 do
    if i mod 2 = 0 then WriteLn(i)
end.
"""
    same_output(src)


def test_postdominators_of_a_diamond() -> None:
    _, m = front("program P; var x: Integer; begin x := 1; if x > 0 then WriteLn(1) else WriteLn(2) end.")
    f = m.functions[0]
    tidy(f)
    d = dominators(f)
    pd = postdominators(f, d.rpo)
    branch = next(b for b in d.rpo if isinstance(f.blocks[b].term, Q.Branch))
    t = f.blocks[branch].term
    assert isinstance(t, Q.Branch)
    # each arm depends on the branch, and the branch's post-dominator is where they meet
    assert branch in pd.rdf[t.then] and branch in pd.rdf[t.else_]
    join = pd.ipdom[branch]
    assert pd.ipdom[t.then] == join and pd.ipdom[t.else_] == join


def test_adce_keeps_strict_ssa_on_every_example() -> None:
    for path in sorted((Path(__file__).resolve().parent.parent / "examples").glob("*.pas")):
        text = path.read_text()
        if "unit " in text.split("\n", 1)[0].lower() or "uses " in text.lower():
            continue
        _, m = front(text)
        for f in m.functions:
            tidy(f)
            build(f)
            adce(f)
            check_ssa(f)
            dse(f)
            check_ssa(f)
            destruct(f)


GLOBALS = """
program P;
var total, calls: Integer;
procedure Reset;
begin
  total := -1;
  calls := calls + 1;
  total := 0
end;
procedure Twice;
begin
  total := 5;
  WriteLn(calls);
  total := 6
end;
begin calls := 0; Reset; Twice; WriteLn(total, ' ', calls) end.
"""


def test_a_global_overwritten_before_any_read_loses_its_first_store() -> None:
    m = optimised(GLOBALS)
    reset = function(m, "P.Reset")
    assert [q.src for q in stores(reset)][1:] == [Q.Imm(0)]    # calls := ..., total := 0
    # a call may read a global: Twice keeps both stores
    assert len(stores(function(m, "P.Twice"))) == 2
    same_output(GLOBALS)


RECORD = """
program P;
type Pair = record lo, hi: Integer end;
function Span(n: Integer): Integer;
var p: Pair;
    i: Integer;
begin
  p.lo := 0;
  p.hi := n;
  p.lo := n div 2;
  for i := 1 to 3 do p.lo := p.lo + i;
  Span := p.hi - p.lo
end;
begin WriteLn(Span(10)) end.
"""


def test_own_slot_stores_overwritten_or_never_read_go() -> None:
    f = function(optimised(RECORD), "P.Span")
    # p.lo := 0 is overwritten, p.hi := n is never read (loadvn forwarded it);
    # what is left is the store of n div 2 and the store in the loop
    assert len(stores(f)) == 2
    same_output(RECORD)


def test_a_slot_whose_address_escapes_keeps_its_stores() -> None:
    src = """
program P;
type Pair = record lo, hi: Integer end;
procedure Show(var q: Pair);
begin WriteLn(q.lo + q.hi) end;
procedure Run;
var p: Pair;
begin
  p.lo := 1; p.hi := 2;
  Show(p);
  p.lo := 3
end;
begin Run end.
"""
    _, m = front(src)
    run_ = function(m, "P.Run")
    tidy(run_)
    build(run_)
    n = len(stores(run_))
    # Show may keep the address: even p.lo := 3, read by no one, stays
    assert not dse(run_)
    assert len(stores(run_)) == n
    same_output(src)


def test_a_routine_that_passes_its_frame_keeps_its_stores() -> None:
    src = """
program P;
procedure Outer;
var a: array[1..2] of Integer;
  procedure Inner;
  begin WriteLn(a[1]) end;
begin
  a[1] := 4;
  Inner;
  a[1] := 5
end;
begin Outer end.
"""
    _, m = front(src)
    outer = function(m, "P.Outer")
    tidy(outer)
    build(outer)
    n = len(stores(outer))
    assert not dse(outer)
    assert len(stores(outer)) == n
    same_output(src)
