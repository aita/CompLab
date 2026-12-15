"""The compiler written only in Lean (lean/SableCMain.lean): every example, through Sable's own
assembler and linker, under qemu.  Skipped unless `lake build sablec` has been run."""
from __future__ import annotations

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
