"""The -O passes: which run, in which order, at which level (passes.py says
what a pass is). compiler.py runs each list where the compiler gets to its
level:

    MODULE ─ SELECTION ─ each routine: BEFORE_SSA ─ SSA built ─ SSA
    ─ out of SSA ─ OUT_OF_SSA ─ selection (with SELECTION's choices) ─ IRC
    ─ AFTER_ALLOCATION; then emit

Adding a pass is a line here (its name, level, description and function)
and a place in one of the lists. The book's chapters are doc/05-scalar.md
(§6.1: this file), doc/06-loops.md and doc/21-backopt.md. Entry point for
tests: ``optimize``, the SSA passes on one routine.
"""

from __future__ import annotations

from dataclasses import dataclass, field
from typing import TYPE_CHECKING, Any

from . import quad as Q
from .cfg import Snapshot, layout, restore, shrink_wrap, snapshot, tidy
from .loop.forest import Loop, loops_with_preheaders
from .loop.opts import checkelim, ivpointers, licm, strength_reduce
from .opt.adce import adce
from .opt.arith import divchecks, divconst
from .opt.dse import dse
from .opt.gvn import gvn
from .opt.inline import inline_module, tailrec_module
from .opt.inplace import inplace_module
from .opt.pre import pre
from .opt.loads import deadslots, loadvn
from .opt.reassoc import reassoc
from .opt.sccp import sccp
from .opt.simple import addrfold, copyprop, dce, dvnt
from .opt.sincos import sincos_module
from .passes import ByRoutine, Counts, Fixpoint, Level, Nest, Pass, Runner, Step, passes
from .peephole import peephole
from .sched import schedule
from .ssa.destruct import merge_latch_copies
from .ssa.dom import DomInfo

if TYPE_CHECKING:
    from . import assem as R
    from .opt.promote import Promotion
    from .target import Target

__all__ = ["sccp", "copyprop", "reassoc", "gvn", "dvnt", "loadvn", "deadslots", "divconst", "divchecks", "pre", "dce",
           "adce", "dse", "addrfold", "loops", "optimize", "PIPELINE", "NAMES"]


@dataclass(slots=True)
class Routine:
    """One routine out of SSA (QUAD level), and what its passes decide."""
    f: Q.Function
    promotion: Promotion | None = None  # the module's facts, for promote
    frame: bool = False                 # whether the frame may move (shrink-wrapping: IRC only)
    wrap: int | None = None             # the block that sets up the frame, if it moved
    unwrapped: Snapshot | None = None   # the routine before shrink_wrap, to go back to


@dataclass(slots=True)
class Loops:
    """The loop forest of a routine in SSA, with preheaders, and its dominators."""
    f: Q.Function
    loops: list[Loop]
    dom: DomInfo


@dataclass(slots=True)
class Choices:
    """What -O asks of instruction selection and the emitter (target.Tuning):
    the SELECT passes turn these on."""
    m: Q.Module
    rotate: bool = False
    hoist: bool = False
    near: frozenset[str] = frozenset()
    light: bool = False


@dataclass(slots=True)
class Code:
    """One routine's allocated code, and what its passes need to know."""
    code: list[R.Instr]
    colours: dict[int, int]
    target: Target
    copies: set[int] = field(default_factory=set)   # the allocator's rematerialised copies
    spills: set[int] = field(default_factory=set)   # the allocator's spill slots


def _inplace(m: Q.Module) -> ByRoutine:
    """In-place updates; the rewrites in each routine."""
    return ByRoutine({name: {"inplace": n} for name, n in inplace_module(m).items()})


def _tidy(m: Q.Module) -> None:
    """Every routine tidied (the next passes want them so)."""
    for f in m.functions:
        tidy(f)


def _tailrec(m: Q.Module) -> ByRoutine:
    """Tail recursion; the tail calls of each routine."""
    return ByRoutine({name: {"tail": n} for name, n in tailrec_module(m).items()})


def _sincos(m: Q.Module) -> None:
    """Sin and Cos paired (before inlining: a copied body splits the block between them)."""
    sincos_module(m)


def _inline(m: Q.Module) -> ByRoutine:
    """Inlining; the calls inlined in each routine."""
    calls = inline_module(m, {f.name: 0 for f in m.functions})     # tail recursion is its own pass
    return ByRoutine({name: {"inlined": n} for name, (_, n) in calls.items()})


def _promote(r: Routine) -> None:
    """Promotion, with the facts gathered over the whole module."""
    assert r.promotion is not None
    r.promotion.rewrite(r.f)


def _forest(f: Q.Function) -> tuple[Loops, Counts]:
    """The loop forest, with preheaders; how many loops."""
    ls, d = loops_with_preheaders(f)
    return Loops(f, ls, d), {"loops": len(ls)}


def _ivpointers(x: Loops) -> Counts:
    """Pointers, and the exit tests replaced; how many of each."""
    pointers, lftr = ivpointers(x.f, x.loops, x.dom)
    return {"pointers": pointers, "lftr": lftr}


def _licm(x: Loops) -> Counts:
    """Invariant code motion; how many quads moved."""
    return {"licm": licm(x.f, x.loops)}


def _checkelim(x: Loops) -> Counts:
    """Range-check elimination; how many checks removed."""
    return {"checks": checkelim(x.f, x.loops, x.dom)}


def _strength(x: Loops) -> Counts:
    """Strength reduction; how many products reduced."""
    return {"strength": strength_reduce(x.f, x.loops, x.dom)}


def _merge(r: Routine) -> Counts:
    """Latch copies merged; how many."""
    return {"merged": merge_latch_copies(r.f)}


def _wrap(r: Routine) -> None:
    """Shrink-wrapping; if it leads nowhere, what peel_entry did is undone."""
    if not r.frame:
        return
    r.unwrapped = snapshot(r.f)
    r.wrap = shrink_wrap(r.f)
    if r.wrap is None:
        restore(r.f, r.unwrapped)


def _rotate(c: Choices) -> None:
    """Rotate loops in the block order."""
    c.rotate = True


def _hoist(c: Choices) -> None:
    """Build a loop's constants in its preheader."""
    c.hoist = True


def _light(c: Choices) -> None:
    """Use the light frame."""
    c.light = True


def _near(c: Choices) -> None:
    """Call the routines in reach with jal."""
    from .compiler import near_routines
    c.near = near_routines(c.m)


def _peephole(c: Code) -> Counts:
    """The peephole optimiser; how many rewrites."""
    c.code, n = peephole(c.code, c.colours, c.target, c.copies, c.spills)
    return {"peephole": n}


def _schedule(c: Code) -> Counts:
    """Scheduling; how many instructions moved."""
    c.code, n = schedule(c.code, c.target, c.colours)
    return {"scheduled": n}


M, QD, S, L, SEL, C = Level.MODULE, Level.QUAD, Level.SSA, Level.LOOPS, Level.SELECT, Level.CODE

# The passes. The chapter and section in each description are the book's (doc/).
INPLACE = Pass("inplace", M, "strings and sets updated in place (ch. 21 §6)", _inplace, ("inplace",))
TIDY = Pass("tidy", M, "jumps to empty blocks bypassed, unreachable blocks removed (ch. 3 §12)", _tidy)
TAILREC = Pass("tailrec", M, "tail recursion made a loop (ch. 21 §5)", _tailrec, ("tail",))
SINCOS = Pass("sincos", M, "a Sin and a Cos of one value made one SinCos call (ch. 23 §6)", _sincos)
INLINE = Pass("inline", M, "small and nested routines inlined (ch. 21 §5, §8)", _inline, ("inlined",))
PROMOTE = Pass("promote", QD, "variables shared with nested routines promoted to temps (ch. 19)", _promote)

SCCP = Pass("sccp", S, "sparse conditional constant propagation (ch. 5 §1)", sccp)
COPYPROP = Pass("copyprop", S, "copy propagation (ch. 5 §2)", copyprop)
REASSOC = Pass("reassoc", S, "sums and products of integers reassociated by rank (ch. 26 §1)", reassoc)
GVN = Pass("gvn", S, "optimistic global value numbering, through φ (ch. 26 §2)", gvn)
LOADVN = Pass("loadvn", S, "value numbering of loads (ch. 21 §10)", loadvn)
DIVCONST = Pass("divconst", S, "multiplication and division by constants as shifts and multiplications "
                "(ch. 21 §11)", divconst)
DIVCHECKS = Pass("divchecks", S, "division-by-zero checks of divisors known not to be 0 removed (ch. 21 §12)",
                 divchecks)
PRE = Pass("pre", S, "partial redundancy elimination by lazy code motion (ch. 24)", pre)
DCE = Pass("dce", S, "dead code elimination (ch. 5 §4)", dce)
ADCE = Pass("adce", S, "aggressive dead code elimination: branches no live code depends on removed (ch. 5 §8)",
            adce)
DSE = Pass("dse", S, "stores overwritten or never read again removed (ch. 5 §9)", dse)
DEADSLOTS = Pass("deadslots", S, "stores to slots never read again removed (ch. 23 §6)", deadslots)
ADDRFOLD = Pass("addrfold", S, "address arithmetic folded into loads and stores (ch. 5 §5)", addrfold)

LICM = Pass("licm", L, "loop-invariant code motion (ch. 6 §4)", _licm, ("licm",))
CHECKELIM = Pass("checkelim", L, "range checks an induction variable always passes removed (ch. 6 §6)",
                 _checkelim, ("checks",))
STRENGTH = Pass("strength", L, "strength reduction (ch. 6 §7)", _strength, ("strength",))
IVPOINTERS = Pass("ivpointers", L, "addresses as induction variables, exit tests replaced (LFTR; ch. 21 §4)",
                  _ivpointers, ("pointers", "lftr"))

MERGE = Pass("merge", QD, "the copies at a loop's latch merged (ch. 21 §7)", _merge, ("merged",))
WRAP = Pass("wrap", QD, "shrink-wrapping: the frame set up only where it is needed (ch. 21 §3, §9)", _wrap)

NEAR = Pass("near", SEL, "calls to the routines in reach made with jal (ch. 21 §2)", _near)
ROTATE = Pass("rotate", SEL, "loops rotated in the block order (ch. 21 §1)", _rotate)
HOIST = Pass("hoist", SEL, "the constants a loop uses built before it (ch. 21 §2)", _hoist)
LIGHT = Pass("light", SEL, "small frames set up with fewer instructions (ch. 21 §3)", _light)

PEEPHOLE = Pass("peephole", C, "peephole optimisation of the allocated code (ch. 21 §17)", _peephole,
                ("peephole",))
SCHED = Pass("sched", C, "instruction scheduling (ch. 21 §18)", _schedule, ("scheduled",))

# The scalar passes, repeated while any of them changes something. GVN finds
# all that dvnt (ch. 5 §3) finds, and runs in its place (ch. 26 §2).
SCALAR = Fixpoint(10, (SCCP, COPYPROP, REASSOC, GVN, LOADVN, DIVCONST, DIVCHECKS, PRE, COPYPROP, DCE, ADCE, DSE,
                       DEADSLOTS))

# The loop passes, once, over the loop forest.
LOOPS = Nest("loops", S, "the loop forest with preheaders, for the loop passes (ch. 6 §1-§3)", _forest,
             (LICM, CHECKELIM, STRENGTH, IVPOINTERS), ("loops",))

# Tail recursion before pairing: it skips routines with a frame slot, and
# pairing gives one. Sin and Cos are paired before inlining: a copied body
# splits the block between them (doc/23-real.md §6).
MODULE: list[Step[Q.Module]] = [INPLACE, TIDY, TAILREC, SINCOS, INLINE]
BEFORE_SSA: list[Step[Routine]] = [PROMOTE]
SSA: list[Step[Q.Function]] = [SCALAR, LOOPS, SCALAR, ADDRFOLD, DCE]
OUT_OF_SSA: list[Step[Routine]] = [MERGE, WRAP]
SELECTION: list[Step[Choices]] = [NEAR, ROTATE, HOIST, LIGHT]
AFTER_ALLOCATION: list[Step[Code]] = [PEEPHOLE, SCHED]

# Every list, in the order the compiler runs them (for --list-passes and --skip).
PIPELINE: list[list[Step[Any]]] = [MODULE, BEFORE_SSA, SSA, OUT_OF_SSA, SELECTION, AFTER_ALLOCATION]
NAMES = [p.name for steps in PIPELINE for p in passes(steps)]


def loops(f: Q.Function) -> Counts:
    """The loop passes, once; for --stats, how many loops and what each pass did."""
    stats: Counts = {}
    Runner().run([LOOPS], f, stats)
    return stats


def optimize(f: Q.Function, runner: Runner = Runner()) -> Counts:
    """Optimise f, in SSA form (the list SSA). Returns the loop passes' statistics."""
    stats: Counts = {}
    runner.run(SSA, f, stats)
    return stats
