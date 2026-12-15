"""The benchmark suite (doc/20-bench.md): Sable's generated code against gcc, and the three
compilers' compile times. Run it from Sable/ as a module:

    python3 -m bench.run                 # everything (13 minutes on a busy 4-core machine)
    python3 -m bench.run --quick         # -O and -O0 only, gcc -O2 only, one run each
    python3 -m bench.run --only sieve,fib --no-compile-time
    python3 -m bench.run --hot sort      # the hottest RISC-V instructions of Sable -O and gcc -O2
    python3 -m bench.run --breakdown     # their executed instructions by class, every program

For each program in bench/programs/ (and its C version in bench/programs/c/) it measures

  - dynamic instruction counts on riscv64 and aarch64 under qemu, with the small input
    (<name>.small.in): `qemu-<arch> -one-insn-per-tb -d exec,nochain -D log` and counting the
    "Trace" lines, as in doc/08 §9 and doc/19 §6. The start-up of each toolchain (Sable's
    runtime, or glibc's static start-up, scanf and printf) is measured on a program that reads
    one number and writes it, and is subtracted;
  - native wall time on x86-64 with the large input (<name>.in), best of --runs runs;
  - static size: instructions in the program's part of the assembly (Sable: before the
    runtime; gcc: `gcc -S`);
  - compile time of Python Sable (in this process, and the command line), SableOCaml and the
    Lean-only sablec, on these programs and on bench/big.py's programs.

Every run's output is compared with <name>.out / <name>.small.out. The results go to
bench/results.json and bench/results.md (or --json / --md). Compiled programs always read
their input from a file, never from the terminal.
"""
from __future__ import annotations

import argparse
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import time
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any

BENCH = Path(__file__).resolve().parent
ROOT = BENCH.parent
PROGS = BENCH / "programs"
OCAML = ROOT.parent / "SableOCaml" / "_build" / "default" / "bin" / "sablec.exe"
LEAN = ROOT / "lean" / ".lake" / "build" / "bin" / "sablec"

NAMES = ["sieve", "matmul", "sort", "fib", "queens", "nbody", "words", "sets", "nested", "calls", "aobench"]
# Programs with reals (doc/22-real.md), and the compilers that do not compile them yet
REALS = {"aobench"}
NO_REALS: set[str] = {"ocaml", "lean"}
SABLE = {"O": [], "O0": ["-O0"], "k9": ["--k", "9"], "naive": ["--regalloc", "naive"]}
GCC = {"gcc-O0": ["-O0"], "gcc-O1": ["-O1"], "gcc-O2": ["-O2"]}
QEMU = {"riscv64": "qemu-riscv64", "aarch64": "qemu-aarch64"}
CROSS_GCC = {"riscv64": "riscv64-linux-gnu-gcc", "aarch64": "aarch64-linux-gnu-gcc", "x86_64": "gcc"}
BIG = [200, 800, 2000]

BASE_PAS = "program Base;\nvar n: Integer;\nbegin\n  Read(n);\n  WriteLn(n)\nend.\n"
BASE_C = ('#include <stdio.h>\nint main(void) { long long n; if (scanf("%lld", &n) != 1) return 1;'
          ' printf("%lld\\n", n); return 0; }\n')


def sh(cmd: list[str], stdin: Path | None = None, timeout: float = 600) -> subprocess.CompletedProcess[bytes]:
    with open(stdin if stdin else os.devnull, "rb") as f:
        return subprocess.run(cmd, stdin=f, capture_output=True, timeout=timeout, cwd=ROOT)


class Failure(Exception):
    pass


def check(p: subprocess.CompletedProcess[bytes], what: str) -> None:
    if p.returncode != 0:
        raise Failure(f"{what}: exit {p.returncode}\n{p.stderr.decode(errors='replace')[-2000:]}")


# ------------------------------------------------------------------------ building

def build_sable(src: Path, cfg: str, target: str, out: Path) -> Path:
    """Compile with Python Sable's command line; returns the executable (the .s is beside it)."""
    exe = out / f"{src.stem}.{cfg}.{target}"
    p = sh([sys.executable, "-m", "sable", str(src), *SABLE[cfg], "--target", target,
            "-o", str(exe) + ".s", "--exe", str(exe)])
    check(p, f"sable {cfg} {target} {src.name}")
    return exe


def build_gcc(src: Path, cfg: str, target: str, out: Path) -> Path:
    exe = out / f"{src.stem}.{cfg}.{target}"
    cc = CROSS_GCC[target]
    # no fused multiply-add (GNU C contracts a*b+c by default where the machine has one):
    # every real operation rounded once, as Sable's, so that both print the same (doc/22-real.md)
    fp = ["-ffp-contract=off"]
    check(sh([cc, *GCC[cfg], *fp, "-static", "-w", "-o", str(exe), str(src), "-lm"]), f"{cc} {cfg} {src.name}")
    check(sh([cc, *GCC[cfg], *fp, "-w", "-S", "-o", str(exe) + ".s", str(src)]), f"{cc} -S {cfg} {src.name}")
    return exe


INSN = re.compile(r"^\s+[a-z]")


def static_size(asm: Path, sable: bool) -> int:
    """Instruction lines of the program's own code: indented, not a directive, not a label."""
    n = 0
    for line in asm.read_text().splitlines():
        if sable and re.match(r"^(#|//) Sable start-up code", line):
            break                       # the runtime follows (emit.py appends crt0.s and rt.s)
        s = line.strip()
        if INSN.match(line) and not s.startswith(".") and not s.endswith(":") and not s.startswith(("#", "//")):
            n += 1
    return n


# ------------------------------------------------------------------------ running

def run_native(exe: Path, stdin: Path, runs: int) -> tuple[float, bytes]:
    best = float("inf")
    out = b""
    for _ in range(runs):
        t = time.perf_counter()
        p = sh([str(exe)], stdin)
        dt = time.perf_counter() - t
        check(p, str(exe))
        out = p.stdout
        best = min(best, dt)
    return best, out


TRACE = re.compile(rb"Trace \d+: 0x[0-9a-f]+ \[[0-9a-f]+/([0-9a-f]+)/")


def run_counted(exe: Path, target: str, stdin: Path, work: Path,
                profile: bool = False) -> tuple[int, bytes, Counter[int] | None]:
    """Executed instructions under qemu, one instruction per translation block."""
    log = work / (exe.name + ".log")
    try:
        p = sh([QEMU[target], "-one-insn-per-tb", "-d", "exec,nochain", "-D", str(log), str(exe)], stdin)
        check(p, f"qemu {exe.name}")
        n = 0
        pcs: Counter[int] | None = Counter() if profile else None
        with open(log, "rb") as f:
            if pcs is None:
                tail = b""
                while chunk := f.read(1 << 24):
                    n += (tail + chunk).count(b"Trace ")    # one split across chunks is counted once:
                    tail = chunk[-5:]                       # 5 bytes cannot hold a whole "Trace "
            else:
                for line in f:
                    m = TRACE.match(line)
                    if m:
                        n += 1
                        pcs[int(m.group(1), 16)] += 1
        return n, p.stdout, pcs
    finally:
        log.unlink(missing_ok=True)


# ------------------------------------------------------------------------ compile time

def time_cmd(cmd: list[str], runs: int, timeout: float = 600) -> float | None:
    best = float("inf")
    for _ in range(runs):
        for attempt in range(10):          # dune may be replacing SableOCaml's executable just now
            t = time.perf_counter()
            try:
                p = sh(cmd, timeout=timeout)
                break
            except subprocess.TimeoutExpired:
                return None
            except OSError:
                if attempt == 9:
                    return None
                time.sleep(3)
        if p.returncode != 0:
            raise Failure(f"{' '.join(cmd)}: {p.stderr.decode(errors='replace')[-500:]}")
        best = min(best, time.perf_counter() - t)
    return best


def compile_times(sources: list[Path], work: Path, runs: int) -> dict[str, dict[str, float | None]]:
    from sable.compiler import Options, compile_source
    res: dict[str, dict[str, float | None]] = {}
    for src in sources:
        text = src.read_text()
        row: dict[str, float | None] = {}
        for name, opt in (("py -O", True), ("py -O0", False)):
            best = float("inf")
            for _ in range(runs):
                t = time.perf_counter()
                compile_source(text, Options(optimize=opt))
                best = min(best, time.perf_counter() - t)
            row[name] = best
        s = str(work / "ct.s")
        row["py -O (cli)"] = time_cmd([sys.executable, "-m", "sable", str(src), "-o", s], runs)
        if OCAML.exists() and not (src.stem in REALS and "ocaml" in NO_REALS):
            row["ocaml -O"] = time_cmd([str(OCAML), str(src), "-o", s], runs)
            row["ocaml -O0"] = time_cmd([str(OCAML), str(src), "-O0", "-o", s], runs)
        if LEAN.exists() and not (src.stem in REALS and "lean" in NO_REALS):
            row["lean -O"] = time_cmd([str(LEAN), str(src), "-o", s], runs, timeout=300)
            row["lean -O0"] = time_cmd([str(LEAN), str(src), "-O0", "-o", s], runs, timeout=300)
        res[src.stem] = row
        print(f"  compile {src.stem:10s} " + "  ".join(
            f"{k} {v * 1000:7.1f}ms" if v is not None else f"{k} timeout" for k, v in row.items()), flush=True)
    return res


def check_other_compilers(work: Path) -> dict[str, str]:
    """SableOCaml and the Lean sablec must give working programs too (riscv64, small input)."""
    notes: dict[str, str] = {}
    for tag, exe in (("ocaml", OCAML), ("lean", LEAN)):
        if not exe.exists():
            notes[tag] = "not built"
            continue
        bad = []
        for name in [n for n in NAMES if not (n in REALS and tag in NO_REALS)]:
            s = work / f"{name}.{tag}.s"
            check(sh([str(exe), str(PROGS / f"{name}.pas"), *(["-O"] if tag == "ocaml" else []), "-o", str(s)]),
                  f"{tag} {name}")
            x = work / f"{name}.{tag}.exe"
            check(sh([sys.executable, "-m", "sable.asm", str(s), "-o", str(x)]), f"link {tag} {name}")
            p = sh([QEMU["riscv64"], str(x)], PROGS / f"{name}.small.in")
            if p.returncode != 0 or p.stdout != (PROGS / f"{name}.small.out").read_bytes():
                bad.append(name)
        notes[tag] = "all outputs right" if not bad else "WRONG OUTPUT: " + ", ".join(bad)
    return notes


# ------------------------------------------------------------------------ main

def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--quick", action="store_true", help="-O and -O0, gcc -O2, one run, no big.py n=2000")
    ap.add_argument("--only", help="comma-separated program names")
    ap.add_argument("--runs", type=int, help="native runs per measurement (best of; default 3, --quick 1)")
    ap.add_argument("--jobs", type=int, default=os.cpu_count() or 2, help="parallel qemu runs and builds")
    ap.add_argument("--no-qemu", action="store_true")
    ap.add_argument("--no-native", action="store_true")
    ap.add_argument("--no-compile-time", action="store_true")
    ap.add_argument("--workdir", help="where executables and logs go (default: a fresh temporary directory)")
    ap.add_argument("--json", default=str(BENCH / "results.json"))
    ap.add_argument("--md", default=str(BENCH / "results.md"))
    ap.add_argument("--breakdown", action="store_true",
                    help="classify the executed riscv64 instructions of Sable -O and gcc -O2 (bench/breakdown.json)")
    ap.add_argument("--hot", metavar="NAME", help="print the hottest RISC-V instructions of Sable -O and gcc -O2")
    a = ap.parse_args()

    names = a.only.split(",") if a.only else NAMES
    runs = a.runs or (1 if a.quick else 3)
    scfgs = ["O", "O0"] if a.quick else list(SABLE)
    gcfgs = ["gcc-O2"] if a.quick else list(GCC)
    work = Path(a.workdir) if a.workdir else Path(tempfile.mkdtemp(prefix="sable-bench-"))
    work.mkdir(parents=True, exist_ok=True)
    have_cross = {t: shutil.which(CROSS_GCC[t]) is not None for t in CROSS_GCC}
    have_qemu = {t: shutil.which(QEMU[t]) is not None for t in QEMU}
    is_x86 = platform.machine() in ("x86_64", "AMD64")

    if a.hot:
        hot(a.hot, work)
        return
    if a.breakdown:
        breakdown(names, work, BENCH / "breakdown.json")
        return

    t_start = time.perf_counter()
    results: dict[str, Any] = {"programs": {}, "baseline": {}, "env": {
        "git": sh(["git", "-C", str(ROOT), "describe", "--always", "--dirty"]).stdout.decode().strip(),
        "machine": platform.machine(), "python": platform.python_version(), "runs": runs,
        "gcc": sh(["gcc", "-dumpfullversion"]).stdout.decode().strip(),
        "cross_gcc": have_cross, "qemu": have_qemu,
        "cpu": next((l.split(":", 1)[1].strip() for l in open("/proc/cpuinfo") if l.startswith("model name")), "?")
        if os.path.exists("/proc/cpuinfo") else "?"}}

    # 1. build everything (in parallel)
    (work / "base.pas").write_text(BASE_PAS)
    (work / "base.c").write_text(BASE_C)
    (work / "base.in").write_text("42\n")
    jobs: list[tuple[str, str, str, Path]] = []          # (name, cfg, target, src)
    targets = ["riscv64", "aarch64", "x86_64"]
    for name in names + ["base"]:
        psrc = PROGS / f"{name}.pas" if name != "base" else work / "base.pas"
        csrc = PROGS / "c" / f"{name}.c" if name != "base" else work / "base.c"
        for t in targets:
            if t == "x86_64" and not is_x86:
                continue
            if t != "x86_64" and (a.no_qemu or not have_qemu[t]):
                continue
            for c in scfgs:
                jobs.append((name, c, t, psrc))
            if have_cross[t]:
                for c in gcfgs:
                    jobs.append((name, c, t, csrc))

    def build(j: tuple[str, str, str, Path]) -> tuple[tuple[str, str, str], Path]:
        name, cfg, t, src = j
        exe = build_sable(src, cfg, t, work) if cfg in SABLE else build_gcc(src, cfg, t, work)
        return (name, cfg, t), exe

    print(f"building {len(jobs)} executables in {work}", flush=True)
    with ThreadPoolExecutor(a.jobs) as pool:
        exes = dict(pool.map(build, jobs))

    for name in names:
        results["programs"][name] = {"static": {}, "count": {}, "time": {}}
    for (name, cfg, t), exe in exes.items():
        if name != "base":
            results["programs"][name]["static"].setdefault(t, {})[cfg] = static_size(Path(str(exe) + ".s"), cfg in SABLE)

    # 2. dynamic instruction counts under qemu (in parallel)
    if not a.no_qemu:
        qjobs = [(k, e) for k, e in exes.items() if k[2] in QEMU]

        def count(item: tuple[tuple[str, str, str], Path]) -> tuple[tuple[str, str, str], int]:
            (name, cfg, t), exe = item
            stdin = work / "base.in" if name == "base" else PROGS / f"{name}.small.in"
            n, out, _ = run_counted(exe, t, stdin, work)
            want = b"42\n" if name == "base" else (PROGS / f"{name}.small.out").read_bytes()
            if out != want:
                raise Failure(f"WRONG OUTPUT: {name} {cfg} {t}: {out[:200]!r}")
            print(f"  count {name:8s} {cfg:7s} {t:8s} {n:>12,}", flush=True)
            return (name, cfg, t), n

        print(f"counting {len(qjobs)} runs under qemu", flush=True)
        with ThreadPoolExecutor(a.jobs) as pool:
            counts = dict(pool.map(count, qjobs))
        for (name, cfg, t), n in counts.items():
            if name == "base":
                results["baseline"].setdefault(t, {})[cfg] = n
        for (name, cfg, t), n in counts.items():
            if name != "base":
                results["programs"][name]["count"].setdefault(t, {})[cfg] = n - results["baseline"][t][cfg]

    # 3. native times on x86-64 (one at a time)
    if is_x86 and not a.no_native:
        print("timing natively", flush=True)
        for name in names:
            want = (PROGS / f"{name}.out").read_bytes()
            for cfg in scfgs + (gcfgs if have_cross["x86_64"] else []):
                dt, out = run_native(exes[(name, cfg, "x86_64")], PROGS / f"{name}.in", runs)
                if out != want:
                    raise Failure(f"WRONG OUTPUT: {name} {cfg} x86_64: {out[:200]!r}")
                results["programs"][name]["time"][cfg] = dt
                print(f"  time  {name:8s} {cfg:7s} {dt:8.3f}s", flush=True)

    # 4. compile times
    if not a.no_compile_time:
        print("compile times", flush=True)
        notes = check_other_compilers(work)
        results["other_compilers"] = notes
        print(f"  {notes}", flush=True)
        big_srcs = []
        from bench.big import gen
        for n in BIG[:2] if a.quick else BIG:
            p = work / f"big{n}.pas"
            p.write_text(gen(n))
            big_srcs.append(p)
        results["compile"] = compile_times([PROGS / f"{n}.pas" for n in names] + big_srcs, work, runs)

    results["seconds"] = time.perf_counter() - t_start
    Path(a.json).write_text(json.dumps(results, indent=1) + "\n")
    Path(a.md).write_text(markdown(results, names, scfgs, gcfgs))
    print(f"done in {results['seconds']:.0f}s: {a.json}, {a.md}")


# ------------------------------------------------------------------------ report

def fmt_n(n: float | None) -> str:
    return "–" if n is None else f"{n:,.0f}"


def markdown(r: dict[str, Any], names: list[str], scfgs: list[str], gcfgs: list[str]) -> str:
    out = ["# Sable benchmarks", "",
           f"`python3 -m bench.run` on {r['env']['cpu']} ({r['env']['machine']}), Python {r['env']['python']}, "
           f"gcc {r['env']['gcc']}; best of {r['env']['runs']} runs. Generated by bench/run.py.", ""]
    progs = r["programs"]
    for t in ("riscv64", "aarch64"):
        if not any(t in progs[n]["count"] for n in names):
            continue
        cfgs = [c for c in scfgs + gcfgs if any(c in progs[n]["count"].get(t, {}) for n in names)]
        out += [f"## Executed instructions, {t} (small input, start-up subtracted)", "",
                "| program | " + " | ".join(cfgs) + " | O / gcc-O2 |", "|---|" + "---:|" * (len(cfgs) + 1)]
        for n in names:
            c = progs[n]["count"].get(t, {})
            ratio = f"{c['O'] / c['gcc-O2']:.2f}" if c.get("O") and c.get("gcc-O2") else "–"
            out.append(f"| {n} | " + " | ".join(fmt_n(c.get(k)) for k in cfgs) + f" | {ratio} |")
        base = r["baseline"].get(t, {})
        out += ["", "Start-up (a program that reads and writes one number): " +
                ", ".join(f"{k} {v:,}" for k, v in base.items()), ""]
    if any(progs[n]["time"] for n in names):
        cfgs = [c for c in scfgs + gcfgs if any(c in progs[n]["time"] for n in names)]
        out += ["## Native time, x86-64 (large input), seconds", "",
                "| program | " + " | ".join(cfgs) + " | O / gcc-O2 |", "|---|" + "---:|" * (len(cfgs) + 1)]
        for n in names:
            c = progs[n]["time"]
            ratio = f"{c['O'] / c['gcc-O2']:.2f}" if c.get("O") and c.get("gcc-O2") else "–"
            out.append(f"| {n} | " + " | ".join(f"{c[k]:.3f}" if k in c else "–" for k in cfgs) + f" | {ratio} |")
        out.append("")
    for t in ("riscv64", "aarch64", "x86_64"):
        if not any(t in progs[n]["static"] for n in names):
            continue
        cfgs = [c for c in scfgs + gcfgs if any(c in progs[n]["static"].get(t, {}) for n in names)]
        out += [f"## Static size, {t} (instructions of the program, without the runtime or libc)", "",
                "| program | " + " | ".join(cfgs) + " |", "|---|" + "---:|" * len(cfgs)]
        for n in names:
            c = progs[n]["static"].get(t, {})
            out.append(f"| {n} | " + " | ".join(fmt_n(c.get(k)) for k in cfgs) + " |")
        out.append("")
    if "compile" in r:
        cols = list(next(iter(r["compile"].values())).keys())
        out += ["## Compile time, ms (to assembly, riscv64)", "",
                "`py` is Python Sable inside one process (no start-up); `(cli)` is `python3 -m sable` "
                "as a command; ocaml and lean are the native executables.", "",
                "| program | " + " | ".join(cols) + " |", "|---|" + "---:|" * len(cols)]
        for n, row in r["compile"].items():
            out.append(f"| {n} | " + " | ".join("timeout" if row.get(k) is None else f"{row[k] * 1000:.1f}"
                                               for k in cols) + " |")
        out += ["", f"Other compilers' outputs: {r.get('other_compilers')}", ""]
    out += [f"Whole run: {r['seconds']:.0f} s.", ""]
    return "\n".join(out)


# ------------------------------------------------------------------------ --hot

def profile(exe: Path, stdin: Path, work: Path) -> tuple[int, Counter[int], dict[int, str], dict[int, str]]:
    """Executed instructions per address (riscv64), with objdump's text and function for each."""
    n, _, pcs = run_counted(exe, "riscv64", stdin, work, profile=True)
    assert pcs is not None
    dis = sh(["riscv64-linux-gnu-objdump", "-d", "--no-show-raw-insn", str(exe)]).stdout.decode()
    text: dict[int, str] = {}
    where: dict[int, str] = {}
    func = ""
    for line in dis.splitlines():
        m = re.match(r"^([0-9a-f]+) <(.+)>:", line)
        if m:
            func = m.group(2)
            continue
        m = re.match(r"^\s+([0-9a-f]+):\s+(.*)$", line)
        if m:
            pc = int(m.group(1), 16)
            text[pc] = re.sub(r"\s+", " ", m.group(2).strip())
            where[pc] = func
    return n, pcs, text, where


SAVED = re.compile(r"^(sd|ld) (ra|s[0-9]|s1[01]|fp),-?\d+\((sp|s0|fp)\)$")
CATEGORIES = ["frame", "call/ret", "move", "jump", "const", "check", "load", "store", "branch", "mul/div", "alu"]


def classify(pc: int, text: dict[int, str]) -> str:
    """A rough class of one RISC-V instruction, from objdump's text."""
    t = text.get(pc, "?")
    op = t.split(" ", 1)[0]
    if SAVED.match(t) or re.match(r"^(addi (sp,sp|s0,sp),|mv (t6,s0|sp,t6|s0,sp|sp,s0)$)", t):
        return "frame"
    if op in ("jal", "jalr", "ret", "call", "tail") or (op == "j" and "<P." in t and "+" not in t):
        return "call/ret"
    if op == "mv":
        return "move"
    if op == "j":
        return "jump"
    if op in ("li", "lui", "auipc") or (op == "addiw" and text.get(pc - 4, "").startswith("lui")):
        return "const"
    if op.startswith("b"):
        nxt = text.get(pc + 4, "")
        return "check" if "__rt_error" in nxt else "branch"
    if op in ("ld", "lbu", "lb", "lw", "lwu", "lh", "lhu"):
        return "load"
    if op in ("sd", "sb", "sw", "sh"):
        return "store"
    if op.startswith(("mul", "div", "rem")):
        return "mul/div"
    return "alu"


def reuse_or_build(build: Any, src: Path, cfg: str, work: Path) -> Path:
    """The riscv64 executable a previous run left in --workdir, or a new one."""
    exe = work / f"{src.stem}.{cfg}.riscv64"
    return exe if exe.exists() else build(src, cfg, "riscv64", work)


def breakdown(names: list[str], work: Path, out: Path) -> None:
    """Executed riscv64 instructions of Sable -O and gcc -O2 by class (the small inputs; start-up
    included, about 300 instructions for Sable and 2,000 for glibc)."""
    res: dict[str, dict[str, dict[str, int]]] = {}
    rows = ["| program | compiler | total | " + " | ".join(CATEGORIES) + " |",
            "|---|---|---:|" + "---:|" * len(CATEGORIES)]
    for name in names:
        res[name] = {}
        for cfg, build in (("O", build_sable), ("gcc-O2", build_gcc)):
            src = PROGS / (f"{name}.pas" if cfg in SABLE else f"c/{name}.c")
            exe = reuse_or_build(build, src, cfg, work)
            n, pcs, text, _ = profile(exe, PROGS / f"{name}.small.in", work)
            cats: Counter[str] = Counter()
            for pc, k in pcs.items():
                cats[classify(pc, text)] += k
            res[name][cfg] = {"total": n, **{c: cats[c] for c in CATEGORIES}}
            rows.append(f"| {name} | {cfg} | {n:,} | " + " | ".join(f"{cats[c]:,}" for c in CATEGORIES) + " |")
            print(rows[-1], flush=True)
    out.write_text(json.dumps(res, indent=1) + "\n")
    print("\n".join(rows))


def hot(name: str, work: Path, top: int = 40) -> None:
    """The hottest instructions of Sable -O and gcc -O2 on riscv64, with the small input."""
    for cfg, build in (("O", build_sable), ("gcc-O2", build_gcc)):
        src = PROGS / (f"{name}.pas" if cfg in SABLE else f"c/{name}.c")
        exe = reuse_or_build(build, src, cfg, work)
        n, pcs, text, where = profile(exe, PROGS / f"{name}.small.in", work)
        funcs: Counter[str] = Counter()
        for pc, k in pcs.items():
            funcs[where.get(pc, "?")] += k
        print(f"==== {name} {cfg}: {n:,} instructions")
        for f, k in funcs.most_common(8):
            print(f"  {k:>12,} {100 * k / n:5.1f}%  {f}")
        for pc in sorted(pc for pc, _ in pcs.most_common(top)):
            print(f"  {pcs[pc]:>10,}  {pc:x}  {where.get(pc, '?'):20s} {classify(pc, text):8s} {text.get(pc, '?')}")


if __name__ == "__main__":
    main()
