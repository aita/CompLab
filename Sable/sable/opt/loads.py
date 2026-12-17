"""Redundant loads: value numbering of memory (doc/21-backopt.md §10, H).

Entry points: ``loadvn`` and ``deadslots``. Advanced: -O only. Textbook:
redundant-load elimination by value numbering over the dominator tree
(Briggs, Cooper and Simpson, "Value Numbering", 1997), with a simple
type-free alias analysis (Appel, Modern Compiler Implementation, ch. 17.5).

A load ``%d = load8 [%b + o]`` reads what an earlier load of the same
location read, or what an earlier store wrote there, if nothing between
them may have changed it. ``loadvn`` replaces such a load by a copy of the
earlier value; copy propagation and DCE do the rest.

**Locations.** A base is followed back through copies and additions of a
constant (``%b = %a + 8``) to its *anchor*, so that ``[%b + 0]`` and
``[%a + 8]`` are the same location. An anchor defined by ``addr G.x`` or
by ``frameaddr slot s`` names an *object* (a global, a frame slot); any
other anchor (a parameter, a loaded pointer, a ``var`` argument, an array
element's address with a variable index) is a pointer we know nothing of.

**Aliasing.** Two accesses may overlap unless

* they have the same anchor (or name the same object) and their byte
  ranges ``[o, o + width)`` are disjoint, or
* they name two different objects: two globals, a global and a slot, or
  two slots of the same frame. Their offsets are constants, and a constant
  index is checked at compile time (semant), so each access stays inside
  its object.

A call may write anything (a global, a ``var`` argument, a frame through a
static link), so it forgets every location. A check writes nothing.

**Across blocks.** Blocks are visited in dominator-tree preorder. The
table a block starts with is its immediate dominator X's table at the end
of X, less every location that a store in the *region* may overwrite, or
all of it if the region calls: the region is every block that reaches the
block without passing X again, the block itself included when it does so
through a cycle (a loop that does not contain X). Every path from the end
of X's last execution to here runs through the region, so a value in the
table is the one in memory. A region larger than ``REGION_MAX`` blocks
starts the block with an empty table.

Within a block, a load either finds its location in the table (and
becomes a copy) or enters it; a store forgets what it may overwrite and
enters its own value (an 8-byte store, or a 1-byte store of a constant,
which reads back as the constant's low byte).

**The table** (``_Table``) is indexed by object and offset, so that a store
looks only at what it may overwrite: the entries of its own object within
8 bytes of it, and whole groups of other objects (every pointer anchor;
frames with another base). A block of n stores costs O(n), not O(n^2).
"""

from __future__ import annotations

from collections.abc import Callable
from typing import Literal

from .. import quad as Q
from ..quad import Imm, Op, Operand
from ..ssa.dom import dominators

REGION_MAX = 256            # bounds the cost of the region walk on large routines
OFFSET_MAX = 1 << 31        # an anchor's offset stays well inside 64 bits

# What a location is relative to: ("addr", symbol) a global, ("frame", slot,
# base) a frame slot (base -1: this routine's frame, otherwise the temp holding
# the frame pointer), or ("temp", anchor) a pointer we know nothing about.
type ObjKind = Literal["temp", "addr", "frame"]
type Obj = tuple[Literal["temp"], int] | tuple[Literal["addr"], str] | tuple[Literal["frame"], int, int]
type Loc = tuple[Obj, int, int]       # (object or anchor, offset, width)


def loadvn(f: Q.Function) -> bool:
    """Replace loads of values already known by copies; returns whether any changed."""
    d = dominators(f)
    loc = _locator(f)
    effects = _store_effects(f, d.rpo, loc)
    exit_tables: dict[int, _Table] = {}
    changed = False
    for y in d.preorder():
        table = _Table() if y == d.entry else _entry_table(d.preds, d.idom[y], y, exit_tables, effects)
        changed |= _number_block(f.blocks[y], table, loc)
        exit_tables[y] = table
    return changed


type _Locator = Callable[[int, int, int], Loc]


def _locator(f: Q.Function) -> _Locator:
    """The function that gives the location [base + off] of a width,
    relative to base's anchor (see "Locations" above)."""
    defs: dict[int, Q.Quad] = {}
    for b in f.blocks.values():
        for q in b.body:
            for t in Q.defs(q):
                defs[t] = q

    def loc(base: int, off: int, width: int) -> Loc:
        while True:
            q = defs.get(base)
            if isinstance(q, Q.Copy) and isinstance(q.src, int):
                base = q.src
            elif isinstance(q, Q.Bin) and q.op in (Op.ADD, Op.SUB) and isinstance(q.a, int) \
                    and isinstance(q.b, Imm):
                c = q.b.value if q.op == Op.ADD else -q.b.value
                if not (-OFFSET_MAX < c < OFFSET_MAX and -OFFSET_MAX < off + c < OFFSET_MAX):
                    break
                base, off = q.a, off + c
            else:
                break
        q = defs.get(base)
        obj: Obj
        if isinstance(q, Q.Addr):
            obj = ("addr", q.sym)
        elif isinstance(q, Q.FrameAddr) and q.slot is not None:
            obj = ("frame", q.slot, -1 if q.base is None else q.base)
        else:
            obj = ("temp", base)
        return (obj, off, width)

    return loc


def _store_effects(f: Q.Function, blocks: list[int], loc: _Locator) -> dict[int, list[Loc] | None]:
    """The locations each block's stores write; None if the block calls."""
    effects: dict[int, list[Loc] | None] = {}
    for b in blocks:
        eff: list[Loc] | None = []
        for q in f.blocks[b].body:
            if isinstance(q, Q.Call):
                eff = None
                break
            if isinstance(q, Q.Store):
                assert eff is not None
                eff.append(loc(q.base, q.off, q.width))
        effects[b] = eff
    return effects


def _entry_table(preds: dict[int, list[int]], x: int, y: int, exit_tables: dict[int, _Table],
                 effects: dict[int, list[Loc] | None]) -> _Table:
    """The table block y starts with: its immediate dominator x's at its end,
    less what the region between them may overwrite (see "Across blocks")."""
    region = _region(preds, x, y)
    if region is None:
        return _Table()
    table = exit_tables[x].copy()
    for r in sorted(region):
        eff = effects[r]
        if eff is None:
            return _Table()
        for w in eff:
            table.forget(w)
        if not table.vals:
            break
    return table


def _number_block(blk: Q.Block, table: _Table, loc: _Locator) -> bool:
    """Value-number the loads of one block from ``table``, which it updates;
    returns whether a load became a copy."""
    changed = False
    body: list[Q.Quad] = []
    for q in blk.body:
        if isinstance(q, Q.Load):
            k = loc(q.base, q.off, q.width)
            v = table.vals.get(k)
            if v is not None:
                body.append(Q.Copy(q.dst, v))
                changed = True
                continue
            table.put(k, q.dst)
        elif isinstance(q, Q.Store):
            k = loc(q.base, q.off, q.width)
            table.forget(k)
            if q.width == 8:
                table.put(k, q.src)
            elif isinstance(q.src, Imm):
                table.put(k, Imm(q.src.value & 255))
        elif isinstance(q, Q.Call):
            table.clear()
        body.append(q)
    blk.body = body
    return changed


def deadslots(f: Q.Function) -> bool:
    """Remove the stores to the frame slots of f that are written but never
    read; returns whether any went.

    Once ``loadvn`` has turned the loads of a local record into copies of
    the values stored, the stores are all that is left of it. A slot's
    stores go when every ``FrameAddr`` of it in f has no base and its temp is
    used only as the base of a ``Store`` (never stored, passed, compared or
    copied). No other routine can reach the slot unless f passes its frame
    pointer as a static link (a ``FrameAddr`` of no slot), so a routine that
    does so keeps all its stores. The slot itself stays in the frame: a
    routine nested in f still names it, though never with f's frame."""
    named: dict[int, set[int]] = {}
    for b in f.blocks.values():
        for q in b.body:
            if isinstance(q, Q.FrameAddr):
                if q.slot is None:
                    return False
                if q.base is None:
                    named.setdefault(q.slot, set()).add(q.dst)
    if not named:
        return False
    bad: set[int] = set()              # slots whose address goes somewhere other than a store's base
    owner = {t: sl for sl, ts in named.items() for t in ts}
    for b in f.blocks.values():
        for q in [*b.phis, *b.body, b.term]:
            if isinstance(q, Q.FrameAddr) and q.slot is not None and q.base is None:
                continue
            ok = isinstance(q, Q.Store) and q.src not in owner
            bad.update(owner[t] for t in Q.uses(q) if t in owner and not ok)
            bad.update(owner[t] for t in Q.defs(q) if t in owner)
    dead = {sl for sl in named if sl not in bad and sl in f.slots}
    if not dead:
        return False
    gone = {t for sl in dead for t in named[sl]}
    for b in f.blocks.values():
        b.body = [q for q in b.body if not (isinstance(q, Q.Store) and q.base in gone
                                            or isinstance(q, Q.FrameAddr) and q.dst in gone)]
    return True


def _region(preds: dict[int, list[int]], x: int, y: int) -> set[int] | None:
    """The blocks that reach y without passing x (y itself only through a cycle),
    or None if there are more than REGION_MAX of them."""
    seen: set[int] = set()
    work = [p for p in preds[y] if p != x]
    while work:
        b = work.pop()
        if b in seen:
            continue
        seen.add(b)
        if len(seen) > REGION_MAX:
            return None
        work.extend(p for p in preds[b] if p != x and p not in seen)
    return seen


def _inside(x: int) -> bool:
    """Is the offset small enough for the table's index?"""
    return -OFFSET_MAX < x < OFFSET_MAX


def _group(o: Obj) -> tuple[ObjKind, int]:
    """Objects that a store to another object overwrites all together or not at all:
    every pointer anchor; the globals; the slots of the frames with one base."""
    if o[0] == "temp":
        return ("temp", 0)
    if o[0] == "addr":
        return ("addr", 0)
    assert len(o) == 3
    return ("frame", o[2])


class _Table:
    """The loads' table: location -> the value there, with an index so that
    ``forget`` visits only what it removes, plus at most 15 offsets of the
    store's own object. ``forget(w)`` removes exactly the k with may_alias(k, w)."""

    __slots__ = ("vals", "objs", "groups", "wild")

    def __init__(self) -> None:
        self.vals: dict[Loc, Operand] = {}
        # object -> offset -> the locations there (widths 1 and 8)
        self.objs: dict[Obj, dict[int, set[Loc]]] = {}
        self.groups: dict[tuple[ObjKind, int], set[Obj]] = {}
        self.wild: set[Loc] = set()     # offsets outside ±OFFSET_MAX: alias anything

    def copy(self) -> _Table:
        """An independent copy of the table."""
        t = _Table()
        t.vals = dict(self.vals)
        t.objs = {o: {x: set(ks) for x, ks in offs.items()} for o, offs in self.objs.items()}
        t.groups = {g: set(os) for g, os in self.groups.items()}
        t.wild = set(self.wild)
        return t

    def clear(self) -> None:
        """Forget everything (after a call)."""
        self.vals.clear()
        self.objs.clear()
        self.groups.clear()
        self.wild.clear()

    def put(self, k: Loc, v: Operand) -> None:
        """Location k holds v."""
        if k not in self.vals:
            o, x, _ = k
            if not _inside(x):
                self.wild.add(k)
            else:
                self.objs.setdefault(o, {}).setdefault(x, set()).add(k)
                self.groups.setdefault(_group(o), set()).add(o)
        self.vals[k] = v

    def _drop_obj(self, o: Obj) -> None:
        """Forget every location of object o (the caller updates the groups)."""
        for ks in self.objs.pop(o).values():
            for k in ks:
                del self.vals[k]

    def forget(self, w: Loc) -> None:
        """Forget every location a store to w may overwrite."""
        ow, xw, ww = w
        for k in self.wild:
            del self.vals[k]
        self.wild.clear()
        if not _inside(xw):
            self.vals.clear()
            self.objs.clear()
            self.groups.clear()
            return

        # Other objects: whole groups at a time.
        gw = _group(ow)
        for g in list(self.groups):
            # a pointer anchor may be anything; a slot of another frame may be ours
            if gw[0] == "temp" or g[0] == "temp" or (g[0] == gw[0] == "frame" and g != gw):
                os = self.groups[g]
                for o in [o for o in os if o != ow]:
                    self._drop_obj(o)
                    os.discard(o)
                if not os:
                    del self.groups[g]

        offs = self.objs.get(ow)
        if offs is None:
            return
        # the same object: the bytes [x, x + width) and [xw, xw + ww) overlap; widths are 1 or 8
        for x in range(xw - 7, xw + ww):
            ks = offs.get(x)
            if ks is None:
                continue
            for k in [k for k in ks if x < xw + ww and xw < x + k[2]]:
                ks.discard(k)
                del self.vals[k]
            if not ks:
                del offs[x]
        if not offs:
            del self.objs[ow]
            os = self.groups[gw]
            os.discard(ow)
            if not os:
                del self.groups[gw]


def may_alias(a: Loc, b: Loc) -> bool:
    """May accesses to locations a and b overlap?"""
    (oa, xa, wa), (ob, xb, wb) = a, b
    if not (-OFFSET_MAX < xa < OFFSET_MAX and -OFFSET_MAX < xb < OFFSET_MAX):
        return True                     # an offset as large as a whole address: anything
    if oa == ob:
        return xa < xb + wb and xb < xa + wa
    if oa[0] == "temp" or ob[0] == "temp":
        return True
    if len(oa) == 3 and len(ob) == 3:   # two slots: apart in one frame; two frames may be one
        return oa[2] != ob[2]
    return False                        # two globals, or a global and a slot
