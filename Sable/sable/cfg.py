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
