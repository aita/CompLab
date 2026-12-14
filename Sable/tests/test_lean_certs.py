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
from tests.certcheck import check_regalloc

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
