"""What the visualiser replays: snapshots and decisions of the algorithms.

Only data goes here, as JSON-ready dicts; ``viz/page.py`` turns it into a
page. The register allocator records its own events (``regalloc.Event``);
for the dominator computation the result is small enough to show whole.

The book's chapter is doc/10-viz.md §1. Entry points: ``dom_trace`` and
``regalloc_trace``.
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
    """The blocks, the dominator tree and the dominance frontiers of f."""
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
    """The allocator's rounds (its events and interference graph each) and its result.

    ``phys`` is the number of physical registers; past 32, the floating-point
    registers follow the integer ones."""
    def fmt(i: R.Instr) -> str:
        if target is None:
            return R.format_instr(i, None, phys)
        return target.format_instr(i, None, phys)

    # The events, split into rounds; a "round" event starts the next one.
    rounds: list[dict[str, Any]] = []
    for ev in res.events:
        if ev.kind == "round":
            rounds.append({"events": []})
            continue
        rounds[-1]["events"].append([ev.kind, ev.node, ev.other, ev.note])

    for r, g in zip(rounds, res.graphs):
        r["graph"] = graph_json(g)

    names = R.NAMES if target is None else target.regs
    if phys > 32:
        names = names + (R.FNAMES if target is None else target.fnames)

    live = liveness(res.code)
    out: dict[str, Any] = {
        "names": names,
        "rounds": rounds,
        "code": [fmt(i) for i in res.code],
        "live_out": [sorted(s) for s in live],
        "colour": {str(t): c for t, c in res.colour.items()},
        "final": [fmt(i) for i in apply_colour(res.code, res.colour)],
        "spilled": res.spilled,
    }
    if phys != 32:
        out["physical"] = phys
    return out


def graph_json(g: dict[str, Any]) -> dict[str, Any]:
    """An interference graph with lists for tuples and string keys, as JSON wants."""
    g = dict(g)
    g["edges"] = [list(e) for e in g["edges"]]
    g["moves"] = [list(m) for m in g["moves"]]
    g["precolored"] = {str(k): v for k, v in g["precolored"].items()}
    g["cost"] = {str(k): v for k, v in g["cost"].items()}

    if "real" in g:
        # The floating-point registers' graph (doc/23-real.md §5): the page
        # draws the two classes' graphs side by side as one, with no edge
        # between them.
        fg = graph_json(g.pop("real"))
        for key in ("nodes", "edges", "moves", "colours"):
            g[key] = g[key] + fg[key]
        g["precolored"] = g["precolored"] | fg["precolored"]
        g["cost"] = g["cost"] | fg["cost"]
    return g
