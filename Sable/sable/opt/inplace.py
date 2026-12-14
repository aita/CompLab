"""Strings and sets in memory updated in place (doc/21-backopt.md §9, F).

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
"""

from __future__ import annotations

from .. import quad as Q
from ..quad import Imm, Op

SETOPS = ("__rt_set_union", "__rt_set_inter", "__rt_set_diff")


class _Pass:
    def __init__(self, m: Q.Module, f: Q.Function, refs: dict[int, int]) -> None:
        self.m, self.f, self.refs = m, f, refs
        self.aligned = {d.label for d in m.data if d.align >= 8}
        self.count = 0

    # ------------------------------------------------------------- helpers

    def tmp(self) -> int:
        return self.f.new_temp()

    def uses(self, t: int) -> int:
        n = 0
        for b in self.f.blocks.values():
            for q in [*b.phis, *b.body, b.term]:
                n += sum(1 for u in Q.uses(q) if u == t)
        return n

    @staticmethod
    def def_before(body: list[Q.Quad], t: int, i: int) -> tuple[int, Q.Quad] | None:
        for k in range(i - 1, -1, -1):
            if t in Q.defs(body[k]):
                return k, body[k]
        return None

    @staticmethod
    def defined_in(body: list[Q.Quad], t: int, i: int, j: int) -> bool:
        return any(t in Q.defs(q) for q in body[i:j])

    def place(self, body: list[Q.Quad], t: int, i: int) -> tuple[str, object] | None:
        """What address temp ``t`` holds at ``body[i]``, if it was made in this block."""
        d = self.def_before(body, t, i)
        if d is None:
            return None
        q = d[1]
        if isinstance(q, Q.Addr):
            return ("addr", q.sym)
        if isinstance(q, Q.FrameAddr) and q.base is None and q.slot is not None:
            return ("slot", q.slot)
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
        if not isinstance(t, int):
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
        if sum(1 for b in self.f.blocks.values() for x in b.body if t in Q.defs(x)) != 1:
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
        if isinstance(how, int):
            return [], how
        n = self.tmp()
        if isinstance(how, Q.Addr):
            return [Q.Addr(n, how.sym)], n
        assert isinstance(how, Q.FrameAddr)
        return [Q.FrameAddr(n, how.slot)], n

    def quiet(self, body: list[Q.Quad], i: int, j: int, dest: tuple[str, object] | None,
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
        if not isinstance(t, int):
            return False
        p = self.place(body, t, i)
        if p is None:
            return False
        kind, what = p
        if kind == "addr":
            return what in self.aligned
        assert isinstance(what, int)
        s = self.f.slots.get(what)
        return s is not None and s.align >= 8

    # ------------------------------------------------------------ rewrites

    def block(self, blk: Q.Block) -> Q.Block | None:
        """One rewrite in ``blk``; returns the block to go on with (``blk``, or
        the block after a split), or None when nothing applies."""
        for local in (False, True):
            for j, q in enumerate(blk.body):
                if not isinstance(q, Q.Call):
                    continue
                r = self.local(blk.body, j, q) if local else self.shape(blk, j, q)
                if r is not None:
                    self.count += 1
                    return blk if local else r
        return None

    def shape(self, blk: Q.Block, j: int, q: Q.Call) -> Q.Block | None:
        """The rewrites of whole statements, tried first."""
        body = blk.body
        if q.fn == "__rt_str_assign":
            return self.append(blk, j, q)
        if q.fn == "__rt_memcpy" and q.args[2] == Imm(32):
            if self.direct(body, j, q) or self.build(body, j, q):
                return blk
            return None
        if q.fn in ("__rt_set_union", "__rt_set_diff") and self.add(body, j, q):
            return blk
        return None

    def local(self, body: list[Q.Quad], j: int, q: Q.Call) -> Q.Block | None:
        """One run-time call replaced by quads in place; returns a non-None marker."""
        fn, args = q.fn, q.args
        if fn == "__rt_set_range" and isinstance(args[0], int) and args[1] == args[2]:
            body[j:j + 1] = self.set_bit(args[0], args[1], True, self.byte(body, args[1], j))
            return Q.Block(-1)
        if fn == "__rt_set_in" and q.dst is not None and isinstance(args[1], int):
            qs, _, b, lo, inr = self.bit(args[1], args[0], self.byte(body, args[0], j))
            v = self.tmp()
            # (byte shr (x and 7)) and (x <u 256)
            body[j:j + 1] = qs + [Q.Bin(v, Op.SHR, b, lo), Q.Bin(q.dst, Op.AND, v, inr)]
            return Q.Block(-1)
        if fn == "__rt_memzero" and isinstance(args[1], Imm):
            n = args[1].value
            if 0 < n <= 32 and n % 8 == 0 and self.known_aligned(body, args[0], j):
                assert isinstance(args[0], int)
                body[j:j + 1] = [Q.Store(args[0], o, Imm(0), 8) for o in range(0, n, 8)]
                return Q.Block(-1)
        return None

    def append(self, blk: Q.Block, j: int, q: Q.Call) -> Q.Block | None:
        body = blk.body
        dst, mx, r = q.args
        if not isinstance(mx, Imm) or not isinstance(dst, int):
            return None
        if self.private(body, r, j, "concat", 256) is None or self.uses(r) != 2:  # type: ignore[arg-type]
            return None
        k = next((i for i in range(j - 1, -1, -1) if isinstance(body[i], Q.Call)), None)
        if k is None:
            return None
        cat = body[k]
        assert isinstance(cat, Q.Call)
        if cat.fn != "__rt_str_concat" or cat.args[0] != r:
            return None
        _, a, d = cat.args
        if self.private(body, d, k, "char", 2) is None or self.uses(d) != 3:  # type: ignore[arg-type]
            return None
        stores = [i for i in range(k) if isinstance(body[i], Q.Store) and body[i].base == d]  # type: ignore[union-attr]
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
        f = self.f
        app, full, after = f.new_block(), f.new_block(), f.new_block()
        after.body, after.term = body[j + 1:], blk.term
        n, p, n1 = self.tmp(), self.tmp(), self.tmp()
        keep = [x for i, x in enumerate(body[:j]) if i not in (k, *stores)]
        blk.body = keep + [Q.Load(n, dst, 0, 1)]
        blk.term = Q.Branch(Op.GEU, n, mx, full.id, app.id)     # the usual case falls through
        app.body = [Q.Bin(p, Op.ADD, dst, n), Q.Store(p, 1, c, 1), Q.Bin(n1, Op.ADD, n, Imm(1)),
                    Q.Store(dst, 0, n1, 1)]
        app.term = Q.Jump(after.id)
        full.body = [Q.Store(dst, 0, mx, 1)]
        full.term = Q.Jump(after.id)
        return after

    def direct(self, body: list[Q.Quad], j: int, q: Q.Call) -> bool:
        dst, r, _ = q.args
        if not isinstance(r, int) or self.private(body, r, j, "set", 32) is None or self.uses(r) != 2:
            return False
        k = next((i for i in range(j - 1, -1, -1) if r in Q.uses(body[i])), None)
        if k is None:
            return False
        op = body[k]
        if not (isinstance(op, Q.Call) and op.fn in SETOPS and op.args[0] == r):
            return False
        if not self.quiet(body, k + 1, j, None):
            return False
        how = self.available(body, dst, k, j)
        if how is None or isinstance(how, Q.Imm):
            return False
        pend, b = self.materialise(how)
        op.args = [b, op.args[1], op.args[2]]
        del body[j]
        body[k:k] = pend
        return True

    def build(self, body: list[Q.Quad], j: int, q: Q.Call) -> bool:
        dst, r, _ = q.args
        if not isinstance(r, int) or self.private(body, r, j, "set", 32) is None:
            return False
        sites = [i for i in range(j) if r in Q.uses(body[i])]
        if not sites or 1 + len(sites) != self.uses(r):
            return False
        i0 = sites[0]
        z = body[i0]
        if not (isinstance(z, Q.Call) and z.fn == "__rt_memzero" and z.args == [r, Imm(32)]):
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
            x.args = [b, *x.args[1:]]
        del body[j]
        body[i0:i0 + 1] = pend + [Q.Store(b, o, Imm(0), 8) for o in range(0, 32, 8)]
        return True

    def add(self, body: list[Q.Quad], j: int, q: Q.Call) -> bool:
        dst, a, t = q.args
        if not isinstance(t, int) or self.private(body, t, j, "set", 32) is None:
            return False
        if not self.same_place(body, a, j, dst, j) or not isinstance(a, int):
            return False
        sites = [i for i in range(j) if t in Q.uses(body[i])]
        if len(sites) < 2 or 1 + len(sites) != self.uses(t):
            return False
        z = body[sites[0]]
        if not (isinstance(z, Q.Call) and z.fn == "__rt_memzero" and z.args == [t, Imm(32)]):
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
        out: list[Q.Quad] = []
        for i, x in enumerate(body):
            if i == sites[0] or i == j:
                continue
            if i == s1:
                out += pend
            if i in sites[1:]:
                assert isinstance(x, Q.Call)
                if on:
                    x.args = [b, *x.args[1:]]
                    out.append(x)
                else:
                    out += self.set_bit(b, x.args[1], False, self.byte(body, x.args[1], i))
                continue
            out.append(x)
        body[:] = out
        return True


def inplace_module(m: Q.Module) -> dict[str, int]:
    """Rewrite every routine of ``m`` (at -O, before inlining); returns the
    number of rewrites in each."""
    refs: dict[int, int] = {}
    for f in m.functions:
        for b in f.blocks.values():
            for q in b.body:
                if isinstance(q, Q.FrameAddr) and q.slot is not None:
                    refs[q.slot] = refs.get(q.slot, 0) + 1
    out: dict[str, int] = {}
    for f in m.functions:
        p = _Pass(m, f, refs)
        work = list(f.blocks)
        while work:
            blk: Q.Block | None = f.blocks[work.pop(0)]
            while blk is not None:
                nxt = p.block(blk)
                if nxt is not None and nxt is not blk:
                    work.insert(0, nxt.id)
                    nxt = None
                blk = nxt
        out[f.name] = p.count
    used: set[int] = set()
    for f in m.functions:
        if not out[f.name]:
            continue
        live = {u for b in f.blocks.values() for q in [*b.body, b.term] for u in Q.uses(q)}
        for b in f.blocks.values():
            b.body = [q for q in b.body if not (isinstance(q, Q.FrameAddr) and q.dst not in live)]
    for f in m.functions:
        for b in f.blocks.values():
            for q in b.body:
                if isinstance(q, Q.FrameAddr) and q.slot is not None:
                    used.add(q.slot)
    for f in m.functions:
        if not out[f.name]:
            continue
        for s in [s for s in f.slots if s not in used]:
            del f.slots[s]
    return out
