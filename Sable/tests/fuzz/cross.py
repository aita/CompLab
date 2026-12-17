"""The fuzzing campaign across the three compilers.

    python3 -m tests.fuzz.cross [--n N] [--seed S] [--jobs J] [--save DIR] [--only I]

run from Sable/. Input i of seed S is drawn from ``random.Random(S, i)``
(``mutate.any_input``), so ``--only I`` replays one. Each input is a
directory (main.pas, and units); each compiler runs in its own copy of it,
``main.pas -o out.s`` and a random choice of ``-O0`` / ``-c`` / ``-I inc``,
with standard input from /dev/null and a time limit. Then:

* every run ends cleanly: exit code 0, or 1 with each line of standard error
  a diagnostic ``FILE:LINE:COL: message`` or ``sable: ...`` (``sablec:`` is
  read as ``sable:``); no traceback, uncaught exception, panic, signal or
  timeout;
* the three agree: the same exit code, the same standard error byte for
  byte, and the same files written (the .s files, by name: the ports need
  not write Python's instructions byte for byte);
* when the run compiles a whole program (no ``-c``) and Python accepts it,
  each compiler's .s files (out.s and the units' .s it wrote) are linked
  with Sable's own assembler and linker (``sable.asm``) and run under
  qemu-riscv64, standard input from /dev/null and a time limit; each
  port's program prints and exits as Python's does. (Skipped if
  qemu-riscv64 is not there.)

The compilers: ``python3 -m sable``; SableOCaml's ``sablec.exe`` (or
``$SABLEC_OCAML``); the Lean ``sablec`` (or ``$SABLEC_LEAN``). One that is
not built is left out, with a note. A failing input is written to
``--save`` (default: a directory in the system's temporary directory) with
the outputs of each compiler.
"""

from __future__ import annotations

import argparse
import hashlib
import os
import random
import re
import shutil
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path

from sable.asm import assemble, link
from tests.fuzz.mutate import (
    SABLE,
    RandomChooser,
    Tree,
    any_input,
    corpus,
    pick,
    write_tree,
)

TIMEOUT = 120.0
RUN_TIMEOUT = 10.0
SLOW = 40.0

_DIAG = re.compile(r"^(sable: .*|[^:\n]+:\d+:\d+: .+)$")
_CRASH = ("Traceback", "Fatal error", "exception", "PANIC", "panic", "Stack overflow",
          "Segmentation", "INTERNAL", "uncaught", "Aborted", "RecursionError", "core dumped")


def compilers() -> dict[str, list[str]]:
    """The compilers that are there: name -> command."""
    out = {"py": [sys.executable, "-m", "sable"]}
    ml = Path(os.environ.get("SABLEC_OCAML", SABLE.parent / "SableOCaml/_build/default/bin/sablec.exe"))
    lean = Path(os.environ.get("SABLEC_LEAN", SABLE / "lean/.lake/build/bin/sablec"))
    for name, exe in (("ml", ml), ("lean", lean)):
        if exe.is_file() and os.access(exe, os.X_OK):
            out[name] = [str(exe)]
    return out


@dataclass
class Run:
    code: int               # the exit code; -N for signal N; 124 for the time limit
    err: str
    files: dict[str, str]   # the files written: name -> SHA-256 of the contents
    seconds: float
    asm: dict[str, str]     # the .s files written: name -> text


def run(cmd: list[str], src: Path, work: Path, args: list[str]) -> Run:
    shutil.copytree(src, work)
    env = dict(os.environ, PYTHONPATH=str(SABLE))
    t0 = time.monotonic()
    try:
        with open(os.devnull, "rb") as null:
            p = subprocess.run(cmd + ["main.pas", "-o", "out.s"] + args, cwd=work, stdin=null,
                               capture_output=True, timeout=TIMEOUT, env=env)
        code, err = p.returncode, p.stderr.decode("utf-8", "replace")
    except subprocess.TimeoutExpired:
        code, err = 124, f"timeout after {TIMEOUT:g} s"
    dt = time.monotonic() - t0
    err = re.sub(r"(?m)^sablec: ", "sable: ", err)
    files, asm = {}, {}
    for f in sorted(work.rglob("*")):
        rel = str(f.relative_to(work))
        if f.is_file() and not (src / rel).exists() and "__pycache__" not in rel:
            data = f.read_bytes()
            files[rel] = hashlib.sha256(data).hexdigest()
            if rel.endswith(".s"):
                asm[rel] = data.decode("utf-8", "replace")
    shutil.rmtree(work, ignore_errors=True)
    return Run(code, err, files, dt, asm)


def execute(r: Run, exe: Path) -> tuple[str, bytes, int]:
    """Link the run's .s files with sable.asm and run the program under qemu, standard input
    from /dev/null: ("ok", stdout, exit code), ("timeout", b"", 124), or ("link error: ...", b"", -1)."""
    try:
        exe.write_bytes(link([assemble(text) for _, text in sorted(r.asm.items())]))
    except Exception as e:  # noqa: BLE001 -- any error of sable.asm on a port's .s is a result to compare
        return f"link error: {type(e).__name__}: {e}", b"", -1
    exe.chmod(0o755)
    try:
        with open(os.devnull, "rb") as null:
            p = subprocess.run(["qemu-riscv64", str(exe)], stdin=null, capture_output=True, timeout=RUN_TIMEOUT,
                               check=False)
    except subprocess.TimeoutExpired:
        return "timeout", b"", 124
    finally:
        exe.unlink(missing_ok=True)
    return "ok", p.stdout, p.returncode


def clean(r: Run) -> str | None:
    """Why this run did not end cleanly, or None."""
    if r.code == 124:
        return "timeout"
    if r.code < 0:
        return f"signal {-r.code}"
    if r.code not in (0, 1):
        return f"exit code {r.code}"
    if any(s in r.err for s in _CRASH):
        return "crash message"
    if r.code == 1:
        lines = r.err.splitlines()
        if not lines:
            return "exit 1 without a message"
        bad = [ln for ln in lines if not _DIAG.match(ln)]
        if bad:
            return f"not a diagnostic: {bad[0][:80]!r}"
    if r.seconds > SLOW:
        return f"slow: {r.seconds:.1f} s"
    return None


def options(rng: random.Random, tree: Tree) -> list[str]:
    args = [f for inc in tree.include for f in ("-I", inc)]
    args += pick(RandomChooser(rng), [[], [], ["-O0"], ["-c"], ["--k", "9"]])
    return args


def draw(seed: int, i: int, texts: list[str]) -> tuple[Tree, list[str]]:
    rng = random.Random(f"{seed}/{i}")
    tree = any_input(RandomChooser(rng), texts)
    return tree, options(rng, tree)


def check(i: int, tree: Tree, args: list[str], cs: dict[str, list[str]],
          tmp: Path) -> tuple[str | None, dict[str, Run]]:
    """What is wrong (None if all is well), and the runs."""
    d = tmp / f"in{i}"
    write_tree(tree, d / "src")
    runs = {name: run(cmd, d / "src", d / name, args) for name, cmd in cs.items()}
    problems = []
    for name, r in runs.items():
        why = clean(r)
        if why:
            problems.append(f"{name}: {why}")
    ref = runs["py"]
    for name, r in runs.items():
        if name == "py":
            continue
        if r.code != ref.code:
            problems.append(f"{name}: exit {r.code}, py {ref.code}")
        elif r.err != ref.err:
            problems.append(f"{name}: stderr differs")
        elif sorted(r.files) != sorted(ref.files):
            problems.append(f"{name}: files differ")
    if ref.code == 0 and "-c" not in args and shutil.which("qemu-riscv64") is not None:
        want = execute(ref, d / "py.exe")
        if want[0] != "timeout":
            for name, r in runs.items():
                if name == "py" or r.code != 0 or sorted(r.files) != sorted(ref.files):
                    continue
                got = execute(r, d / f"{name}.exe")
                if got[0] != want[0] or got[2] != want[2]:
                    problems.append(f"{name}: program: {got[0]}, exit {got[2]}; py {want[0]}, exit {want[2]}")
                elif got[1] != want[1]:
                    problems.append(f"{name}: program: stdout differs from py's")
    shutil.rmtree(d, ignore_errors=True)
    return ("; ".join(problems) if problems else None), runs


def save(where: Path, seed: int, i: int, tree: Tree, args: list[str], why: str, runs: dict[str, Run]) -> Path:
    d = where / f"s{seed}-i{i}"
    shutil.rmtree(d, ignore_errors=True)
    write_tree(tree, d / "src")
    (d / "args").write_text(" ".join(args) + "\n")
    (d / "why").write_text(why + "\n")
    for name, r in runs.items():
        (d / f"{name}.err").write_text(r.err)
        (d / f"{name}.code").write_text(f"{r.code}\n")
        for rel, text in r.asm.items():
            (d / name / rel).parent.mkdir(parents=True, exist_ok=True)
            (d / name / rel).write_text(text)
    return d


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="python3 -m tests.fuzz.cross", description=__doc__.split("\n")[0])
    ap.add_argument("--n", type=int, default=200, help="number of inputs")
    ap.add_argument("--seed", type=int, default=0)
    ap.add_argument("--start", type=int, default=0, help="first input index")
    ap.add_argument("--jobs", type=int, default=os.cpu_count() or 1)
    ap.add_argument("--only", type=int, default=None, help="replay input I alone")
    ap.add_argument("--save", default=os.path.join(tempfile.gettempdir(), "sable-fuzz"))
    ap.add_argument("--quiet", action="store_true")
    a = ap.parse_args(argv)
    cs = compilers()
    missing = sorted({"py", "ml", "lean"} - set(cs))
    if missing:
        print(f"note: not built, left out: {', '.join(missing)}", file=sys.stderr)
    texts = corpus()
    idx = [a.only] if a.only is not None else list(range(a.start, a.start + a.n))
    failures = 0
    counts: dict[str, int] = {"accepted": 0, "rejected": 0, "run": 0}
    t0 = time.monotonic()
    with tempfile.TemporaryDirectory(prefix="sable-fuzz-") as tmpdir:
        tmp = Path(tmpdir)

        def one(i: int) -> tuple[int, Tree, list[str], tuple[str | None, dict[str, Run]]]:
            tree, args = draw(a.seed, i, texts)
            return i, tree, args, check(i, tree, args, cs, tmp)

        with ThreadPoolExecutor(a.jobs) as ex:
            for i, tree, args, (why, runs) in ex.map(one, idx):
                counts["accepted" if runs["py"].code == 0 else "rejected"] += 1
                counts["run"] += runs["py"].code == 0 and "-c" not in args and shutil.which("qemu-riscv64") is not None
                if why is None:
                    continue
                failures += 1
                d = save(Path(a.save), a.seed, i, tree, args, why, runs)
                print(f"FAIL input {i} ({' '.join(args)}): {why}\n  saved in {d}", flush=True)
    dt = time.monotonic() - t0
    print(f"fuzz: {len(idx)} inputs ({counts['accepted']} accepted, {counts['run']} of them run, "
          f"{counts['rejected']} rejected), "
          f"seed {a.seed}, {', '.join(cs)}: {failures} failing, {dt:.0f} s")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
