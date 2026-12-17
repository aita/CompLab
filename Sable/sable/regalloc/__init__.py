"""Register allocation by iterated register coalescing (George and Appel,
"Iterated Register Coalescing", TOPLAS 1996; Appel, Modern Compiler
Implementation, ch. 11). The book's chapter is doc/08-regalloc.md.

The algorithm, as the textbook gives it::

    Build ─► MakeWorklist ─► repeat { Simplify | Coalesce | Freeze | SelectSpill }
          ─► AssignColors ─► (actual spills?) RewriteProgram and start again

* **Build** makes the interference graph and Chaitin's spill costs: uses and
  definitions weighted by 10 to the loop depth (loopdepth.py).
* **Simplify** removes a node of insignificant degree (< K) that is not
  move-related and pushes it on the select stack.
* **Coalesce** merges the two ends of a move when that cannot make the graph
  uncolourable: Briggs's test (the merged node has fewer than K neighbours of
  significant degree) for two virtual temps, George's test (every neighbour
  of the virtual temp already interferes with the register, or has
  insignificant degree) when one end is a machine register.
* **Freeze** gives up on the moves of a low-degree node so it can be simplified.
* **SelectSpill** picks a potential spill by its cost divided by its degree.
* **AssignColors** pops the stack; a node with no colour left is an actual
  spill.
* **RewriteProgram** puts a load before each use and a store after each
  definition of an actual spill, in fresh temps of tiny live ranges, and the
  next round starts.

Machine registers are precoloured nodes of infinite degree. The callee-saved
registers are moved into temps at entry and back at exit by instruction
selection, so this allocator decides by itself whether saving one is worth
it: coalesced, the moves vanish; spilled, they become a save and a restore.

Where each part lives:

* ``allocate`` (here): the loop over rounds, and the register classes;
* irc.py: one round, Build to AssignColors (the ``IRC`` class);
* spill.py: RewriteProgram (``rewrite``);
* loopdepth.py: the loop depth that weighs the spill costs;
* certificate.py: the code over registers (``apply_colour``) and the
  certificate for the Lean checker (doc/08-regalloc.md §10).

The advanced parts (-O only, ``tuned``):

* remat.py: a spilled temp that holds a constant or an address is built
  again before each use instead of going to a frame slot (rematerialisation,
  Chaitin and Briggs), when that costs no more (doc/08-regalloc.md §12);
* irc.py, last section: biased colouring, which prefers the colour at the
  other end of a move unless that spills more than the first free colour
  would (§12), and the weighing of a callee-saved register's save (§6);
* callsplit.py: reals split around calls on x86-64 (§13).
"""

from __future__ import annotations

from dataclasses import dataclass, field
from typing import Any

from .. import assem as R
from .. import quad as Q
from ..assem import Instr, MoveI, Oper
from ..liveness import liveness
from ..target import Target, default as default_target
from .callsplit import split_around_calls
from .certificate import apply_colour, certificate, instr_json, remat_json, slot_numbers
from .irc import INF, IRC, Event, EventKind, MinSet
from .loopdepth import calls_itself, loop_depth
from .remat import dead_defs, remat_values
from .spill import rewrite

__all__ = ["Result", "allocate", "IRC", "Event", "EventKind", "MinSet", "INF", "rewrite", "dead_defs",
           "remat_values", "split_around_calls", "loop_depth", "calls_itself", "apply_colour",
           "certificate", "instr_json", "remat_json", "slot_numbers"]

# Spill code makes temps of tiny live ranges, so a few rounds always do;
# more means a bug.
MAX_ROUNDS = 20


@dataclass(slots=True)
class Result:
    """What the allocator returns for one routine."""
    code: list[Instr]               # the final program, over temps
    colour: dict[int, int]          # virtual temp -> machine register
    rounds: int
    spilled: list[int]
    coalesced: int
    events: list[Event] = field(default_factory=list)
    cert: dict[str, Any] = field(default_factory=dict)
    graphs: list[dict[str, Any]] = field(default_factory=list)     # one per round
    rebuilt: dict[int, tuple[Oper, list[int]]] = field(default_factory=dict)   # rematerialised: see remat_json


@dataclass(slots=True)
class Classes:
    """The register classes of one routine: the integer registers, and the
    floating-point ones when it uses reals (doc/23-real.md §5)."""
    colours: list[int]
    fcolours: list[int]
    callee: list[int]               # the callee-saved registers of both
    real: bool                      # whether there are floating-point registers to colour


def allocate(f: Q.Function, code: list[Instr], k: int = 25, snapshots: bool = True,
             target: Target | None = None, tuned: bool = False) -> Result:
    """Colour ``code`` with ``k`` registers of ``target`` (RISC-V by default);
    ``snapshots`` keeps each round's graph for the visualiser. ``tuned`` (-O)
    weighs the save of a callee-saved register against spilling the temps that
    would use it, counts a loop that recurses on every iteration as no loop,
    rematerialises constants and addresses, and biases colours towards moves
    (doc/08-regalloc.md §6, §9, §12)."""
    target = target or default_target()
    classes = register_classes(f, code, target, k)
    if tuned and classes.real:
        code = split_around_calls(f, code, target)

    given = code
    fresh: set[int] = set()                         # temps made by spill code
    events: list[Event] = []
    spilled_all: list[int] = []
    graphs: list[dict[str, Any]] = []
    rebuilt: dict[int, tuple[Oper, list[int]]] = {}
    removed: set[int] = set()
    rounds = 0
    while True:
        rounds += 1
        events.append(Event("round", note=str(rounds)))
        ircs, remat = colour_round(f, code, classes, target, fresh, events, snapshots, tuned)
        if snapshots:
            graphs.append(ircs[0].snap | ({"real": ircs[1].snap} if len(ircs) > 1 else {}))

        spilled = [n for irc in ircs for n in irc.spilled]
        if not spilled:
            break
        if rounds > MAX_ROUNDS:
            raise RuntimeError(f"{f.name}: register allocation does not converge")
        spilled_all += spilled
        cheap = set().union(*(irc.cheap for irc in ircs))
        code = rewrite(f, code, spilled, fresh, target, remat, cheap, rebuilt, removed)

    phys = f.phys
    colour = {t: c for irc in ircs for t, c in irc.color.items() if t >= phys}
    res = Result(code, colour, rounds, spilled_all, sum(len(irc.coalesced_moves) for irc in ircs), events,
                 graphs=graphs, rebuilt=rebuilt)
    res.cert = certificate(code, colour, classes.colours, target.name, rebuilt, given, removed,
                           [classes.colours, classes.fcolours] if classes.real else None, phys)
    return res


def register_classes(f: Q.Function, code: list[Instr], target: Target, k: int) -> Classes:
    """The colours of ``f``'s register classes, ``k`` of each."""
    colours = target.colours(k)
    real = f.fregs and (bool(f.freal) or any(32 <= t < 64 for i in code for t in (*R.defs(i), *R.uses(i))))
    fcolours = target.fcolours(k) if real else []
    callee = target.callee + (target.fcallee if real else [])
    return Classes(colours, fcolours, callee, bool(real))


def colour_round(f: Q.Function, code: list[Instr], classes: Classes, target: Target, fresh: set[int],
                 events: list[Event], snapshots: bool, tuned: bool) -> tuple[list[IRC], dict[int, Oper]]:
    """One round: each register class coloured on its own. Returns the rounds
    of IRC, and (-O) the temps that can be built again, with their instruction."""
    phys = f.phys
    saves, opened = callee_saved_temps(code, classes.callee, phys, fresh) if tuned else ({}, set())
    remat = remat_values(code, target, phys) if tuned else {}
    sizes = {t: target.remat_size(i) for t, i in remat.items()}

    def colour_class(cs: list[int], member: set[int] | None) -> IRC:
        return IRC(code, cs, set(fresh), events, snapshots, saves, opened, tuned, sizes, member, phys)

    if not classes.real:
        irc = colour_class(classes.colours, None)
        irc.run()
        return [irc], remat

    # one graph per register class, each coloured on its own (doc/23-real.md §5)
    temps = {t for i in code for t in (*R.defs(i), *R.uses(i))}
    freg = {t for t in temps if 32 <= t < 64 or t in f.freal}
    live = liveness(code)
    depth = loop_depth(code, recursion=tuned)
    ircs = []
    for cs, member in ((classes.colours, temps - freg), (classes.fcolours, freg)):
        irc = colour_class(cs, member)
        irc.run(live, depth)
        ircs.append(irc)
    return ircs, remat


def callee_saved_temps(code: list[Instr], callee: list[int], phys: int,
                       fresh: set[int]) -> tuple[dict[int, int], set[int]]:
    """(-O; doc/08-regalloc.md §6) Which temps keep a callee-saved register
    (register -> temp), and which callee-saved registers an earlier round's
    spill already saves."""
    saves = {i.src: i.dst for i in code if isinstance(i, MoveI)
             and i.src in callee and i.dst >= phys and i.dst not in fresh}
    opened = {i.src for i in code if isinstance(i, MoveI) and i.src in callee and i.dst in fresh}
    return saves, opened
