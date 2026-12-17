"""The middle end: which passes run, in which order.

The book's chapters are doc/05-scalar.md (the scalar passes) and
doc/06-loops.md (the loop passes). Entry point: ``optimize``.
"""

from __future__ import annotations

from . import quad as Q
from .opt.sccp import sccp
from .opt.arith import divchecks, divconst
from .opt.loads import deadslots, loadvn
from .opt.simple import addrfold, copyprop, dce, dvnt

__all__ = ["sccp", "copyprop", "dvnt", "loadvn", "deadslots", "divconst", "divchecks", "dce", "addrfold", "scalar"]


def scalar(f: Q.Function) -> None:
    """The scalar passes, repeated while any of them changes something."""
    for _ in range(10):
        changed = sccp(f)
        changed |= copyprop(f)
        changed |= dvnt(f)
        changed |= loadvn(f)            # doc/21-backopt.md §10
        changed |= divconst(f)          # §11
        changed |= divchecks(f)         # §12
        changed |= copyprop(f)
        changed |= dce(f)
        changed |= deadslots(f)         # doc/23-real.md §6
        if not changed:
            break


def loops(f: Q.Function) -> dict[str, int]:
    """The loop passes, once; for --stats, how many loops and what each pass did."""
    from .loop.forest import loops_with_preheaders
    from .loop.opts import checkelim, ivpointers, licm, strength_reduce
    ls, d = loops_with_preheaders(f)
    stats = {"loops": len(ls), "licm": licm(f, ls)}
    stats["checks"] = checkelim(f, ls, d)
    stats["strength"] = strength_reduce(f, ls, d)
    stats["pointers"], stats["lftr"] = ivpointers(f, ls, d)
    return stats


def optimize(f: Q.Function) -> dict[str, int]:
    """Optimise f, in SSA form: scalar passes, loop passes, scalar passes again,
    then address folding and dead code. Returns the loop passes' statistics."""
    scalar(f)
    stats = loops(f)
    scalar(f)
    addrfold(f)
    dce(f)
    return stats
