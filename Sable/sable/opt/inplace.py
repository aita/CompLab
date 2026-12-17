"""Strings and sets in memory updated in place (doc/21-backopt.md §6, F).

Entry point: ``inplace_module(m)``. Advanced: -O only, run before SSA, on
the shapes of code that ``lower.py`` writes. Textbook relatives: peephole
rewriting of whole statements and copy elimination ("update in place").

Lowering builds every string or large-set value in a frame temporary and
copies it to its destination: ``s := s + c`` concatenates ``s`` and a
one-character string into a 256-byte slot (``__rt_str_concat``) and copies
that back (``__rt_str_assign``); ``S := S + [x]`` zeroes a 32-byte set,
adds ``x`` (``__rt_set_range``), unites it with ``S`` into another and
copies that to ``S`` (``__rt_memcpy``). At -O, before tail recursion and
inlining, this pass rewrites those shapes within a block, where the
temporaries are private (their slot is named by one ``FrameAddr`` in the
module, and its temp is used only by the shape):

  * **append** ``str_concat(R, A, D); str_assign(B, max, R)`` with ``D`` the
    one-character string ``c`` and ``A``, ``B`` the same place: if the
    length ``n`` at ``B`` is below ``max`` (the branch's else side, which
    the block order puts next), ``c`` goes to ``B[n+1]`` and the
    length becomes ``n+1``; otherwise the length becomes ``max`` (what the
    two calls leave: the first ``max`` characters);
  * **direct** ``OP(R, a, b); memcpy(B, R, 32)`` (``OP`` a union, an
    intersection or a difference): ``OP`` writes ``B`` itself. The run-time
    routines read the words of ``a`` and ``b`` before they write that word
    of the result, so ``B`` may be ``a`` or ``b``; two different sets never
    overlap otherwise;
  * **build** ``memzero(R, 32); set_range(R, …)…; memcpy(B, R, 32)``: the
    constructor is built in ``B``, zeroed with four 8-byte stores (a set is
    8-byte aligned);
  * **add** ``memzero(T, 32); set_range(T, …)…; OP(D, A, T)`` with ``A`` and
    ``D`` the same place: a union adds the elements to ``A`` itself; a
    difference of single elements clears their bits;
  * a single element ``set_range(X, x, x)`` sets one bit, ``set_in(x, S)``
    reads one, and ``memzero`` of an 8-byte-aligned slot of at most 32
    bytes is that many 8-byte stores.

Moving a write of the destination earlier is allowed only past quads that
cannot see it: no call, no store, and no load that may read the destination.
The order of everything else is kept. Slots no ``FrameAddr`` names any more
are then dropped from their routine.

The pass reads each block once, from the front: after a rewrite it goes on
at the first quad the rewrite changed (none before it can match now), and
after an append in the block made by the split. The numbers of uses and of
definitions of every temp of the routine, which most tests ask for, are
counted once per routine and kept up to date by the rewrites, and a search
for the earlier uses of a temp stops once all of them are found; so the
pass takes time about linear in the size of the routine.
"""

from __future__ import annotations

from collections import Counter, deque
from enum import Enum, auto

from .. import quad as Q
from ..quad import Imm, Op
from ..types import SET_SIZE, STRING_BUFFER_SIZE

SETOPS = ("__rt_set_union", "__rt_set_inter", "__rt_set_diff")

# The temporaries lowering makes: their slot names and sizes (FnLower.temp_slot).
CONCAT_SLOT = ("concat", STRING_BUFFER_SIZE)
CHAR_SLOT = ("char", 2)                   # a Char made a one-character string
SET_SLOT = ("set", SET_SIZE)


class PlaceKind(Enum):
    """Where an address points: at a global symbol or at a frame slot."""
    ADDR = auto()
    SLOT = auto()


# An address known in a block: its kind and the symbol or slot.
type Place = tuple[PlaceKind, object]


class _Pass:
    """The rewrites of one routine, with use and definition counts kept up to date."""

    def __init__(self, m: Q.Module, f: Q.Function, refs: dict[int, int]) -> None:
        self.m, self.f, self.refs = m, f, refs
        self.aligned = {d.label for d in m.data if d.align >= 8}
        self.count = 0
        self.resume = 0         # where the scan of a block goes on after a rewrite
        self.nuses: Counter[int] = Counter()    # occurrences as an operand
        self.ndefs: Counter[int] = Counter()    # quads of the bodies that define it
        for b in f.blocks.values():
            self.add_counts(*b.phis)
            self.add_counts(*b.body, b.term)

    # Questions about a block, and small pieces of code.

    def tmp(self) -> int:
        """A new temp."""
        return self.f.new_temp()

    def add_counts(self, *qs: Q.Quad | Q.Term, by: int = 1) -> None:
        """Count the uses and definitions of quads added to the routine."""
        for q in qs:
            for u in Q.uses(q):
                self.nuses[u] += by
            if not isinstance(q, Q.Phi):
                for d in Q.defs(q):
                    self.ndefs[d] += by

    def drop_counts(self, *qs: Q.Quad | Q.Term) -> None:
        """Uncount the uses and definitions of quads removed from the routine."""
        self.add_counts(*qs, by=-1)

    def uses(self, t: int) -> int:
        """How many times t is used in the routine."""
        return self.nuses[t]

    def sites_before(self, body: list[Q.Quad], t: int, j: int) -> list[int]:
        """The indices of the quads before ``body[j]`` that use ``t``, in order;
        the search stops once every use of ``t`` in the routine is found."""
        left = self.nuses[t] - Q.uses(body[j]).count(t)
        out: list[int] = []
        i = j - 1
        while i >= 0 and left > 0:
            n = Q.uses(body[i]).count(t)
            if n:
                out.append(i)
                left -= n
            i -= 1
        out.reverse()
        return out

    @staticmethod
    def def_before(body: list[Q.Quad], t: int, i: int) -> tuple[int, Q.Quad] | None:
        """The last quad before body[i] that defines t, with its index; None if none in the block."""
        for k in range(i - 1, -1, -1):
            if t in Q.defs(body[k]):
                return k, body[k]
        return None

    @staticmethod
    def defined_in(body: list[Q.Quad], t: int, i: int, j: int) -> bool:
        """Does a quad in body[i:j] define t?"""
        return any(t in Q.defs(q) for q in body[i:j])

    def place(self, body: list[Q.Quad], t: int, i: int) -> Place | None:
        """What address temp ``t`` holds at ``body[i]``, if it was made in this block."""
        d = self.def_before(body, t, i)
        if d is None:
            return None
        q = d[1]
        if isinstance(q, Q.Addr):
            return (PlaceKind.ADDR, q.sym)
        if isinstance(q, Q.FrameAddr) and q.base is None and q.slot is not None:
            return (PlaceKind.SLOT, q.slot)
        return None

    def same_place(self, body: list[Q.Quad], a: Q.Operand, i: int, b: Q.Operand, j: int) -> bool:
        """Whether ``a`` at ``body[i]`` and ``b`` at ``body[j]`` (i <= j) hold the same address."""
        if not isinstance(a, int) or not isinstance(b, int):
            return False
        if a == b and not self.defined_in(body, a, i, j):
            return True
        pa, pb = self.place(body, a, i), self.place(body, b, j)
        return pa is not None and pa == pb

    def private(self, body: list[Q.Quad], t: Q.Operand, i: int, name: str, size: int) -> int | None:
        """The slot of a lowering temporary ``t`` (used at ``body[i]``): its own
        ``FrameAddr`` in this block, of a slot ``name`` of ``size`` bytes that
        nothing else names."""
        if not isinstance(t, int) or self.ndefs[t] != 1:
            return None
        d = self.def_before(body, t, i)
        if d is None or not isinstance(d[1], Q.FrameAddr):
            return None
        q = d[1]
        if q.base is not None or q.slot is None or self.refs.get(q.slot, 0) != 1:
            return None
        s = self.f.slots.get(q.slot)
        if s is None or s.name != name or s.size != size:
            return None
        return q.slot

    def available(self, body: list[Q.Quad], t: Q.Operand, i: int, j: int) -> Q.Operand | Q.Quad | None:
        """How to have ``t``'s value at ``body[j]`` at ``body[i]`` (i <= j): ``t``
        itself if nothing in between defines it, or its definition (an ``Addr``,
        or a ``FrameAddr`` of this frame) to copy to a fresh temp before
        ``body[i]`` (``materialise``); None if neither."""
        if not isinstance(t, int) or not self.defined_in(body, t, i, j):
            return t
        d = self.def_before(body, t, j)
        assert d is not None
        q = d[1]
        if isinstance(q, Q.Addr) or (isinstance(q, Q.FrameAddr) and q.base is None):
            return q
        return None

    def materialise(self, how: Q.Operand | Q.Quad) -> tuple[list[Q.Quad], int]:
        """The quads that make a value ``available`` found, and the temp that holds it."""
        if isinstance(how, int):
            return [], how
        n = self.tmp()
        if isinstance(how, Q.Addr):
            return [Q.Addr(n, how.sym)], n
        assert isinstance(how, Q.FrameAddr)
        return [Q.FrameAddr(n, how.slot)], n

    def quiet(self, body: list[Q.Quad], i: int, j: int, dest: Place | None,
              allow: Q.Operand | None = None) -> bool:
        """Whether ``body[i:j]`` neither writes memory nor may read the place
        ``dest`` (None: unknown, so no load at all); calls of ``set_range`` on
        ``allow`` are let through."""
        for k in range(i, j):
            q = body[k]
            if isinstance(q, Q.Call):
                if q.fn == "__rt_set_range" and allow is not None and q.args[0] == allow:
                    continue
                return False
            if isinstance(q, Q.Store):
                return False
            if isinstance(q, Q.Load):
                p = self.place(body, q.base, k)
                if dest is None or p is None or p == dest:
                    return False
        return True

    def byte(self, body: list[Q.Quad], x: Q.Operand, i: int) -> bool:
        """Whether ``x`` at ``body[i]`` is surely in 0..255: a constant, a byte
        loaded in this block, or ``y and c`` with ``c`` in 0..255."""
        if isinstance(x, Imm):
            return 0 <= x.value <= 255
        d = self.def_before(body, x, i)
        if d is None:
            return False
        q = d[1]
        if isinstance(q, Q.Load):
            return q.width == 1
        return (isinstance(q, Q.Bin) and q.op is Op.AND and isinstance(q.b, Imm)
                and 0 <= q.b.value <= 255)

    def bit(self, s: Q.Operand, x: Q.Operand, byte: bool) -> tuple[list[Q.Quad], int, int, int, Q.Operand]:
        """Quads for the byte of element ``x`` of the set at ``s``: (quads,
        address, byte, x and 7, x <u 256). With ``byte``, ``x`` is known to be in
        0..255 and the test and the mask of the index are left out."""
        assert isinstance(s, int)
        if byte:
            hi, p, b, lo = (self.tmp() for _ in range(4))
            return ([Q.Bin(hi, Op.SHR, x, Imm(3)), Q.Bin(p, Op.ADD, s, hi), Q.Load(b, p, 0, 1),
                     Q.Bin(lo, Op.AND, x, Imm(7))], p, b, lo, Imm(1))
        inr, hi, idx, p, b, lo = (self.tmp() for _ in range(6))
        qs: list[Q.Quad] = [
            Q.Bin(inr, Op.LTU, x, Imm(256)),
            Q.Bin(hi, Op.SHR, x, Imm(3)),
            Q.Bin(idx, Op.AND, hi, Imm(31)),
            Q.Bin(p, Op.ADD, s, idx),
            Q.Load(b, p, 0, 1),
            Q.Bin(lo, Op.AND, x, Imm(7)),
        ]
        return qs, p, b, lo, inr

    def set_bit(self, s: Q.Operand, x: Q.Operand, on: bool, byte: bool) -> list[Q.Quad]:
        """Quads that set (on) or clear element x of the set at s."""
        qs, p, b, lo, inr = self.bit(s, x, byte)
        m, nb = self.tmp(), self.tmp()
        qs.append(Q.Bin(m, Op.SHL, inr, lo))      # 0 when x is outside 0..255
        if on:
            qs.append(Q.Bin(nb, Op.OR, b, m))
        else:
            nm = self.tmp()
            qs += [Q.Bin(nm, Op.XOR, m, Imm(-1)), Q.Bin(nb, Op.AND, b, nm)]
        qs.append(Q.Store(p, 0, nb, 1))
        return qs

    def known_aligned(self, body: list[Q.Quad], t: Q.Operand, i: int) -> bool:
        """Is the address t at body[i] known to be 8-byte aligned?"""
        if not isinstance(t, int):
            return False
        p = self.place(body, t, i)
        if p is None:
            return False
        kind, what = p
        if kind is PlaceKind.ADDR:
            return what in self.aligned
        assert isinstance(what, int)
        s = self.f.slots.get(what)
        return s is not None and s.align >= 8

    # The rewrites.

    # The driver of one block.

    def block(self, blk: Q.Block) -> Q.Block | None:
        """The rewrites of ``blk``: first the whole statements (``shape``), then
        the single calls (``local``). Returns the block made by a split, to go
        on with, or None when the block is done."""
        j = 0
        while j < len(blk.body):
            q = blk.body[j]
            if isinstance(q, Q.Call):
                r = self.shape(blk, j, q)
                if r is not None:
                    self.count += 1
                    if r is not blk:
                        return r
                    j = self.resume
                    continue
            j += 1

        j = 0
        while j < len(blk.body):
            q = blk.body[j]
            if isinstance(q, Q.Call):
                n = self.local(blk.body, j, q)
                if n is not None:
                    self.count += 1
                    j += n
                    continue
            j += 1
        return None

    def shape(self, blk: Q.Block, j: int, q: Q.Call) -> Q.Block | None:
        """The rewrites of whole statements, tried first: ``blk``, with
        ``resume`` set to the first quad changed, or the block after a split."""
        body = blk.body
        if q.fn == "__rt_str_assign":
            return self.append(blk, j, q)
        if q.fn == "__rt_memcpy" and q.args[2] == Imm(SET_SIZE):
            if self.direct(body, j, q) or self.build(body, j, q):
                return blk
            return None
        if q.fn in ("__rt_set_union", "__rt_set_diff") and self.add(body, j, q):
            return blk
        return None

    def replace(self, body: list[Q.Quad], j: int, qs: list[Q.Quad]) -> int:
        """Replace body[j] by qs; returns how many quads they are."""
        self.drop_counts(body[j])
        self.add_counts(*qs)
        body[j:j + 1] = qs
        return len(qs)

    def local(self, body: list[Q.Quad], j: int, q: Q.Call) -> int | None:
        """One run-time call replaced by quads in place; returns their number."""
        fn, args = q.fn, q.args
        if fn == "__rt_set_range" and isinstance(args[0], int) and args[1] == args[2]:
            return self.replace(body, j, self.set_bit(args[0], args[1], True, self.byte(body, args[1], j)))
        if fn == "__rt_set_in" and q.dst is not None and isinstance(args[1], int):
            qs, _, b, lo, inr = self.bit(args[1], args[0], self.byte(body, args[0], j))
            v = self.tmp()
            # (byte shr (x and 7)) and (x <u 256)
            return self.replace(body, j, qs + [Q.Bin(v, Op.SHR, b, lo), Q.Bin(q.dst, Op.AND, v, inr)])
        if fn == "__rt_memzero" and isinstance(args[1], Imm):
            n = args[1].value
            if 0 < n <= SET_SIZE and n % 8 == 0 and self.known_aligned(body, args[0], j):
                assert isinstance(args[0], int)
                return self.replace(body, j, [Q.Store(args[0], o, Imm(0), 8) for o in range(0, n, 8)])
        return None

    # The whole statements.

    def append(self, blk: Q.Block, j: int, q: Q.Call) -> Q.Block | None:
        """The append shape, ending at the str_assign q = body[j]; returns the block after the split."""
        body = blk.body
        dst, mx, r = q.args
        if not isinstance(mx, Imm) or not isinstance(dst, int):
            return None
        if self.private(body, r, j, *CONCAT_SLOT) is None or self.uses(r) != 2:  # type: ignore[arg-type]
            return None
        k = next((i for i in range(j - 1, -1, -1) if isinstance(body[i], Q.Call)), None)
        if k is None:
            return None
        cat = body[k]
        assert isinstance(cat, Q.Call)
        if cat.fn != "__rt_str_concat" or cat.args[0] != r:
            return None
        _, a, d = cat.args
        if self.private(body, d, k, *CHAR_SLOT) is None or self.uses(d) != 3:  # type: ignore[arg-type]
            return None
        assert isinstance(d, int)
        stores = [i for i in self.sites_before(body, d, k)
                  if isinstance(body[i], Q.Store) and body[i].base == d]  # type: ignore[union-attr]
        if len(stores) != 2:
            return None
        s0, s1 = (body[i] for i in stores)
        assert isinstance(s0, Q.Store) and isinstance(s1, Q.Store)
        if (s0.off, s0.src, s1.off) != (0, Imm(1), 1):
            return None
        c = s1.src
        if isinstance(c, int) and self.defined_in(body, c, stores[1], j):
            return None
        if not self.same_place(body, a, k, dst, j) or not self.quiet(body, k + 1, j, None):
            return None

        # The block is split: n := length; if n >= max then full else app; both go on to after.
        f = self.f
        app, full, after = f.new_block(), f.new_block(), f.new_block()
        after.body, after.term = body[j + 1:], blk.term
        n, p, n1 = self.tmp(), self.tmp(), self.tmp()
        gone = (k, *stores)
        self.drop_counts(*(body[i] for i in gone), q)
        keep = [x for i, x in enumerate(body[:j]) if i not in gone]
        blk.body = keep + [Q.Load(n, dst, 0, 1)]
        blk.term = Q.Branch(Op.GEU, n, mx, full.id, app.id)     # the usual case falls through
        app.body = [Q.Bin(p, Op.ADD, dst, n), Q.Store(p, 1, c, 1), Q.Bin(n1, Op.ADD, n, Imm(1)),
                    Q.Store(dst, 0, n1, 1)]
        app.term = Q.Jump(after.id)
        full.body = [Q.Store(dst, 0, mx, 1)]
        full.term = Q.Jump(after.id)
        self.add_counts(blk.body[-1], blk.term, *app.body, app.term, *full.body, full.term)
        return after

    def direct(self, body: list[Q.Quad], j: int, q: Q.Call) -> bool:
        """The direct shape, ending at the memcpy q = body[j]."""
        dst, r, _ = q.args
        if not isinstance(r, int) or self.private(body, r, j, *SET_SLOT) is None or self.uses(r) != 2:
            return False
        before = self.sites_before(body, r, j)
        if not before:
            return False
        k = before[-1]
        op = body[k]
        if not (isinstance(op, Q.Call) and op.fn in SETOPS and op.args[0] == r):
            return False
        if not self.quiet(body, k + 1, j, None):
            return False
        how = self.available(body, dst, k, j)
        if how is None or isinstance(how, Q.Imm):
            return False

        pend, b = self.materialise(how)
        self.drop_counts(op, q)
        op.args = [b, op.args[1], op.args[2]]
        self.add_counts(op, *pend)
        del body[j]
        body[k:k] = pend
        self.resume = k
        return True

    def build(self, body: list[Q.Quad], j: int, q: Q.Call) -> bool:
        """The build shape, ending at the memcpy q = body[j]."""
        dst, r, _ = q.args
        if not isinstance(r, int) or self.private(body, r, j, *SET_SLOT) is None:
            return False
        sites = self.sites_before(body, r, j)
        if not sites or 1 + len(sites) != self.uses(r):
            return False
        i0 = sites[0]
        z = body[i0]
        if not (isinstance(z, Q.Call) and z.fn == "__rt_memzero" and z.args == [r, Imm(SET_SIZE)]):
            return False
        for i in sites[1:]:
            x = body[i]
            if not (isinstance(x, Q.Call) and x.fn == "__rt_set_range" and x.args[0] == r
                    and r not in x.args[1:]):
                return False
        how = self.available(body, dst, i0, j)
        if how is None or isinstance(how, Q.Imm) or not isinstance(dst, int):
            return False
        if not self.quiet(body, i0 + 1, j, self.place(body, dst, j), allow=r):
            return False

        pend, b = self.materialise(how)
        for i in sites[1:]:
            x = body[i]
            assert isinstance(x, Q.Call)
            self.drop_counts(x)
            x.args = [b, *x.args[1:]]
            self.add_counts(x)
        self.drop_counts(q)
        del body[j]
        self.replace(body, i0, pend + [Q.Store(b, o, Imm(0), 8) for o in range(0, SET_SIZE, 8)])
        self.resume = i0
        return True

    def add(self, body: list[Q.Quad], j: int, q: Q.Call) -> bool:
        """The add shape, ending at the union or difference q = body[j]."""
        dst, a, t = q.args
        if not isinstance(t, int) or self.private(body, t, j, *SET_SLOT) is None:
            return False
        if not self.same_place(body, a, j, dst, j) or not isinstance(a, int):
            return False
        sites = self.sites_before(body, t, j)
        if len(sites) < 2 or 1 + len(sites) != self.uses(t):
            return False
        z = body[sites[0]]
        if not (isinstance(z, Q.Call) and z.fn == "__rt_memzero" and z.args == [t, Imm(SET_SIZE)]):
            return False
        for i in sites[1:]:
            x = body[i]
            if not (isinstance(x, Q.Call) and x.fn == "__rt_set_range" and x.args[0] == t
                    and t not in x.args[1:]):
                return False
            if q.fn == "__rt_set_diff" and x.args[1] != x.args[2]:
                return False
        s1 = sites[1]
        how = self.available(body, a, s1, j)
        if how is None or isinstance(how, Q.Imm):
            return False
        if not self.quiet(body, s1, j, self.place(body, a, j), allow=t):
            return False

        pend, b = self.materialise(how)
        on = q.fn == "__rt_set_union"
        i0, ranges = sites[0], set(sites[1:])
        self.drop_counts(body[i0], q)
        self.add_counts(*pend)
        out: list[Q.Quad] = []
        for i in range(i0 + 1, j):
            x = body[i]
            if i == s1:
                out += pend
            if i in ranges:
                assert isinstance(x, Q.Call)
                self.drop_counts(x)
                if on:
                    x.args = [b, *x.args[1:]]
                    new = [x]
                else:
                    new = self.set_bit(b, x.args[1], False, self.byte(body, x.args[1], i))
                self.add_counts(*new)
                out += new
                continue
            out.append(x)
        body[i0:j + 1] = out
        self.resume = i0
        return True


def inplace_module(m: Q.Module) -> dict[str, int]:
    """Rewrite every routine of ``m`` (at -O, before inlining); returns the
    number of rewrites in each."""
    refs = _slot_refs(m)
    out: dict[str, int] = {}
    for f in m.functions:
        p = _Pass(m, f, refs)
        work = deque(f.blocks.values())
        while work:
            nxt = p.block(work.popleft())
            if nxt is not None:
                work.appendleft(nxt)
        out[f.name] = p.count
    _drop_dead_slots(m, {f.name for f in m.functions if out[f.name]})
    return out


def _slot_refs(m: Q.Module) -> dict[int, int]:
    """For each slot, how many ``FrameAddr``s in the module name it."""
    refs: dict[int, int] = {}
    for f in m.functions:
        for b in f.blocks.values():
            for q in b.body:
                if isinstance(q, Q.FrameAddr) and q.slot is not None:
                    refs[q.slot] = refs.get(q.slot, 0) + 1
    return refs


def _drop_dead_slots(m: Q.Module, changed: set[str]) -> None:
    """In the routines that changed, drop the ``FrameAddr``s no longer used,
    then the slots no ``FrameAddr`` of the module names."""
    for f in m.functions:
        if f.name not in changed:
            continue
        live = {u for b in f.blocks.values() for q in [*b.body, b.term] for u in Q.uses(q)}
        for b in f.blocks.values():
            b.body = [q for q in b.body if not (isinstance(q, Q.FrameAddr) and q.dst not in live)]
    used: set[int] = set()
    for f in m.functions:
        for b in f.blocks.values():
            for q in b.body:
                if isinstance(q, Q.FrameAddr) and q.slot is not None:
                    used.add(q.slot)
    for f in m.functions:
        if f.name not in changed:
            continue
        for s in [s for s in f.slots if s not in used]:
            del f.slots[s]
