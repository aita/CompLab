"""Register promotion of escaped scalars (doc/19-promote.md).

A variable that a nested routine uses lives in a frame slot of its owner,
and every use of it, in the owner too, is a load or a store. SSA renames
temps only, so such a variable gets none of SCCP, value numbering, LICM or
a register. This pass, run at -O before SSA construction, gives the owner a
temp ``v`` for each such slot and keeps memory in step with it only where
something else could look: around the calls that may touch the slot.

Sable has no procedure values, so the callee of every call is named, and a
slot can be reached only by a ``FrameAddr`` of it — in the owner with no
base, in another routine with a base (a frame pointer found along static
links). All of them are in the module, so the pass sees every access.

A slot ``s`` of ``F`` is *promotable* when (``Promotion.__init__``):

  1. its size is 1 or 8;
  2. every ``FrameAddr`` of ``s`` in the module defines a temp that has no
     other definition in its routine (not a parameter either), and that temp
     is used only as the base of a ``Load`` or ``Store`` at offset 0 whose
     width is the slot's size: never as a stored value, an argument, a
     link, an operand of arithmetic, a copy, a φ argument or a terminator
     operand — the address never goes anywhere;
  3. the ``FrameAddr`` has no base exactly when it is in ``F``.

and, in the owner itself (``Promotion.rewrite``):

  4. on every path from the entry, ``F`` stores to ``s`` before it loads
     ``s`` and before any call that may read ``s``. Frames are not cleared
     (locals are zeroed by explicit stores that lowering writes), so this
     says that what memory held before the first store is never observed;
     lowering always meets it.

What a call may do to a slot is summarised per routine: ``G`` reads
(writes) ``s`` directly when it loads (stores) through a ``FrameAddr`` of
``s`` with a base, and ``may_read(G)``/``may_write(G)`` add what every
routine ``G`` calls may do, to a fixpoint (recursion included). Routines
outside the module (``__rt_*``, other units) touch no slot of this module.
Summaries are by slot, not by activation, so a call that reaches ``F``
again (whose slots are new ones) is treated as touching the old ones: safe.

The rewriting of ``F``, for each promotable slot ``s`` with its temp ``v``:

  * ``v := 0`` at the entry (as for every local that lives in a temp);
  * ``x := load [FrameAddr s]`` becomes ``x := v``;
  * ``store [FrameAddr s] := y`` becomes ``v := y`` — for a one-byte slot
    ``v := y and 255``, the truncation the store did, unless ``y`` is
    known to be in 0..255;
  * before a call that may read *or write* ``s``, ``store [s] := v``: a
    callee that may write may also not write, and the reload after it must
    then find ``v`` in memory; the store is left out where memory already
    holds ``v`` (no ``v :=`` since the last such store, on any path);
  * after a call that may write ``s``, ``v := load [s]`` (DCE removes it
    where ``v`` is not used afterwards);
  * on entry to a loop that calls something that may touch ``s`` and does
    not assign ``s`` itself, ``store [s] := v`` at the end of each block
    outside the loop that jumps into it, if ``s`` is assigned on every path
    there: memory is then up to date in the whole loop and the stores
    before its calls go. Storing ``v`` is always safe (it holds the
    variable's value); this is only about where it pays.

Nothing is needed at the exits: the frame dies. A slot that no other
routine names and that needs no store or load any more leaves the frame.

In a nested routine ``G`` (``Promotion.rewrite_outer``), after the above:

  * every base temp gets a *key*, the link slots followed from ``G``'s
    static link to reach it (``()`` for the link itself, which must have no
    other definition; ``k + (l,)`` for a single-definition ``load8 [A]``
    with ``A := frameaddr B slot l``, ``B`` keyed ``k``, and ``l`` *stable*:
    promotable and stored through a base by no routine, so only its owner's
    running activation writes it, never the suspended one whose frame ``G``
    reads — lowering stores a link slot once, in its owner's entry block);
  * the keyed chains are computed once, at the entry, and the chain loads
    become copies;
  * a promotable slot of another routine whose every ``FrameAddr`` in ``G``
    has a base with one same key (and that is not itself a chain step) gets
    a temp ``v``: a must analysis of "v holds the value" (empty at the
    entry; a load, a store or a reload makes it hold; a call that may write
    the slot ends it) puts ``v := load [s]`` before a use only where ``v``
    does not hold it, and at the end of the blocks outside a loop that jump
    into it when the loop uses or assigns the slot and calls nothing that
    may write it; ``store [s] := v`` goes before a call that may read or
    write the slot, before ``ret`` (if ``G`` assigns it) and at the end of a
    block where ``v`` holds the value but a successor's entry does not, and
    the same "v changed" analysis as above drops the stores not needed.
"""

from __future__ import annotations

from dataclasses import dataclass

from .. import quad as Q
from ..cfg import reachable, remove_unreachable
from ..quad import Imm, Op
from ..ssa.build import ensure_entry_has_no_preds


@dataclass(eq=False, slots=True)
class _Save:
    """``store [s] := v`` (before a call, or on entry to a loop)."""
    slot: int
    needed: bool = True


@dataclass(eq=False, slots=True)
class _Reload:
    """``v := load [s]`` after a call."""
    slot: int


@dataclass(eq=False, slots=True)
class _Fill:
    """``v := load [s]`` where v may not hold the value (in a nested routine)."""
    slot: int
    needed: bool = True


@dataclass(eq=False, slots=True)
class _Kill:
    """After a call that may write ``s``: v no longer holds the value."""
    slot: int


type _Item = Q.Quad | _Save | _Reload | _Fill | _Kill


class Promotion:
    """The module-wide facts, computed once before any routine changes:
    which slots are promotable, and what each routine may do to them."""

    def __init__(self, m: Q.Module) -> None:
        self.funcs = {f.name: f for f in m.functions}
        owner: dict[int, str] = {}
        size: dict[int, int] = {}
        for f in m.functions:
            for s, sl in f.slots.items():
                owner[s] = f.name
                size[s] = sl.size
        bad: set[int] = {s for s in owner if size[s] not in (1, 8)}
        self.foreign: set[int] = set()          # named by a routine other than the owner
        direct_r: dict[str, set[int]] = {}
        direct_w: dict[str, set[int]] = {}
        for f in m.functions:
            ndefs = _count_defs(f)
            addr: dict[int, tuple[int, bool]] = {}      # temp -> (slot, with a base)
            for b in f.blocks.values():
                for q in b.body:
                    if isinstance(q, Q.FrameAddr) and q.slot is not None:
                        s = q.slot
                        if s not in owner or (q.base is None) != (owner[s] == f.name) or ndefs[q.dst] != 1:
                            bad.add(s)
                        addr[q.dst] = (s, q.base is not None)
                        if q.base is not None:
                            self.foreign.add(s)
            rd, wr = direct_r.setdefault(f.name, set()), direct_w.setdefault(f.name, set())

            def access(t: int, off: int, width: int, into: set[int]) -> None:
                """A load or store at [t + off]: a slot accessed other than whole is not promotable."""
                if t in addr:
                    s, based = addr[t]
                    if off != 0 or width != size.get(s):
                        bad.add(s)
                    if based:
                        into.add(s)

            for b in f.blocks.values():
                for q in [*b.phis, *b.body]:
                    if isinstance(q, Q.Load):
                        access(q.base, q.off, q.width, rd)
                    elif isinstance(q, Q.Store):
                        access(q.base, q.off, q.width, wr)
                        if isinstance(q.src, int) and q.src in addr:
                            bad.add(addr[q.src][0])
                    else:
                        for t in Q.uses(q):
                            if t in addr:
                                bad.add(addr[t][0])
                for t in Q.uses(b.term):
                    if t in addr:
                        bad.add(addr[t][0])

        self.promotable = {s for s in owner if s not in bad}
        self.size = size
        self.owner = owner
        # Slots that keep their value while any routine that names them with a
        # base runs: no routine stores to them through a base, and their
        # address goes nowhere. The link slots are such slots (lowering stores
        # one only in its owner's entry block), and a frame pointer loaded from
        # one is the same all through an activation of the loading routine.
        written = set().union(*direct_w.values()) if direct_w else set()
        self.stable = self.promotable - written

        # What each routine may read and write, with what it calls, to a fixpoint.
        self.may_r = {n: rd & self.promotable for n, rd in direct_r.items()}
        self.may_w = {n: wr & self.promotable for n, wr in direct_w.items()}
        changed = True
        while changed:
            changed = False
            for f in m.functions:
                r, w = self.may_r[f.name], self.may_w[f.name]
                for b in f.blocks.values():
                    for q in b.body:
                        if isinstance(q, Q.Call) and q.fn in self.funcs:
                            nr, nw = r | self.may_r[q.fn], w | self.may_w[q.fn]
                            if nr != r or nw != w:
                                r, w = nr, nw
                                changed = True
                self.may_r[f.name], self.may_w[f.name] = r, w

    def touches(self, fn: str) -> tuple[set[int], set[int]]:
        """The promotable slots a call of fn may read, and those it may write."""
        return self.may_r.get(fn, set()), self.may_w.get(fn, set())

    # Rewriting one routine.

    def rewrite(self, f: Q.Function) -> int:
        """Promote the promotable slots of ``f``, its own and its parents'; returns how many."""
        return self.rewrite_own(f) + self.rewrite_outer(f)

    def rewrite_own(self, f: Q.Function) -> int:
        """Promote the promotable slots of ``f``'s own frame; returns how many."""
        cand = sorted(s for s in f.slots if s in self.promotable)
        if not cand:
            return 0
        remove_unreachable(f)
        order = reachable(f)
        preds = {b: [p for p in ps if p in f.blocks] for b, ps in Q.predecessors(f).items()}
        own: dict[int, int] = {}
        for blk in f.blocks.values():
            for q in blk.body:
                if isinstance(q, Q.FrameAddr) and q.slot in cand and q.base is None:
                    own[q.dst] = q.slot

        dropped, out_a = self._assigned_before_read(f, cand, own, order, preds)
        slots = [s for s in cand if s not in dropped]
        if not slots:
            return 0
        promoted = set(slots)
        v = {s: f.new_temp() for s in slots}
        vslot = {t: s for s, t in v.items()}
        addr = {t: s for t, s in own.items() if s in promoted}

        in_range = _in_range(f)

        # Each block as items: loads and stores of the slots become copies,
        # and a call is surrounded by the saves and reloads it may need.
        items: dict[int, list[_Item]] = {}
        writes: dict[int, set[int]] = {}
        for blk in f.blocks.values():
            its: list[_Item] = []
            wr: set[int] = set()
            for q in blk.body:
                if isinstance(q, Q.FrameAddr) and q.dst in addr:
                    continue
                if isinstance(q, Q.Load) and q.base in addr:
                    its.append(Q.Copy(q.dst, v[addr[q.base]]))
                elif isinstance(q, Q.Store) and q.base in addr:
                    s = addr[q.base]
                    wr.add(s)
                    its.append(self._assign(v[s], s, q.src, in_range))
                elif isinstance(q, Q.Call):
                    r, w = self.touches(q.fn)
                    its.extend(_Save(s) for s in slots if s in r or s in w)
                    its.append(q)
                    its.extend(_Reload(s) for s in slots if s in w)
                else:
                    its.append(q)
            items[blk.id], writes[blk.id] = its, wr

        # Stores on entry to the loops that call but do not assign.
        num = {b: i for i, b in enumerate(order)}
        entry_saves: dict[int, set[int]] = {}
        for b in order:
            for h in Q.successors(f.blocks[b].term):
                if num[h] > num[b]:
                    continue
                loop = _loop_blocks(preds, h, b)
                for s in slots:
                    if any(isinstance(it, _Save) and it.slot == s for x in loop for it in items[x]) \
                            and not any(s in writes[x] for x in loop):
                        for p in preds[h]:
                            if p not in loop and s in out_a[p]:
                                entry_saves.setdefault(p, set()).add(s)
        for p, ss in entry_saves.items():
            items[p].extend(_Save(s) for s in sorted(ss))

        _decide_saves(items, order, preds, vslot)

        # The items become quads again: the saves that are needed and the reloads, as memory accesses.
        named: set[int] = set()
        for blk in f.blocks.values():
            body: list[Q.Quad] = []
            for it in items[blk.id]:
                if isinstance(it, _Save):
                    if it.needed:
                        a = f.new_temp()
                        body += [Q.FrameAddr(a, it.slot), Q.Store(a, 0, v[it.slot], _width(self.size[it.slot]))]
                        named.add(it.slot)
                elif isinstance(it, _Reload):
                    a = f.new_temp()
                    body += [Q.FrameAddr(a, it.slot), Q.Load(v[it.slot], a, 0, _width(self.size[it.slot]))]
                    named.add(it.slot)
                elif not isinstance(it, (_Fill, _Kill)):
                    body.append(it)
            blk.body = body

        ensure_entry_has_no_preds(f)
        f.blocks[f.entry].body[:0] = [Q.Copy(v[s], Imm(0)) for s in slots]
        for s in slots:
            if s not in named and s not in self.foreign:
                del f.slots[s]
        return len(slots)

    def _assigned_before_read(self, f: Q.Function, cand: list[int], own: dict[int, int], order: list[int],
                              preds: dict[int, list[int]]) -> tuple[set[int], dict[int, frozenset[int]]]:
        """Which candidate slots are assigned before they are read on every path
        (a must analysis). Returns the slots that are not, which stay in memory,
        and the slots surely assigned at the end of each block."""
        full = frozenset(cand)

        def assign(b: int, state: frozenset[int], drop: set[int] | None) -> frozenset[int]:
            """The slots assigned at the end of b, from those at its start; with
            drop, add to it the slots read before they are assigned."""
            st = set(state)
            for q in f.blocks[b].body:
                if isinstance(q, Q.Store) and q.base in own:
                    st.add(own[q.base])
                elif drop is not None and isinstance(q, Q.Load) and q.base in own:
                    if own[q.base] not in st:
                        drop.add(own[q.base])
                elif drop is not None and isinstance(q, Q.Call):
                    drop |= (self.touches(q.fn)[0] & full) - st
            return frozenset(st)

        out_a: dict[int, frozenset[int]] = {b: full for b in order}
        in_a: dict[int, frozenset[int]] = {}
        changed = True
        while changed:
            changed = False
            for b in order:
                sa: frozenset[int] = frozenset() if b == f.entry else full
                for p in preds[b]:
                    sa &= out_a[p]
                in_a[b] = sa
                new = assign(b, sa, None)
                if new != out_a[b]:
                    out_a[b], changed = new, True

        dropped: set[int] = set()
        for b in order:
            assign(b, in_a[b], dropped)
        return dropped, out_a

    def _assign(self, v: int, s: int, src: Q.Operand, in_range: dict[int, bool]) -> Q.Quad:
        """``v := src`` for ``store [s] := src``: a one-byte slot truncates."""
        if self.size[s] == 1 and isinstance(src, Imm):
            return Q.Copy(v, Imm(src.value & 255))
        if self.size[s] == 1 and not (isinstance(src, int) and in_range.get(src, False)):
            return Q.Bin(v, Op.AND, src, Imm(255))
        return Q.Copy(v, src)

    def rewrite_outer(self, f: Q.Function) -> int:
        """Promote, in a nested routine ``f``, the promotable slots of the
        routines around it that ``f`` names through its static link, and
        compute the static-link chains once, at the entry; returns how many
        slots."""
        if f.link is None:
            return 0
        ndefs = _count_defs(f)
        if ndefs[f.link] != 1:
            return 0

        key = self._frame_keys(f, f.link, ndefs)
        chains = {t: k for t, k in key.items() if k}
        steps = {s for k in chains.values() for s in k}
        where: dict[int, tuple[int, ...]] = {}
        mixed: set[int] = set()
        for b in f.blocks.values():
            for q in b.body:
                if isinstance(q, Q.FrameAddr) and q.base is not None and q.slot is not None \
                        and q.slot in self.promotable and self.owner[q.slot] != f.name:
                    k = key.get(q.base)
                    if k is None or where.setdefault(q.slot, k) != k:
                        mixed.add(q.slot)
        slots = sorted(s for s in where if s not in mixed and s not in steps)
        if not slots and not chains:
            return 0

        remove_unreachable(f)
        ensure_entry_has_no_preds(f)
        order = reachable(f)
        preds = {b: [p for p in ps if p in f.blocks] for b, ps in Q.predecessors(f).items()}
        promoted = set(slots)
        v = {s: f.new_temp() for s in slots}
        vslot = {t: s for s, t in v.items()}
        # The chains, once, at the entry.
        need = {k[:i] for k in [*chains.values(), *(where[s] for s in slots)] for i in range(1, len(k) + 1)}
        frame: dict[tuple[int, ...], int] = {(): f.link}
        hoist: list[Q.Quad] = []
        for k in sorted(need, key=lambda k: (len(k), k)):
            a, h = f.new_temp(), f.new_temp()
            hoist += [Q.FrameAddr(a, k[-1], frame[k[:-1]]), Q.Load(h, a, 0, 8)]
            frame[k] = h
        base = {s: frame[where[s]] for s in slots}
        addr: dict[int, int] = {}
        for b in f.blocks.values():
            for q in b.body:
                if isinstance(q, Q.FrameAddr) and q.base is not None and q.slot in promoted:
                    addr[q.dst] = q.slot
        in_range = _in_range(f)

        # Each block as items: accesses become copies, with fills before reads,
        # and saves and kills around the calls.
        items: dict[int, list[_Item]] = {}
        written: set[int] = set()
        for blk in f.blocks.values():
            its: list[_Item] = []
            for q in blk.body:
                if isinstance(q, Q.FrameAddr) and q.dst in addr:
                    continue
                if isinstance(q, Q.Load) and q.base in addr:
                    s = addr[q.base]
                    its += [_Fill(s), Q.Copy(q.dst, v[s])]
                elif isinstance(q, Q.Store) and q.base in addr:
                    s = addr[q.base]
                    written.add(s)
                    its.append(self._assign(v[s], s, q.src, in_range))
                elif isinstance(q, Q.Load) and q.dst in chains:
                    its.append(Q.Copy(q.dst, frame[chains[q.dst]]))
                elif isinstance(q, Q.Call):
                    r, w = self.touches(q.fn)
                    its.extend(_Save(s) for s in slots if s in r or s in w)
                    its.append(q)
                    its.extend(_Kill(s) for s in slots if s in w)
                else:
                    its.append(q)
            items[blk.id] = its
        for blk in f.blocks.values():
            if isinstance(blk.term, Q.Ret):
                items[blk.id].extend(_Save(s) for s in slots if s in written)

        # Loads on entry to the loops that use or assign a slot and call nothing that may write it.
        num = {b: i for i, b in enumerate(order)}
        entry_fills: dict[int, set[int]] = {}
        for b in order:
            for h in Q.successors(f.blocks[b].term):
                if num[h] > num[b]:
                    continue
                loop = _loop_blocks(preds, h, b)
                for s in slots:
                    if any(isinstance(it, _Fill) and it.slot == s
                           or not isinstance(it, (_Save, _Reload, _Fill, _Kill)) and v[s] in Q.defs(it)
                           for x in loop for it in items[x]) \
                            and not any(isinstance(it, _Kill) and it.slot == s for x in loop for it in items[x]):
                        for p in preds[h]:
                            if p not in loop:
                                entry_fills.setdefault(p, set()).add(s)
        for p, ss in entry_fills.items():
            items[p].extend(_Fill(s) for s in sorted(ss))

        # Where v holds the variable's value (a must analysis): a load is needed only where it does not.
        full = frozenset(slots)

        def valid(b: int, state: frozenset[int], decide: bool) -> frozenset[int]:
            """The slots whose v holds the value at the end of b; with decide,
            mark each fill needed or not."""
            st = set(state)
            for it in items[b]:
                if isinstance(it, _Fill):
                    if decide:
                        it.needed = it.slot not in st
                    st.add(it.slot)
                elif isinstance(it, _Kill):
                    st.discard(it.slot)
                elif isinstance(it, (_Save, _Reload)):
                    pass
                else:
                    for t in Q.defs(it):
                        if t in vslot:
                            st.add(vslot[t])
            return frozenset(st)

        out_v: dict[int, frozenset[int]] = {b: full for b in order}
        in_v: dict[int, frozenset[int]] = {}
        changed = True
        while changed:
            changed = False
            for b in order:
                sv: frozenset[int] = frozenset() if b == f.entry else full
                for p in preds[b]:
                    sv &= out_v[p]
                in_v[b] = sv
                new = valid(b, sv, False)
                if new != out_v[b]:
                    out_v[b], changed = new, True
        for b in order:
            valid(b, in_v[b], True)
        # Where v stops holding the value along an edge, memory must hold it.
        for b in order:
            lost: set[int] = set()
            for h in Q.successors(f.blocks[b].term):
                lost |= out_v[b] - in_v[h]
            items[b].extend(_Save(s) for s in sorted(lost))

        _decide_saves(items, order, preds, vslot)

        # The items become quads again.
        for blk in f.blocks.values():
            body: list[Q.Quad] = []
            for it in items[blk.id]:
                if isinstance(it, _Save):
                    if it.needed:
                        a = f.new_temp()
                        body += [Q.FrameAddr(a, it.slot, base[it.slot]),
                                 Q.Store(a, 0, v[it.slot], _width(self.size[it.slot]))]
                elif isinstance(it, _Fill):
                    if it.needed:
                        a = f.new_temp()
                        body += [Q.FrameAddr(a, it.slot, base[it.slot]),
                                 Q.Load(v[it.slot], a, 0, _width(self.size[it.slot]))]
                elif isinstance(it, (_Kill, _Reload)):
                    pass
                else:
                    body.append(it)
            blk.body = body
        f.blocks[f.entry].body[:0] = hoist
        return len(slots)

    def _frame_keys(self, f: Q.Function, link: int, ndefs: dict[int, int]) -> dict[int, tuple[int, ...]]:
        """The frame each base temp of f holds, as the link slots followed from
        f's static link to reach it (the link itself: ())."""
        fa: dict[int, Q.FrameAddr] = {}
        bases: set[int] = set()
        for b in f.blocks.values():
            for q in b.body:
                if isinstance(q, Q.FrameAddr) and q.base is not None:
                    bases.add(q.base)
                    if ndefs[q.dst] == 1:
                        fa[q.dst] = q
                elif isinstance(q, Q.Call) and isinstance(q.link, int):
                    bases.add(q.link)

        key: dict[int, tuple[int, ...]] = {link: ()}
        changed = True
        while changed:
            changed = False
            for b in f.blocks.values():
                for q in b.body:
                    if isinstance(q, Q.Load) and q.dst in bases and q.dst not in key and ndefs[q.dst] == 1 \
                            and q.base in fa and q.off == 0 and q.width == 8:
                        a = fa[q.base]
                        if a.slot in self.stable and a.base in key:
                            key[q.dst] = (*key[a.base], a.slot)
                            changed = True
        return key


def _count_defs(f: Q.Function) -> dict[int, int]:
    """How many times each temp of f is defined (a parameter or the link once)."""
    ndefs: dict[int, int] = {}
    for t in [*f.params, *([f.link] if f.link is not None else [])]:
        ndefs[t] = ndefs.get(t, 0) + 1
    for b in f.blocks.values():
        for q in [*b.phis, *b.body]:
            for t in Q.defs(q):
                ndefs[t] = ndefs.get(t, 0) + 1
    return ndefs


def _loop_blocks(preds: dict[int, list[int]], h: int, b: int) -> set[int]:
    """The blocks of the loop that the back edge b -> h closes."""
    loop = {h, b}
    stack = [b] if b != h else []
    while stack:
        x = stack.pop()
        for p in preds[x]:
            if p not in loop:
                loop.add(p)
                stack.append(p)
    return loop


def _decide_saves(items: dict[int, list[_Item]], order: list[int], preds: dict[int, list[int]],
                  vslot: dict[int, int]) -> None:
    """Where memory already holds v, a save is not needed (a may analysis of "v changed")."""
    def dirty(b: int, state: frozenset[int], decide: bool) -> frozenset[int]:
        """The slots whose v may have changed since memory last held it, at the end of b."""
        st = set(state)
        for it in items[b]:
            if isinstance(it, _Save):
                if decide:
                    it.needed = it.slot in st
                st.discard(it.slot)
            elif isinstance(it, (_Reload, _Fill, _Kill)):
                pass
            else:
                for t in Q.defs(it):
                    if t in vslot:
                        st.add(vslot[t])
        return frozenset(st)

    out_d: dict[int, frozenset[int]] = {b: frozenset() for b in order}
    in_d: dict[int, frozenset[int]] = {}
    changed = True
    while changed:
        changed = False
        for b in order:
            sd: frozenset[int] = frozenset()
            for p in preds[b]:
                sd |= out_d[p]
            in_d[b] = sd
            new = dirty(b, sd, False)
            if new != out_d[b]:
                out_d[b], changed = new, True
    for b in order:
        dirty(b, in_d[b], True)


def _in_range(f: Q.Function) -> dict[int, bool]:
    """Temps whose every definition leaves a value in 0..255."""
    def byte(q: Q.Quad) -> bool:
        match q:
            case Q.Load(width=1):
                return True
            case Q.Bin(op=op) if op in Q.RELS:
                return True
            case Q.Bin(op=Op.AND, a=a, b=bb):
                return any(isinstance(x, Imm) and 0 <= x.value <= 255 for x in (a, bb))
            case Q.Copy(src=Imm(value=x)):
                return 0 <= x <= 255
        return False
    in_range: dict[int, bool] = {}
    for t in [*f.params, *([f.link] if f.link is not None else [])]:
        in_range[t] = False
    for b in f.blocks.values():
        for q in b.body:
            for t in Q.defs(q):
                in_range[t] = in_range.get(t, True) and byte(q)
    return in_range


def _width(size: int) -> Q.Width:
    """The width of an access to a slot of this size."""
    return 1 if size == 1 else 8


def promote(m: Q.Module) -> dict[str, int]:
    """The whole pass on a module: the number of slots promoted in each routine."""
    p = Promotion(m)
    return {f.name: p.rewrite(f) for f in m.functions}
