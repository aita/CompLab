"""Calls that -O removes before SSA (doc/21-backopt.md §5).

Entry points: ``tailrec_module`` and ``inline_module``. Advanced: -O only.
Textbook: tail-recursion elimination and procedure integration (inline
expansion), Muchnick, Advanced Compiler Design and Implementation, ch. 15;
Appel, Modern Compiler Implementation, ch. 15.4.

**Tail recursion.** In a routine ``F`` without frame slots, a call of ``F``
itself whose result is at once ``F``'s own (``r := F(a…); return r``, or a
procedure's call followed by its return) becomes a jump back to the start
with the parameters assigned: each argument is first copied to a fresh temp,
then each parameter from it (a parallel assignment), so ``Gcd(b, a mod b)``
reads the old ``a`` and ``b``. The static link of a nested ``F`` is passed
unchanged by such a call, so it stays as it is. The start is a new block
holding what the entry held; the entry jumps to it, so it keeps no
predecessors. Locals that live in temps are zeroed by lowering at the start,
as a new activation would find them; without slots there is no other frame
state.

**Inlining.** A call of a routine ``G`` of this module is replaced by a copy
of ``G``'s body when ``G``:

  * is not exported (a shared library may bind an exported name elsewhere)
    and is not the main program,
  * has no frame slots and takes no address in its own frame (its body then
    means the same in any frame),
  * is on no cycle of calls within the module (``recursive``: it cannot call
    itself, directly or through others), so inlining terminates; it may call
    other routines, and the copy then calls them from the caller (``Trace`` in
    aobench, doc/20-bench.md §14),
  * has at most ``SMALL`` instructions (terminators included), or ``ONCE``
    if it is nested and called from one place only (``bound``). The bound is
    checked again on the body that is copied: a routine whose own calls were
    inlined earlier in the same round may have grown past it;
  * if nested, uses its static link only as the base of ``FrameAddr``s of
    slots of its parent (``link_only_as_base``), and is called with the
    caller's own frame as the link (``own_frame``): the call is then in the
    parent itself, and those slots are the caller's own. A load of the
    parent's link slot (``link_slot``) through the link is the parent's own
    static link;

and the caller has fewer than ``BIG``. The caller's block is split at the
call: the part before it copies the arguments to fresh copies of ``G``'s
parameters and jumps to the copy of ``G``'s entry; a ``return v`` becomes
``dst := v`` and a jump to the part after. The calls in the copy are not
looked at again in the same round; the next round may inline them, so this
runs in rounds (``ROUNDS`` at most). ``G`` itself stays, for its other
callers, unless it is nested and no call names it any more: then it is
removed, and a slot of its parent that is then only stored to (the link
slot) goes with its stores (``drop_written_only``).
"""

from __future__ import annotations

import copy

from .. import quad as Q
from ..cfg import tidy

SMALL = 32
ONCE = 128          # a nested routine called from one place only
BIG = 1000
ROUNDS = 4


def size(f: Q.Function) -> int:
    """The number of instructions in f, terminators included."""
    return sum(len(b.body) + 1 for b in f.blocks.values())


def tail_target(f: Q.Function, blk: Q.Block) -> int | None:
    """The index of a tail call of ``f`` to itself in ``blk``, if there is one."""
    body = blk.term
    ret: Q.Term = body
    if isinstance(ret, Q.Jump):
        e = f.blocks[ret.target]
        if e.body or e.phis:
            return None
        ret = e.term
    if not isinstance(ret, Q.Ret):
        return None
    v = ret.value
    k = len(blk.body) - 1
    if k >= 0 and isinstance(blk.body[k], Q.Copy):
        c = blk.body[k]
        assert isinstance(c, Q.Copy)
        if v is None or c.dst != v:
            return None
        v = c.src
        k -= 1
    if k < 0:
        return None
    call = blk.body[k]
    if not (isinstance(call, Q.Call) and call.fn == f.name and call.link == f.link):
        return None
    if (call.dst is None) != (v is None) or (call.dst is not None and v != call.dst):
        return None
    return k


def tailrec(f: Q.Function) -> int:
    """Turn tail calls of ``f`` to itself into jumps; returns how many."""
    if f.slots or any(isinstance(q, Q.FrameAddr) and q.base is None
                      for b in f.blocks.values() for q in b.body):
        return 0
    sites = [(b.id, k) for b in f.blocks.values() if (k := tail_target(f, b)) is not None]
    if not sites:
        return 0

    # The entry's code moves to a new block, the target of the jumps.
    entry = f.blocks[f.entry]
    start = f.new_block()
    start.body, start.term = entry.body, entry.term
    entry.body, entry.term = [], Q.Jump(start.id)

    for b, k in sites:
        blk = f.blocks[start.id if b == f.entry else b]
        call = blk.body[k]
        assert isinstance(call, Q.Call)
        fresh = [f.new_temp() for _ in call.args]
        blk.body[k:] = ([Q.Copy(t, a) for t, a in zip(fresh, call.args)]
                        + [Q.Copy(p, t) for p, t in zip(f.params, fresh)])
        blk.term = Q.Jump(start.id)
    tidy(f)
    return len(sites)


def call_sites(m: Q.Module) -> dict[str, int]:
    """How many calls name each routine."""
    n: dict[str, int] = {}
    for f in m.functions:
        for b in f.blocks.values():
            for q in b.body:
                if isinstance(q, Q.Call):
                    n[q.fn] = n.get(q.fn, 0) + 1
    return n


def callees(g: Q.Function) -> set[str]:
    """The routines that ``g`` calls."""
    return {q.fn for b in g.blocks.values() for q in b.body if isinstance(q, Q.Call)}


def recursive(m: Q.Module) -> set[str]:
    """The routines of ``m`` that can call themselves, directly or through others
    of ``m``: those on a cycle of the call graph."""
    calls = {g.name: callees(g) for g in m.functions}
    out: set[str] = set()
    for g in m.functions:
        seen: set[str] = set()
        todo = list(calls[g.name])
        while todo:
            h = todo.pop()
            if h == g.name:
                out.add(g.name)
                break
            if h in seen or h not in calls:
                continue
            seen.add(h)
            todo.extend(calls[h])
    return out


def bound(g: Q.Function, sites: dict[str, int]) -> int:
    """The most instructions ``g`` may have to be inlined: ``ONCE`` for a nested
    routine called from one place, else ``SMALL``."""
    return ONCE if g.link is not None and sites.get(g.name, 0) == 1 else SMALL


def inlinable(m: Q.Module) -> dict[str, tuple[Q.Function, int]]:
    """The routines that may be inlined (see the module's docstring), by name,
    each with its ``bound``."""
    out: dict[str, tuple[Q.Function, int]] = {}
    sites = call_sites(m)
    cycles = recursive(m)
    for g in m.functions:
        limit = bound(g, sites)
        if g.name in m.exports or g.name == m.main or g.slots or size(g) > limit:
            continue
        if g.name in cycles or any(isinstance(q, Q.FrameAddr) and q.base is None
                                   for b in g.blocks.values() for q in b.body):
            continue
        if g.link is not None and not link_only_as_base(g):
            continue
        if g.link is None and any(isinstance(q, Q.FrameAddr) for b in g.blocks.values() for q in b.body):
            continue
        out[g.name] = (g, limit)
    return out


def link_only_as_base(g: Q.Function) -> bool:
    """Whether ``g``'s static link is used only as the base of ``FrameAddr``s of slots."""
    for b in g.blocks.values():
        for q in [*b.body, b.term]:
            if g.link in Q.uses(q) and not (isinstance(q, Q.FrameAddr) and q.slot is not None):
                return False
            if g.link in Q.defs(q):
                return False
    return g.link not in g.params


def ndefs(g: Q.Function, t: int) -> int:
    """How many instructions of g define t."""
    return sum(1 for b in g.blocks.values() for q in b.body if t in Q.defs(q))


def own_frame(f: Q.Function, blk: Q.Block, k: int, link: Q.Operand | None) -> bool:
    """Whether the static link ``link`` of the call ``blk.body[k]`` is ``f``'s own
    frame pointer: a temp made by ``frameaddr fp`` earlier in the block, with no
    other definition in ``f``."""
    if not isinstance(link, int):
        return False
    d = next((q for q in reversed(blk.body[:k]) if link in Q.defs(q)), None)
    if not (isinstance(d, Q.FrameAddr) and d.slot is None and d.base is None):
        return False
    return sum(1 for b in f.blocks.values() for q in b.body if link in Q.defs(q)) == 1


def link_slot(m: Q.Module, f: Q.Function) -> int | None:
    """The slot where ``f``'s entry stores its static link, if nothing else
    stores to it and every other ``FrameAddr`` of it is only loaded through
    with 8 bytes at offset 0: a load from it then gives ``f.link``."""
    if f.link is None:
        return None
    entry = f.blocks[f.entry]
    slot = None
    for q in entry.body:
        if isinstance(q, Q.Store) and q.src == f.link and q.off == 0 and q.width == 8:
            d = next((x for x in entry.body if isinstance(x, Q.FrameAddr) and x.dst == q.base), None)
            if d is not None and d.base is None and d.slot is not None:
                slot = d.slot
                break
    if slot is None:
        return None
    stores = 0
    for g in m.functions:
        addrs = {q.dst for b in g.blocks.values() for q in b.body
                 if isinstance(q, Q.FrameAddr) and q.slot == slot}
        for b in g.blocks.values():
            for q in [*b.body, b.term]:
                if isinstance(q, Q.Store) and q.base in addrs:
                    stores += 1
                    if q.src != f.link or g is not f or q.off != 0 or q.width != 8:
                        return None
                elif isinstance(q, Q.Load) and q.base in addrs:
                    if q.off != 0 or q.width != 8:
                        return None
                elif any(t in addrs for t in Q.uses(q)):
                    return None
    return slot if stores == 1 else None


def inline_call(f: Q.Function, blk: Q.Block, k: int, g: Q.Function,
                lslot: int | None = None) -> Q.Block:
    """Replace the call ``blk.body[k]`` by a copy of ``g``; returns the block after it.

    A nested ``g`` is called here from its parent ``f`` with ``f``'s own frame
    as its static link: a slot of that frame (``frameaddr link slot s``) is
    then ``f``'s own (``frameaddr fp slot s``), and a load of ``f``'s link
    slot ``lslot`` through it is ``f``'s static link."""
    call = blk.body[k]
    assert isinstance(call, Q.Call)
    after = f.new_block()
    after.body, after.term = blk.body[k + 1:], blk.term
    body_copy = _BodyCopy(f, g, lslot)

    blocks = {b: f.new_block().id for b in g.blocks}
    for b, gb in g.blocks.items():
        nb = f.blocks[blocks[b]]
        for q in gb.body:
            body_copy.quad(q, nb.body)
        nb.term = body_copy.term(gb.term, call.dst, nb.body, blocks, after.id)

    # The block of the call assigns the arguments to the copies of the parameters.
    params = [body_copy.temp(p) for p in g.params]
    blk.body = blk.body[:k] + [Q.Copy(p, a) for p, a in zip(params, call.args) if isinstance(p, int)]
    blk.term = Q.Jump(blocks[g.entry])
    return after


class _BodyCopy:
    """Copies g's quads into f, with a fresh temp of f for each temp of g."""

    def __init__(self, f: Q.Function, g: Q.Function, lslot: int | None) -> None:
        self.f, self.g = f, g
        self.temps: dict[int, int] = {}        # g's temp -> its copy in f
        self.parent: set[int] = set()          # g's temps that hold the address of f's link slot
        if g.link is not None:
            for gb in g.blocks.values():
                for q in gb.body:
                    if (isinstance(q, Q.FrameAddr) and q.base == g.link and q.slot == lslot
                            and lslot is not None):
                        self.parent.add(q.dst)
            assert f.link is not None or not self.parent

    def temp(self, o: Q.Operand) -> Q.Operand:
        """The copy in f of g's operand o."""
        if isinstance(o, Q.Imm):
            return o
        assert isinstance(o, int)
        if o not in self.temps:
            self.temps[o] = self.f.new_temp()
        return self.temps[o]

    def dst(self, t: int) -> int:
        """The copy in f of a temp g defines."""
        d = self.temp(t)
        assert isinstance(d, int)
        return d

    def quad(self, q: Q.Quad, out: list[Q.Quad]) -> None:
        """Append the copy of q to out. Through g's static link, a slot of the
        parent is f's own, and the parent's link slot holds f's static link."""
        f, g = self.f, self.g
        if g.link is not None and isinstance(q, Q.FrameAddr) and q.base == g.link:
            if q.dst not in self.parent:
                out.append(Q.FrameAddr(self.dst(q.dst), q.slot))
            return
        if isinstance(q, Q.Load) and q.base in self.parent:
            assert f.link is not None
            if q.dst not in self.temps and ndefs(g, q.dst) == 1:
                self.temps[q.dst] = f.link       # the loaded value is f's static link itself
            else:
                out.append(Q.Copy(self.dst(q.dst), f.link))
            return
        c = copy.copy(q)
        Q.map_operands(c, self.temp)
        # a call of the copy defines its own copy of the result (g may call others)
        if isinstance(c, (Q.Bin, Q.Copy, Q.Load, Q.Addr, Q.FrameAddr, Q.Call)) and c.dst is not None:
            c.dst = self.dst(c.dst)
        out.append(c)

    def term(self, t: Q.Term, result: int | None, out: list[Q.Quad], blocks: dict[int, int],
             after: int) -> Q.Term:
        """The copy of a terminator of g. A return becomes an assignment to the
        call's result (appended to out) and a jump to the block after the call."""
        match t:
            case Q.Ret(value=v):
                if result is not None and v is not None:
                    out.append(Q.Copy(result, self.temp(v)))
                return Q.Jump(after)
            case Q.Jump(target=x):
                return Q.Jump(blocks[x])
            case Q.Branch():
                return Q.Branch(t.rel, self.temp(t.a), self.temp(t.b), blocks[t.then], blocks[t.else_])


def drop_written_only(m: Q.Module, f: Q.Function) -> int:
    """Remove the slots of ``f`` that are only ever stored to (a link slot no
    inlined routine reads any more, say), with those stores; returns how many."""
    named: dict[int, list[Q.FrameAddr]] = {}
    for g in m.functions:
        for b in g.blocks.values():
            for q in b.body:
                if isinstance(q, Q.FrameAddr) and q.slot is not None:
                    named.setdefault(q.slot, []).append(q)
    gone = 0
    here = {id(q) for b in f.blocks.values() for q in b.body}
    for sl in sorted(f.slots):
        fas = named.get(sl, [])
        if any(id(x) not in here or x.base is not None for x in fas):
            continue
        mine = {x.dst for x in fas}
        ok = True
        for b in f.blocks.values():
            for q in [*b.body, b.term]:
                if not any(t in mine for t in Q.uses(q)):
                    continue
                if not (isinstance(q, Q.Store) and q.base in mine and q.src not in mine):
                    ok = False
        if not ok or any(ndefs(f, t) != 1 for t in mine):
            continue
        for b in f.blocks.values():
            b.body = [q for q in b.body if not (isinstance(q, Q.Store) and q.base in mine)
                      and not (isinstance(q, Q.FrameAddr) and q.dst in mine)]
        del f.slots[sl]
        gone += 1
    return gone


def tailrec_module(m: Q.Module) -> dict[str, int]:
    """Tail recursion in every routine of ``m``; returns how many tail calls each had."""
    return {f.name: tailrec(f) for f in m.functions}


def inline_module(m: Q.Module, tails: dict[str, int] | None = None) -> dict[str, tuple[int, int]]:
    """Tail recursion (unless ``tails`` says it was done), then inlining, in every
    routine of ``m`` (at -O, before promotion); returns (tail calls, calls
    inlined) for each routine."""
    if tails is None:
        tails = tailrec_module(m)
    inlined = {f.name: 0 for f in m.functions}
    for _ in range(ROUNDS):
        small = inlinable(m)
        changed = False
        for f in m.functions:
            if size(f) >= BIG:
                continue
            n = _inline_calls_in(m, f, small)
            inlined[f.name] += n
            changed |= n > 0
            if inlined[f.name]:
                drop_unused_frame_pointers(f)
                tidy(f)
        if not changed:
            break
        drop_dead_nested(m)
    return {f.name: (tails[f.name], inlined[f.name]) for f in m.functions}


def _inline_calls_in(m: Q.Module, f: Q.Function, small: dict[str, tuple[Q.Function, int]]) -> int:
    """One round of inlining in f: each call of a routine in ``small`` that
    fits its bound; returns how many calls were inlined."""
    count = 0
    for b in list(f.blocks):
        blk = f.blocks[b]
        k = 0
        while k < len(blk.body):
            q = blk.body[k]
            g, limit = small.get(q.fn, (None, 0)) if isinstance(q, Q.Call) else (None, 0)
            if (isinstance(q, Q.Call) and g is not None and q.fn != f.name and size(f) < BIG
                    and size(g) <= limit and (q.link is None) == (g.link is None)
                    and (q.link is None or own_frame(f, blk, k, q.link))):
                blk = inline_call(f, blk, k, g, link_slot(m, f))
                count += 1
                k = 0
            else:
                k += 1
    return count


def drop_unused_frame_pointers(f: Q.Function) -> None:
    """Remove the frame pointers made for static links of calls that were inlined."""
    used = {t for b in f.blocks.values() for q in [*b.body, b.term] for t in Q.uses(q)}
    for b in f.blocks.values():
        b.body = [q for q in b.body if not (isinstance(q, Q.FrameAddr) and q.slot is None
                                            and q.base is None and q.dst not in used)]


def drop_dead_nested(m: Q.Module) -> None:
    """Remove the nested routines no call names any more, and with them the
    routines nested in them (P.A.B lives inside P.A: it can run only in a
    frame of P.A, and it addresses P.A's slots). Their parents may then
    have slots only stored to (the link slot)."""
    sites = call_sites(m)
    roots = [g.name + "." for g in m.functions
             if g.link is not None and g.name not in m.exports and not sites.get(g.name)]
    dead = [g for g in m.functions
            if any(g.name + "." == r or g.name.startswith(r) for r in roots)]
    if not dead:
        return
    m.functions[:] = [g for g in m.functions if all(g is not x for x in dead)]
    for f in m.functions:
        if drop_written_only(m, f):
            tidy(f)
