"""Redundant loads: value numbering of memory (doc/21-backopt.md §10, H).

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
"""

from __future__ import annotations

from .. import quad as Q
from ..quad import Imm, Op, Operand
from ..ssa.dom import dominators

REGION_MAX = 256
OFFSET_MAX = 1 << 31        # an anchor's offset stays well inside 64 bits

type Obj = tuple[str, int] | tuple[str, str] | tuple[str, int, int]
type Loc = tuple[Obj, int, int]       # (object or anchor, offset, width)


def loadvn(f: Q.Function) -> bool:
    d = dominators(f)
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

    # effects[b]: the locations b's stores write; None if b calls
    effects: dict[int, list[Loc] | None] = {}
    for b in d.rpo:
        eff: list[Loc] | None = []
        for q in f.blocks[b].body:
            if isinstance(q, Q.Call):
                eff = None
                break
            if isinstance(q, Q.Store):
                assert eff is not None
                eff.append(loc(q.base, q.off, q.width))
        effects[b] = eff

    exit_tables: dict[int, dict[Loc, Operand]] = {}
    changed = False
    for y in d.preorder():
        table: dict[Loc, Operand] = {}
        if y != d.entry:
            x = d.idom[y]
            region = _region(d.preds, x, y)
            if region is not None:
                table = dict(exit_tables[x])
                for r in sorted(region):
                    eff = effects[r]
                    if eff is None:
                        table = {}
                        break
                    for w in eff:
                        _forget(table, w)
                    if not table:
                        break
        blk = f.blocks[y]
        body: list[Q.Quad] = []
        for q in blk.body:
            if isinstance(q, Q.Load):
                k = loc(q.base, q.off, q.width)
                if k in table:
                    body.append(Q.Copy(q.dst, table[k]))
                    changed = True
                    continue
                table[k] = q.dst
            elif isinstance(q, Q.Store):
                k = loc(q.base, q.off, q.width)
                _forget(table, k)
                if q.width == 8:
                    table[k] = q.src
                elif isinstance(q.src, Imm):
                    table[k] = Imm(q.src.value & 255)
            elif isinstance(q, Q.Call):
                table = {}
            body.append(q)
        blk.body = body
        exit_tables[y] = table
    return changed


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


def _forget(table: dict[Loc, Operand], w: Loc) -> None:
    for k in [k for k in table if may_alias(k, w)]:
        del table[k]


def may_alias(a: Loc, b: Loc) -> bool:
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
