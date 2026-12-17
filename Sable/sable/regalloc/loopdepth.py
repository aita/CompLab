"""The loop nesting depth of every instruction: the weight of the spill costs.

Chaitin's spill cost counts the uses and definitions of a temp, each weighted
by 10 to the depth of the loops around it (``spill_weight``), since a loop is
guessed to go round ten times. The depth comes from the natural loops of the
instruction graph (Appel, Modern Compiler Implementation, §18.1); the book
explains it in doc/08-regalloc.md §5 and §9.

Entry points: ``loop_depth``, ``spill_weight``, ``calls_itself``.
"""

from __future__ import annotations

from ..assem import Instr, LabelI, Oper
from ..liveness import successors

# Chaitin's guess of how often a loop goes round.
LOOP_WEIGHT = 10.0

# 10.0 ** 309 overflows a float: a deeper nest weighs as much as this one.
MAX_WEIGHT_EXPONENT = 300


def spill_weight(depth: int) -> float:
    """The weight of one use or definition at loop depth ``depth``."""
    return LOOP_WEIGHT ** min(depth, MAX_WEIGHT_EXPONENT)


def loop_depth(code: list[Instr], recursion: bool = False) -> list[int]:
    """The loop nesting depth of every instruction, from the natural loops of the
    instruction graph.

    An edge from ``k`` to a label ``h`` is a loop's back edge only if ``h``
    dominates ``k`` (every path from the entry to ``k`` passes ``h``). The
    candidates are the edges that go back to an instruction still on the stack
    of a depth-first walk from the entry: every back edge is one, whatever the
    order of the code. (A rotated loop, doc/21-backopt.md §1, goes back by
    falling through into its header, which comes after the latch.) A backward
    jump that is not a back edge, such as the jump from a then-part that the
    layout put after its join, adds no depth. The loop's body is every
    instruction that reaches ``k`` without passing ``h``, plus ``h`` itself
    (Appel §18.1).

    With ``recursion`` (advanced: -O only), a loop whose every iteration
    calls the routine itself adds no depth (the call is on every path from
    the header to the back edge). Each iteration then starts an invocation,
    so over the whole run the loop goes round at most once per invocation,
    not ten times: the loop that tail recursion leaves (doc/21-backopt.md §5)
    in hanoi's ``Move`` (doc/08-regalloc.md §9).
    """
    succ = successors(code)
    pred: list[list[int]] = [[] for _ in code]
    for n, ss in enumerate(succ):
        for m in ss:
            pred[m].append(n)
    retreating = _retreating_edges(succ)
    me = code[0].label if recursion and code and isinstance(code[0], LabelI) else None

    depth = [0] * len(code)
    outside: dict[int, set[int]] = {}        # header -> what the entry reaches without it
    for k, ss in enumerate(succ):
        for h in ss:
            if (k, h) not in retreating or not isinstance(code[h], LabelI):
                continue
            if h not in outside:
                outside[h] = _reachable_without(succ, h)
            if k in outside[h]:
                continue                     # h does not dominate k: not a loop
            body = _loop_body(pred, h, k)
            if any(calls_itself(code[c], me) and not _reaches(succ, h, k, body, c) for c in body):
                continue                     # at most once per invocation (doc/08-regalloc.md §9)
            for n in body:
                depth[n] += 1
    return depth


def _retreating_edges(succ: list[list[int]]) -> set[tuple[int, int]]:
    """The edges of a depth-first walk from instruction 0 that go back to an
    instruction still on the walk's stack."""
    retreating: set[tuple[int, int]] = set()
    if not succ:
        return retreating
    unseen, on_stack, done = 0, 1, 2
    state = [unseen] * len(succ)
    stack: list[tuple[int, int]] = [(0, 0)]         # (node, index of the next successor to visit)
    state[0] = on_stack
    while stack:
        n, k = stack.pop()
        if k < len(succ[n]):
            stack.append((n, k + 1))
            m = succ[n][k]
            if state[m] == unseen:
                state[m] = on_stack
                stack.append((m, 0))
            elif state[m] == on_stack:
                retreating.add((n, m))
        else:
            state[n] = done
    return retreating


def _reachable_without(succ: list[list[int]], h: int) -> set[int]:
    """The instructions reached from the entry on paths that avoid ``h``."""
    seen: set[int] = set()
    todo = [0] if succ and h != 0 else []
    while todo:
        n = todo.pop()
        if n in seen or n == h:
            continue
        seen.add(n)
        todo.extend(succ[n])
    return seen


def _loop_body(pred: list[list[int]], h: int, k: int) -> set[int]:
    """The natural loop of the back edge k -> h: ``h`` and everything that
    reaches ``k`` without passing ``h``."""
    body, todo = {h}, [k]
    while todo:
        n = todo.pop()
        if n not in body:
            body.add(n)
            todo.extend(pred[n])
    return body


def _reaches(succ: list[list[int]], h: int, k: int, body: set[int], avoid: int) -> bool:
    """Whether k is reached from h inside ``body`` without passing ``avoid``."""
    seen, todo = set(), [h]
    while todo:
        n = todo.pop()
        if n in seen or n == avoid or n not in body:
            continue
        if n == k:
            return True
        seen.add(n)
        todo.extend(succ[n])
    return False


def calls_itself(i: Instr, me: str | None) -> bool:
    """Whether i is a call of the routine ``me`` (jal, call or bl, as the selectors write it)."""
    if me is None or not isinstance(i, Oper) or i.jumps is not None:
        return False
    w = i.asm.split()
    return len(w) == 2 and w[0] in ("jal", "call", "bl") and w[1] == me
