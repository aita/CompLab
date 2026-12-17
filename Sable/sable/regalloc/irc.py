"""One round of iterated register coalescing over one register class
(George and Appel, "Iterated Register Coalescing", TOPLAS 1996; Appel,
Modern Compiler Implementation, ch. 11; doc/08-regalloc.md §2–§6).

The class ``IRC`` follows the book's pseudocode, procedure by procedure, with
the book's names for the worklists and sets. Its methods come in the order
of the phases:

* **Build** (``build``): the nodes, their spill costs and the interference
  edges, by Appel's rule (liveness.py);
* **MakeWorklist** (``make_worklist``);
* **Simplify** (``simplify``, ``decrement_degree``, ``enable_moves``);
* **Coalesce** (``coalesce``, ``can_merge``, ``combine``): Briggs's test for
  two virtual temps, George's when one end is a machine register;
* **Freeze** (``freeze``, ``freeze_moves``);
* **SelectSpill** (``select_spill``): Chaitin's cost over degree;
* **AssignColors** (``assign_colors``, ``paint``).

``run`` drives them. RewriteProgram, which runs between rounds, is in
spill.py, and the loop over rounds in ``regalloc.allocate``.

The advanced parts (-O only) come last: biased colouring (Briggs), and the
weighing of a callee-saved register's save against spilling the temps that
would use it (doc/08-regalloc.md §6, §12). The rematerialisation costs are
in remat.py.
"""

from __future__ import annotations

import heapq
from dataclasses import dataclass
from typing import Any, Literal

from .. import assem as R
from ..assem import Instr, MoveI
from ..liveness import liveness
from .loopdepth import loop_depth, spill_weight
from .remat import remat_spill_costs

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
    spilled only as a last resort.

    ``tuned``, ``saves`` and ``opened`` are -O's (doc/08-regalloc.md §6, §9);
    without them the allocation is the book's, as Lean's sablec does it at
    -O0. ``remat`` maps each temp that can be computed again at its uses to
    the number of instructions that takes (-O, §12). ``member`` restricts the
    graph to one register class (doc/23-real.md §5; None: all temps); temps
    below ``phys`` are machine registers.
    """

    def __init__(self, code: list[Instr], colours: list[int], no_spill: set[int],
                 events: list[Event], snapshots: bool = True,
                 saves: dict[int, int] | None = None, opened: set[int] | None = None,
                 tuned: bool = False, remat: dict[int, int] | None = None,
                 member: set[int] | None = None, phys: int = 32) -> None:
        self.code = code
        self.colours = colours
        self.K = len(colours)
        self.no_spill = no_spill
        self.ev = events
        self.snapshots = snapshots
        self.tuned = tuned
        self.member = member
        self.phys = phys
        self.remat = remat or {}
        self.cheap: set[int] = set()        # the temps of remat that cost no more to build again
        self.saves = saves or {}            # callee-saved register -> the temp that keeps it
        self.keeps = {t: r for r, t in self.saves.items()}
        self.order = self.colour_order(colours, opened or set())
        self.mergeable = set(colours)       # machine registers that a virtual temp may be merged with

        # The node sets and worklists (each node is in exactly one of them).
        self.precolored: set[int] = set()
        self.initial: set[int] = set()
        self.simplify_wl = MinSet()
        self.freeze_wl: set[int] = set()
        self.spill_wl: set[int] = set()
        self.spilled: list[int] = []
        self.coalesced: set[int] = set()
        self.colored: set[int] = set()
        self.stack: list[int] = []
        self.on_stack: set[int] = set()
        # Lower bounds of the spill priorities of the nodes in spill_wl; see select_spill.
        self.spill_heap: list[tuple[tuple[bool, float], int]] = []

        # The move sets (each move is in exactly one of them), by index in ``moves``.
        self.coalesced_moves: set[int] = set()
        self.constrained_moves: set[int] = set()
        self.frozen_moves: set[int] = set()
        self.worklist_moves: set[int] = set()
        self.active_moves: set[int] = set()

        # The graph.
        self.adj_set: set[tuple[int, int]] = set()
        self.adj_list: dict[int, set[int]] = {}
        self.degree: dict[int, int] = {}
        self.move_list: dict[int, set[int]] = {}
        self.moves: list[MoveI] = []
        self.alias: dict[int, int] = {}
        self.color: dict[int, int] = {}
        self.cost: dict[int, float] = {}
        self.snap: dict[str, Any] = {}

    def colour_order(self, colours: list[int], opened: set[int]) -> list[int]:
        """The order in which colours are tried: the free ones, then the
        callee-saved registers that an earlier round already saves (they cost
        no more), then the callee-saved registers that would need a save."""
        free = [c for c in colours if c not in self.saves and c not in opened]
        already_saved = [c for c in colours if c in opened]
        need_save = [c for c in colours if c in self.saves and c not in opened]
        return free + already_saved + need_save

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

    # Build

    def build(self, live_out: list[set[int]], depth: list[int] | None = None) -> None:
        """Build: the nodes, their spill costs, the interference edges and the moves."""
        if depth is None:
            depth = loop_depth(self.code, recursion=self.tuned)
        self.add_nodes_and_costs(depth)
        self.add_interference(live_out)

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

    def add_nodes_and_costs(self, depth: list[int]) -> None:
        """Every temp of this class becomes a node; a virtual temp's spill cost is
        its uses and definitions, each weighted by 10 to its loop depth."""
        member, phys = self.member, self.phys
        used: dict[int, float] = {}                 # rematerialisable temp -> weighted uses
        count: dict[int, int] = {}                  # temp -> number of uses
        made: dict[int, tuple[Instr, float]] = {}   # rematerialisable temp -> its definition, weighted
        for k, i in enumerate(self.code):
            w = spill_weight(depth[k])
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
        self.cheap = remat_spill_costs(self.remat, used, count, made, self.cost, member)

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

    # MakeWorklist, and the book's queries on the graph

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

    def adjacent(self, n: int) -> set[int]:
        """n's neighbours that are still in the graph."""
        return self.adj_list[n] - self.on_stack - self.coalesced

    def node_moves(self, n: int) -> set[int]:
        """n's moves that may still be coalesced."""
        return self.move_list[n] & (self.active_moves | self.worklist_moves)

    def move_related(self, n: int) -> bool:
        """Whether n has a move that may still be coalesced."""
        return bool(self.node_moves(n))

    # Simplify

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

    # Coalesce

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

    def ok(self, t: int, r: int) -> bool:
        """George's test for one neighbour t of a temp to be merged with register r."""
        return self.degree[t] < self.K or t in self.precolored or (t, r) in self.adj_set

    def conservative(self, nodes: set[int]) -> bool:
        """Briggs's test: fewer than K of ``nodes`` have significant degree."""
        return sum(1 for n in nodes if self.degree[n] >= self.K) < self.K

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

    # Freeze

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

    # SelectSpill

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

    def priority(self, n: int) -> tuple[bool, float]:
        """Spill the cheapest per edge removed; a temp made by an earlier spill only last
        (compared first, so no cost, however deep its loop, outranks it)."""
        return n in self.no_spill, self.cost[n] / max(self.degree[n], 1)

    def to_spill_wl(self, n: int) -> None:
        """Put n on the spill worklist (and its priority on the heap)."""
        self.spill_wl.add(n)
        heapq.heappush(self.spill_heap, (self.priority(n), n))

    # AssignColors

    def assign_colors(self) -> None:
        """AssignColors: colour the stack, give coalesced temps their alias's
        colour, and (-O) weigh the callee-saved registers."""
        if self.tuned:
            self.paint_biased_if_no_worse()
        else:
            self.paint(False)
        for n in self.coalesced:
            a = self.get_alias(n)
            if a in self.color:
                self.color[n] = self.color[a]
        self.weigh_callee_saved()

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

    # Advanced (-O only): biased colouring and the cost of callee-saved registers

    def paint_biased_if_no_worse(self) -> None:
        """Biased colouring (doc/08-regalloc.md §12) can leave a temp without a
        colour that the first free colour would have coloured: keep it only when
        its spills cost no more."""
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

    def biased(self, n: int, ok: list[int]) -> int:
        """A colour that makes one of n's moves (those not coalesced) go: the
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

    # For the visualiser

    def snapshot(self) -> dict[str, Any]:
        """The graph as Build made it, for --viz."""
        virt = sorted(n for n in self.degree if n >= self.phys)
        edges = sorted((u, v) for u, v in self.adj_set if self.phys <= u < v)
        pre = {n: sorted(v for v in self.adj_list[n] if v < self.phys) for n in virt}
        moves = sorted({(m.dst, m.src) for k, m in enumerate(self.moves) if k in self.worklist_moves})
        return {"nodes": virt, "edges": edges, "precolored": pre, "moves": moves,
                "cost": {n: self.cost[n] for n in virt}, "K": self.K, "colours": self.colours}
