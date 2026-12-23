"""Dead-store elimination: stores whose value no one reads (doc/05-scalar.md §9).

Entry point: ``dse``; pipeline.py runs it after ``adce`` in the scalar
passes. Textbook: dead stores found by a backward data-flow problem over
memory locations, as liveness is over temps (Muchnick, Advanced Compiler
Design and Implementation, §18.10 and §8.4; Cooper and Torczon,
Engineering a Compiler, §10.2), with the locations and aliasing of
``loadvn`` (opt/loads.py).

A store is dead if, on every path from it, the bytes it writes are written
again before anything may read them, or are never read again. Only memory
the compiler can see all the readers of counts:

* **its own frame slots** whose address goes nowhere but to the base of a
  load or a store (through copies and additions of a constant, as
  ``locator`` follows it), in a routine that does not pass its frame to a
  nested one (no ``frameaddr`` of no slot). No one else can read them,
  and after ``ret`` no one does;
* **globals**, at a constant offset from ``addr G``: a call may read any of
  them, and so may a load through a pointer (a ``var`` parameter, a
  pointer), and after ``ret`` the caller may.

**The problem.** For each point, the set of bytes of these objects that
are *dead* there: on every path from it, written before they are read, or
not read before the routine returns (own slots only). It is a must problem
(an intersection at the joins), solved backwards to its greatest fixpoint,
starting from every byte that some store writes:

    out[b] = ∩ in[s] over the successors s of b     (at ret: the bytes of own slots)
    in[b]  = the transfer of b's quads, last first, to out[b]

A store to a tracked location adds its bytes; a load removes the bytes it
may read (those it overlaps of its own object; every global's, if it goes
through a pointer; all, if its offset is out of range); a call removes the
globals' bytes. A store whose bytes are all dead just after it goes.

Stores through pointers are never removed and never make anything dead.
The values a removed store wrote are then unused, and ``dce`` removes them.
"""

from __future__ import annotations

from collections.abc import Callable

from .. import quad as Q
from ..cfg import reachable
from .loads import Loc, Locator, Obj, inside, locator


def dse(f: Q.Function) -> bool:
    """Remove the dead stores of f to its own slots and to globals; returns whether any went."""
    loc = locator(f)
    own = own_slots(f, loc)
    stores = [loc(q.base, q.off, q.width) for b in f.blocks.values() for q in b.body
              if isinstance(q, Q.Store)]
    bytes_ = Bytes([w for w in stores if _tracked(w, own)], own)
    if not bytes_.index:
        return False

    rpo = reachable(f)
    dead_in = _solve(f, rpo, loc, own, bytes_)
    changed = False
    for b in rpo:
        blk = f.blocks[b]
        dead = _dead_out(f, b, dead_in, bytes_)
        body: list[Q.Quad] = []
        for q in reversed(blk.body):
            if isinstance(q, Q.Store):
                w = loc(q.base, q.off, q.width)
                if _tracked(w, own) and bytes_.of(w) & ~dead == 0:
                    changed = True
                    continue
            dead = _transfer(q, dead, loc, own, bytes_)
            body.append(q)
        blk.body = body[::-1]
    return changed


def own_slots(f: Q.Function, loc: Locator) -> set[Obj]:
    """The frame slots of f (as ``locator``'s objects) that no one but f's
    own loads and stores can reach: none if f passes its frame on."""
    if any(isinstance(q, Q.FrameAddr) and q.slot is None for b in f.blocks.values() for q in b.body):
        return set()

    def slot_of(t: int) -> Obj | None:
        """The own slot whose address t holds, if any."""
        o = loc(t, 0, 8)[0]
        return o if o[0] == "frame" and o[2] == -1 else None

    slots = {o for b in f.blocks.values() for q in b.body if isinstance(q, Q.FrameAddr)
             and q.base is None and q.slot is not None and q.slot in f.slots
             for o in [slot_of(q.dst)] if o is not None}
    escaped: set[Obj] = set()
    for b in f.blocks.values():
        for q in [*b.phis, *b.body, b.term]:
            for t in Q.uses(q):
                o = slot_of(t)
                if o is not None and not _passes_on(q, t, o, slot_of):
                    escaped.add(o)
    return slots - escaped


def _passes_on(q: Q.Quad | Q.Term, t: int, o: Obj, slot_of: Callable[[int], Obj | None]) -> bool:
    """Does q use t, the address of own slot o, only as an address: the base
    of a load or a store, or the start of a copy or a sum that ``locator``
    follows back to o?"""
    match q:
        case Q.Load():
            return True
        case Q.Store(src=s):
            return s != t
        case Q.Copy(dst=d) | Q.Bin(dst=d):
            return slot_of(d) == o
    return False


def _tracked(w: Loc, own: set[Obj]) -> bool:
    """Is w a location whose readers we know: in an own slot or a global, at an offset in range?"""
    return inside(w[1]) and (w[0] in own or w[0][0] == "addr")


class Bytes:
    """The bytes the stores to tracked locations write, numbered, so that a set
    of them is an int (bit k: byte k); and the sets of all the globals' and all
    the own slots' bytes."""

    def __init__(self, stores: list[Loc], own: set[Obj]) -> None:
        self.index: dict[tuple[Obj, int], int] = {}
        for o, x, w in stores:
            for k in range(x, x + w):
                self.index.setdefault((o, k), len(self.index))
        self.globals = 0
        self.slots = 0
        for (o, _), i in self.index.items():
            if o in own:
                self.slots |= 1 << i
            else:
                self.globals |= 1 << i
        self.all = self.globals | self.slots

    def of(self, w: Loc) -> int:
        """The numbered bytes of location w."""
        o, x, width = w
        out = 0
        for k in range(x, x + width):
            i = self.index.get((o, k))
            if i is not None:
                out |= 1 << i
        return out


def _transfer(q: Q.Quad, dead: int, loc: Locator, own: set[Obj], bytes_: Bytes) -> int:
    """The bytes dead just before q, given those dead just after it."""
    match q:
        case Q.Store(base=b, off=x, width=w):
            k = loc(b, x, w)
            return dead | bytes_.of(k) if _tracked(k, own) else dead
        case Q.Load(base=b, off=x, width=w):
            o, x, w = loc(b, x, w)
            if not inside(x):
                return 0
            if o[0] == "temp":
                return dead & ~bytes_.globals
            return dead & ~bytes_.of((o, x, w))
        case Q.Call():
            return dead & ~bytes_.globals
    return dead


def _dead_out(f: Q.Function, b: int, dead_in: dict[int, int], bytes_: Bytes) -> int:
    """The bytes dead at the end of b: those dead at the start of every successor."""
    t = f.blocks[b].term
    if isinstance(t, Q.Ret):
        return bytes_.slots
    out = bytes_.all
    for s in Q.successors(t):
        out &= dead_in[s]
    return out


def _solve(f: Q.Function, rpo: list[int], loc: Locator, own: set[Obj], bytes_: Bytes) -> dict[int, int]:
    """The bytes dead at the start of each block: the greatest fixpoint,
    the blocks visited in postorder until nothing changes."""
    dead_in = {b: bytes_.all for b in rpo}
    changed = True
    while changed:
        changed = False
        for b in reversed(rpo):
            dead = _dead_out(f, b, dead_in, bytes_)
            for q in reversed(f.blocks[b].body):
                dead = _transfer(q, dead, loc, own, bytes_)
            if dead != dead_in[b]:
                dead_in[b] = dead
                changed = True
    return dead_in
