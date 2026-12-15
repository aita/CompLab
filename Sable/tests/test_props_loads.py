"""loadvn's indexed table (sable/opt/loads.py ``_Table``) forgets exactly the
locations ``may_alias`` says a store may overwrite: random tables and stores
against the plain filter over every entry."""

from __future__ import annotations

from hypothesis import given, settings
from hypothesis import strategies as st

from sable.opt.loads import OFFSET_MAX, Loc, _Table, may_alias
from sable.quad import Imm

objs = st.one_of(st.tuples(st.just("temp"), st.integers(0, 3)),
                 st.tuples(st.just("addr"), st.sampled_from(["G.a", "G.b"])),
                 st.tuples(st.just("frame"), st.integers(0, 3), st.integers(-1, 2)))
offs = st.one_of(st.integers(-20, 40), st.sampled_from([OFFSET_MAX, -OFFSET_MAX, OFFSET_MAX - 1]))
locs = st.tuples(objs, offs, st.sampled_from([1, 8]))


@settings(max_examples=400, deadline=None)
@given(st.lists(st.tuples(st.booleans(), locs), max_size=40))
def test_forget_is_may_alias(ops: list[tuple[bool, Loc]]) -> None:
    t = _Table()
    ref: dict[Loc, Imm] = {}
    for n, (store, k) in enumerate(ops):
        if store:
            t.forget(k)
            ref = {j: v for j, v in ref.items() if not may_alias(j, k)}
            if n % 3 == 0:
                t = t.copy()
        t.put(k, Imm(n))
        ref[k] = Imm(n)
        assert t.vals == ref
