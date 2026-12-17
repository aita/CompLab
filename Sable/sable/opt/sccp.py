"""Sparse conditional constant propagation (Wegman and Zadeck, 1991) (doc/05-scalar.md).

Entry point: ``sccp(f)``. Wegman and Zadeck, "Constant Propagation with
Conditional Branches", TOPLAS 1991; Appel, Modern Compiler Implementation,
ch. 19.3.

Each temp has a lattice value: ⊤ (no definition seen yet), a constant, or
⊥ (varies). Each CFG edge is executable or not. Two worklists drive it:

* a newly executable edge makes its target's φs and — the first time the
  block is reached — its whole body be evaluated;
* a temp whose value went down the lattice makes its uses be evaluated again.

A φ meets only the arguments on executable edges, and a branch whose
condition is a constant makes only one of its edges executable. That is
what makes it stronger than constant propagation followed by dead-branch
removal: a value that is constant because the other path is never taken is
found constant.

Afterwards temps with constant values are replaced by immediates, branches
with a constant condition become jumps, blocks never reached are deleted,
and checks that always pass are removed.
"""

from __future__ import annotations

from enum import Enum

from .. import quad as Q
from ..cfg import remove_unreachable
from ..quad import Imm, Operand


class Level(Enum):
    """The two lattice values that are not a constant."""
    TOP = "top"         # no definition seen yet
    BOT = "bot"         # varies


# A lattice value: ⊤, a constant, or ⊥.
type Lat = Level | int
TOP = Level.TOP
BOT = Level.BOT


def meet(a: Lat, b: Lat) -> Lat:
    """The greatest lower bound: ⊤ meet x is x; two different constants meet at ⊥."""
    if a == TOP:
        return b
    if b == TOP:
        return a
    return a if a == b else BOT


class SCCP:
    """The analysis of one function, then the rewrite it allows."""

    def __init__(self, f: Q.Function) -> None:
        self.f = f
        self.val: dict[int, Lat] = {}                   # each temp's lattice value; ⊤ if absent
        self.exec_edges: set[tuple[int, int]] = set()
        self.reached: set[int] = set()
        self.users: dict[int, list[tuple[int, Q.Quad | Q.Term]]] = {}   # temp -> (block, quad) using it
        for b in f.blocks.values():
            for q in [*b.phis, *b.body, b.term]:
                for t in Q.uses(q):
                    self.users.setdefault(t, []).append((b.id, q))
        for t in f.params:
            self.val[t] = BOT
        if f.link is not None:
            self.val[f.link] = BOT

        # (-1, entry) is the edge into the function.
        self.edge_work: list[tuple[int, int]] = [(-1, f.entry)]
        self.ssa_work: list[int] = []

    def get(self, o: Operand) -> Lat:
        """The lattice value of an operand; an immediate is its constant."""
        if isinstance(o, Imm):
            return o.value
        return self.val.get(o, TOP)

    def set(self, t: int, v: Lat) -> None:
        """Lower t's value to v (meeting it with the old one); if it changed, revisit t's uses."""
        old = self.get(t)
        new = meet(old, v) if old != TOP else v
        if new != old:
            self.val[t] = new
            self.ssa_work.append(t)

    def visit(self, b: int, q: Q.Quad | Q.Term) -> None:
        """Evaluate q, in block b, on the lattice."""
        match q:
            case Q.Phi(dst=d, args=args):
                v: Lat = TOP
                for p, a in args.items():
                    if (p, b) in self.exec_edges:
                        v = meet(v, self.get(a))
                self.set(d, v)
            case Q.Bin(dst=d, op=op, a=x, b=y):
                vx, vy = self.get(x), self.get(y)
                if isinstance(vx, int) and isinstance(vy, int):
                    self.set(d, Q.signed(Q.evaluate(op, vx, vy)))
                elif vx == BOT or vy == BOT:
                    # x*0, x and 0 are 0 whatever x is
                    if op in (Q.Op.MUL, Q.Op.AND) and (vx == 0 or vy == 0):
                        self.set(d, 0)
                    else:
                        self.set(d, BOT)
            case Q.Copy(dst=d, src=s):
                self.set(d, self.get(s))
            case Q.Load(dst=d) | Q.FrameAddr(dst=d) | Q.Addr(dst=d):
                self.set(d, BOT)
            case Q.Call(dst=d) if d is not None:
                self.set(d, BOT)
            case Q.Branch(rel=r, a=x, b=y, then=t, else_=e):
                vx, vy = self.get(x), self.get(y)
                if isinstance(vx, int) and isinstance(vy, int):
                    self.edge_work.append((b, t if Q.evaluate(r, vx, vy) else e))
                elif vx == BOT or vy == BOT:
                    self.edge_work += [(b, t), (b, e)]
            case Q.Jump(target=t):
                self.edge_work.append((b, t))

    def run(self) -> None:
        """Propagate until both worklists are empty."""
        f = self.f
        while self.edge_work or self.ssa_work:
            while self.edge_work:
                e = self.edge_work.pop()
                if e in self.exec_edges:
                    continue
                self.exec_edges.add(e)
                b = e[1]
                blk = f.blocks[b]
                for p in blk.phis:
                    self.visit(b, p)
                if b not in self.reached:
                    self.reached.add(b)
                    for q in [*blk.body, blk.term]:
                        self.visit(b, q)
            while self.ssa_work:
                t = self.ssa_work.pop()
                for b, q in self.users.get(t, []):
                    if b in self.reached:
                        self.visit(b, q)

    def rewrite(self) -> bool:
        """Apply what the analysis found; returns whether anything changed."""
        f = self.f
        changed = False

        def sub(o: Operand) -> Operand:
            """A temp with a constant value becomes the immediate."""
            v = self.get(o)
            return Imm(v) if isinstance(o, int) and isinstance(v, int) else o

        for b in list(f.blocks.values()):
            if b.id not in self.reached:
                continue
            for p in b.phis:
                p.args = {k: sub(a) for k, a in p.args.items() if (k, b.id) in self.exec_edges}
            body: list[Q.Quad] = []
            for q in b.body:
                d = Q.defs(q)
                if d and isinstance(self.get(d[0]), int) and Q.is_pure(q) and not isinstance(q, Q.Copy):
                    v = self.get(d[0])
                    assert isinstance(v, int)
                    body.append(Q.Copy(d[0], Imm(v)))
                    changed = True
                    continue
                Q.map_operands(q, sub)
                if isinstance(q, Q.Check) and isinstance(q.a, Imm) and isinstance(q.b, Imm) \
                        and Q.evaluate(q.rel, q.a.value, q.b.value):
                    changed = True
                    continue                            # can never fail
                body.append(q)
            b.body = body

            # A branch with one executable edge becomes a jump.
            Q.map_operands(b.term, sub)
            t = b.term
            if isinstance(t, Q.Branch):
                live = [s for s in (t.then, t.else_) if (b.id, s) in self.exec_edges]
                if len(live) == 1:
                    b.term = Q.Jump(live[0])
                    changed = True
                    dead = t.else_ if live[0] == t.then else t.then
                    if dead != live[0]:
                        for p in f.blocks[dead].phis:
                            p.args.pop(b.id, None)
        if remove_unreachable(f):
            changed = True
        return changed


def sccp(f: Q.Function) -> bool:
    """Sparse conditional constant propagation on f; returns whether anything changed."""
    s = SCCP(f)
    s.run()
    return s.rewrite()
