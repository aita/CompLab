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
"""

from __future__ import annotations

import heapq
from dataclasses import dataclass, field
from typing import Any

from . import assem as R
from . import quad as Q
from .assem import Instr, LabelI, MoveI, Oper
from .liveness import liveness, successors
from .naive import new_spill_slot
from .target import Target, default as default_target

INF = 1 << 60


@dataclass(slots=True)
class Event:
    """One step of the algorithm, for --viz."""
    kind: str
    node: int | None = None
    other: int | None = None
    note: str = ""


@dataclass(slots=True)
class Result:
    code: list[Instr]               # the final program, over temps
    colour: dict[int, int]          # virtual temp -> machine register
    rounds: int
    spilled: list[int]
    coalesced: int
    events: list[Event] = field(default_factory=list)
    cert: dict[str, Any] = field(default_factory=dict)
    graphs: list[dict[str, Any]] = field(default_factory=list)     # one per round


def loop_depth(code: list[Instr]) -> list[int]:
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
    """
    succ = successors(code)
    pred: list[list[int]] = [[] for _ in code]
    for n, ss in enumerate(succ):
        for m in ss:
            pred[m].append(n)

    def reachable_without(h: int) -> set[int]:
        seen, todo = set(), [0] if code and h != 0 else []
        while todo:
            n = todo.pop()
            if n in seen or n == h:
                continue
            seen.add(n)
            todo.extend(succ[n])
        return seen

    retreating: set[tuple[int, int]] = set()
    if code:
        state = [0] * len(code)              # 0 unseen, 1 on the stack, 2 done
        stack: list[tuple[int, int]] = [(0, 0)]
        state[0] = 1
        while stack:
            n, k = stack.pop()
            if k < len(succ[n]):
                stack.append((n, k + 1))
                m = succ[n][k]
                if state[m] == 0:
                    state[m] = 1
                    stack.append((m, 0))
                elif state[m] == 1:
                    retreating.add((n, m))
            else:
                state[n] = 2

    depth = [0] * len(code)
    avoid: dict[int, set[int]] = {}
    for k, ss in enumerate(succ):
        for h in ss:
            if (k, h) not in retreating or not isinstance(code[h], LabelI):
                continue
            if h not in avoid:
                avoid[h] = reachable_without(h)
            if k in avoid[h]:
                continue                     # h does not dominate k: not a loop
            body, todo = {h}, [k]
            while todo:
                n = todo.pop()
                if n not in body:
                    body.add(n)
                    todo.extend(pred[n])
            for n in body:
                depth[n] += 1
    return depth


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
        if n not in self.items:
            self.items.add(n)
            heapq.heappush(self.heap, n)

    def discard(self, n: int) -> None:
        self.items.discard(n)

    def __contains__(self, n: object) -> bool:
        return n in self.items

    def __bool__(self) -> bool:
        return bool(self.items)

    def pop_min(self) -> int:
        while True:
            n = heapq.heappop(self.heap)
            if n in self.items:
                self.items.remove(n)
                return n


class IRC:
    def __init__(self, code: list[Instr], colours: list[int], no_spill: set[int],
                 events: list[Event], snapshots: bool = True) -> None:
        self.snapshots = snapshots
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

    # ------------------------------------------------------------------ build

    def node(self, n: int) -> None:
        if n in self.degree:
            return
        self.adj_list[n] = set()
        self.move_list[n] = set()
        if n < 32:
            self.precolored.add(n)
            self.degree[n] = INF
            self.color[n] = n
        else:
            self.initial.add(n)
            self.degree[n] = 0
            self.cost[n] = 0.0

    def add_edge(self, u: int, v: int) -> None:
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

    def build(self, live_out: list[set[int]]) -> None:
        depth = loop_depth(self.code)
        for k, i in enumerate(self.code):
            for n in (*R.defs(i), *R.uses(i)):
                self.node(n)
                if n >= 32:
                    self.cost[n] += 10.0 ** min(depth[k], 300)
        # The inner loop runs once per (definition, live temp): add_edge is inlined here.
        adj_set, adj_list, degree, pre = self.adj_set, self.adj_list, self.degree, self.precolored
        for k, i in enumerate(self.code):
            d = R.defs(i)
            live = live_out[k]
            if isinstance(i, MoveI):
                live = live - {i.src}
                ok = all(t >= 32 or t in self.mergeable for t in (i.src, i.dst))
                m = len(self.moves)
                self.moves.append(i)
                if ok and i.src != i.dst:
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

    # -------------------------------------------------------------- worklists

    def adjacent(self, n: int) -> set[int]:
        return self.adj_list[n] - self.on_stack - self.coalesced

    def node_moves(self, n: int) -> set[int]:
        return self.move_list[n] & (self.active_moves | self.worklist_moves)

    def move_related(self, n: int) -> bool:
        return bool(self.node_moves(n))

    def make_worklist(self) -> None:
        for n in sorted(self.initial):
            if self.degree[n] >= self.K:
                self.to_spill_wl(n)
            elif self.move_related(n):
                self.freeze_wl.add(n)
            else:
                self.simplify_wl.add(n)
        self.initial.clear()

    def simplify(self) -> None:
        n = self.simplify_wl.pop_min()
        self.stack.append(n)
        self.on_stack.add(n)
        self.ev.append(Event("simplify", n))
        for m in self.adjacent(n):
            self.decrement_degree(m)

    def decrement_degree(self, m: int) -> None:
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
        for n in nodes:
            for m in self.node_moves(n):
                if m in self.active_moves:
                    self.active_moves.remove(m)
                    self.worklist_moves.add(m)

    # ----------------------------------------------------------------- coalesce

    def get_alias(self, n: int) -> int:
        while n in self.coalesced:
            n = self.alias[n]
        return n

    def add_worklist(self, u: int) -> None:
        if u not in self.precolored and not self.move_related(u) and self.degree[u] < self.K:
            self.freeze_wl.discard(u)
            self.simplify_wl.add(u)

    def ok(self, t: int, r: int) -> bool:
        return self.degree[t] < self.K or t in self.precolored or (t, r) in self.adj_set

    def conservative(self, nodes: set[int]) -> bool:
        return sum(1 for n in nodes if self.degree[n] >= self.K) < self.K

    def coalesce(self) -> None:
        m = min(self.worklist_moves)
        self.worklist_moves.remove(m)
        mv = self.moves[m]
        x, y = self.get_alias(mv.dst), self.get_alias(mv.src)
        u, v = (y, x) if y in self.precolored else (x, y)
        if u == v:
            self.coalesced_moves.add(m)
            self.add_worklist(u)
            self.ev.append(Event("coalesce", u, v, "same"))
        elif v in self.precolored or (u, v) in self.adj_set:
            self.constrained_moves.add(m)
            self.add_worklist(u)
            self.add_worklist(v)
            self.ev.append(Event("constrain", u, v))
        elif (u in self.precolored and all(self.ok(t, u) for t in self.adjacent(v))) or \
             (u not in self.precolored and self.conservative(self.adjacent(u) | self.adjacent(v))):
            self.coalesced_moves.add(m)
            self.combine(u, v)
            self.add_worklist(u)
            self.ev.append(Event("coalesce", u, v, "George" if u in self.precolored else "Briggs"))
        else:
            self.active_moves.add(m)

    def combine(self, u: int, v: int) -> None:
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

    # ------------------------------------------------------------- freeze, spill

    def freeze(self) -> None:
        u = min(self.freeze_wl)
        self.freeze_wl.remove(u)
        self.simplify_wl.add(u)
        self.ev.append(Event("freeze", u))
        self.freeze_moves(u)

    def freeze_moves(self, u: int) -> None:
        for m in self.node_moves(u):
            mv = self.moves[m]
            x, y = mv.dst, mv.src
            v = self.get_alias(x) if self.get_alias(y) == self.get_alias(u) else self.get_alias(y)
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

    # -------------------------------------------------------------------- colour

    def assign_colors(self) -> None:
        while self.stack:
            n = self.stack.pop()
            self.on_stack.discard(n)
            ok = list(self.colours)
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
                self.colored.add(n)
                self.color[n] = ok[0]
                self.ev.append(Event("select", n, ok[0]))
        for n in self.coalesced:
            a = self.get_alias(n)
            if a in self.color:
                self.color[n] = self.color[a]

    def snapshot(self) -> dict[str, Any]:
        """The graph as Build made it, for the visualiser."""
        virt = sorted(n for n in self.degree if n >= 32)
        edges = sorted((u, v) for u, v in self.adj_set if 32 <= u < v)
        pre = {n: sorted(v for v in self.adj_list[n] if v < 32) for n in virt}
        moves = sorted({(m.dst, m.src) for k, m in enumerate(self.moves) if k in self.worklist_moves})
        return {"nodes": virt, "edges": edges, "precolored": pre, "moves": moves,
                "cost": {n: self.cost[n] for n in virt}, "K": self.K, "colours": self.colours}

    def run(self) -> None:
        self.build(liveness(self.code))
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


def rewrite(f: Q.Function, code: list[Instr], spilled: list[int], fresh: set[int],
            target: Target | None = None) -> list[Instr]:
    t_ = target or default_target()
    slot = {t: new_spill_slot(f) for t in spilled}
    out: list[Instr] = []
    for i in code:
        if isinstance(i, LabelI):
            out.append(i)
            continue
        ren: dict[int, int] = {}

        def new(t: int) -> int:
            if t not in ren:
                ren[t] = f.new_temp()
                fresh.add(ren[t])
            return ren[t]

        src = [new(t) if t in slot else t for t in R.uses(i)]
        for t in R.uses(i):
            if t in slot:
                out.append(t_.spill_load(ren[t], slot[t]))
        dst = [new(t) if t in slot else t for t in R.defs(i)]
        if isinstance(i, MoveI):
            out.append(MoveI(i.asm, dst[0], src[0]))
        else:
            out.append(Oper(i.asm, dst, src, i.jumps, i.slot))
        for t in R.defs(i):
            if t in slot:
                out.append(t_.spill_store(ren[t], slot[t]))
    return out


def allocate(f: Q.Function, code: list[Instr], k: int = 25, snapshots: bool = True,
             target: Target | None = None) -> Result:
    """Colour ``code`` with ``k`` registers of ``target`` (RISC-V by default);
    ``snapshots`` keeps each round's graph for the visualiser."""
    target = target or default_target()
    colours = target.colours(k)
    fresh: set[int] = set()
    events: list[Event] = []
    spilled_all: list[int] = []
    graphs: list[dict[str, Any]] = []
    rounds = 0
    while True:
        rounds += 1
        events.append(Event("round", note=str(rounds)))
        irc = IRC(code, colours, set(fresh), events, snapshots)
        irc.run()
        if snapshots:
            graphs.append(irc.snap)
        if not irc.spilled:
            break
        if rounds > 20:
            raise RuntimeError(f"{f.name}: register allocation does not converge")
        spilled_all += irc.spilled
        code = rewrite(f, code, irc.spilled, fresh, target)
    colour = {t: c for t, c in irc.color.items() if t >= 32}
    res = Result(code, colour, rounds, spilled_all, len(irc.coalesced_moves), events, graphs=graphs)
    res.cert = certificate(code, colour, colours, target.name)
    return res


# ------------------------------------------------------------------ certificate

def instr_json(i: Instr) -> dict[str, Any]:
    if isinstance(i, LabelI):
        return {"kind": "label", "label": i.label}
    if isinstance(i, MoveI):
        return {"kind": "move", "asm": i.asm, "defs": [i.dst], "uses": [i.src], "jumps": None}
    return {"kind": "oper", "asm": i.asm, "defs": list(i.dst), "uses": list(i.src), "jumps": i.jumps}


def apply_colour(code: list[Instr], colour: dict[int, int]) -> list[Instr]:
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


def certificate(code: list[Instr], colour: dict[int, int], colours: list[int],
                target: str = "riscv64") -> dict[str, Any]:
    live = liveness(code)
    assert len(successors(code)) == len(code)
    return {
        "allocatable": colours,
        "instrs": [instr_json(i) for i in code],
        "live_out": [sorted(s) for s in live],
        "color": sorted([t, r] for t, r in colour.items()),
        "result": [instr_json(i) for i in apply_colour(code, colour)],
        # the Lean checker matches each instruction's asm against its defs, uses and
        # jumps with this machine's move, call and caller-saved registers
        "target": target,
    }
