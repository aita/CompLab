"""Every check of the Lean checker (lean/CERT.md), again in Python, plus a
call of the Lean checker itself when it is built.

The regalloc check is tests/certcheck.py's. The others are written here from
the definitions, not from the compiler's code: dominators by brute force on the
certificate's own CFG, strictness from the certificate's own tree, a parallel
copy by running the moves on symbolic values.
"""

from __future__ import annotations

import json
import subprocess
import tempfile
from pathlib import Path
from typing import Any

from sable.compiler import checker
from tests.certcheck import check_regalloc


def brute_dominators(entry: int, succ: dict[int, list[int]]) -> dict[int, set[int]]:
    """dom(b) = the blocks without which b cannot be reached."""
    nodes = set(succ)
    out: dict[int, set[int]] = {b: set() for b in nodes}
    for a in nodes:
        seen: set[int] = set()
        work = [entry] if entry != a else []
        while work:
            x = work.pop()
            if x in seen:
                continue
            seen.add(x)
            work += [s for s in succ.get(x, []) if s != a]
        for b in nodes:
            if b not in seen:
                out[b].add(a)
    return out


def check_dom(c: dict[str, Any]) -> None:
    entry = c["entry"]
    succ = {b: list(s) for b, s in c["succ"]}
    idom = {b: p for b, p in c["idom"]}
    assert set(idom) == set(succ) - {entry}, "idom must name every block but the entry"
    dom = brute_dominators(entry, succ)
    for b, p in idom.items():
        strict = dom[b] - {b}
        assert p in strict, f"idom(B{b}) = B{p} does not dominate it"
        assert all(x in dom[p] for x in strict), f"idom(B{b}) = B{p} is not the closest dominator"


def check_ssa_cert(c: dict[str, Any]) -> None:
    entry = c["entry"]
    blocks = {b["id"]: b for b in c["blocks"]}
    succ = {b: list(blk.get("term", {}).get("succ", [])) for b, blk in blocks.items()}
    check_dom({"entry": entry, "succ": [[b, s] for b, s in succ.items()], "idom": c["idom"]})
    idom = {b: p for b, p in c["idom"]}

    def chain(b: int) -> list[int]:               # b and its ancestors in the tree
        out = [b]
        while out[-1] != entry:
            out.append(idom[out[-1]])
        return out

    preds: dict[int, set[int]] = {b: set() for b in blocks}
    for b, ss in succ.items():
        for s in ss:
            preds[s].add(b)
    where: dict[int, tuple[int, int]] = {}
    for t in c["params"]:
        assert t not in where, f"%{t} defined twice"
        where[t] = (entry, -2)
    for b, blk in blocks.items():
        for p in blk.get("phis", []):
            assert p["dst"] not in where, f"%{p['dst']} defined twice"
            where[p["dst"]] = (b, -1)
            ps = [k for k, _ in p["args"]]
            assert len(ps) == len(set(ps)) and set(ps) <= preds[b], f"φ %{p['dst']} in B{b}"
        for k, q in enumerate(blk.get("body", [])):
            for t in q["defs"]:
                assert t not in where, f"%{t} defined twice"
                where[t] = (b, k)

    def avail(t: int, b: int, k: int) -> bool:
        if t not in where:
            return False
        db, dk = where[t]
        if db == b:
            return dk < k
        return db in chain(b)

    for b, blk in blocks.items():
        for p in blk.get("phis", []):
            for pred, t in p["args"]:
                assert avail(t, pred, 1 << 30), f"φ argument %{t} not defined at the end of B{pred}"
        body = blk.get("body", [])
        for k, q in enumerate(body):
            for t in q["uses"]:
                assert avail(t, b, k), f"%{t} used in B{b} before its definition dominates"
        for t in blk.get("term", {}).get("uses", []):
            assert avail(t, b, len(body)), f"%{t} used in B{b}'s terminator"


def check_pcopy(c: dict[str, Any]) -> None:
    par = [(d, s) for d, s in c["parallel"]]
    dsts = [d for d, _ in par]
    assert len(dsts) == len(set(dsts)), "a parallel copy writes a temp twice"
    fresh = c["fresh"]
    temps = {fresh} | {x for d, s in par for x in (d, s)} | {x for d, s in c["seq"] for x in (d, s)}
    env: dict[int, object] = {t: ("old", t) for t in temps}
    want = dict(env)
    for d, s in par:
        want[d] = env[s]
    got = dict(env)
    for d, s in c["seq"]:
        got[d] = got[s]
    for t in temps - {fresh}:
        assert got[t] == want[t], f"after the moves %{t} is not what the parallel copy gives it"


def check_python(cert: dict[str, Any]) -> None:
    assert cert["version"] == 1
    for fn in cert["functions"]:
        if "dom" in fn:
            check_dom(fn["dom"])
        if "ssa" in fn:
            check_ssa_cert(fn["ssa"])
        for pc in fn.get("pcopies", []):
            check_pcopy(pc)
        check_regalloc(fn["regalloc"])


def check_lean(cert: dict[str, Any]) -> str | None:
    """Run sable-check if it is built: None when it accepts (or is absent), else its output."""
    chk = checker()
    if chk is None or not Path(chk).exists():
        return None
    with tempfile.TemporaryDirectory() as tmp:
        p = Path(tmp) / "cert.json"
        p.write_text(json.dumps(cert))
        r = subprocess.run([str(chk), str(p)], capture_output=True, text=True, timeout=120)
    return None if r.returncode == 0 else r.stdout + r.stderr


def lean_available() -> bool:
    chk = checker()
    return chk is not None and Path(chk).exists()
