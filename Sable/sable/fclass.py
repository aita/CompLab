"""Which temps hold reals: the register class of every temp (doc/23-real.md §4).

Entry point: ``real_temps(f, fsig)``. Textbook: register classes found by
union-find over copies (Tarjan's disjoint sets), as type inference does.

Quad IR has no types: a temp holds 64 bits, and a real is a temp that holds
the bits of a double. Instruction selection needs to know which temps to put
in the floating-point registers. The evidence is where a temp is made or
used as a real:

* the destination of an operator whose result is a real (``Q.REAL_RESULT``),
  and a temp operand of one whose operands are reals (``Q.REAL_OPERANDS``);
* an argument or the result of a call, a parameter, and the value of a
  return, where ``Module.fsig`` says the routine's is a real.

A copy and a φ put their temps in one group (union-find): the group is a
real group when any of its temps has such evidence, and an integer group
otherwise. A load, a store and a compare say nothing. Where a temp of one
class is used or defined where the other class is needed (an optimisation
may give one temp both uses, for example a constant), the selector moves it
between the register files. The result depends only on the function and
``fsig``, so the three implementations agree on it.
"""

from __future__ import annotations

from . import quad as Q


def real_temps(f: Q.Function, fsig: dict[str, Q.FSig]) -> set[int]:
    """The virtual temps of ``f`` that go in floating-point registers."""
    parent: dict[int, int] = {}

    def find(t: int) -> int:
        while parent.get(t, t) != t:
            t = parent[t]
        return t

    def union(a: int, b: int) -> None:
        ra, rb = find(a), find(b)
        if ra != rb:
            if ra < rb:
                parent[rb] = ra
            else:
                parent[ra] = rb

    # The evidence: temps made or used as reals.
    real: set[int] = set()
    sig = fsig.get(f.name)
    if sig is not None:
        real.update(p for p, r in zip(f.params, sig[0]) if r)
    for b in f.blocks.values():
        for q in [*b.phis, *b.body, b.term]:
            match q:
                case Q.Copy(dst=d, src=s) if isinstance(s, int):
                    union(d, s)
                case Q.Phi(dst=d, args=args):
                    for v in args.values():
                        if isinstance(v, int):
                            union(d, v)
                case Q.Bin(dst=d, op=op, a=a, b=b_):
                    if op in Q.REAL_RESULT:
                        real.add(d)
                    if op in Q.REAL_OPERANDS:
                        real.update(x for x in (a, b_) if isinstance(x, int))
                case Q.Call(dst=d, fn=fn, args=args):
                    cs = fsig.get(fn)
                    if cs is not None:
                        real.update(a for a, r in zip(args, cs[0]) if r and isinstance(a, int))
                        if d is not None and cs[1]:
                            real.add(d)
                case Q.Ret(value=v) if isinstance(v, int) and sig is not None and sig[1]:
                    real.add(v)

    # Every temp in a group with evidence is a real.
    groups = {find(t) for t in real}
    temps: set[int] = set()
    for b in f.blocks.values():
        for q in [*b.phis, *b.body, b.term]:
            temps.update(Q.uses(q))
            temps.update(Q.defs(q))
    temps.update(f.params)
    return {t for t in temps if find(t) in groups}
