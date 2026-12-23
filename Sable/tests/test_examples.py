"""Every example, through every configuration, against its expected output.

The interpreter of Quad IR is the reference: after lowering, after SSA
construction, after each optimisation and after leaving SSA, it must print
the same thing. The machine code runs under qemu-riscv64 when it is
installed, and the certificate goes to the Lean checker when it is built.
"""

from __future__ import annotations

import json
import shutil
import subprocess
from pathlib import Path

import pytest

from sable import quad as Q
from sable.cfg import tidy
from sable.compiler import Options, checker, compile_source, link, run_exe
from sable.driver import front
from sable.opt.inline import inline_module
from sable.opt.inplace import inplace_module
from sable.opt.promote import promote
from sable.opt.sincos import sincos_module
from sable.pipeline import (adce, addrfold, copyprop, dce, deadslots, divchecks, divconst, dse, dvnt, gvn, loadvn,
                            loops, pre, reassoc, sccp)
from sable.quadinterp import run
from sable.ssa.build import build, check_ssa
from sable.ssa.destruct import destruct, merge_latch_copies

EX = Path(__file__).resolve().parent.parent / "examples"
NAMES = sorted(p.stem for p in EX.glob("*.pas"))


def expected(name: str) -> tuple[bytes, bytes, int]:
    inp = EX / f"{name}.in"
    code = EX / f"{name}.code"
    return ((inp.read_bytes() if inp.exists() else b""), (EX / f"{name}.out").read_bytes(),
            int(code.read_text()) if code.exists() else 0)


@pytest.mark.parametrize("name", NAMES)
def test_each_pass_keeps_meaning(name: str) -> None:
    stdin, out, code = expected(name)
    _, m = front((EX / f"{name}.pas").read_text())

    def same(stage: str) -> None:
        r = run(m, stdin)
        assert (r.output, r.code) == (out, code), stage

    same("lowered")
    inplace_module(m)
    same("inplace")
    for f in m.functions:
        tidy(f)
    sincos_module(m)
    same("sincos")
    inline_module(m)
    same("inline")
    promote(m)
    same("promote")
    for f in m.functions:
        build(f)
        check_ssa(f)
    same("ssa")
    for p in [sccp, copyprop, dvnt, reassoc, gvn, loadvn, divconst, divchecks, pre, copyprop, dce, adce, dse, deadslots,
              loops, sccp, copyprop, reassoc, gvn, loadvn, divconst, divchecks, pre, copyprop, dce, adce, dse, addrfold,
              dce]:
        for f in m.functions:
            p(f)
            check_ssa(f)
        same(p.__name__)
    for f in m.functions:
        destruct(f)
        tidy(f)
        assert all(not b.phis for b in f.blocks.values())
    same("out of ssa")
    for f in m.functions:
        merge_latch_copies(f)
    same("latch copies")


CONFIGS = {"O": Options(), "O0": Options(optimize=False), "K9": Options(k=9),
           "naive": Options(optimize=False, regalloc="naive")}
HAVE_QEMU = shutil.which("qemu-riscv64") is not None and shutil.which("riscv64-linux-gnu-as") is not None


@pytest.mark.parametrize("config", sorted(CONFIGS))
@pytest.mark.parametrize("name", NAMES)
def test_machine_code(name: str, config: str, tmp_path: Path) -> None:
    stdin, out, code = expected(name)
    res = compile_source((EX / f"{name}.pas").read_text(), CONFIGS[config])
    from tests.certcheck import check_regalloc
    for fn in res.cert["functions"]:
        check_regalloc(fn["regalloc"])
    chk = checker()
    if chk is not None:
        c = tmp_path / "cert.json"
        c.write_text(json.dumps(res.cert))
        p = subprocess.run([str(chk), str(c)], capture_output=True, text=True)
        assert p.returncode == 0, p.stdout
    if not HAVE_QEMU:
        pytest.skip("no RISC-V toolchain")
    exe = tmp_path / "prog"
    link(res.asm, exe)
    assert run_exe(exe, stdin) == (out, code)


def test_optimisation_reduces_work() -> None:
    for name, factor in [("matrix", 0.75), ("sieve", 0.99), ("queens", 0.9)]:
        stdin, _, _ = expected(name)
        _, m0 = front((EX / f"{name}.pas").read_text())
        before = run(m0, stdin).steps
        _, m = front((EX / f"{name}.pas").read_text())
        from sable.pipeline import optimize
        for f in m.functions:
            tidy(f)
            build(f)
            optimize(f)
            destruct(f)
            tidy(f)
        assert run(m, stdin).steps < before * factor, name


def test_range_checks_removed_but_not_the_failing_one() -> None:
    _, m = front((EX / "ranges.pas").read_text())
    from sable.pipeline import optimize
    f = m.functions[0]
    tidy(f)
    build(f)
    optimize(f)
    left = [q for b in f.blocks.values() for q in b.body if isinstance(q, Q.Check)]
    assert 1 <= len(left) <= 3


def test_run_timeout_keeps_the_output(tmp_path: Path, monkeypatch: pytest.MonkeyPatch,
                                      capsysbinary: pytest.CaptureFixture[bytes]) -> None:
    """``--run`` past its time limit: what the program printed before it, then the message."""
    import io
    import sys

    import sable.__main__ as cli

    def too_slow(exe: Path, stdin: bytes) -> tuple[bytes, int]:
        raise subprocess.TimeoutExpired([str(exe)], 60, output=b"so far\n", stderr=b"")

    monkeypatch.setattr(cli, "run_exe", too_slow)
    monkeypatch.setattr(sys, "stdin", io.TextIOWrapper(io.BytesIO(b"")))
    src = tmp_path / "p.pas"
    src.write_text("program P;\nbegin\n  WriteLn(1)\nend.\n")
    assert cli.main([str(src), "--run", "-o", str(tmp_path / "p.s")]) == 124
    out, err = capsysbinary.readouterr()
    assert out == b"so far\n"
    assert err.endswith(b"sable: the program did not finish in 60 s\n")


def test_read_at_end_of_input_is_runtime_error_106() -> None:
    """Read(n) with nothing left: Runtime error 106, as the machine code, not a ValueError."""
    _, m = front("program P; var i: Integer; begin WriteLn(1); Read(i); WriteLn(i) end.")
    r = run(m, b"")
    assert (r.output, r.code) == (b"1\nRuntime error 106\n", 106)
    assert (run(m, b"  \n").output, run(m, b"7").output) == (b"1\nRuntime error 106\n", b"1\n7\n")


@pytest.mark.parametrize("lit, msg", [("9" * 4301, "integer constant out of range"),
                                      ("#" + "7" * 4400, "character code " + "7" * 4400 + " is out of range"),
                                      ("#$" + "f" * 3600, r"character code \d{4335} is out of range")],
                         ids=["int", "char", "hexchar"])
def test_literals_past_4300_digits(lit: str, msg: str) -> None:
    """Past Python's int()/str() limit of 4300 digits: the usual diagnostics, not a ValueError."""
    from sable.source import CompileError
    with pytest.raises(CompileError, match=msg):
        front(f"program P; begin WriteLn({lit}) end.")
    # leading zeros do not count
    _, m = front("program P; begin WriteLn(" + "0" * 5000 + "7, #" + "0" * 5000 + "65) end.")
    assert run(m, b"").output == b"7A\n"


def test_immediates_are_64_bit() -> None:
    """Every immediate is a 64-bit Integer, as the ports' int64: lowering (a range check
    or case label over more than 2^63 values), strength reduction (i shl 63 is i * -2^63)
    and the Quad JSON reader (Python's int(), then wrapped) never make a wider one."""
    from sable.quadjson import read_opnd
    from tests.props.oracle import optimise
    lo, hi = -(1 << 63), (1 << 63) - 1

    def imms(m: Q.Module) -> list[int]:
        return [o.value for f in m.functions for b in f.blocks.values()
                for q in [*b.phis, *b.body, b.term] for o in Q.operands(q) if isinstance(o, Q.Imm)]
    _, m = front((EX / "wideranges.pas").read_text())
    assert all(lo <= v <= hi for v in imms(m))
    assert -1 in imms(m)                        # the range check of Lo..Hi: <=u 2^64 - 1
    optimise(m)
    assert all(lo <= v <= hi for v in imms(m)) and lo in imms(m)
    assert [read_opnd({"imm": v}) for v in (2**70, 2**63, -2**63 - 1, 1.5, -1.5, 1e30)] == \
        [Q.Imm(0), Q.Imm(lo), Q.Imm(hi), Q.Imm(1), Q.Imm(-1), Q.Imm(Q.signed(int(1e30)))]
