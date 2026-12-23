"""What a pass is, and how a list of them runs.

A pass has a name (what ``--skip`` and ``--list-passes`` call it), the level
of the program it works on, a one-line description, the ``--stats`` counters
it reports, and the function that runs it. A pipeline is data: a list of
steps, each a pass, a fixpoint (passes repeated while one of them changes
something) or a nest (passes over a structure built for them, such as the
loop forest). ``Runner`` runs a pipeline: it leaves out the passes named in
``--skip`` and collects what the others report.

The pipeline itself is pipeline.py; the book's section is doc/05-scalar.md §6.
"""

from __future__ import annotations

from collections.abc import Callable, Iterator, Sequence
from dataclasses import dataclass
from enum import Enum
from typing import Any


class Level(Enum):
    """What a pass works on, in the order the compiler gets there."""
    MODULE = "module"       # the whole module, in Quad IR, before any routine is compiled
    QUAD = "quad"           # one routine in Quad IR, not in SSA: before SSA or after leaving it
    SSA = "ssa"             # one routine in SSA
    LOOPS = "loops"         # the loop forest of one routine in SSA
    SELECT = "select"       # a choice instruction selection and the emitter make
    CODE = "code"           # one routine's allocated machine code


# What a pass reports: whether it changed something, or counters for --stats
# (by name), or for a module pass, counters for each routine (by routine).
type Counts = dict[str, int]


@dataclass(frozen=True, slots=True)
class ByRoutine:
    """A module pass's counters, for each routine (by name)."""
    counts: dict[str, Counts]


type Report = bool | Counts | ByRoutine | None


@dataclass(frozen=True, slots=True)
class Pass[C]:
    """One pass over a ``C`` (the level's IR, or a context holding it)."""
    name: str
    level: Level
    doc: str
    run: Callable[[C], Report]
    stats: tuple[str, ...] = ()     # the counters it reports; 0 when it is skipped


@dataclass(frozen=True, slots=True)
class Fixpoint[C]:
    """``passes`` in turn, again while any of them changes something, at most ``rounds`` times."""
    rounds: int
    passes: tuple[Pass[C], ...]


@dataclass(frozen=True, slots=True)
class Nest[C, D]:
    """A structure ``D`` built over a ``C`` (``enter``, which also reports its own
    counters), then ``passes`` over it, once. Skipping ``name`` skips them all."""
    name: str
    level: Level
    doc: str
    enter: Callable[[C], tuple[D, Counts]]
    passes: tuple[Pass[D], ...]
    stats: tuple[str, ...] = ()     # enter's counters


type Step[C] = Pass[C] | Fixpoint[C] | Nest[C, Any]


def passes(steps: Sequence[Step[Any]]) -> Iterator[Pass[Any] | Nest[Any, Any]]:
    """Every pass and nest of a pipeline, in order, each once (for --list-passes)."""
    seen: set[str] = set()
    for s in steps:
        inner: Sequence[Pass[Any] | Nest[Any, Any]] = s.passes if isinstance(s, Fixpoint) else [s]
        for p in inner:
            if p.name not in seen:
                seen.add(p.name)
                yield p
            if isinstance(p, Nest):
                yield from p.passes


def counters(step: Step[Any]) -> Counts:
    """Every counter a step reports, at 0, in order."""
    if isinstance(step, Fixpoint):
        return {k: 0 for p in step.passes for k in p.stats}
    out = dict.fromkeys(step.stats, 0)
    if isinstance(step, Nest):
        for p in step.passes:
            out |= counters(p)
    return out


def zeros(steps: Sequence[Step[Any]]) -> Counts:
    """Every counter a pipeline reports, at 0, in order."""
    out: Counts = {}
    for s in steps:
        out |= counters(s)
    return out


@dataclass(frozen=True, slots=True)
class Runner:
    """Runs pipelines, leaving out the passes named in ``skip``."""
    skip: frozenset[str] = frozenset()

    def run[C](self, steps: Sequence[Step[C]], ctx: C, stats: dict[str, Any],
               after: Callable[[str, C], None] | None = None) -> bool:
        """Run ``steps`` over ``ctx``; whether any pass changed something. Counters
        go into ``stats`` (added up, in the order the passes run), a module pass's
        into ``stats[routine]``. ``after(name, ctx)`` is called after each pass and
        nest, skipped or not (for the dumps and SABLE_CHECK_PASSES)."""
        changed = False
        for s in steps:
            if isinstance(s, Fixpoint):
                changed |= self.fixpoint(s, ctx, stats, after)
            elif isinstance(s, Nest):
                self.nest(s, ctx, stats)
                if after is not None:
                    after(s.name, ctx)
            else:
                changed |= self.one(s, ctx, stats)
                if after is not None:
                    after(s.name, ctx)
        return changed

    def fixpoint[C](self, s: Fixpoint[C], ctx: C, stats: dict[str, Any],
                    after: Callable[[str, C], None] | None) -> bool:
        """A fixpoint group: whether any round changed something."""
        changed = False
        for _ in range(s.rounds):
            if not self.run(s.passes, ctx, stats, after):
                break
            changed = True
        return changed

    def nest[C, D](self, s: Nest[C, D], ctx: C, stats: dict[str, Any]) -> None:
        """A nest: its structure, then its steps (all counters 0 when skipped)."""
        if s.name in self.skip:
            add(stats, counters(s))
            return
        inner, counts = s.enter(ctx)
        add(stats, counts)
        self.run(s.passes, inner, stats)

    def one[C](self, p: Pass[C], ctx: C, stats: dict[str, Any]) -> bool:
        """One pass: whether it changed something."""
        if p.name in self.skip:
            if p.level is not Level.MODULE:     # a module pass's counters are by routine
                add(stats, dict.fromkeys(p.stats, 0))
            return False
        r = p.run(ctx)
        if isinstance(r, ByRoutine):
            for routine, counts in r.counts.items():
                add(stats.setdefault(routine, {}), counts)
        elif isinstance(r, dict):
            add(stats, r)
        return r is True


def add(stats: dict[str, Any], counts: Counts) -> None:
    """Add ``counts`` into ``stats``, a new name at the end."""
    for k, n in counts.items():
        stats[k] = stats.get(k, 0) + n
