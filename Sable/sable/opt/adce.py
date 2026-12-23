"""Aggressive dead-code elimination: branches are dead too, unless something
live depends on them (doc/05-scalar.md §8).

Entry point: ``adce``; pipeline.py runs it after ``dce`` in the scalar
passes. Textbook: Cytron, Ferrante, Rosen, Wegman and Zadeck, "Efficiently
Computing Static Single Assignment Form and the Control Dependence Graph"
(TOPLAS 1991), §7.1; Cooper and Torczon, Engineering a Compiler, §10.2
(``Mark`` and ``Sweep``); Muchnick, Advanced Compiler Design and
Implementation, §18.10.

``dce`` (opt/simple.py) takes every terminator to be live, so a loop or an
``if`` whose result no one uses stays. ADCE assumes the opposite: nothing is
live but what has an effect, and a branch becomes live only when something
live is *control dependent* on it, that is when whether the live thing runs
depends on which way the branch goes.

* **Post-dominators.** Block Y post-dominates X if every path from X to the
  end of the routine passes Y. They are the dominators of the reversed CFG,
  from a virtual exit that every ``ret`` jumps to.
* **Control dependence.** Y is control dependent on the branch at the end
  of X if Y post-dominates one successor of X but not X itself: one way
  out of X surely reaches Y, the other may not. The blocks Y depends on are
  its *reverse dominance frontier*, the dominance frontier in the reversed
  CFG (Cytron et al., §6).
* **Mark.** The quads with an effect (stores, calls, checks) and every
  ``ret`` are live. When a quad is live, so are the definitions of what it
  uses, and its block is *useful*; when a block is useful, so are the
  branches at the end of its reverse dominance frontier. A live φ makes the
  blocks its values come from useful: which one control came from decides
  its value.
* **Sweep.** Remove what is not live. A branch that is not live becomes a
  jump to the nearest post-dominator that is useful. Every path from the
  branch reaches that block without passing anything useful (anything
  useful in between would have made the branch live), so the blocks in
  between did nothing that matters; they become unreachable and go.

**Loops that may not end.** Removing a loop that would run for ever would
make a program end that must not. Cytron's ADCE does that; here every
cycle keeps a live instruction, unless it surely ends: the terminator of a
block whose edge closes a cycle (an edge to a block not later in reverse
postorder) is live, unless the edge is a back edge of a loop that is
*counted* (``counted``): its header has an induction variable that steps by
an odd constant on every way round, and a block on every way round tests it
against a value the loop does not change and leaves when the test holds,
with a test that holds for some value. The variable takes every 64-bit
value within 2^64 times round, so the test holds in the end and the loop
ends. A ``for`` loop is such a loop. A block from which no ``ret`` can be
reached (a loop with no way out) is live, its terminator too.
"""

from __future__ import annotations

from collections.abc import Callable
from dataclasses import dataclass

from .. import quad as Q
from ..cfg import remove_unreachable
from ..quad import Imm, Op, Operand
from ..ssa.dom import DomInfo, dominance_frontiers, dominators, immediate_dominators
from .simple import removable

EXIT = -1           # the virtual exit of the reversed CFG

# The relations "x rel n" true of some x whatever n is (x = n, or n + 1 for !=).
ALWAYS_SOME = frozenset({Op.EQ, Op.NE, Op.LE, Op.GE, Op.LEU, Op.GEU})

# For the strict relations, the n of which "x rel n" holds for no x.
NEVER = {Op.LT: -(1 << 63), Op.GT: (1 << 63) - 1, Op.LTU: 0, Op.GTU: -1}


@dataclass(slots=True)
class PostDom:
    """The post-dominator tree of a routine and its control dependences."""
    ipdom: dict[int, int]           # each block's immediate post-dominator; EXIT maps to itself
    rdf: dict[int, set[int]]        # the reverse dominance frontier: the branches a block depends on
    stuck: set[int]                 # the blocks from which no ret can be reached


def adce(f: Q.Function) -> bool:
    """Aggressive dead-code elimination on f; returns whether anything changed."""
    d = dominators(f)
    pd = postdominators(f, d.rpo)
    defs = definitions(f, d.rpo)
    useful, live, live_terms = mark(f, d, pd, defs)
    return sweep(f, d.rpo, pd, useful, live, live_terms)


def postdominators(f: Q.Function, rpo: list[int]) -> PostDom:
    """The post-dominators of the blocks in ``rpo`` (the reachable ones):
    the dominators of the reversed CFG, entered from EXIT, which has an edge
    to every block ending in ``ret`` and to every block that cannot reach one."""
    succs = {b: Q.successors(f.blocks[b].term) for b in rpo}
    preds: dict[int, list[int]] = {b: [] for b in rpo}
    for b in rpo:
        for s in succs[b]:
            preds[s].append(b)

    rets = [b for b in rpo if isinstance(f.blocks[b].term, Q.Ret)]
    reach = set(rets)
    work = list(rets)
    while work:
        for p in preds[work.pop()]:
            if p not in reach:
                reach.add(p)
                work.append(p)
    stuck = [b for b in rpo if b not in reach]

    # The reversed CFG: a block's successors are its predecessors, and its
    # predecessors its successors (and EXIT, for the blocks EXIT enters).
    rsuccs = {EXIT: rets + stuck} | preds
    rpreds: dict[int, list[int]] = {EXIT: []} | {b: list(succs[b]) for b in rpo}
    for b in rets + stuck:
        rpreds[b].append(EXIT)
    rrpo = _reverse_postorder(EXIT, rsuccs)
    ipdom = immediate_dominators(rrpo, rpreds, EXIT)
    rdf = dominance_frontiers(rrpo, rpreds, ipdom, EXIT)
    return PostDom(ipdom, rdf, set(stuck))


def _reverse_postorder(entry: int, succs: dict[int, list[int]]) -> list[int]:
    """The nodes reachable from entry, in reverse postorder of a depth-first search."""
    seen = {entry}
    post: list[int] = []
    stack: list[tuple[int, int]] = [(entry, 0)]
    while stack:
        b, k = stack.pop()
        if k < len(succs[b]):
            stack.append((b, k + 1))
            s = succs[b][k]
            if s not in seen:
                seen.add(s)
                stack.append((s, 0))
        else:
            post.append(b)
    return post[::-1]


type Defs = dict[int, tuple[int, Q.Quad]]


def definitions(f: Q.Function, rpo: list[int]) -> Defs:
    """The block and the quad or φ that define each temp."""
    defs: Defs = {}
    for b in rpo:
        blk = f.blocks[b]
        for q in [*blk.phis, *blk.body]:
            for t in Q.defs(q):
                defs[t] = (b, q)
    return defs


def mark(f: Q.Function, d: DomInfo, pd: PostDom, defs: Defs) -> tuple[set[int], set[int], set[int]]:
    """The useful blocks, the live temps and the blocks whose terminator is live."""
    useful: set[int] = set()
    live: set[int] = set()
    live_terms: set[int] = set()
    temps: list[int] = []
    blocks: list[int] = []

    def use(q: Q.Quad | Q.Term) -> None:
        """The temps q reads are live."""
        for t in Q.uses(q):
            if t not in live:
                live.add(t)
                temps.append(t)

    def make_useful(b: int) -> None:
        """Block b is useful: the branches it depends on are to be made live."""
        if b not in useful:
            useful.add(b)
            blocks.append(b)

    def live_term(b: int) -> None:
        """The terminator of b is live."""
        if b not in live_terms:
            live_terms.add(b)
            use(f.blocks[b].term)
            make_useful(b)

    reached = set(d.rpo)
    endless = cycle_anchors(f, d, defs)
    for b in d.rpo:
        blk = f.blocks[b]
        for q in blk.body:
            if not removable(q):
                use(q)
                make_useful(b)
        if isinstance(blk.term, Q.Ret) or b in pd.stuck or b in endless:
            live_term(b)

    while temps or blocks:
        while temps:
            t = temps.pop()
            if t not in defs:
                continue                        # a parameter or the static link
            b, q = defs[t]
            use(q)
            make_useful(b)
            if isinstance(q, Q.Phi):
                for p in q.args:
                    if p in reached:
                        make_useful(p)
        while blocks:
            for c in pd.rdf[blocks.pop()]:
                live_term(c)
    return useful, live, live_terms


def sweep(f: Q.Function, rpo: list[int], pd: PostDom, useful: set[int], live: set[int],
          live_terms: set[int]) -> bool:
    """Remove the φs and quads that are not live, make the branches that are
    not live jumps to their nearest useful post-dominator, and remove the
    blocks no longer reached; returns whether anything changed."""
    changed = False
    for b in rpo:
        blk = f.blocks[b]
        n = len(blk.phis) + len(blk.body)
        blk.phis = [p for p in blk.phis if p.dst in live]
        blk.body = [q for q in blk.body if not removable(q) or any(t in live for t in Q.defs(q))]
        changed |= n != len(blk.phis) + len(blk.body)
        for q in blk.body:
            if isinstance(q, Q.Call) and q.dst is not None and q.dst not in live:
                q.dst = None
        if isinstance(blk.term, Q.Branch) and b not in live_terms:
            p = pd.ipdom[b]
            while p not in useful:
                if p == EXIT:
                    raise AssertionError(f"adce: no useful post-dominator of B{b}")
                p = pd.ipdom[p]
            blk.term = Q.Jump(p)
            changed = True
    if changed:
        remove_unreachable(f)
    return changed


def cycle_anchors(f: Q.Function, d: DomInfo, defs: Defs) -> set[int]:
    """The blocks whose terminator is live because it closes a cycle that may
    not end: an edge to a block not later in reverse postorder, unless it is a
    back edge of a counted loop."""
    num = {b: i for i, b in enumerate(d.rpo)}
    latches: dict[int, list[int]] = {}
    for b in d.rpo:
        for s in Q.successors(f.blocks[b].term):
            if d.dominates(s, b):
                latches.setdefault(s, []).append(b)
    finite = {h for h, ts in latches.items() if counted(f, d, h, ts, defs)}

    anchors: set[int] = set()
    for b in d.rpo:
        for s in Q.successors(f.blocks[b].term):
            if num[s] <= num[b] and not (s in finite and d.dominates(s, b)):
                anchors.add(b)
    return anchors


def loop_body(d: DomInfo, h: int, latches: list[int]) -> set[int]:
    """The natural loop of header h: the blocks that reach a latch without passing h."""
    body = {h}
    work = list(latches)
    while work:
        x = work.pop()
        if x not in body:
            body.add(x)
            work.extend(d.preds[x])
    return body


def counted(f: Q.Function, d: DomInfo, h: int, latches: list[int], defs: Defs) -> bool:
    """Does the loop of header h surely end? It does if a φ of h, i, is
    i + c on every back edge, for an odd c, and a block on every way round
    leaves the loop when i (or i + c) and a value the loop does not change
    satisfy a relation that holds for some value of i."""
    body = loop_body(d, h, latches)
    tests = [e for e in sorted(body) if isinstance(f.blocks[e].term, Q.Branch)
             and all(d.dominates(e, t) for t in latches)]

    def invariant(o: Operand) -> bool:
        """Is o the same on every way round the loop (defined outside it)?"""
        return isinstance(o, Imm) or o not in defs or defs[o][0] not in body

    for p in f.blocks[h].phis:
        nxt = {p.args.get(t) for t in latches}
        if len(nxt) != 1:
            continue
        i2 = nxt.pop()
        if not isinstance(i2, int) or i2 not in defs or not _steps(defs[i2][1], p.dst):
            continue
        for e in tests:
            t = f.blocks[e].term
            assert isinstance(t, Q.Branch)
            if _leaves(t, {p.dst, i2}, body, invariant):
                return True
    return False


def _steps(q: Q.Quad, i: int) -> bool:
    """Is q ``i + c`` (or ``c + i``, ``i - c``) for an odd constant c?"""
    match q:
        case Q.Bin(op=Op.ADD, a=a, b=Imm(value=c)) | Q.Bin(op=Op.ADD, a=Imm(value=c), b=a) \
                | Q.Bin(op=Op.SUB, a=a, b=Imm(value=c)) if a == i:
            return c % 2 == 1
    return False


def _leaves(t: Q.Branch, ivs: set[int], body: set[int], invariant: Callable[[Operand], bool]) -> bool:
    """Does branch t leave the loop (whose blocks are ``body``) when an
    induction variable in ``ivs`` and an invariant satisfy a relation that
    holds for some value of the variable?"""
    if (t.then in body) == (t.else_ in body):
        return False
    rel = t.rel if t.then not in body else Q.NEGATE[t.rel]
    a, b = t.a, t.b
    if isinstance(b, int) and b in ivs and not (isinstance(a, int) and a in ivs):
        a, b, rel = b, a, Q.SWAP[rel]
    if not (isinstance(a, int) and a in ivs and invariant(b)):
        return False
    return rel in ALWAYS_SOME or isinstance(b, Imm) and Q.signed(b.value) != NEVER[rel]
