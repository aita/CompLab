"""What the program properties compare: the interpreter after each stage.

``each_pass`` is the sequence of tests/test_examples.py's
``test_each_pass_keeps_meaning``: lowered, in-place updates, tail recursion
and inlining, SSA,
every scalar and loop pass in the order ``optimize`` runs them, out of
SSA, the copies merged into loop latches, and shrink-wrapping (with the
entry peeled off a loop), with ``check_ssa`` after every pass in SSA form.
"""

from __future__ import annotations

from collections.abc import Callable

from hypothesis import reject

from sable import quad as Q
from sable.cfg import shrink_wrap, tidy
from sable.opt.inline import inline_module
from sable.opt.inplace import inplace_module
from sable.opt.promote import Promotion
from sable.pipeline import (adce, addrfold, copyprop, dce, divchecks, divconst, dse, gvn, loadvn, loops, optimize, pre,
                            reassoc, sccp)
from sable.quadinterp import OutOfFuel, run
from sable.ssa.build import build, check_ssa
from sable.ssa.destruct import destruct, merge_latch_copies

PASSES: list[Callable[[Q.Function], object]] = [
    sccp, copyprop, reassoc, gvn, loadvn, divconst, divchecks, pre, copyprop, dce, adce, dse, loops,
    sccp, copyprop, reassoc, gvn, loadvn, divconst, divchecks, pre, copyprop, dce, adce, dse, addrfold, dce]

# Interpreter steps a generated program may take. Programs that need more are
# rejected (Hypothesis draws another): they are slow, not wrong.
FUEL = 300_000


def each_pass(m: Q.Module, same: Callable[[str], None]) -> None:
    """Call ``same(stage)`` after lowering and after every stage of the middle end."""
    same("lowered")
    inplace_module(m)
    same("inplace")
    for f in m.functions:
        tidy(f)
    inline_module(m)
    same("tail, inline")
    promotion = Promotion(m)
    for f in m.functions:
        tidy(f)
        promotion.rewrite(f)
    same("promote")
    for f in m.functions:
        build(f)
        check_ssa(f)
    same("ssa")
    for p in PASSES:
        for f in m.functions:
            p(f)
            check_ssa(f)
        same(getattr(p, "__name__", str(p)))
    for f in m.functions:
        destruct(f)
        tidy(f)
        assert all(not b.phis for b in f.blocks.values())
    same("out of ssa")
    for f in m.functions:
        merge_latch_copies(f)
    same("latch copies")
    for f in m.functions:
        shrink_wrap(f)                  # with peel_entry; compiler.py may undo it after allocation
    same("shrink wrap")


def optimise(m: Q.Module) -> None:
    """What ``compile_module`` does at -O before instruction selection."""
    inplace_module(m)
    for f in m.functions:
        tidy(f)
    inline_module(m)
    promotion = Promotion(m)
    for f in m.functions:
        tidy(f)
        promotion.rewrite(f)
        build(f)
        optimize(f)
        destruct(f)
        tidy(f)
        merge_latch_copies(f)


def reference(m: Q.Module, stdin: bytes = b"") -> tuple[bytes, int]:
    """The interpreter on freshly lowered code; rejects a program that runs too long."""
    try:
        r = run(m, stdin, fuel=FUEL)
    except OutOfFuel:
        reject()
    return r.output, r.code


def interp(m: Q.Module, stdin: bytes = b"") -> tuple[bytes, int]:
    # optimised code takes fewer steps; the margin is for the odd pass that adds some
    r = run(m, stdin, fuel=4 * FUEL)
    return r.output, r.code
