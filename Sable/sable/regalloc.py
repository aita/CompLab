"""Iterated register coalescing (George and Appel, 1996; Appel, ch. 11).

The algorithm, as the book gives it::

    Build ─► MakeWorklist ─► repeat { Simplify | Coalesce | Freeze | SelectSpill }
          ─► AssignColors ─► (actual spills?) RewriteProgram and start again

* **Simplify** removes a node of insignificant degree (< K) that is not
  move-related and pushes it on the select stack.
* **Coalesce** merges the two ends of a move when that cannot make the graph
  uncolourable: Briggs's test (the merged node has fewer than K neighbours of
  significant degree) for two virtual temps, George's test (every neighbour
  of the virtual temp already interferes with the register, or has
  insignificant degree) when one end is a machine register.
* **Freeze** gives up on the moves of a low-degree node so it can be simplified.
* **SelectSpill** picks a potential spill by Chaitin's cost: uses and
  definitions weighted by 10 to the loop depth, divided by the degree.
* **AssignColors** pops the stack; a node with no colour left is an actual
  spill, and the program is rewritten with a load before each use and a
  store after each definition, in fresh temps of tiny live ranges.

Machine registers are precoloured nodes of infinite degree. The callee-saved
registers are moved into temps at entry and back at exit by instruction
selection, so this allocator decides by itself whether saving one is worth
it: coalesced, the moves vanish; spilled, they become a save and a restore.

At -O (``tuned``), a spilled temp that holds a constant or an address is built
again before each use instead of going to a frame slot (rematerialisation,
Chaitin and Briggs), when that costs no more, and AssignColors prefers the
colour at the other end of a move (biased colouring), unless that spills more than
the first free colour would: doc/08-regalloc.md §12.
"""

from __future__ import annotations

import heapq
from dataclasses import dataclass, field
from typing import Any, Literal

from . import assem as R
from . import quad as Q
from .assem import Instr, LabelI, MoveI, Oper
from .liveness import liveness, successors
from .naive import new_spill_slot
from .target import Target, default as default_target

# The degree of a machine register: larger than any K, so it is never simplified.
INF = 1 << 60

# The steps of the algorithm, as the visualiser's event stream names them.
type EventKind = Literal["round", "simplify", "coalesce", "constrain", "freeze", "potential-spill",
                         "actual-spill", "select", "callee-saved"]


@dataclass(slots=True)
class Event:
    """One step of the algorithm, for --viz."""
    kind: EventKind
    node: int | None = None
    other: int | None = None
    note: str = ""


@dataclass(slots=True)
class Result:
    """What the allocator returns for one routine."""
    code: list[Instr]               # the final program, over temps
    colour: dict[int, int]          # virtual temp -> machine register
    rounds: int
    spilled: list[int]
    coalesced: int
    events: list[Event] = field(default_factory=list)
    cert: dict[str, Any] = field(default_factory=dict)
    graphs: list[dict[str, Any]] = field(default_factory=list)     # one per round
    rebuilt: dict[int, tuple[Oper, list[int]]] = field(default_factory=dict)   # rematerialised: see remat_json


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

    With ``recursion`` (-O), a loop whose every iteration calls the routine
    itself adds no depth (the call is on every path from the header to the
    back edge). Each iteration then starts an invocation, so over the whole
    run the loop goes round at most once per invocation, not ten times: the
    loop that tail recursion leaves (doc/21-backopt.md §5) in hanoi's ``Move``
    (doc/08-regalloc.md §9).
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


class MinSet:
    """A set of temps that also hands out its smallest member quickly.

    Simplify always takes the smallest node, so the order of the whole run does not
    depend on how Python orders a set; ``min`` over the set each time made it quadratic.
    The heap may hold numbers that have left the set (or the same number twice): they
    are skipped when they come to the top.
    """

    def __init__(self) -> None:
        self.items: set[int] = set()
        self.heap: list[int] = []

    def add(self, n: int) -> None:
        """Put ``n`` in the set."""
        if n not in self.items:
            self.items.add(n)
            heapq.heappush(self.heap, n)

    def discard(self, n: int) -> None:
        """Take ``n`` out of the set, if it is there; its heap entry stays until it surfaces."""
        self.items.discard(n)

    def __contains__(self, n: object) -> bool:
        return n in self.items

    def __bool__(self) -> bool:
        return bool(self.items)

    def pop_min(self) -> int:
        """Remove and return the smallest member (the set must not be empty)."""
        while True:
            n = heapq.heappop(self.heap)
            if n in self.items:
                self.items.remove(n)
                return n


class IRC:
    """One round of iterated register coalescing over one register class.

    ``run`` builds the interference graph of ``code``, empties the worklists,
    and colours the temps with ``colours``; afterwards ``color`` maps each
    coloured temp to its register and ``spilled`` lists the actual spills.
    ``no_spill`` are temps made by an earlier round's spill code, which are
    spilled only as a last resort. The names of the worklists and sets are
    the book's.
    """

    def __init__(self, code: list[Instr], colours: list[int], no_spill: set[int],
                 events: list[Event], snapshots: bool = True,
                 saves: dict[int, int] | None = None, opened: set[int] | None = None,
                 tuned: bool = False, remat: dict[int, int] | None = None,
                 member: set[int] | None = None, phys: int = 32) -> None:
        # tuned, saves and opened are -O's (doc/08-regalloc.md §6, §9); without them
        # the allocation is the book's, as Lean's sablec does it at -O0
        self.tuned = tuned
        # several register classes (doc/23-real.md §5): this graph has only the temps
        # in ``member`` (None: all of them); temps below ``phys`` are registers
        self.member = member
        self.phys = phys
        # -O: temps that can be computed again at each use -> the instructions that takes
        # (doc/08-regalloc.md §12); ``cheap`` are those for which that costs no more than a slot
        self.remat = remat or {}
        self.cheap: set[int] = set()
        self.snapshots = snapshots
        self.saves = saves or {}        # callee-saved register -> the temp that keeps it
        self.keeps = {t: r for r, t in self.saves.items()}
        # The order in which colours are tried: the free ones, then the callee-saved
        # registers that an earlier round already saves (they cost no more), then the
        # callee-saved registers that would need a save.
        opened = opened or set()
        free = [c for c in colours if c not in self.saves and c not in opened]
        already_saved = [c for c in colours if c in opened]
        need_save = [c for c in colours if c in self.saves and c not in opened]
        self.order = free + already_saved + need_save
        self.code = code
        self.colours = colours
        self.K = len(colours)
        self.no_spill = no_spill
        self.ev = events
        # Machine registers that a virtual temp may be merged with.
        self.mergeable = set(colours)

        self.precolored: set[int] = set()
        self.initial: set[int] = set()
        self.simplify_wl = MinSet()
        self.freeze_wl: set[int] = set()
        self.spill_wl: set[int] = set()
        # Lower bounds of the spill priorities of the nodes in spill_wl; see select_spill.
        self.spill_heap: list[tuple[tuple[bool, float], int]] = []
        self.spilled: list[int] = []
        self.coalesced: set[int] = set()
        self.colored: set[int] = set()
        self.stack: list[int] = []
        self.on_stack: set[int] = set()

        self.coalesced_moves: set[int] = set()
        self.constrained_moves: set[int] = set()
        self.frozen_moves: set[int] = set()
        self.worklist_moves: set[int] = set()
        self.active_moves: set[int] = set()

        self.adj_set: set[tuple[int, int]] = set()
        self.adj_list: dict[int, set[int]] = {}
        self.degree: dict[int, int] = {}
        self.move_list: dict[int, set[int]] = {}
        self.moves: list[MoveI] = []
        self.alias: dict[int, int] = {}
        self.color: dict[int, int] = {}
        self.cost: dict[int, float] = {}
        self.snap: dict[str, Any] = {}

    def node(self, n: int) -> None:
        """Add temp ``n`` to the graph, once: a register is precoloured, a virtual temp initial."""
        if n in self.degree:
            return
        self.adj_list[n] = set()
        self.move_list[n] = set()
        if n < self.phys:
            self.precolored.add(n)
            self.degree[n] = INF
            self.color[n] = n
        else:
            self.initial.add(n)
            self.degree[n] = 0
            self.cost[n] = 0.0

    def add_edge(self, u: int, v: int) -> None:
        """Make ``u`` and ``v`` interfere (AddEdge); a register keeps no adjacency list."""
        if u == v or (u, v) in self.adj_set:
            return
        self.adj_set.add((u, v))
        self.adj_set.add((v, u))
        if u not in self.precolored:
            self.adj_list[u].add(v)
            self.degree[u] += 1
        if v not in self.precolored:
            self.adj_list[v].add(u)
            self.degree[v] += 1

    def build(self, live_out: list[set[int]], depth: list[int] | None = None) -> None:
        """Build: the nodes, their spill costs, the interference edges and the moves."""
        if depth is None:
            depth = loop_depth(self.code, recursion=self.tuned)
        self.add_nodes_and_costs(depth)
        self.add_interference(live_out)

    def add_nodes_and_costs(self, depth: list[int]) -> None:
        """Every temp of this class becomes a node; a virtual temp's spill cost is
        its uses and definitions, each weighted by 10 to its loop depth."""
        member, phys = self.member, self.phys
        used: dict[int, float] = {}                 # rematerialisable temp -> weighted uses
        count: dict[int, int] = {}                  # temp -> number of uses
        made: dict[int, tuple[Instr, float]] = {}   # rematerialisable temp -> its definition, weighted
        for k, i in enumerate(self.code):
            w = 10.0 ** min(depth[k], 300)
            for n in (*R.defs(i), *R.uses(i)):
                if member is not None and n not in member:
                    continue
                self.node(n)
                if n >= phys:
                    self.cost[n] += w
            for n in R.uses(i):
                count[n] = count.get(n, 0) + 1
                if n in self.remat:
                    used[n] = used.get(n, 0.0) + w
            for n in R.defs(i):
                if n in self.remat:
                    made[n] = (i, w)
        self.cost_rematerialisation(used, count, made)

    def cost_rematerialisation(self, used: dict[int, float], count: dict[int, int],
                               made: dict[int, tuple[Instr, float]]) -> None:
        """-O: a temp that is cheaper to compute again at each use than to spill
        gets that lower cost, and goes into ``cheap`` (§12)."""
        member = self.member

        def saved(n: int) -> float:
            """What goes with n's definition: the instruction, and for a move from a
            temp used nowhere else, what goes with that temp's (dead_defs). Along a
            chain of moves w1 + (w2 + (... + w * size)), summed from the far end as
            the recursive definition would (a loop: a long chain needs no stack)."""
            ws: list[float] = []
            while True:
                i, w = made[n]
                if not isinstance(i, MoveI):
                    total = w * self.remat[n]
                    break
                ws.append(w)
                if count[i.src] != 1:
                    total = 0.0
                    break
                n = i.src
            for w in reversed(ws):
                total = w + total
            return total

        # Spilled, a temp in remat costs its instruction before each use, no store, and
        # its definition goes: when that is no more than a store and the loads, that is
        # its cost (§12)
        for n, size in self.remat.items():
            if member is not None and n not in member:
                continue
            again = max(used.get(n, 0.0) * size - saved(n), 0.0)
            if again <= self.cost[n]:
                self.cost[n] = again
                self.cheap.add(n)

    def add_interference(self, live_out: list[set[int]]) -> None:
        """The edges by Appel's rule (liveness.py), and the moves that may be coalesced."""
        member, phys = self.member, self.phys
        # The inner loop runs once per (definition, live temp): add_edge is inlined here.
        adj_set, adj_list, degree, pre = self.adj_set, self.adj_list, self.degree, self.precolored
        for k, i in enumerate(self.code):
            d = R.defs(i)
            live = live_out[k]
            if member is not None:
                d = [x for x in d if x in member]
                live = live & member
                if isinstance(i, MoveI) and i.dst not in member:
                    continue
            if isinstance(i, MoveI):
                live = live - {i.src}
                mergeable = all(t >= phys or t in self.mergeable for t in (i.src, i.dst))
                m = len(self.moves)
                self.moves.append(i)
                if mergeable and i.src != i.dst:
                    self.move_list[i.src].add(m)
                    self.move_list[i.dst].add(m)
                    self.worklist_moves.add(m)
            for x in d:
                x_free = x not in pre
                for y in (*live, *d):
                    if x == y or (x, y) in adj_set:
                        continue
                    adj_set.add((x, y))
                    adj_set.add((y, x))
                    if x_free:
                        adj_list[x].add(y)
                        degree[x] += 1
                    if y not in pre:
                        adj_list[y].add(x)
                        degree[y] += 1

    def adjacent(self, n: int) -> set[int]:
        """n's neighbours that are still in the graph."""
        return self.adj_list[n] - self.on_stack - self.coalesced

    def node_moves(self, n: int) -> set[int]:
        """n's moves that may still be coalesced."""
        return self.move_list[n] & (self.active_moves | self.worklist_moves)

    def move_related(self, n: int) -> bool:
        """Whether n has a move that may still be coalesced."""
        return bool(self.node_moves(n))

    def make_worklist(self) -> None:
        """Sort the virtual temps into the spill, freeze and simplify worklists."""
        for n in sorted(self.initial):
            if self.degree[n] >= self.K:
                self.to_spill_wl(n)
            elif self.move_related(n):
                self.freeze_wl.add(n)
            else:
                self.simplify_wl.add(n)
        self.initial.clear()

    def simplify(self) -> None:
        """Push the smallest node of insignificant degree on the select stack."""
        n = self.simplify_wl.pop_min()
        self.stack.append(n)
        self.on_stack.add(n)
        self.ev.append(Event("simplify", n))
        for m in self.adjacent(n):
            self.decrement_degree(m)

    def decrement_degree(self, m: int) -> None:
        """One neighbour of m is gone: at degree K - 1, m may now be simplified or frozen."""
        if m in self.precolored:
            return
        d = self.degree[m]
        self.degree[m] = d - 1
        if d == self.K:
            self.enable_moves({m} | self.adjacent(m))
            self.spill_wl.discard(m)
            if self.move_related(m):
                self.freeze_wl.add(m)
            else:
                self.simplify_wl.add(m)

    def enable_moves(self, nodes: set[int]) -> None:
        """The moves of ``nodes`` that waited for a degree to fall may be tried again."""
        for n in nodes:
            for m in self.node_moves(n):
                if m in self.active_moves:
                    self.active_moves.remove(m)
                    self.worklist_moves.add(m)

    def get_alias(self, n: int) -> int:
        """The node that n was coalesced into, through every merge."""
        while n in self.coalesced:
            n = self.alias[n]
        return n

    def add_worklist(self, u: int) -> None:
        """A node with no moves left and insignificant degree moves to the simplify worklist."""
        if u not in self.precolored and not self.move_related(u) and self.degree[u] < self.K:
            self.freeze_wl.discard(u)
            self.simplify_wl.add(u)

    def ok(self, t: int, r: int) -> bool:
        """George's test for one neighbour t of a temp to be merged with register r."""
        return self.degree[t] < self.K or t in self.precolored or (t, r) in self.adj_set

    def conservative(self, nodes: set[int]) -> bool:
        """Briggs's test: fewer than K of ``nodes`` have significant degree."""
        return sum(1 for n in nodes if self.degree[n] >= self.K) < self.K

    def coalesce(self) -> None:
        """Try the smallest move of the worklist: merge its ends, give it up as
        constrained, or set it aside until a degree falls."""
        m = min(self.worklist_moves)
        self.worklist_moves.remove(m)
        mv = self.moves[m]
        x, y = self.get_alias(mv.dst), self.get_alias(mv.src)
        u, v = (y, x) if y in self.precolored else (x, y)      # a register end is u
        if u == v:
            self.coalesced_moves.add(m)
            self.add_worklist(u)
            self.ev.append(Event("coalesce", u, v, "same"))
        elif v in self.precolored or (u, v) in self.adj_set:
            self.constrained_moves.add(m)
            self.add_worklist(u)
            self.add_worklist(v)
            self.ev.append(Event("constrain", u, v))
        elif self.can_merge(u, v):
            self.coalesced_moves.add(m)
            self.combine(u, v)
            self.add_worklist(u)
            self.ev.append(Event("coalesce", u, v, "George" if u in self.precolored else "Briggs"))
        else:
            self.active_moves.add(m)

    def can_merge(self, u: int, v: int) -> bool:
        """George's test when u is a register, Briggs's when both are virtual."""
        if u in self.precolored:
            return all(self.ok(t, u) for t in self.adjacent(v))
        return self.conservative(self.adjacent(u) | self.adjacent(v))

    def combine(self, u: int, v: int) -> None:
        """Merge v into u: v's edges, moves and cost become u's."""
        if v in self.freeze_wl:
            self.freeze_wl.remove(v)
        else:
            self.spill_wl.discard(v)
        self.coalesced.add(v)
        self.alias[v] = u
        self.move_list[u] |= self.move_list[v]
        self.enable_moves({v})
        self.cost[u] = self.cost.get(u, 0.0) + self.cost.get(v, 0.0)
        if v in self.no_spill:
            self.no_spill.add(u)
        for t in self.adjacent(v):
            self.add_edge(t, u)
            self.decrement_degree(t)
        if u in self.spill_wl:
            heapq.heappush(self.spill_heap, (self.priority(u), u))   # u's degree may have grown
        if u not in self.precolored and self.degree[u] >= self.K and u in self.freeze_wl:
            self.freeze_wl.remove(u)
            self.to_spill_wl(u)

    def freeze(self) -> None:
        """Give up the moves of the smallest low-degree move-related node, so it can be simplified."""
        u = min(self.freeze_wl)
        self.freeze_wl.remove(u)
        self.simplify_wl.add(u)
        self.ev.append(Event("freeze", u))
        self.freeze_moves(u)

    def freeze_moves(self, u: int) -> None:
        """Freeze every move of u; the other end may become simplifiable."""
        for m in self.node_moves(u):
            mv = self.moves[m]
            x, y = mv.dst, mv.src
            v = self.get_alias(x) if self.get_alias(y) == self.get_alias(u) else self.get_alias(y)    # the other end
            self.active_moves.discard(m)
            self.frozen_moves.add(m)
            if v not in self.precolored and not self.node_moves(v) and self.degree[v] < self.K:
                self.freeze_wl.discard(v)
                self.simplify_wl.add(v)

    def priority(self, n: int) -> tuple[bool, float]:
        """Spill the cheapest per edge removed; a temp made by an earlier spill only last
        (compared first, so no cost, however deep its loop, outranks it)."""
        return n in self.no_spill, self.cost[n] / max(self.degree[n], 1)

    def to_spill_wl(self, n: int) -> None:
        """Put n on the spill worklist (and its priority on the heap)."""
        self.spill_wl.add(n)
        heapq.heappush(self.spill_heap, (self.priority(n), n))

    def select_spill(self) -> None:
        """Take the node of least cost/degree (the smallest number on a tie).

        Scanning spill_wl every time is quadratic, so the candidates sit in a heap.  A
        node's priority only grows while it waits (its degree falls), except when
        Combine merges into it, and then it is pushed again: so every entry is at most
        the node's priority now.  An entry whose node has left the worklist is dropped;
        one that is out of date goes back with the priority of now.  The first entry
        that is up to date is the minimum, exactly as a scan would find it.
        """
        while True:
            p, m = heapq.heappop(self.spill_heap)
            if m not in self.spill_wl:
                continue
            q = self.priority(m)
            if q == p:
                break
            heapq.heappush(self.spill_heap, (q, m))
        self.spill_wl.remove(m)
        self.simplify_wl.add(m)
        self.ev.append(Event("potential-spill", m, note=f"cost {self.priority(m)[1]:.3g}"))
        self.freeze_moves(m)

    def assign_colors(self) -> None:
        """AssignColors: colour the stack, give coalesced temps their alias's
        colour, and weigh the callee-saved registers."""
        if self.tuned:
            self.paint_biased_if_no_worse()
        else:
            self.paint(False)
        for n in self.coalesced:
            a = self.get_alias(n)
            if a in self.color:
                self.color[n] = self.color[a]
        self.weigh_callee_saved()

    def paint_biased_if_no_worse(self) -> None:
        """Biased colouring (§12) can leave a temp without a colour that the first
        free colour would have coloured: keep it only when its spills cost no more."""
        stack, colored, color, first_event = list(self.stack), set(self.colored), dict(self.color), len(self.ev)
        self.paint(True)
        if not self.spilled:
            return
        lost = sum(self.cost[n] for n in self.spilled)
        biased = (self.colored, self.color, self.spilled, self.ev[first_event:])

        # Colour again, from the same stack, with the first free colour every time.
        self.stack, self.colored, self.color = list(stack), set(colored), dict(color)
        self.on_stack = set(self.stack)
        self.spilled = []
        del self.ev[first_event:]
        self.paint(False)

        if not sum(self.cost[n] for n in self.spilled) < lost:
            self.colored, self.color, self.spilled = biased[0], biased[1], biased[2]
            del self.ev[first_event:]
            self.ev.extend(biased[3])

    def paint(self, bias: bool) -> None:
        """Pop the stack and colour (Select, the first half of AssignColors)."""
        while self.stack:
            n = self.stack.pop()
            self.on_stack.discard(n)
            ok = list(self.order)               # the colours no coloured neighbour has
            for w in self.adj_list[n]:
                a = self.get_alias(w)
                if a in self.colored or a in self.precolored:
                    c = self.color[a]
                    if c in ok:
                        ok.remove(c)
            if not ok:
                self.spilled.append(n)
                self.ev.append(Event("actual-spill", n))
            else:
                # a temp that keeps a callee-saved register takes that register when it is free
                c = self.keeps.get(n, -1)
                c = c if c in ok else self.biased(n, ok) if bias else ok[0]
                self.colored.add(n)
                self.color[n] = c
                self.ev.append(Event("select", n, c))

    def biased(self, n: int, ok: list[int]) -> int:
        """-O: a colour that makes one of n's moves (those not coalesced) go: the
        colour of the other end, when that is coloured; else one of the colours of
        the other ends of that end's moves (Briggs's biased colouring, with one step
        of look-ahead, doc/08-regalloc.md §12). Never a callee-saved register that
        would have to be saved; without any, the first colour."""
        later: list[int] = []
        for m in sorted(self.move_list[n]):
            mv = self.moves[m]
            for x in (mv.dst, mv.src):
                a = self.get_alias(x)
                if a == n:
                    continue
                if a in self.colored or a in self.precolored:
                    c = self.color[a]
                    if c in ok and c not in self.saves:
                        return c
                elif a not in later:
                    later.append(a)
        for a in later:
            for m in sorted(self.move_list[a]):
                mv = self.moves[m]
                for x in (mv.dst, mv.src):
                    b = self.get_alias(x)
                    if b != a and b != n and (b in self.colored or b in self.precolored):
                        c = self.color[b]
                        if c in ok and c not in self.saves:
                            return c
        return ok[0]

    def weigh_callee_saved(self) -> None:
        """Spill the temps of a callee-saved colour instead of saving the register
        when that costs no more (doc/08-regalloc.md §6).

        A callee-saved register costs its save and restore once per invocation:
        the spill of the temp that keeps its value (``saves``), whose cost the
        loop depth of the entry and the exits weighs as for any temp. Once that
        temp is spilled in this round, the register is free for others; if the
        temps coloured with it would cost no more to spill than the save and
        restore together, they are spilled instead and the keeping temp is not,
        so that it coalesces with its register in the next round. Temps made by
        an earlier spill cannot be spilled again, so a register they use stays.
        """
        for r, keep in self.saves.items():
            if keep not in self.spilled or keep in self.no_spill:
                continue
            users = sorted(n for n in self.colored if self.color[n] == r and n not in self.coalesced)
            if not users or any(n in self.no_spill for n in users):
                continue
            if sum(self.cost[n] for n in users) <= self.cost[keep]:
                self.spilled = [n for n in self.spilled if n != keep] + users
                for n in users:
                    self.colored.discard(n)
                self.ev.append(Event("callee-saved", r, note=f"spill {len(users)} rather than save"))

    def snapshot(self) -> dict[str, Any]:
        """The graph as Build made it, for the visualiser."""
        virt = sorted(n for n in self.degree if n >= self.phys)
        edges = sorted((u, v) for u, v in self.adj_set if self.phys <= u < v)
        pre = {n: sorted(v for v in self.adj_list[n] if v < self.phys) for n in virt}
        moves = sorted({(m.dst, m.src) for k, m in enumerate(self.moves) if k in self.worklist_moves})
        return {"nodes": virt, "edges": edges, "precolored": pre, "moves": moves,
                "cost": {n: self.cost[n] for n in virt}, "K": self.K, "colours": self.colours}

    def run(self, live: list[set[int]] | None = None, depth: list[int] | None = None) -> None:
        """The whole round: Build, MakeWorklist, the loop of the four steps, AssignColors."""
        self.build(liveness(self.code) if live is None else live, depth)
        if self.snapshots:
            self.snap = self.snapshot()
        self.make_worklist()
        while self.simplify_wl or self.worklist_moves or self.freeze_wl or self.spill_wl:
            if self.simplify_wl:
                self.simplify()
            elif self.worklist_moves:
                self.coalesce()
            elif self.freeze_wl:
                self.freeze()
            else:
                self.select_spill()
        self.assign_colors()


def remat_values(code: list[Instr], target: Target, phys: int = 32) -> dict[int, Oper]:
    """The virtual temps whose value an instruction can compute again anywhere
    (-O, doc/08-regalloc.md §12): a temp with one definition that is
    ``target.remat`` (a constant, a symbol's address, a frame address), or a
    move from such a temp, which holds the same value. Each maps to that
    instruction."""
    count: dict[int, int] = {}
    where: dict[int, Instr] = {}
    for i in code:
        for t in R.defs(i):
            count[t] = count.get(t, 0) + 1
            where[t] = i
    val: dict[int, Oper] = {}
    for t, i in where.items():
        if count[t] == 1 and isinstance(i, Oper) and (target.remat(i) if phys == 32 else target.remat(i, phys)):
            val[t] = i
    changed = True
    while changed:
        changed = False
        for i in code:
            if isinstance(i, MoveI) and i.dst >= phys and count[i.dst] == 1 and i.dst not in val \
                    and i.src in val:
                val[i.dst] = val[i.src]
                changed = True
    return val


def dead_defs(code: list[Instr], spilled: list[int], remat: dict[int, Oper]) -> set[int]:
    """The positions of the definitions that a rematerialised spill removes: the
    one definition of each spilled temp in ``remat``, and then, for a move, the
    definition of its source if nothing else uses that (a chain of moves from a
    constant, as SSA destruction and hoisting leave it)."""
    uses: dict[int, int] = {}
    where: dict[int, int] = {}
    for k, i in enumerate(code):
        for t in R.uses(i):
            uses[t] = uses.get(t, 0) + 1
        for t in R.defs(i):
            where[t] = k
    gone: set[int] = set()
    todo = [t for t in spilled if t in remat]
    while todo:
        t = todo.pop()
        k = where[t]
        if k in gone:
            continue
        gone.add(k)
        i = code[k]
        if isinstance(i, MoveI) and i.src in remat:
            uses[i.src] -= 1
            if uses[i.src] == 0:
                todo.append(i.src)
    return gone


def rewrite(f: Q.Function, code: list[Instr], spilled: list[int], fresh: set[int],
            target: Target | None = None, remat: dict[int, Oper] | None = None,
            cheap: set[int] | None = None,
            rebuilt: dict[int, tuple[Oper, list[int]]] | None = None,
            removed: set[int] | None = None) -> list[Instr]:
    """Spill code: a load before each use and a store after each definition, in
    fresh temps. A spilled temp in ``cheap`` (-O; ``remat`` gives its instruction)
    has no slot: its definition goes, and the instruction that computes it is done
    again before each use. ``rebuilt`` collects, for the certificate, each such
    temp's instruction and the temps of its copies, and ``removed`` the temps
    (not fresh ones) whose definitions go."""
    tg = target or default_target()
    remat = remat or {}
    rebuild = {t: remat[t] for t in spilled if cheap and t in cheap}     # spilled temp -> its instruction
    gone = dead_defs(code, list(rebuild), remat) if rebuild else set()
    if removed is not None:
        removed.update(t for k in gone for t in R.defs(code[k]) if t not in fresh)
    slot = {t: new_spill_slot(f) for t in spilled if t not in rebuild}

    out: list[Instr] = []
    for k, i in enumerate(code):
        if isinstance(i, LabelI):
            out.append(i)
            continue
        if k in gone:
            continue

        # Each spilled temp of this instruction gets a fresh temp, live only around it.
        renamed: dict[int, int] = {}

        def fresh_for(t: int) -> int:
            if t not in renamed:
                renamed[t] = f.new_temp()
                fresh.add(renamed[t])
                if t in f.freal:
                    f.freal.add(renamed[t])
            return renamed[t]

        src = [fresh_for(t) if t in slot or t in rebuild else t for t in R.uses(i)]
        for t in R.uses(i):
            if t in slot:
                out.append(tg.spill_load(renamed[t], slot[t], t in f.freal))
            elif t in rebuild:
                c = rebuild[t]
                # the certificate's "remat" (doc/08-regalloc.md §12) shows the copy and
                # its original: the checker sees that it depends on nothing that changes
                out.append(Oper(c.asm, [renamed[t]], list(c.src), None, c.slot))
                if rebuilt is not None:
                    rebuilt.setdefault(t, (c, []))[1].append(renamed[t])

        dst = [fresh_for(t) if t in slot else t for t in R.defs(i)]
        if isinstance(i, MoveI):
            out.append(MoveI(i.asm, dst[0], src[0]))
        else:
            out.append(Oper(i.asm, dst, src, i.jumps, i.slot))

        for t in R.defs(i):
            if t in slot:
                out.append(tg.spill_store(renamed[t], slot[t], t in f.freal))
    return out


def split_around_calls(f: Q.Function, code: list[Instr], target: Target) -> list[Instr]:
    """-O, on a machine with no callee-saved floating-point register (x86-64,
    doc/08-regalloc.md §13): a real live across a call can only be in memory
    there, and a spilled temp is loaded before every use and stored after every
    definition, also where no call is near. So a temp for which that costs more
    is split around its calls instead: a move to a new temp just before each
    call it is live across, and a move back just after. The new temp lives only
    across calls, where every floating-point register is clobbered, so it is
    spilled (a store before the call and a load after it) and the temp itself
    keeps a register everywhere else.

    Calls that follow each other in straight-line code with no use or
    definition of the temp between them share one save and one restore. The
    cost of the split is a store and a load per such group, weighted by 10 to the
    loop depth, as the allocator weighs spill code; the temp is split only when
    that is less than its own spill cost (its uses and definitions, weighted the
    same way). A temp that can be computed again (rematerialised) is left alone."""
    if target.fcallee or not f.freal:
        return code
    clobbered = set(target.fcaller)
    calls = [k for k, i in enumerate(code)
             if isinstance(i, Oper) and i.jumps is None and clobbered <= set(i.dst)]
    if not calls:
        return code
    phys = f.phys
    live = liveness(code)
    depth = loop_depth(code, recursion=True)
    remat = remat_values(code, target, phys)

    def weight(k: int) -> float:
        return 10.0 ** min(depth[k], 300)

    cost: dict[int, float] = {}                  # real temp -> its spill cost
    for k, i in enumerate(code):
        for n in (*R.defs(i), *R.uses(i)):
            if n >= phys and n in f.freal:
                cost[n] = cost.get(n, 0.0) + weight(k)
    across: dict[int, list[int]] = {}            # real temp -> the calls it is live across
    for k in calls:
        for t in live[k]:
            if t >= phys and t in f.freal and t not in remat and t not in R.defs(code[k]):
                across.setdefault(t, []).append(k)

    def straight(a: int, b: int, t: int) -> bool:
        """Whether the code from after ``a`` to ``b`` is straight-line and leaves t alone."""
        for i in code[a + 1:b + 1]:
            if isinstance(i, LabelI) or (isinstance(i, Oper) and i.jumps is not None):
                return False
            if t in R.defs(i) or t in R.uses(i):
                return False
        return True

    before: dict[int, list[Instr]] = {}
    after: dict[int, list[Instr]] = {}
    for t in sorted(across):
        groups: list[list[int]] = []
        for k in across[t]:
            if groups and straight(groups[-1][-1], k, t):
                groups[-1].append(k)
            else:
                groups.append([k])
        if sum(2 * weight(g[0]) for g in groups) >= cost[t]:
            continue
        s = f.new_temp()
        f.freal.add(s)
        for g in groups:
            before.setdefault(g[0], []).append(MoveI(target.fmove_asm, s, t))
            after.setdefault(g[-1], []).append(MoveI(target.fmove_asm, t, s))
    if not before:
        return code
    out: list[Instr] = []
    for k, i in enumerate(code):
        out += before.get(k, [])
        out.append(i)
        out += after.get(k, [])
    return out


def allocate(f: Q.Function, code: list[Instr], k: int = 25, snapshots: bool = True,
             target: Target | None = None, tuned: bool = False) -> Result:
    """Colour ``code`` with ``k`` registers of ``target`` (RISC-V by default);
    ``snapshots`` keeps each round's graph for the visualiser. ``tuned`` (-O)
    weighs the save of a callee-saved register against spilling the temps that
    would use it, counts a loop that recurses on every iteration as no loop,
    rematerialises constants and addresses, and biases colours towards moves
    (doc/08-regalloc.md §6, §9, §12)."""
    target = target or default_target()
    colours = target.colours(k)
    phys = f.phys
    real = f.fregs and (bool(f.freal) or any(32 <= t < 64 for i in code for t in (*R.defs(i), *R.uses(i))))
    fcolours = target.fcolours(k) if real else []
    callee = target.callee + (target.fcallee if real else [])
    if tuned and real:
        code = split_around_calls(f, code, target)

    given = code
    fresh: set[int] = set()                         # temps made by spill code
    events: list[Event] = []
    spilled_all: list[int] = []
    graphs: list[dict[str, Any]] = []
    rebuilt: dict[int, tuple[Oper, list[int]]] = {}
    removed: set[int] = set()
    rounds = 0
    while True:
        rounds += 1
        events.append(Event("round", note=str(rounds)))

        # -O: which temps keep a callee-saved register, which callee-saved registers an
        # earlier round's spill already saves, and what can be computed again
        saves = {i.src: i.dst for i in code if tuned and isinstance(i, MoveI)
                 and i.src in callee and i.dst >= phys and i.dst not in fresh}
        opened = {i.src for i in code if tuned and isinstance(i, MoveI) and i.src in callee and i.dst in fresh}
        remat = remat_values(code, target, phys) if tuned else {}
        sizes = {t: target.remat_size(i) for t, i in remat.items()}

        def colour_class(cs: list[int], member: set[int] | None) -> IRC:
            return IRC(code, cs, set(fresh), events, snapshots, saves, opened, tuned, sizes, member, phys)

        if not real:
            ircs = [colour_class(colours, None)]
            ircs[0].run()
        else:
            # one graph per register class, each coloured on its own (doc/23-real.md §5)
            temps = {t for i in code for t in (*R.defs(i), *R.uses(i))}
            freg = {t for t in temps if 32 <= t < 64 or t in f.freal}
            live = liveness(code)
            depth = loop_depth(code, recursion=tuned)
            ircs = []
            for cs, member in ((colours, temps - freg), (fcolours, freg)):
                irc = colour_class(cs, member)
                irc.run(live, depth)
                ircs.append(irc)

        if snapshots:
            graphs.append(ircs[0].snap | ({"real": ircs[1].snap} if len(ircs) > 1 else {}))
        spilled = [n for irc in ircs for n in irc.spilled]
        if not spilled:
            break
        if rounds > 20:
            raise RuntimeError(f"{f.name}: register allocation does not converge")
        spilled_all += spilled
        cheap = set().union(*(irc.cheap for irc in ircs))
        code = rewrite(f, code, spilled, fresh, target, remat, cheap, rebuilt, removed)
    colour = {t: c for irc in ircs for t, c in irc.color.items() if t >= phys}
    res = Result(code, colour, rounds, spilled_all, sum(len(irc.coalesced_moves) for irc in ircs), events,
                 graphs=graphs, rebuilt=rebuilt)
    res.cert = certificate(code, colour, colours, target.name, rebuilt, given, removed,
                           [colours, fcolours] if real else None, phys)
    return res


def instr_json(i: Instr, slots: dict[int, int] | None = None) -> dict[str, Any]:
    """One instruction as the certificate writes it (``slots`` renumbers its frame slot)."""
    if isinstance(i, LabelI):
        return {"kind": "label", "label": i.label}
    if isinstance(i, MoveI):
        return {"kind": "move", "asm": i.asm, "defs": [i.dst], "uses": [i.src], "jumps": None}
    j: dict[str, Any] = {"kind": "oper", "asm": i.asm, "defs": list(i.dst), "uses": list(i.src), "jumps": i.jumps}
    if i.slot is not None:          # the frame slot whose offset replaces {off}
        j["slot"] = i.slot if slots is None else slots.setdefault(i.slot, len(slots))
    return j


def slot_numbers(code: list[Instr]) -> dict[int, int]:
    """The certificate numbers the frame slots of a routine 0, 1, ... in the order
    in which ``code`` (the final code, then the input) first names them: only
    which instructions share a slot matters to the checker, and the slots' own
    numbers run on across the modules of a program (Lean's sablec starts them
    again in each)."""
    slots: dict[int, int] = {}
    for i in code:
        if isinstance(i, Oper) and i.slot is not None:
            slots.setdefault(i.slot, len(slots))
    return slots


def apply_colour(code: list[Instr], colour: dict[int, int]) -> list[Instr]:
    """``code`` over registers instead of temps; the moves whose ends got one register go."""
    def c(t: int) -> int:
        return colour.get(t, t)

    out: list[Instr] = []
    for i in code:
        if isinstance(i, MoveI):
            if c(i.dst) != c(i.src):
                out.append(MoveI(i.asm, c(i.dst), c(i.src)))
        elif isinstance(i, Oper):
            out.append(Oper(i.asm, [c(t) for t in i.dst], [c(t) for t in i.src], i.jumps, i.slot))
        else:
            out.append(i)
    return out


def remat_json(code: list[Instr], rebuilt: dict[int, tuple[Oper, list[int]]],
               slots: dict[int, int] | None = None) -> list[dict[str, Any]]:
    """The rematerialised temps (doc/08-regalloc.md §12), in the order of their
    numbers: each one's instruction (``def``) and the copies of it that are still
    in ``code`` (a later round removes a copy whose one use was a move it
    rematerialised in turn). Every rematerialised temp is listed, also one that
    has no copy left: the checker lets the allocator remove a definition of the
    input only for a temp of a listed one's chain."""
    defined = {t for i in code for t in R.defs(i)}
    out: list[dict[str, Any]] = []
    for t in sorted(rebuilt):
        c, copies = rebuilt[t]
        left = sorted({x for x in copies if x in defined})
        out.append({"temp": t, "def": instr_json(c, slots), "copies": left})
    return out


def certificate(code: list[Instr], colour: dict[int, int], colours: list[int],
                target: str = "riscv64",
                rebuilt: dict[int, tuple[Oper, list[int]]] | None = None,
                given: list[Instr] | None = None, removed: set[int] | None = None,
                classes: list[list[int]] | None = None, phys: int = 32) -> dict[str, Any]:
    """The regalloc certificate (doc/08-regalloc.md §10, §12). ``given`` is the
    code the allocator was given (IRC's; the naive allocator's certificate has
    none): with it the checker sees that ``code`` is that code with the
    rematerialisation of ``remat`` (copies put in, the definitions of the temps
    ``removed`` taken out) and spill code, and nothing else. ``classes``: the
    colours of each register class, when there is more than one (doc/23-real.md
    §5); ``phys``: the temps below it are registers."""
    live = liveness(code)
    assert len(successors(code)) == len(code)
    slots = slot_numbers(code + (given or []))
    remat = remat_json(code, rebuilt or {}, slots)
    cert: dict[str, Any] = {
        "allocatable": [c for cs in classes for c in cs] if classes is not None else colours,
        "instrs": [instr_json(i, slots) for i in code],
        "live_out": [sorted(s) for s in live],
        "color": sorted([t, r] for t, r in colour.items()),
        "result": [instr_json(i, slots) for i in apply_colour(code, colour)],
        # the Lean checker matches each instruction's asm against its defs, uses and
        # jumps with this machine's move, call and caller-saved registers
        "target": target,
    }
    # The optional fields, in the order the checker's JSON has always had them.
    if remat:
        cert["remat"] = remat
    if removed:
        cert["removed"] = sorted(removed)
    if given is not None:
        cert["input"] = [instr_json(i, slots) for i in given]
    if phys != 32:
        cert["physical"] = phys
    if classes is not None:
        cert["classes"] = classes
    return cert
