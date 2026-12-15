"""The Lean checker on the hand-written certificates of lean/tests/: it accepts the
good ones and rejects each broken one for the expected reason (lean/tests/run.sh).
The broken ones include forged instruction metadata: a call whose defs are cut to
a0, a conditional branch without its taken label in jumps, an addi labelled move.
The Python mirror of the regalloc checks (tests/certcheck.py) must agree."""

from __future__ import annotations

import json
import subprocess
from pathlib import Path

import pytest

from sable.compiler import checker
from tests.certcheck import asm_labels, check_regalloc

LEAN = Path(__file__).resolve().parent.parent / "lean"


@pytest.mark.skipif(checker() is None, reason="sable-check is not built")
def test_run_sh() -> None:
    p = subprocess.run(["sh", str(LEAN / "tests" / "run.sh")], capture_output=True, text=True,
                       stdin=subprocess.DEVNULL, timeout=120)
    assert p.returncode == 0, p.stdout + p.stderr


@pytest.mark.parametrize("name,ok", [("call_ok", True), ("gcd_ok", True), ("bad_call_defs", False),
                                     ("bad_branch_jumps", False), ("bad_move_kind", False),
                                     ("bad_interference", False), ("bad_liveness", False)])
def test_python_mirror(name: str, ok: bool) -> None:
    cert = json.loads((LEAN / "tests" / f"{name}.json").read_text())
    rejected = False
    for f in cert["functions"]:
        try:
            check_regalloc(f["regalloc"])
        except AssertionError:
            rejected = True
    assert rejected != ok


def test_asm_labels_inside_names() -> None:
    """A label whose routine name starts with L holds a second ".L" (`.LP.Lookup.B3`):
    the whole label is read, and a ".L" after a name character is not a label."""
    assert asm_labels("j .LP.Lookup.B3") == [".LP.Lookup.B3"]
    assert asm_labels("beq `s0, `s1, .LP.A.Li.B1 # x.Ly .Lz") == [".LP.A.Li.B1", ".Lz"]
    assert asm_labels("lea `d0, [rip + .LP.Loop1.frame]") == [".LP.Loop1.frame"]


@pytest.mark.skipif(checker() is None, reason="sable-check is not built")
@pytest.mark.parametrize("opt", [True, False])
@pytest.mark.parametrize("target", ["riscv64", "aarch64", "x86_64"])
def test_lnames_certificate(opt: bool, target: str, tmp_path: Path) -> None:
    """Routines named Lookup, List, Loop1 and a nested Li: Python's mirror and the Lean
    checker both accept the branch labels .LP.Lookup.B<n> (they used to be cut at the
    inner .L)."""
    from sable.compiler import Options, compile_source
    src = (Path(__file__).resolve().parent.parent / "examples" / "lnames.pas").read_text()
    res = compile_source(src, Options(optimize=opt, target=target))
    names = [f["name"] for f in res.cert["functions"]]
    assert "P.Lookup" in names
    for f in res.cert["functions"]:
        check_regalloc(f["regalloc"])
    c = tmp_path / "cert.json"
    c.write_text(json.dumps(res.cert))
    chk = checker()
    assert chk is not None
    p = subprocess.run([str(chk), str(c)], capture_output=True, text=True, stdin=subprocess.DEVNULL)
    assert p.returncode == 0, p.stdout
