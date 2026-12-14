"""Time every example: compile (-O, IRC), assemble+link (Sable's own), and the Quad interpreter.

    python3 bench/examples.py
"""
from __future__ import annotations

import glob
import os
import sys
import time

ROOT = os.path.join(os.path.dirname(__file__), "..")
sys.path.insert(0, ROOT)

from sable.compiler import Options, compile_source, link_own  # noqa: E402
from sable.driver import front  # noqa: E402
from sable.quadinterp import run  # noqa: E402

for p in sorted(glob.glob(os.path.join(ROOT, "examples", "*.pas"))):
    src = open(p).read()
    t0 = time.perf_counter()
    out = compile_source(src, Options(optimize=True, regalloc="irc", k=25))
    t1 = time.perf_counter()
    link_own(out.program)
    t2 = time.perf_counter()
    _, m = front(src)
    stdin = open(p[:-4] + ".in", "rb").read() if os.path.exists(p[:-4] + ".in") else b""
    t3 = time.perf_counter()
    r = run(m, stdin)
    t4 = time.perf_counter()
    print(f"{os.path.basename(p):18s} compile {(t1 - t0) * 1000:6.1f}ms  asm+link {(t2 - t1) * 1000:5.1f}ms  "
          f"interp {(t4 - t3) * 1000:7.1f}ms ({r.steps} steps)")
