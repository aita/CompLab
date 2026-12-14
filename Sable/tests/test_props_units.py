"""Units and dynamic linking (appendix B), on random programs.

* Cutting a random program into units — the types and globals in one, its
  routines in consecutive groups of random sizes, one unit each — does not
  change what it prints or its exit code (interpreter on the merged modules);
* the machine code agrees as well, linked statically and dynamically (slow),
  and so does the program in one piece, linked dynamically.
"""

from __future__ import annotations

import shutil
import tempfile
from pathlib import Path

import pytest
from hypothesis import given, reject, settings
from hypothesis import strategies as st

from sable.asm import LinkError
from sable.compiler import Options, compile_module, compile_program, link_dynamic, link_units, run_exe
from sable.driver import front, front_file, merge
from tests.props import examples
from tests.props.gen import KNOWN_BUGS, Program, programs
from tests.props.oracle import interp, reference

HAVE_QEMU = shutil.which("qemu-riscv64") is not None
cuts = st.lists(st.integers(1, 4), max_size=3)


def write(files: dict[str, str], d: Path) -> Path:
    for name, text in files.items():
        (d / name).write_text(text)
    return d / "main.pas"


@settings(max_examples=examples(40))
@given(programs(), cuts)
def test_units_keep_the_meaning(p: Program, cut: list[int]) -> None:
    _, m = front(p.pascal())
    want = reference(m)
    with tempfile.TemporaryDirectory() as tmp:
        main = write(p.split(cut), Path(tmp))
        parts = front_file(main)
    assert interp(merge([q.module for q in parts])) == want


def linked(make: object) -> None:
    """Run a link; a branch out of reach is bug 4 (doc/16-props.md), not this property's business."""
    try:
        make()  # type: ignore[operator]
    except LinkError as e:
        if "naive-long-branch" in KNOWN_BUGS and "out of reach" in str(e):
            reject()
        raise


@pytest.mark.slow
@pytest.mark.skipif(not HAVE_QEMU, reason="no qemu-riscv64")
@settings(max_examples=examples(15))
@given(programs(), cuts, st.sampled_from([Options(), Options(optimize=False, regalloc="naive"), Options(k=9)]))
def test_static_and_dynamic_linking_agree(p: Program, cut: list[int], opt: Options) -> None:
    src = p.pascal()
    _, m = front(src)
    want = reference(m)
    with tempfile.TemporaryDirectory() as tmp:
        d = Path(tmp)
        # the program in one piece, dynamically linked
        (d / "one").mkdir()
        _, m = front(src)
        one = compile_module(m, opt).program
        linked(lambda: link_dynamic(one, d / "one" / "prog"))
        assert run_exe(d / "one" / "prog", b"") == want, "one piece, dynamic"
        # in units, statically and dynamically
        main = write(p.split(cut), d)
        parts = compile_program(main, opt)
        static = d / "static"
        linked(lambda: static.write_bytes(link_units([o.program for _, o in parts])))
        static.chmod(0o755)
        assert run_exe(static, b"") == want, "units, static"
        (d / "dyn").mkdir()
        first = parts[0]
        linked(lambda: link_dynamic(first[1].program, d / "dyn" / "prog", first[0].uses,
                                    [(q.name, o.program, q.uses) for q, o in parts[1:]]))
        assert run_exe(d / "dyn" / "prog", b"") == want, "units, dynamic"
