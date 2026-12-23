"""Reassociation of sums and products of integers (doc/26-gvn.md §1).

Entry point: ``reassoc``; pipeline.py runs it in the scalar fixpoint,
before value numbering. Textbook: Briggs and Cooper, "Effective Partial
Redundancy Elimination" (PLDI 1994), §3; Cooper and Torczon, Engineering
a Compiler, §8.4 (reassociation by rank); Muchnick, §12.3.

Integer ``+``, ``-`` and ``*`` in Sable are those of 64-bit two's
complement and never trap (``MaxInt + 1`` is the smallest integer;
there is no overflow check, doc/A-language.md), so they form a
commutative ring: any order of a sum or a product computes the same bits.
Reals are not reassociated (``f+`` rounds).

The pass looks at **trees**: a ``+``, ``-`` or ``*`` whose result is used
exactly once, by an operator of the same family in the same block, is an
inner node of its user's tree; the others are roots. A root's tree is
flattened into its leaves (with a sign, for sums), then rebuilt as a
chain:

* a temp added and subtracted cancels out;
* the other leaves are sorted by **rank** (then by temp number): a
  constant has rank 0, a φ, a parameter, a load or a call the reverse
  postorder number of its block plus one, any other value the greatest
  rank of its operands. A value computed outside a loop has a lower rank
  than one that changes in it, so the invariant leaves come first and
  their partial sum or product is a value of its own, which LICM can move
  out (ch. 6 §4) and value numbering can find again elsewhere;
* the constants are folded into one, which joins the leaves of the lowest
  rank (it is invariant too), or comes last when all the leaves have one
  rank (``x + 3``, as ``addi`` and address folding want it).

Inner nodes are in the root's block, so the chain replaces the root there
and no computation moves between blocks. A tree already in this form is
left alone (the pass then reports no change, as the fixpoint wants).
"""

from __future__ import annotations

from collections import Counter
from collections.abc import Callable
from dataclasses import dataclass

from .. import quad as Q
from ..quad import Imm, Op, Operand
from ..ssa.dom import dominators

# The operators of each family: sums (with a sign on each leaf) and products.
SUM = frozenset({Op.ADD, Op.SUB})
PRODUCT = frozenset({Op.MUL})

MIN_INT = -(1 << 63)

# One link of a chain: (op, a, b), where a is None for the previous link's result.
type Link = tuple[Op, Operand | None, Operand]

# What a tree becomes: a chain, or one value (a constant, or a leaf) when nothing is left to compute.
type Plan = list[Link] | Operand


@dataclass(slots=True)
class Trees:
    """What the pass knows of a function: the rank of each temp, how many
    times each is used, the definitions that can be nodes of a tree, and
    the user of each temp that one of them uses."""
    rank: dict[int, int]
    uses: Counter[int]
    defs: dict[int, tuple[int, Q.Bin]]      # temp -> (block, its + - or *)
    users: dict[int, tuple[int, Q.Bin]]     # temp -> (block, a + - or * that uses it)

    def inner(self, o: Operand, block: int, fam: frozenset[Op] | None) -> Q.Bin | None:
        """The definition of o, if o is an inner node of a tree of this family in this block."""
        if not isinstance(o, int) or self.uses[o] != 1 or o not in self.defs:
            return None
        b, q = self.defs[o]
        return q if b == block and family(q.op) == fam else None

    def is_inner(self, q: Q.Bin, block: int) -> bool:
        """Is q an inner node of a tree, which the tree's root rebuilds?"""
        if self.uses[q.dst] != 1 or q.dst not in self.users:
            return False
        b, user = self.users[q.dst]
        return b == block and family(user.op) == family(q.op)

    def leaves(self, q: Q.Bin, block: int, sign: int, out: list[tuple[int, Operand]]) -> None:
        """The leaves of q's tree, each with its sign (always 1 for products)."""
        fam = family(q.op)
        for o, s in ((q.a, sign), (q.b, -sign if q.op == Op.SUB else sign)):
            d = self.inner(o, block, fam)
            if d is None:
                out.append((s, o))
            else:
                self.leaves(d, block, s, out)

    def nodes(self, q: Q.Bin, block: int, out: set[int]) -> None:
        """The inner nodes of q's tree, added to out."""
        for o in (q.a, q.b):
            d = self.inner(o, block, family(q.op))
            if d is not None:
                out.add(d.dst)
                self.nodes(d, block, out)

    def chain(self, q: Q.Bin, block: int) -> list[Link] | None:
        """The tree of q as it is, if it is a chain (every left operand the previous link)."""
        fam = family(q.op)
        if self.inner(q.b, block, fam) is not None:
            return None
        d = self.inner(q.a, block, fam)
        if d is None:
            return [(q.op, q.a, q.b)]
        rest = self.chain(d, block)
        return None if rest is None else [*rest, (q.op, None, q.b)]


def family(op: Op) -> frozenset[Op] | None:
    """The family of an operator, if it is reassociated."""
    return SUM if op in SUM else PRODUCT if op in PRODUCT else None


def reassoc(f: Q.Function) -> bool:
    """Reassociate every tree of + - and * that is not in rank order; whether anything changed."""
    rpo = dominators(f).rpo
    trees = _survey(f, rpo)
    changed = False
    for b in rpo:
        blk = f.blocks[b]
        body: list[Q.Quad] = []
        gone: set[int] = set()          # the inner nodes of the trees rebuilt
        for q in blk.body:
            if not isinstance(q, Q.Bin) or family(q.op) is None or trees.is_inner(q, b):
                body.append(q)
                continue
            plan = _plan(trees, q, b)
            if plan == trees.chain(q, b):
                body.append(q)
                continue
            trees.nodes(q, b, gone)
            body += _emit(f, q.dst, plan)
            changed = True
        blk.body = [q for q in body if not (isinstance(q, Q.Bin) and q.dst in gone)]
    return changed


def _survey(f: Q.Function, rpo: list[int]) -> Trees:
    """The ranks, the use counts and the trees' nodes of f."""
    num = {b: i + 1 for i, b in enumerate(rpo)}
    rank: dict[int, int] = {t: 1 for t in f.params}
    if f.link is not None:
        rank[f.link] = 1
    defs: dict[int, tuple[int, Q.Bin]] = {}
    users: dict[int, tuple[int, Q.Bin]] = {}
    for b in rpo:
        blk = f.blocks[b]
        for p in blk.phis:
            rank[p.dst] = num[b]
        for q in blk.body:
            for t in Q.defs(q):
                rank[t] = num[b] if isinstance(q, (Q.Load, Q.Call)) else _operand_rank(rank, q)
            if isinstance(q, Q.Bin) and family(q.op) is not None:
                defs[q.dst] = (b, q)
                for t in Q.uses(q):
                    users[t] = (b, q)
    uses: Counter[int] = Counter()
    for blk in f.blocks.values():
        for x in [*blk.phis, *blk.body, blk.term]:
            uses.update(Q.uses(x))
    return Trees(rank, uses, defs, users)


def _operand_rank(rank: dict[int, int], q: Q.Quad) -> int:
    """The greatest rank of q's operands (a constant has rank 0)."""
    return max((rank.get(t, 0) for t in Q.uses(q)), default=0)


def _plan(trees: Trees, q: Q.Bin, block: int) -> Plan:
    """What computes q's tree: its leaves in rank order, the constant after
    those of the lowest rank (or last, when all have one rank)."""
    leaves: list[tuple[int, Operand]] = []
    trees.leaves(q, block, 1, leaves)

    def rank(t: Operand) -> int:
        return trees.rank.get(t, 0) if isinstance(t, int) else 0

    if q.op in PRODUCT:
        c = 1
        for _, o in leaves:
            if isinstance(o, Imm):
                c = Q.signed(c * o.value)
        if c == 0:
            return Imm(0)
        temps = sorted((o for _, o in leaves if isinstance(o, int)), key=lambda t: (rank(t), t))
        terms: list[tuple[Op, Operand]] = [(Op.MUL, t) for t in temps]
        return _chain(_with_constant(terms, Op.MUL, c, 1, rank))

    c = 0
    count: Counter[int] = Counter()
    for s, o in leaves:
        if isinstance(o, Imm):
            c = Q.signed(c + s * o.value)
        else:
            count[o] += s
    terms = [(Op.ADD if count[t] > 0 else Op.SUB, t)
             for t in sorted(count, key=lambda t: (rank(t), t)) for _ in range(abs(count[t]))]
    terms = _with_constant(terms, Op.ADD, c, 0, rank)
    start = next((i for i, (op, o) in enumerate(terms) if op == Op.ADD), None)
    if start is None:                   # nothing is added: start from 0
        return _chain([(Op.ADD, Imm(0)), *terms])
    terms.insert(0, terms.pop(start))
    return _chain(terms)


def _with_constant(terms: list[tuple[Op, Operand]], op: Op, c: int, unit: int,
                   rank: Callable[[Operand], int]) -> list[tuple[Op, Operand]]:
    """The terms with the constant c (unless it is the unit) after those of
    the lowest rank, which it joins: in a loop, the invariant part of the
    sum or product, built before the loop, then has the constant in it. When
    all have one rank, the constant goes last, where an immediate operand or
    a load's offset can take it."""
    if c == unit:
        return terms
    k = sum(1 for _, t in terms if rank(t) == rank(terms[0][1])) if terms else 0
    if k == len(terms):
        return [*terms, (op, Imm(c))]
    return [*terms[:k], (op, Imm(c)), *terms[k:]]


def _chain(terms: list[tuple[Op, Operand]]) -> Plan:
    """The chain that starts from the first term's operand (its operator is
    ignored) and applies each other term's operator and operand in turn; a
    negative constant is subtracted. With nothing to apply, the one value."""
    acc: Operand | None = terms[0][1]
    links: list[Link] = []
    for op, o in terms[1:]:
        if op == Op.ADD and isinstance(o, Imm) and o.value < 0 and o.value != MIN_INT:
            op, o = Op.SUB, Imm(-o.value)
        links.append((op, acc, o))
        acc = None
    if not links:
        assert acc is not None
        return acc
    return links


def _emit(f: Q.Function, dst: int, plan: Plan) -> list[Q.Quad]:
    """The quads of a plan; the last one defines dst."""
    if not isinstance(plan, list):
        return [Q.Copy(dst, plan)]
    out: list[Q.Quad] = []
    prev: Operand | None = None
    for i, (op, a, b) in enumerate(plan):
        t = dst if i == len(plan) - 1 else f.new_temp()
        x = prev if a is None else a
        assert x is not None
        out.append(Q.Bin(t, op, x, b))
        prev = t
    return out
