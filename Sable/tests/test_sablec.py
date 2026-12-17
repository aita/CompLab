"""The compiler written only in Lean (lean/SableCMain.lean): every example, through Sable's own
assembler and linker, under qemu; its command line, diagnostics and reports against
`python3 -m sable`. sablec need not write Python's instructions byte for byte: the tests look at
what the programs do, which files are written, the diagnostics and the certificates.
Skipped unless `lake build sablec` has been run."""
from __future__ import annotations

import json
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


def run_asm(asms: list[Path], stdin: bytes, tmp_path: Path) -> tuple[bytes, int]:
    """Link the .s files with Sable's own assembler and linker and run them under qemu:
    the program's stdout and exit code."""
    exe = tmp_path / "a.out"
    exe.write_bytes(link([assemble(s.read_text()) for s in asms]))
    exe.chmod(0o755)
    r = subprocess.run(["qemu-riscv64", str(exe)], input=stdin, capture_output=True, timeout=60)
    return r.stdout, r.returncode


def expected(src: Path) -> tuple[bytes, int]:
    """What the example must print and exit with (X.out, and X.code or 0)."""
    code = int(src.with_suffix(".code").read_text()) if src.with_suffix(".code").exists() else 0
    return src.with_suffix(".out").read_bytes(), code


def stdin_of(src: Path) -> bytes:
    return src.with_suffix(".in").read_bytes() if src.with_suffix(".in").exists() else b""


@pytest.mark.parametrize("k", [25, 9])
@pytest.mark.parametrize("src", EXAMPLES, ids=lambda p: p.stem)
def test_sablec(src: Path, k: int, tmp_path: Path) -> None:
    """-O0: the program does what the example expects. A program that uses Real comes with
    SysReal's .s next to it (doc/23-real.md §3), as Python writes it."""
    lean, py = tmp_path / "lean", tmp_path / "py"
    lean.mkdir()
    py.mkdir()
    subprocess.run([str(SABLEC), str(src), "-O0", "-o", str(lean / "a.s"), "--k", str(k)], check=True,
                   stdin=subprocess.DEVNULL)
    subprocess.run([sys.executable, "-m", "sable", str(src), "-O0", "--k", str(k), "-o", str(py / "a.s")],
                   check=True, cwd=ROOT, stdin=subprocess.DEVNULL)
    assert sorted(p.name for p in lean.iterdir()) == sorted(p.name for p in py.iterdir())
    units = [lean / "sysreal.s"] if (lean / "sysreal.s").exists() else []
    assert run_asm([lean / "a.s", *units], stdin_of(src), tmp_path) == expected(src)


def test_sablec_reports_errors(tmp_path: Path) -> None:
    bad = tmp_path / "bad.pas"
    bad.write_text("program a; var x: Integer; begin x := 'a' end.")
    r = subprocess.run([str(SABLEC), str(bad)], capture_output=True, text=True, stdin=subprocess.DEVNULL)
    assert r.returncode == 1 and r.stderr.startswith(f"{bad}:1:")


def test_sablec_fuel_out(tmp_path: Path) -> None:
    """A bounded -O loop that runs out of fuel is an internal error: a message, exit 1 (as an uncaught
    Python exception), and no .s. SABLEC_DEBUG_FUEL_OUT forces it (doc/17-sablec.md §9.5)."""
    src = tmp_path / "a.pas"
    shutil.copy(EXAMPLES[0], src)
    out = tmp_path / "out.s"
    env = {"PATH": "/usr/bin:/bin", "SABLEC_DEBUG_FUEL_OUT": "1", "LEAN_BACKTRACE": "0"}
    for args in [["-o", str(out)], []]:
        r = subprocess.run([str(SABLEC), str(src), "-O", "--dump", OPT_DUMPS, *args], capture_output=True,
                           text=True, stdin=subprocess.DEVNULL, env=env)
        assert (r.returncode, r.stdout, r.stderr) == (
            1, "", "sablec: internal error: debug (SABLEC_DEBUG_FUEL_OUT): the loop did not end within its bound\n")
        assert not out.exists() and not src.with_suffix(".s").exists()


@pytest.mark.parametrize("args", [[], ["-O"], ["-O0"], ["-O", "-O0"], ["-O0", "-O"], ["--k=9"], ["--k", "+9"],
                                  ["--k", " 1_0 "], ["--k", "x"], ["--k", "30"], ["--du", "quad"],
                                  ["--d", "quad"], ["-O0", "--dump", "quad,asm,alloc"], ["--dump", "zz,aa"],
                                  ["-cO"], ["-O0c"], ["--foo"], ["--regalloc", "irc"], ["--target", "riscv64"],
                                  ["--trace"], ["--sta"], ["--verify"], ["-O0", "--verif"]])
def test_sablec_command_line(args: list[str], tmp_path: Path) -> None:
    """The command line as Python's argparse reads it: the default (-O), -O and -O0 exclusive,
    --k=9, int() values, unique prefixes, run-together flags, --dump at -O0, the same errors."""
    src = ROOT / "examples" / "gcd.pas"
    out = []
    for name, cmd in [("lean", [str(SABLEC)]), ("py", [sys.executable, "-m", "sable"])]:
        asm = tmp_path / f"{name}.s"
        r = subprocess.run([*cmd, str(src), "-o", str(asm), *args], capture_output=True, text=True, cwd=ROOT,
                           stdin=subprocess.DEVNULL)
        last = r.stderr.splitlines()[-1:] if r.stderr else []
        out.append((r.returncode, r.stdout, [x.replace("sablec:", "sable:") for x in last], asm.exists()))
    assert out[0] == out[1]


@pytest.mark.parametrize("path", ["./nofile.pas", "examples//nofile.pas", "examples/./"])
def test_sablec_cannot_read(path: str) -> None:
    """`cannot read` names the file as pathlib spells it, as Python does."""
    rs = [subprocess.run([*cmd, path], capture_output=True, text=True, cwd=ROOT, stdin=subprocess.DEVNULL)
          for cmd in ([str(SABLEC)], [sys.executable, "-m", "sable"])]
    assert (rs[0].returncode, rs[0].stderr.replace("sablec:", "sable:")) == (rs[1].returncode, rs[1].stderr)


# ------------------------------------------------------------------- sablec -O

# Every stage sablec -O dumps (lean/tests/sablec_opt.sh).
OPT_DUMPS = "quad,ssa,opt,dessa,asm,alloc,peep,sched"


def dump_stages(dumps: bytes) -> list[str]:
    """The stages a --dump output shows, in order (each begins with a line `==== <stage> ====`)."""
    return [m.group(1) for m in re.finditer(r"^==== (\w+) ====$", dumps.decode(), re.M)]


@pytest.mark.parametrize("k", [25, 9])
@pytest.mark.parametrize("src", EXAMPLES, ids=lambda p: p.stem)
def test_sablec_opt_stages(src: Path, k: int, tmp_path: Path) -> None:
    """sablec -O dumps the same stages as Python's -O, and its program does what the example expects."""
    lean, py = tmp_path / "lean", tmp_path / "py"
    lean.mkdir()
    py.mkdir()
    ld = subprocess.run([str(SABLEC), str(src), "-O", "--k", str(k), "--dump", OPT_DUMPS, "-o", str(lean / "a.s")],
                        check=True, capture_output=True, stdin=subprocess.DEVNULL).stdout
    pd = subprocess.run([sys.executable, "-m", "sable", str(src), "-O", "--k", str(k), "--dump", OPT_DUMPS,
                         "-o", str(py / "a.s")], check=True, capture_output=True, cwd=ROOT,
                        stdin=subprocess.DEVNULL).stdout
    assert dump_stages(ld) == dump_stages(pd)
    assert sorted(p.name for p in lean.iterdir()) == sorted(p.name for p in py.iterdir())
    for d in (lean, py):
        units = [d / "sysreal.s"] if (d / "sysreal.s").exists() else []
        assert run_asm([d / "a.s", *units], stdin_of(src), tmp_path) == expected(src), d.name


def test_sablec_opt_long_branches(tmp_path: Path) -> None:
    """bench.big's gen(140) at K=9: the routine, allocated at -O, is out of reach of short
    conditional branches, so it is selected again with long ones (Pipeline.lean, compiler.py);
    Python takes that path here, and sablec's program prints and exits as Python's does."""
    from bench.big import gen
    from sable.compiler import Options, compile_source
    from sable.target import get
    cls = type(get("riscv64"))
    orig = cls.out_of_reach
    hits: list[bool] = []

    def spy(self: object, *a: object) -> bool:
        r: bool = orig(self, *a)  # type: ignore[arg-type]
        hits.append(r)
        return r
    src = tmp_path / "big.pas"
    src.write_text(gen(140))
    try:
        cls.out_of_reach = spy  # type: ignore[method-assign]
        compile_source(src.read_text(), Options(optimize=True, k=9))
    finally:
        cls.out_of_reach = orig  # type: ignore[method-assign]
    assert True in hits
    lean = tmp_path / "lean.s"
    subprocess.run([str(SABLEC), str(src), "-O", "--k", "9", "-o", str(lean)], check=True, capture_output=True,
                   stdin=subprocess.DEVNULL)
    py = subprocess.run([sys.executable, "-m", "sable", str(src), "-O", "--k", "9", "-o", str(tmp_path / "py.s"),
                         "--run"], capture_output=True, cwd=ROOT, stdin=subprocess.DEVNULL)
    assert run_asm([lean], b"", tmp_path) == (py.stdout, py.returncode)


# -------------------------------------------------------------------- units

UNITS = ROOT / "examples" / "units"
UNIT_PROGRAMS = sorted(p for p in UNITS.glob("*.pas") if re.search(r"^\s*program\b", p.read_text(), re.M | re.I))
UNIT_FILES = sorted(UNITS.glob("*.pas"))
UNIT_CASES = sorted(d for d in (ROOT / "lean" / "tests" / "units").iterdir() if d.is_dir())


def _both(src: Path, tmp_path: Path, *args: str) -> tuple[subprocess.CompletedProcess[bytes], dict[str, bytes],
                                                          subprocess.CompletedProcess[bytes], dict[str, bytes]]:
    """sablec and `python3 -m sable` on the same source and options, each writing into a directory
    of its own: what each exits with, prints, and the .s files it writes."""
    out = []
    for name, cmd in [("lean", [str(SABLEC)]), ("py", [sys.executable, "-m", "sable"])]:
        d = tmp_path / name
        d.mkdir()
        r = subprocess.run([*cmd, str(src.relative_to(ROOT)), "-o", str(d / "out.s"), *args], capture_output=True,
                           cwd=ROOT, stdin=subprocess.DEVNULL)
        out += [r, {f.name: f.read_bytes() for f in sorted(d.glob("*.s"))}]
    return out[0], out[1], out[2], out[3]


@pytest.mark.parametrize("opt", ["-O0", "-O"])
@pytest.mark.parametrize("k", [25, 9])
@pytest.mark.parametrize("src", UNIT_PROGRAMS, ids=lambda p: p.stem)
def test_sablec_units(src: Path, k: int, opt: str, tmp_path: Path) -> None:
    """A program with its units: one .s per module, named as Python names them, at -O0 and at -O;
    linked statically with Sable's own assembler and linker, it prints the expected output."""
    lr, ls, pr, ps = _both(src, tmp_path, opt, "--k", str(k))
    assert lr.returncode == pr.returncode == 0, lr.stderr
    assert sorted(ls) == sorted(ps) and len(ls) > 1
    assert run_asm(sorted((tmp_path / "lean").glob("*.s")), stdin_of(src), tmp_path) == expected(src)


@pytest.mark.parametrize("opt", ["-O0", "-O"])
@pytest.mark.parametrize("src", UNIT_FILES, ids=lambda p: p.stem)
def test_sablec_compile_only(src: Path, opt: str, tmp_path: Path) -> None:
    """-c: the file alone, a unit or a program, to one .s without the runtime, as Python writes it."""
    lr, ls, pr, ps = _both(src, tmp_path, opt, "-c")
    assert lr.returncode == pr.returncode == 0, lr.stderr
    assert list(ls) == list(ps) == ["out.s"]


@pytest.mark.parametrize("opt", ["-O0", "-O"])
@pytest.mark.parametrize("case", UNIT_CASES, ids=lambda p: p.name)
def test_sablec_unit_cases(case: Path, opt: str, tmp_path: Path) -> None:
    """lean/tests/units: the same exit code, the same diagnostics (message, order, file) and the
    same .s files (by name) as Python, for each file of the case as the one compiled, with and without -c."""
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
            lr, ls, pr, ps = _both(src, d, opt, *c, *args)
            # sablec's own messages begin "sablec:" where Python's begin "sable:"
            lerr = lr.stderr.replace(b"sablec: ", b"sable: ")
            assert (lr.returncode, lerr, sorted(ls)) == (pr.returncode, pr.stderr, sorted(ps)), (src, c)


# ------------------------------------------------- --stats, --cert, --verify, --viz

REPORTS = ["--stats", "--verify"]


def _reports(src: Path, tmp_path: Path, *args: str) -> list[tuple[int, bytes, bytes, bytes, bytes, bytes]]:
    """sablec and `python3 -m sable` with --stats, --verify, --cert and --viz: the exit code, stdout,
    stderr (the --stats lines, then what the checker printed), the certificate, the page and the .s."""
    out = []
    for name, cmd in [("lean", [str(SABLEC)]), ("py", [sys.executable, "-m", "sable"])]:
        d = tmp_path / name
        d.mkdir()
        r = subprocess.run([*cmd, str(src), *args, *REPORTS, "--cert", str(d / "c.json"), "--viz", str(d / "v.html"),
                            "-o", str(d / "a.s")], capture_output=True, cwd=ROOT, stdin=subprocess.DEVNULL)
        out.append((r.returncode, r.stdout, r.stderr, (d / "c.json").read_bytes(), (d / "v.html").read_bytes(),
                    (d / "a.s").read_bytes()))
    return out


def stat_keys(stderr: bytes) -> list[str]:
    """The lines of --stats and --verify with the counts left out (`P.Gcd rounds= spilled= ...`)."""
    return [re.sub(r"=(\([^)]*\)|\S+)", "=", x) for x in stderr.decode().splitlines()]


@pytest.mark.parametrize("opt", ["-O", "-O0"])
@pytest.mark.parametrize("k", [25, 9])
@pytest.mark.parametrize("src", EXAMPLES, ids=lambda p: p.stem)
def test_sablec_reports(src: Path, k: int, opt: str, tmp_path: Path) -> None:
    """--stats, --verify, --cert and --viz: sablec exits as Python does, prints nothing on stdout,
    writes a certificate, a page and the .s, and its own checker accepts the certificate
    (lean/tests/sablec_report.sh does the same, with units, -c and the long-branch retry)."""
    lean, py = _reports(src, tmp_path, opt, "--k", str(k))
    assert lean[0] == py[0] == 0 and lean[2].endswith(b"certificate accepted\n")
    assert lean[1] == py[1] == b""
    assert all(lean[3:]), "an empty certificate, page or .s"
    # --stats and --verify: the same lines for the same routines, in the same order (the counts may differ)
    assert stat_keys(lean[2]) == stat_keys(py[2])


@pytest.mark.parametrize("opt", ["-O", "-O0"])
@pytest.mark.parametrize("src", EXAMPLES, ids=lambda p: p.stem)
def test_sablec_cert_python_checks(src: Path, opt: str, tmp_path: Path) -> None:
    """sablec's certificate passes both checkers: Lean's sable-check, and the Python mirror of
    its regalloc checks (tests/certcheck.py)."""
    from sable.compiler import checker
    from tests.certcheck import check_regalloc
    cert = tmp_path / "c.json"
    subprocess.run([str(SABLEC), str(src), opt, "--cert", str(cert), "-o", str(tmp_path / "a.s")], check=True,
                   stdin=subprocess.DEVNULL)
    fs = json.loads(cert.read_text())["functions"]
    assert fs and all(f["regalloc"]["target"] == "riscv64" for f in fs)
    assert all(("dom" in f and "ssa" in f and "pcopies" in f) == (opt == "-O") for f in fs)
    for f in fs:
        check_regalloc(f["regalloc"])
    chk = checker()
    if chk is not None:
        p = subprocess.run([str(chk), str(cert)], capture_output=True, text=True, stdin=subprocess.DEVNULL)
        assert p.returncode == 0 and " FAIL" not in p.stdout, p.stdout


def test_sablec_viz_title(tmp_path: Path) -> None:
    """--viz: the title (the file's name) escaped for HTML, the source with "</" broken up and its
    non-ASCII characters kept, as Python's viz/page.py writes them; --cert '' writes nothing."""
    src = tmp_path / "a<&'\">.pas"
    src.write_text("program q;\nbegin\n  { コメント </script> \x01 \U0001F600 }\n  WriteLn(1)\nend.\n")
    out = []
    for name, cmd in [("lean", [str(SABLEC)]), ("py", [sys.executable, "-m", "sable"])]:
        d = tmp_path / name
        d.mkdir()
        r = subprocess.run([*cmd, str(src), "--viz", str(d / "v.html"), "--cert", "", "-o", str(d / "a.s")],
                           capture_output=True, cwd=ROOT, stdin=subprocess.DEVNULL)
        out.append((r.returncode, r.stderr, sorted(p.name for p in d.iterdir()), (d / "v.html").read_bytes()))
    assert out[0][:3] == out[1][:3] and out[0][0] == 0
    assert "a&lt;&amp;&#x27;&quot;&gt;.pas".encode() in out[0][3]
    source = json.dumps(src.read_text(), ensure_ascii=False).replace("</", "<\\/")
    assert source.encode() in out[0][3]
