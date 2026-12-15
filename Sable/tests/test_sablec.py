"""The compiler written only in Lean (lean/SableCMain.lean): every example, through Sable's own
assembler and linker, under qemu.  Skipped unless `lake build sablec` has been run."""
from __future__ import annotations

import re
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

from sable.asm import assemble, link

ROOT = Path(__file__).resolve().parent.parent
SABLEC = ROOT / "lean" / ".lake" / "build" / "bin" / "sablec"
EXAMPLES = sorted((ROOT / "examples").glob("*.pas"))

pytestmark = pytest.mark.skipif(not SABLEC.exists() or shutil.which("qemu-riscv64") is None,
                                reason="needs lean/.lake/build/bin/sablec and qemu-riscv64")


@pytest.mark.parametrize("k", [25, 9])
@pytest.mark.parametrize("src", EXAMPLES, ids=lambda p: p.stem)
def test_sablec(src: Path, k: int, tmp_path: Path) -> None:
    asm = tmp_path / "a.s"
    subprocess.run([str(SABLEC), str(src), "-o", str(asm), "--k", str(k)], check=True)
    exe = tmp_path / "a.out"
    exe.write_bytes(link([assemble(asm.read_text())]))
    exe.chmod(0o755)
    stdin = src.with_suffix(".in").read_bytes() if src.with_suffix(".in").exists() else b""
    r = subprocess.run(["qemu-riscv64", str(exe)], input=stdin, capture_output=True, timeout=60)
    code = int(src.with_suffix(".code").read_text()) if src.with_suffix(".code").exists() else 0
    assert (r.stdout, r.returncode) == (src.with_suffix(".out").read_bytes(), code)


@pytest.mark.parametrize("k", [25, 9])
@pytest.mark.parametrize("src", EXAMPLES, ids=lambda p: p.stem)
def test_sablec_same_asm(src: Path, k: int, tmp_path: Path) -> None:
    """sablec's .s is byte-identical to `python3 -m sable -O0` (the long-branch retry included)."""
    lean, py = tmp_path / "lean.s", tmp_path / "py.s"
    subprocess.run([str(SABLEC), str(src), "-o", str(lean), "--k", str(k)], check=True,
                   stdin=subprocess.DEVNULL)
    subprocess.run([sys.executable, "-m", "sable", str(src), "-O0", "--k", str(k), "-o", str(py)],
                   check=True, cwd=ROOT, stdin=subprocess.DEVNULL)
    assert lean.read_bytes() == py.read_bytes()


def test_sablec_reports_errors(tmp_path: Path) -> None:
    bad = tmp_path / "bad.pas"
    bad.write_text("program a; var x: Integer; begin x := 'a' end.")
    r = subprocess.run([str(SABLEC), str(bad)], capture_output=True, text=True)
    assert r.returncode == 1 and r.stderr.startswith(f"{bad}:1:")


# ------------------------------------------------------------------- sablec -O

# The stages whose dumps sablec -O already writes as Python does (lean/tests/sablec_opt.sh).
OPT_DUMPS = "quad,ssa,opt,dessa,asm,alloc"


def _unported() -> str:
    """The -O passes not yet ported to Lean, from sablec's own refusal of a bare -O."""
    r = subprocess.run([str(SABLEC), str(EXAMPLES[0]), "-O", "-o", "/dev/null"],
                       capture_output=True, text=True, stdin=subprocess.DEVNULL)
    if r.returncode == 0:
        return ""
    assert r.returncode == 2 and "not ported" in r.stderr, r.stderr
    return r.stderr.split("yet: ", 1)[1].split(" not ported", 1)[0].replace(", ", ",")


@pytest.mark.parametrize("k", [25, 9])
@pytest.mark.parametrize("src", EXAMPLES, ids=lambda p: p.stem)
def test_sablec_opt_stages(src: Path, k: int, tmp_path: Path) -> None:
    """Every stage of sablec -O dumps what Python's -O dumps, with the passes not yet ported
    left out on both sides (lean/tests/pyopt.py); once all are ported, the .s is the same too."""
    skip = _unported()
    lean, py = tmp_path / "lean.s", tmp_path / "py.s"
    extra = ["--skip", skip] if skip else []
    ld = subprocess.run([str(SABLEC), str(src), "-O", "--k", str(k), "--dump", OPT_DUMPS, "-o", str(lean),
                         *extra], check=True, capture_output=True, stdin=subprocess.DEVNULL).stdout
    if skip:
        cmd = [sys.executable, str(ROOT / "lean" / "tests" / "pyopt.py"), str(src), "--skip", skip]
    else:
        cmd = [sys.executable, "-m", "sable", str(src), "-O"]
    pd = subprocess.run([*cmd, "--k", str(k), "--dump", OPT_DUMPS, "-o", str(py)], check=True,
                        capture_output=True, cwd=ROOT, stdin=subprocess.DEVNULL).stdout
    assert ld == pd
    if not skip:
        assert lean.read_bytes() == py.read_bytes()


# -------------------------------------------------------------------- units

UNITS = ROOT / "examples" / "units"
UNIT_PROGRAMS = sorted(p for p in UNITS.glob("*.pas") if re.search(r"^\s*program\b", p.read_text(), re.M | re.I))
UNIT_FILES = sorted(UNITS.glob("*.pas"))
UNIT_CASES = sorted(d for d in (ROOT / "lean" / "tests" / "units").iterdir() if d.is_dir())


def _both(src: Path, tmp_path: Path, *args: str) -> tuple[subprocess.CompletedProcess[bytes], dict[str, bytes],
                                                          subprocess.CompletedProcess[bytes], dict[str, bytes]]:
    """sablec and `python3 -m sable -O0` on the same source and options, each writing into a directory
    of its own: what each exits with, prints, and the .s files it writes."""
    out = []
    for name, cmd in [("lean", [str(SABLEC)]), ("py", [sys.executable, "-m", "sable", "-O0"])]:
        d = tmp_path / name
        d.mkdir()
        r = subprocess.run([*cmd, str(src.relative_to(ROOT)), "-o", str(d / "out.s"), *args], capture_output=True,
                           cwd=ROOT, stdin=subprocess.DEVNULL)
        out += [r, {f.name: f.read_bytes() for f in sorted(d.glob("*.s"))}]
    return out[0], out[1], out[2], out[3]


@pytest.mark.parametrize("k", [25, 9])
@pytest.mark.parametrize("src", UNIT_PROGRAMS, ids=lambda p: p.stem)
def test_sablec_units(src: Path, k: int, tmp_path: Path) -> None:
    """A program with its units: one .s per module, each byte-identical to Python's -O0; linked
    statically with Sable's own assembler and linker, it prints the expected output."""
    lr, ls, pr, ps = _both(src, tmp_path, "--k", str(k))
    assert lr.returncode == pr.returncode == 0, lr.stderr
    assert sorted(ls) == sorted(ps) and len(ls) > 1
    assert ls == ps
    exe = tmp_path / "a.out"
    exe.write_bytes(link([assemble(s.decode()) for s in ls.values()]))
    exe.chmod(0o755)
    inp = src.with_suffix(".in")
    r = subprocess.run(["qemu-riscv64", str(exe)], input=inp.read_bytes() if inp.exists() else b"",
                       capture_output=True, timeout=60)
    code = int(src.with_suffix(".code").read_text()) if src.with_suffix(".code").exists() else 0
    assert (r.stdout, r.returncode) == (src.with_suffix(".out").read_bytes(), code)


@pytest.mark.parametrize("src", UNIT_FILES, ids=lambda p: p.stem)
def test_sablec_compile_only(src: Path, tmp_path: Path) -> None:
    """-c: the file alone, a unit or a program, to one .s without the runtime, as Python writes it."""
    lr, ls, pr, ps = _both(src, tmp_path, "-c")
    assert lr.returncode == pr.returncode == 0, lr.stderr
    assert list(ls) == ["out.s"] and ls == ps


@pytest.mark.parametrize("case", UNIT_CASES, ids=lambda p: p.name)
def test_sablec_unit_cases(case: Path, tmp_path: Path) -> None:
    """lean/tests/units: the same exit code, the same diagnostics (message, order, file) and the
    same .s files as Python, for each file of the case as the one compiled, with and without -c."""
    args: list[str] = []
    if (case / "inc").is_dir():
        args += ["-I", str((case / "inc").relative_to(ROOT))]
    if (case / "args").exists():
        words = (case / "args").read_text().split()
        args += [w if w == "-I" else str((case / w).relative_to(ROOT)) for w in words]
    for src in sorted(p for p in case.glob("*.pas") if p.is_file()):
        for c in ([], ["-c"]):
            d = tmp_path / f"{src.stem}{''.join(c)}"
            d.mkdir()
            lr, ls, pr, ps = _both(src, d, *c, *args)
            # sablec's own messages begin "sablec:" where Python's begin "sable:"
            lerr = lr.stderr.replace(b"sablec: ", b"sable: ")
            assert (lr.returncode, lerr, ls) == (pr.returncode, pr.stderr, ps), (src, c)
