"""Python の -O を、パスを選んで外して走らせる（sablec -O の段ごとの比較のため）。

    python3 lean/tests/pyopt.py prog.pas [--k K] [--skip p1,p2,...] [--dump s1,s2,...] [-o out.s]

`--skip` に挙げたパスは何もしないものに差し替える（Sable/sable は変えない。実行中に属性を
置き換えるだけ）。sablec の `--skip` と同じ名前：
  inplace inline sincos promote sccp copyprop dvnt loadvn divconst divchecks dce deadslots addrfold loops licm
  checkelim strength
  ivpointers merge wrap rotate hoist near light peephole sched
ダンプは `python3 -m sable --dump` と同じ形で標準出力に出す。
"""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

from sable import cfg, compiler, peephole, pipeline, sched  # noqa: E402
from sable.compiler import STAGES, Options, compile_module  # noqa: E402
from sable.driver import front_file  # noqa: E402
from sable.loop import opts as loopopts  # noqa: E402
from sable.opt import inline, inplace, sincos  # noqa: E402
from sable.opt.promote import Promotion  # noqa: E402
from sable.ssa import destruct  # noqa: E402


def skip(names: set[str]) -> None:
    if "inplace" in names:
        inplace.inplace_module = lambda m: {f.name: 0 for f in m.functions}
    if "inline" in names:
        inline.inline_module = lambda m: {f.name: (0, 0) for f in m.functions}
    if "sincos" in names:
        sincos.sincos_module = lambda m: {f.name: 0 for f in m.functions}
    if "promote" in names:
        Promotion.rewrite = lambda self, f: 0
    for n in ("sccp", "copyprop", "dvnt", "loadvn", "divconst", "divchecks", "dce", "deadslots", "addrfold"):
        if n in names:
            setattr(pipeline, n, lambda f: False)
    if "loops" in names:
        pipeline.loops = lambda f: {}
    for n, attr, val in (("licm", "licm", lambda f, ls: 0),
                         ("checkelim", "checkelim", lambda f, ls, d: 0),
                         ("strength", "strength_reduce", lambda f, ls, d: 0),
                         ("ivpointers", "ivpointers", lambda f, ls, d: (0, 0))):
        if n in names:
            setattr(loopopts, attr, val)
    if "merge" in names:
        destruct.merge_latch_copies = lambda f: 0
    if "wrap" in names:
        cfg.shrink_wrap = lambda f: None
    if "rotate" in names:
        cfg.rotated_layout = lambda f: (cfg.layout(f), set())
    if "hoist" in names:
        cfg.hoist_homes = lambda f, saved: ({}, {})
    if "near" in names:
        compiler.near_routines = lambda m: frozenset()
    if "peephole" in names:
        peephole.peephole = lambda code, colour, tg, copies, spills: (code, 0)
    if "sched" in names:
        sched.schedule = lambda code, tg, colour: (code, 0)
    if "light" in names:
        em = compiler.emit_module
        compiler.emit_module = lambda *a, **k: em(*a, **{**k, "light": False})


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("source")
    ap.add_argument("--k", type=int, default=25)
    ap.add_argument("--skip", default="")
    ap.add_argument("--dump", default="")
    ap.add_argument("-o")
    a = ap.parse_args()
    skip({s for s in a.skip.split(",") if s})
    dumps = {s for s in a.dump.split(",") if s}
    m = front_file(Path(a.source), [], True)[0].module
    out = compile_module(m, Options(True, "irc", a.k, dumps))
    for s in STAGES:
        if s in dumps and s in out.dumps:
            print(f"==== {s} ====\n" + out.dumps[s] + "\n")
    if a.o:
        Path(a.o).write_text(out.asm)
    return 0


if __name__ == "__main__":
    sys.exit(main())
