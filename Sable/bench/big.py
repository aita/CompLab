"""A synthetic stress test: one routine with 60 Integer variables that are all live
nearly everywhere, n assignments, an `if` every 10 and a loop every 50.

    python3 bench/big.py 200 800 2000      # K=9..25 via the environment variable K
"""
from __future__ import annotations

import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from sable.compiler import Options, compile_source, link_own  # noqa: E402


def gen(n: int) -> str:
    vs = ", ".join(f"v{i}" for i in range(60))
    body = [f"  read(v{i});" for i in range(60)]
    for i in range(n):
        body.append(f"  v{i % 60} := v{(i * 7) % 60} + v{(i * 13) % 60} * {i % 9 + 1};")
        if i % 10 == 0:
            body.append(f"  if v{i % 60} > 1000 then v{i % 60} := v{i % 60} mod 997;")
        if i % 50 == 0:
            body.append(f"  for k := 1 to 10 do v{i % 60} := v{i % 60} + a[k] * v{(i + 1) % 60};")
    body.append("  writeln(" + " + ".join(f"v{i}" for i in range(60)) + ")")
    return ("program big; var a: array[1..100] of Integer;\nprocedure p;\n"
            f"var k, {vs}: Integer;\nbegin\n" + "\n".join(body) + "\nend;\nbegin p end.\n")


if __name__ == "__main__":
    k = int(os.environ.get("K", "25"))
    for n in map(int, sys.argv[1:] or ["200", "800", "2000"]):
        src = gen(n)
        t0 = time.perf_counter()
        out = compile_source(src, Options(optimize=True, regalloc="irc", k=k))
        t1 = time.perf_counter()
        link_own(out.program)
        t2 = time.perf_counter()
        print(f"n={n:5d}  {len(src.splitlines()):5d} lines  compile {t1 - t0:6.2f}s  "
              f"assemble+link {t2 - t1:5.2f}s  {out.asm.count(chr(10))} asm lines")
