"""Shaping the control-flow graph: unreachable blocks, critical edges, order.

Book: doc/03-quad.md §12 (``tidy``), doc/04-ssa.md (critical edges,
liveness), doc/07-select.md (``layout``); the second half of the module,
shrink-wrapping and loop rotation, is advanced (-O only, doc/21-backopt.md).

Entry points: ``reachable`` (reverse postorder), ``remove_unreachable``,
``split_critical_edges``, ``tidy``, ``layout``, ``liveness`` (the iterative
backward dataflow of Appel, Modern Compiler Implementation, ch. 10), and
``shrink_wrap``, ``peel_entry``, ``hoist_homes``, ``rotated_layout`` (advanced).

Lowering leaves blocks behind that nothing jumps to (the code after an
``Exit`` or a ``Break``). They would confuse the dominator computation —
a block that cannot be reached has no dominator — so they go first.

An edge is critical if it leaves a block with several successors and
enters a block with several predecessors. No instruction can be placed on
such an edge without affecting other paths, and SSA destruction must place
copies on edges, so every critical edge gets a block of its own.
"""

from __future__ import annotations

import copy
from collections.abc import Callable

from . import quad as Q


def reachable(f: Q.Function) -> list[int]:
    """Blocks reachable from the entry, in reverse postorder."""
    seen: set[int] = set()
    post: list[int] = []
    stack: list[tuple[int, int]] = [(f.entry, 0)]
    seen.add(f.entry)
    while stack:
        b, k = stack.pop()
        succ = Q.successors(f.blocks[b].term)
        if k < len(succ):
            stack.append((b, k + 1))
            s = succ[k]
            if s not in seen:
                seen.add(s)
                stack.append((s, 0))
        else:
            post.append(b)
    return post[::-1]


def remove_unreachable(f: Q.Function) -> list[int]:
    """Delete the blocks the entry cannot reach, and their φ arguments; return them."""
    keep = set(reachable(f))
    gone = [b for b in f.blocks if b not in keep]
    for b in gone:
        del f.blocks[b]
    for b in f.blocks.values():
        for p in b.phis:
            p.args = {k: v for k, v in p.args.items() if k in keep}
    return gone


def thread_jumps(f: Q.Function) -> None:
    """A block that is only ``jump B`` is bypassed (not the entry, and only without φs)."""
    def final(b: int) -> int:
        seen = set()
        while True:
            blk = f.blocks[b]
            if b == f.entry or blk.body or blk.phis or not isinstance(blk.term, Q.Jump) or b in seen:
                return b
            seen.add(b)
            nxt = blk.term.target
            if f.blocks[nxt].phis:
                return b
            b = nxt

    for blk in f.blocks.values():
        t = blk.term
        if isinstance(t, Q.Jump):
            t.target = final(t.target)
        elif isinstance(t, Q.Branch):
            t.then, t.else_ = final(t.then), final(t.else_)
            if t.then == t.else_:
                blk.term = Q.Jump(t.then)


def split_critical_edges(f: Q.Function) -> list[tuple[int, int, int]]:
    """Put a new block on every critical edge; return each as (from, to, new block)."""
    preds = Q.predecessors(f)
    made: list[tuple[int, int, int]] = []
    for b in list(f.blocks.values()):
        t = b.term
        if not isinstance(t, Q.Branch):
            continue
        for attr in ("then", "else_"):
            s = getattr(t, attr)
            if len(preds[s]) > 1:
                # b -> s becomes b -> m -> s; s's φs now name m.
                m = f.new_block()
                m.term = Q.Jump(s)
                setattr(t, attr, m.id)
                for p in f.blocks[s].phis:
                    if b.id in p.args:
                        p.args[m.id] = p.args.pop(b.id)
                preds[s] = [m.id if x == b.id else x for x in preds[s]]
                made.append((b.id, s, m.id))
    return made


def tidy(f: Q.Function) -> None:
    """Bypass empty jump blocks, then drop what became unreachable."""
    thread_jumps(f)
    remove_unreachable(f)


def layout(f: Q.Function) -> list[int]:
    """An order for the blocks in which as many jumps as possible fall through.

    A greedy trace: from each placed block continue with its preferred
    successor (a branch's else, a jump's target) if it is not placed yet.
    """
    order: list[int] = []
    placed: set[int] = set()
    rpo = reachable(f)
    for start in rpo:
        b = start
        while b not in placed:
            order.append(b)
            placed.add(b)
            t = f.blocks[b].term
            match t:
                case Q.Branch(else_=e):
                    b = e
                case Q.Jump(target=tg):
                    b = tg
                case _:
                    break
    return order


def live_out(f: Q.Function) -> dict[int, set[int]]:
    """The temps live at the end of each block (out of SSA)."""
    return liveness(f)[1]


def liveness(f: Q.Function) -> tuple[dict[int, set[int]], dict[int, set[int]]]:
    """The temps live at the start and at the end of each block (out of SSA)."""
    use: dict[int, set[int]] = {}
    kill: dict[int, set[int]] = {}
    for b in f.blocks.values():
        u: set[int] = set()
        d: set[int] = set()
        for q in [*b.body, b.term]:
            u |= {t for t in Q.uses(q) if t not in d}
            d |= set(Q.defs(q))
        use[b.id], kill[b.id] = u, d
    live_in: dict[int, set[int]] = {b: set() for b in f.blocks}
    out: dict[int, set[int]] = {b: set() for b in f.blocks}
    order = reachable(f)[::-1]
    changed = True
    while changed:
        changed = False
        for b in order:
            o: set[int] = set()
            for s in Q.successors(f.blocks[b].term):
                o |= live_in[s]
            i = use[b] | (o - kill[b])
            if o != out[b] or i != live_in[b]:
                out[b], live_in[b] = o, i
                changed = True
    return live_in, out


# What follows is used at -O only (advanced, doc/21-backopt.md): block orders
# that rotate loops, shrink-wrapping, and where to build constants used in loops.

def natural_loops(f: Q.Function) -> list[tuple[int, set[int]]]:
    """Every natural loop as (header, blocks), innermost (smallest) first.

    loop/forest.py's ``find_loops`` does the same on SSA, but it also sets the
    loop depths the register allocator reads; this one changes nothing.
    """
    from .ssa.dom import dominators
    d = dominators(f)
    body: dict[int, set[int]] = {}
    headers: list[int] = []
    for b in d.rpo:
        for s in Q.successors(f.blocks[b].term):
            if d.dominates(s, b):
                if s not in body:
                    body[s] = {s}
                    headers.append(s)
                work = [b]
                while work:
                    x = work.pop()
                    if x not in body[s]:
                        body[s].add(x)
                        work.extend(d.preds[x])
    return sorted(((h, body[h]) for h in headers), key=lambda l: len(l[1]))


# A routine with more parameters receives some on the stack, in its caller's
# frame: it is never shrink-wrapped.
MAX_REGISTER_ARGS = 8


def frame_label(f: Q.Function) -> str:
    """The label where a shrink-wrapped routine sets up its frame."""
    return f".L{f.name}.frame"


def frameless(b: Q.Block) -> bool:
    """The block makes no call and takes no frame address: it can run without a frame."""
    return not any(isinstance(q, (Q.Call, Q.FrameAddr)) for q in b.body)


def returns(f: Q.Function, b: Q.Block) -> Q.Ret | None:
    """The return ``b`` ends in: its own, or that of a block that only returns."""
    t = b.term
    if isinstance(t, Q.Jump):
        r = f.blocks[t.target]
        if r.body or not isinstance(r.term, Q.Ret):
            return None
        t = r.term
    return t if isinstance(t, Q.Ret) else None


PEEL_MAX = 8                # the most quads of a loop head copied into the entry


def peel_entry(f: Q.Function) -> bool:
    """Give the entry of a routine whose recursion became a loop (opt/inline.py)
    the test of the loop's head (doc/21-backopt.md §9), for shrink_wrap.

    The entry, and the blocks after it that only it enters, jump to a head H
    entered from elsewhere too (the loop), which makes no call and ends in a
    branch one of whose successors, X, is entered only from H and only
    returns (a value computed there would want the result register while the
    loop's values want it too: Ack got slower). The entry then takes those
    blocks' quads and a copy of H's, and branches as H does, to a return of
    its own, or to H's other successor. Only when some block needs the frame,
    and H has at most ``PEEL_MAX`` quads (the copy is code the routine
    carries twice). Returns whether it did; the caller (compiler.py) undoes
    it with ``restore`` when shrink-wrapping does not follow."""
    preds = Q.predecessors(f)
    if len(f.params) > MAX_REGISTER_ARGS or preds[f.entry]:
        return False
    entry = f.blocks[f.entry]
    body = list(entry.body)
    cur, t = f.entry, entry.term
    while isinstance(t, Q.Jump) and preds[t.target] == [cur] and t.target != f.entry:
        cur = t.target
        body += f.blocks[cur].body
        t = f.blocks[cur].term
    if not isinstance(t, Q.Jump) or t.target == f.entry:
        return False
    h = f.blocks[t.target]
    ht = h.term
    if not isinstance(ht, Q.Branch) or ht.then == ht.else_ or len(h.body) > PEEL_MAX or not frameless(h) \
            or any(isinstance(q, (Q.Call, Q.FrameAddr)) for q in body) \
            or all(frameless(b) for b in f.blocks.values()):
        return False
    for x in (ht.then, ht.else_):
        xb = f.blocks[x]
        ret = returns(f, xb)
        if preds[x] != [h.id] or xb.body or ret is None:
            continue
        xc = f.new_block()
        xc.term = Q.Ret(ret.value)
        entry.body = body + [copy.copy(q) for q in h.body]
        entry.term = Q.Branch(ht.rel, ht.a, ht.b, xc.id if ht.then == x else ht.then,
                              xc.id if ht.else_ == x else ht.else_)
        remove_unreachable(f)
        return True
    return False


type Snapshot = tuple[dict[Q.BlockId, Q.Block], Q.BlockId, int, int]


def snapshot(f: Q.Function) -> Snapshot:
    """A copy of the blocks of ``f`` (and its counters), for ``restore``."""
    blocks = {i: Q.Block(i, [copy.copy(p) for p in b.phis], [copy.copy(q) for q in b.body], copy.copy(b.term))
              for i, b in f.blocks.items()}
    return blocks, f.entry, f.next_temp, f.next_block


def restore(f: Q.Function, s: Snapshot) -> None:
    """``f`` as it was at ``snapshot``."""
    f.blocks, f.entry, f.next_temp, f.next_block = s


def shrink_wrap(f: Q.Function) -> int | None:
    """Prepare a routine for shrink-wrapping (doc/21-backopt.md §3), out of SSA.

    The simple case only: the entry block E has no predecessor, makes no call
    and takes no frame address, and ends in a branch one of whose successors,
    X, is entered only from E, does the same, and returns (or jumps to a block
    that only returns: X gets a return of its own). The other successor Y
    leads to everything else, which needs the frame (it makes a call or takes
    a frame address). Then E and X run without a frame: a new block F on the
    edge to Y is where the frame is set up, and every temp live into Y is
    copied in F to a new temp, which the blocks after F use instead. The
    temps of E and X, which live while the callee-saved registers still hold
    the caller's values, then never share a live range with those of the
    rest, which live across calls. Returns F, or None.
    """
    if isinstance(f.blocks[f.entry].term, Q.Jump) and not peel_entry(f):
        return None

    preds = Q.predecessors(f)
    entry = f.blocks[f.entry]
    t = entry.term
    if len(f.params) > MAX_REGISTER_ARGS or preds[f.entry] or not isinstance(t, Q.Branch) \
            or t.then == t.else_ or not frameless(entry):
        return None
    for x, y in ((t.then, t.else_), (t.else_, t.then)):
        xb = f.blocks[x]
        if preds[x] != [f.entry] or not frameless(xb):
            continue
        ret = returns(f, xb)
        if ret is None:
            continue
        rest = [b for b in reachable(f) if b not in (f.entry, x)]
        if all(frameless(f.blocks[b]) for b in rest):
            return None

        if ret is not xb.term:
            xb.term = Q.Ret(ret.value)      # X gets a return of its own
        remove_unreachable(f)
        return _frame_setup_block(f, t, x, y)
    return None


def _frame_setup_block(f: Q.Function, t: Q.Branch, x: int, y: int) -> int:
    """The block F on the entry's edge to Y, where the frame is set up: it
    copies every temp live into Y to a new temp, and the rest of the routine
    uses the new ones. Returns F."""
    rest = [b for b in reachable(f) if b not in (f.entry, x)]
    live = sorted(liveness(f)[0][y])
    new = {v: f.new_temp() for v in live}
    fb = f.new_block()
    fb.body = [Q.Copy(new[v], v) for v in live]
    fb.term = Q.Jump(y)
    if t.then == y:
        t.then = fb.id
    else:
        t.else_ = fb.id

    def ren(o: Q.Operand) -> Q.Operand:
        return new.get(o, o) if isinstance(o, int) else o

    for b in rest:
        blk = f.blocks[b]
        for q in [*blk.body, blk.term]:
            Q.map_operands(q, ren)
            if isinstance(q, (Q.Bin, Q.Copy, Q.Load, Q.FrameAddr, Q.Addr)):
                q.dst = new.get(q.dst, q.dst)
            elif isinstance(q, Q.Call) and q.dst is not None:
                q.dst = new.get(q.dst, q.dst)
    return fb.id


def hoist_homes(f: Q.Function, saved: int) -> tuple[dict[int, int], dict[int, int | None]]:
    """Where a constant used in a loop is built once (doc/21-backopt.md §2): for
    every block of a loop, the preheader of the outermost loop that contains it,
    has one — the one block outside the loop that enters it, by a jump — and
    makes no call; for a block of no such loop, the innermost loop's preheader.

    Also, for each such preheader, how many constants it may build: any number
    if its loop makes no call; otherwise the constant lives across the call in
    a callee-saved register, so only as many as the ``saved`` callee-saved
    registers leave after the temps live across the loop's calls (a constant
    spilled would cost more than building it at each use)."""
    preds = Q.predecessors(f)
    homes: dict[int, int] = {}
    room: dict[int, int | None] = {}
    lo: dict[int, set[int]] | None = None
    for h, body in natural_loops(f):                  # innermost first: the outer loops win
        outside = [p for p in preds[h] if p not in body]
        if len(outside) != 1 or not jumps_to(f.blocks[outside[0]].term, h):
            continue
        pre = outside[0]
        across = -1                                   # the most temps live across one call
        for b in sorted(body):
            blk = f.blocks[b]
            if not any(isinstance(q, Q.Call) for q in blk.body):
                continue
            if lo is None:
                lo = live_out(f)
            live = set(lo[b]) | set(Q.uses(blk.term))
            for q in reversed(blk.body):
                live -= set(Q.defs(q))
                if isinstance(q, Q.Call):
                    across = max(across, len(live))
                live |= set(Q.uses(q))
        room[pre] = None if across < 0 else max(0, saved - across)
        for b in body:
            if across < 0 or b not in homes:         # a loop with a call: only its own blocks
                homes[b] = pre
    return homes, room


def jumps_to(t: Q.Term, h: int) -> bool:
    """Is t an unconditional jump to h?"""
    return isinstance(t, Q.Jump) and t.target == h


def rotated_layout(f: Q.Function) -> tuple[list[int], set[int]]:
    """The order of ``layout`` (except that a trace goes on into the successor
    that stays inside more loops, and into the other successor when that one
    is placed already), with loops rotated so that the edge
    back to the top of each loop is a conditional branch rather than a jump
    (doc/21-backopt.md §1).

    A loop placed as ``P, H, …, E, …, L`` (P outside the loop, L ending in
    ``jump H``, E a branch out of the loop or on to the next block) becomes
    ``P, …, L, H, …, E``: L falls into H, and E branches back to the new top,
    so the jump per iteration is gone; P jumps to H once per entry instead.
    The rotation is kept only if it lowers the cost of the order: the jumps
    left, each weighted 10^d where d is the number of loops that contain both
    ends of its edge (at most 9).

    Also returns the branches that should branch to their else and jump to
    their then, where neither successor comes next: the jump goes to the
    colder successor (the one outside more loops).
    """
    loops = natural_loops(f)

    def weight(a: int, b: int) -> int:
        """10^d for an edge a -> b inside d loops; capped, as the OCaml port's ints are."""
        n = min(9, sum(1 for _, body in loops if a in body and b in body))
        return int(10 ** n)

    order = weighted_trace(f, weight)
    if not loops:
        return order, set()
    order = rotate_loops(f, loops, order, weight)

    # A branch with neither successor next: jump to the colder one.
    flip: set[int] = set()
    for k, b in enumerate(order):
        t = f.blocks[b].term
        nxt = order[k + 1] if k + 1 < len(order) else None
        if isinstance(t, Q.Branch) and nxt not in (t.then, t.else_) \
                and weight(b, t.else_) > weight(b, t.then):
            flip.add(b)
    return order, flip


def weighted_trace(f: Q.Function, weight: Callable[[int, int], int]) -> list[int]:
    """The greedy trace of ``layout``, but a branch continues into the successor
    whose edge weighs more (the else on a tie), or into the other if that one
    is placed already."""
    order: list[int] = []
    placed: set[int] = set()
    for start in reachable(f):
        b = start
        while b not in placed:
            order.append(b)
            placed.add(b)
            t = f.blocks[b].term
            if isinstance(t, Q.Branch):
                if weight(b, t.else_) >= weight(b, t.then):
                    first, second = t.else_, t.then
                else:
                    first, second = t.then, t.else_
                b = first if first not in placed else second
            elif isinstance(t, Q.Jump):
                b = t.target
            else:
                break
    return order


def rotate_loops(f: Q.Function, loops: list[tuple[int, set[int]]], order: list[int],
                 weight: Callable[[int, int], int]) -> list[int]:
    """Rotate each loop in ``order`` whose rotation lowers the cost (see ``rotated_layout``)."""
    inner: dict[int, int] = {}            # the innermost loop of each block
    for h, body in loops:
        for b in body:
            inner.setdefault(b, h)

    def cost(order: list[int]) -> int:
        """The jumps an order leaves, each weighted by its edge."""
        total = 0
        for k, b in enumerate(order):
            nxt = order[k + 1] if k + 1 < len(order) else None
            t = f.blocks[b].term
            if isinstance(t, Q.Jump) and t.target != nxt:
                total += weight(b, t.target)
            elif isinstance(t, Q.Branch) and nxt not in (t.then, t.else_):
                total += min(weight(b, t.then), weight(b, t.else_))
        return total

    for h, body in loops:
        # The run of the loop's blocks that starts at H, entered from outside the loop.
        pos = order.index(h)
        if pos == 0 or order[pos - 1] in body:
            continue
        end = pos
        while end < len(order) and order[end] in body:
            end += 1
        run = order[pos:end]

        # L: the first block of the run that jumps back to H.
        latch = next((k for k, b in enumerate(run) if jumps_to(f.blocks[b].term, h)), None)
        if latch is None:
            continue
        top, rest = run[:latch + 1], run[latch + 1:]

        # E: the last branch before L, in this loop, whose other successor leaves the loop.
        for e in range(len(top) - 2, -1, -1):
            t = f.blocks[top[e]].term
            if not isinstance(t, Q.Branch) or inner[top[e]] != h:
                continue
            nxt = top[e + 1]
            if t.else_ == nxt:
                other: int | None = t.then
            elif t.then == nxt:
                other = t.else_
            else:
                other = None
            if other is None or other in body:
                continue
            candidate = order[:pos] + rest + top[e + 1:] + top[:e + 1] + order[end:]
            if cost(candidate) < cost(order):
                order = candidate
            break
    return order
