"""Properties of whole programs, on random well-typed terminating programs
(tests/props/gen.py). The interpreter of Quad IR is the oracle throughout.

(a) every pass of the middle end keeps what the program prints and its exit
    code, and so does -O as a whole against -O0;
(a') constant folding agrees with run-time evaluation: the same program with
    its literals moved into variables behaves the same;
(b) the machine code under qemu agrees with the interpreter at -O/K=25,
    -O0/naive and -O/K=9 (slow);
(c) every certificate is accepted by the Python checks and by the Lean checker;
(2) printing the parsed program and parsing it again gives the same tree.
"""

from __future__ import annotations

import shutil
import tempfile
from pathlib import Path

import pytest
from hypothesis import given, note, reject, settings

from sable.asm import LinkError
from sable.compiler import Options, compile_module, link_own, run_exe
from sable.driver import front
from sable.parser import parse
from tests.props import examples
from tests.props.astprint import same, show
from tests.props.certs import check_lean, check_python
from tests.props.gen import KNOWN_BUGS, Program, programs
from tests.props.oracle import each_pass, interp, optimise, reference

HAVE_QEMU = shutil.which("qemu-riscv64") is not None
EX = Path(__file__).resolve().parent.parent / "examples"


@settings(max_examples=examples(60))
@given(programs())
def test_every_pass_keeps_the_meaning(p: Program) -> None:
    src = p.pascal()
    _, m = front(src)
    want = reference(m)
    note(f"interpreter: exit {want[1]}, output {want[0]!r}")

    def same_result(stage: str) -> None:
        assert interp(m) == want, f"after {stage}"

    each_pass(m, same_result)
    _, m2 = front(src)
    optimise(m2)
    assert interp(m2) == want, "-O against -O0"


@settings(max_examples=examples(60))
@given(programs())
def test_folding_agrees_with_run_time(p: Program) -> None:
    _, m = front(p.pascal())
    want = reference(m)
    _, h = front(p.pascal(hoist=True))
    assert interp(h) == want


CONFIGS = {"O": Options(), "O0-naive": Options(optimize=False, regalloc="naive"), "O-K9": Options(k=9)}


@pytest.mark.slow
@pytest.mark.skipif(not HAVE_QEMU, reason="no qemu-riscv64")
@settings(max_examples=examples(40))
@given(programs())
def test_machine_code_agrees_with_interpreter(p: Program) -> None:
    src = p.pascal()
    _, m = front(src)
    want = reference(m)
    with tempfile.TemporaryDirectory() as tmp:
        for name, opt in CONFIGS.items():
            _, m = front(src)
            res = compile_module(m, opt)
            exe = Path(tmp) / name
            try:
                exe.write_bytes(link_own(res.program))
            except LinkError as e:
                if "naive-long-branch" in KNOWN_BUGS and "out of reach" in str(e):
                    reject()
                raise
            exe.chmod(0o755)
            assert run_exe(exe, b"") == want, name


@settings(max_examples=examples(25))
@given(programs())
def test_certificates_are_accepted(p: Program) -> None:
    src = p.pascal()
    for name, opt in CONFIGS.items():
        _, m = front(src)
        cert = compile_module(m, opt).cert
        check_python(cert)
        failed = check_lean(cert)
        assert failed is None, f"{name}: the Lean checker rejects:\n{failed}"


@settings(max_examples=examples(150))
@given(programs())
def test_parser_round_trip(p: Program) -> None:
    a = parse(p.pascal())
    s = show(a)
    b = parse(s)
    assert same(a, b), s
    assert show(b) == s


@pytest.mark.parametrize("name", sorted(q.stem for q in EX.glob("*.pas")))
def test_parser_round_trip_examples(name: str) -> None:
    a = parse((EX / f"{name}.pas").read_text())
    s = show(a)
    assert same(a, parse(s))


@pytest.mark.xfail(strict=True, raises=LinkError,
                   reason="select() decides on long branches before allocation (naive-long-branch)")
def test_far_branch_with_own_linker() -> None:
    # tests/test_examples.py links with GNU ld, which relaxes the branch; our own
    # linker does not, so this is where examples/farbranch.pas shows the bug.
    _, m = front((EX / "farbranch.pas").read_text())
    link_own(compile_module(m, CONFIGS["O0-naive"]).program)
