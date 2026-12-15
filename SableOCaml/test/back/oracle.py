"""Test oracle: Python Sable's Quad JSON, assembly, dumps and stats.

    python3 oracle.py OUTDIR                 # every Sable/examples/*.pas
    python3 oracle.py OUTDIR --random N      # N random programs (Sable/tests/props/gen.py)
    python3 oracle.py OUTDIR --big 200,800   # bench/big.py's stress routine
    python3 oracle.py OUTDIR --json F.json.. # Quad JSON written by the OCaml generator

Writes OUTDIR/NAME.json (the Quad IR as lowered) and, for every configuration,
OUTDIR/NAME.CFG.s (the program alone, without the runtime) and NAME.CFG.dump
(all dumps and the stats).  CFG is O|O0 . irc|naive . K on RISC-V (K = 25, 9),
and TARGET.O|O0.irc|naive.K for aarch64 (K = 27, 9) and x86_64 (K = 14, 9).
Only a test oracle:
the OCaml build never runs Python.
"""
import json, sys, warnings
from pathlib import Path

# Run with Sable/ on PYTHONPATH (compare.sh does this).
SABLE = Path(__file__).resolve().parents[3] / "Sable"

from sable.driver import front
from sable.quadjson import module_json, read_module
from sable.compiler import compile_module, Options, STAGES


TARGETS = (("riscv64", 25), ("aarch64", 27), ("x86_64", 14))


def compile_all(out: Path, name: str, j: str) -> None:
    (out / f"{name}.json").write_text(j)
    for target, kmax in TARGETS:
        pre = "" if target == "riscv64" else target + "."
        for o in (True, False):
            for ra in ("irc", "naive"):
                for k in (kmax, 9):
                    cfg = f"{pre}{'O' if o else 'O0'}.{ra}.{k}"
                    try:
                        r = compile_module(read_module(json.loads(j)), Options(o, ra, k, set(STAGES), target=target))
                    except Exception as e:      # recorded, so that the OCaml side can be compared on it too
                        (out / f"{name}.{cfg}.s").write_text(f"error: {type(e).__name__}\n")
                        continue
                    (out / f"{name}.{cfg}.s").write_text(r.program)
                    d = "".join(f"==== {s} ====\n{r.dumps[s]}\n\n" for s in STAGES if s in r.dumps)
                    st = "".join(fn + " " + " ".join(f"{k}={v}" for k, v in s.items()) + "\n"
                                 for fn, s in r.stats.items())
                    (out / f"{name}.{cfg}.dump").write_text(d + "==== stats ====\n" + st)


out = Path(sys.argv[1]); out.mkdir(parents=True, exist_ok=True)
args = sys.argv[2:]
if args[:1] == ["--random"]:
    from tests.props.gen import programs
    warnings.filterwarnings("ignore")
    strat = programs(reals=False)      # OCaml 版はまだ Real を移植していない
    for n in range(int(args[1])):
        src = strat.example().pascal(hoist=n % 2 == 1)
        name = f"rand{n:03d}"
        try:
            _, m = front(src)
        except Exception:               # the front end is not under test here
            continue
        (out / f"{name}.pas").write_text(src)
        compile_all(out, name, json.dumps(module_json(m)))
elif args[:1] == ["--big"]:
    from bench.big import gen
    for n in args[1].split(","):
        _, m = front(gen(int(n)))
        compile_all(out, f"big{n}", json.dumps(module_json(m)))
elif args[:1] == ["--json"]:
    for p in args[1:]:
        compile_all(out, Path(p).stem, Path(p).read_text())
else:
    # Real を使う例題は飛ばす：OCaml 版はまだ Real を移植していない（examples/reals.list）
    reals = {l for l in (SABLE / "examples" / "reals.list").read_text().splitlines() if l and not l.startswith("#")}
    for name in args or sorted(p.stem for p in (SABLE / "examples").glob("*.pas") if p.stem not in reals):
        _, m = front((SABLE / "examples" / f"{name}.pas").read_text())
        compile_all(out, name, json.dumps(module_json(m)))
