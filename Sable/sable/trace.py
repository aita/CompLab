"""What the visualiser replays: snapshots and decisions of the algorithms.

Only data goes here, as JSON-ready dicts; ``viz/page.py`` turns it into a
page. The register allocator records its own events (``regalloc.Event``);
for the dominator computation the result is small enough to show whole.
"""

from __future__ import annotations

from typing import Any

from . import assem as R
from . import quad as Q
from .liveness import liveness
from .regalloc import Result, apply_colour
from .ssa.dom import DomInfo
from .target import Target


def dom_trace(f: Q.Function, d: DomInfo) -> dict[str, Any]:
    blocks = []
    for b in d.rpo:
        blk = f.blocks[b]
        lines = [Q.show_quad(q) for q in [*blk.phis, *blk.body, blk.term]]
        blocks.append({"id": b, "code": lines, "succ": Q.successors(blk.term)})
    return {
        "entry": f.entry,
        "rpo": d.rpo,
        "blocks": blocks,
        "idom": {str(b): d.idom[b] for b in d.rpo if b != f.entry},
        "frontier": {str(b): sorted(d.frontier[b]) for b in d.rpo},
    }


def regalloc_trace(selected: list[R.Instr], res: Result, target: Target | None = None,
                   phys: int = 32) -> dict[str, Any]:
    def fmt(i: R.Instr) -> str:
        return R.format_instr(i, None, phys) if target is None else target.format_instr(i, None, phys)
    rounds: list[dict[str, Any]] = []
    for ev in res.events:
        if ev.kind == "round":
            rounds.append({"events": []})
            continue
        rounds[-1]["events"].append([ev.kind, ev.node, ev.other, ev.note])
    def graph(g: dict[str, Any]) -> dict[str, Any]:
        g = dict(g)
        g["edges"] = [list(e) for e in g["edges"]]
        g["moves"] = [list(m) for m in g["moves"]]
        g["precolored"] = {str(k): v for k, v in g["precolored"].items()}
        g["cost"] = {str(k): v for k, v in g["cost"].items()}
        if "real" in g:
            # the floating-point registers' graph (doc/23-real.md §5): the page draws
            # the two classes' graphs side by side as one, which has no edge between them
            fg = graph(g.pop("real"))
            for key in ("nodes", "edges", "moves", "colours"):
                g[key] = g[key] + fg[key]
            g["precolored"] = g["precolored"] | fg["precolored"]
            g["cost"] = g["cost"] | fg["cost"]
        return g

    for r, g in zip(rounds, res.graphs):
        r["graph"] = graph(g)
    live = liveness(res.code)
    return {
        "names": (R.NAMES if target is None else target.regs) +
                 ((R.FNAMES if target is None else target.fnames) if phys > 32 else []),
        "rounds": rounds,
        "code": [fmt(i) for i in res.code],
        "live_out": [sorted(s) for s in live],
        "colour": {str(t): c for t, c in res.colour.items()},
        "final": [fmt(i) for i in apply_colour(res.code, res.colour)],
        "spilled": res.spilled,
    } | ({"physical": phys} if phys != 32 else {})
