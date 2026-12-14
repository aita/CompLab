"""The regalloc checks of the Lean checker, again in Python, for the tests."""

from __future__ import annotations

from typing import Any


def check_regalloc(c: dict[str, Any]) -> None:
    ins = c["instrs"]
    where = {}
    for k, i in enumerate(ins):
        if i["kind"] == "label":
            where.setdefault(i["label"], k)
    colour = {t: r for t, r in c["color"]}

    def col(t: int) -> int:
        if t < 32:
            return t
        assert t in colour, f"%{t} has no colour"
        assert colour[t] in c["allocatable"]
        return colour[t]

    live_out = [set(x) for x in c["live_out"]]
    assert len(live_out) == len(ins)
    for k, i in enumerate(ins):
        d = set(i.get("defs", [])) if i["kind"] != "label" else set()
        u = set(i.get("uses", [])) if i["kind"] != "label" else set()
        if i["kind"] == "oper" and i["jumps"] is not None:
            succ = [where[j] for j in i["jumps"]]
        else:
            succ = [k + 1] if k + 1 < len(ins) else []
        for s in succ:
            j = ins[s]
            ds = set(j.get("defs", [])) if j["kind"] != "label" else set()
            us = set(j.get("uses", [])) if j["kind"] != "label" else set()
            assert us | (live_out[s] - ds) <= live_out[k], f"live_out not a post-fixpoint at {k}"
        for x in d:
            for y in live_out[k]:
                if y == x or (i["kind"] == "move" and y in u):
                    continue
                assert col(x) != col(y), f"%{x} and %{y} interfere at {k} but share a colour"
        for t in d | u:
            col(t)
