"""Shaping the control-flow graph: unreachable blocks, critical edges, order.

Lowering leaves blocks behind that nothing jumps to (the code after an
``Exit`` or a ``Break``). They would confuse the dominator computation —
a block that cannot be reached has no dominator — so they go first.

An edge is critical if it leaves a block with several successors and
enters a block with several predecessors. No instruction can be placed on
such an edge without affecting other paths, and SSA destruction must place
copies on edges, so every critical edge gets a block of its own.
"""

from __future__ import annotations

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
    preds = Q.predecessors(f)
    made: list[tuple[int, int, int]] = []
    for b in list(f.blocks.values()):
        t = b.term
        if not isinstance(t, Q.Branch):
            continue
        for attr in ("then", "else_"):
            s = getattr(t, attr)
            if len(preds[s]) > 1:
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


# ------------------------------------------------- -O: loops rotated in the order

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


def jumps_to(t: Q.Term, h: int) -> bool:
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
    inner: dict[int, int] = {}
    for h, body in loops:
        for b in body:
            inner.setdefault(b, h)

    def weight(a: int, b: int) -> int:                    # capped, as the OCaml port's ints are
        n = min(9, sum(1 for _, body in loops if a in body and b in body))
        return int(10 ** n)

    order: list[int] = []
    placed: set[int] = set()
    for start in reachable(f):
        b = start
        while b not in placed:
            order.append(b)
            placed.add(b)
            t = f.blocks[b].term
            if isinstance(t, Q.Branch):
                # the successor that stays in more loops first, the else on a tie
                first, second = ((t.else_, t.then) if weight(b, t.else_) >= weight(b, t.then)
                                 else (t.then, t.else_))
                b = first if first not in placed else second
            elif isinstance(t, Q.Jump):
                b = t.target
            else:
                break
    if not loops:
        return order, set()

    def cost(order: list[int]) -> int:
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
        pos = order.index(h)
        if pos == 0 or order[pos - 1] in body:
            continue
        end = pos
        while end < len(order) and order[end] in body:
            end += 1
        run = order[pos:end]
        latch = next((k for k, b in enumerate(run) if jumps_to(f.blocks[b].term, h)), None)
        if latch is None:
            continue
        top, rest = run[:latch + 1], run[latch + 1:]
        for e in range(len(top) - 2, -1, -1):
            t = f.blocks[top[e]].term
            if not isinstance(t, Q.Branch) or inner[top[e]] != h:
                continue
            nxt = top[e + 1]
            other = t.then if t.else_ == nxt else t.else_ if t.then == nxt else None
            if other is None or other in body:
                continue
            cand = order[:pos] + rest + top[e + 1:] + top[:e + 1] + order[end:]
            if cost(cand) < cost(order):
                order = cand
            break
    flip: set[int] = set()
    for k, b in enumerate(order):
        t = f.blocks[b].term
        nxt = order[k + 1] if k + 1 < len(order) else None
        if isinstance(t, Q.Branch) and nxt not in (t.then, t.else_) \
                and weight(b, t.else_) > weight(b, t.then):
            flip.add(b)
    return order, flip
