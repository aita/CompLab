"""Properties aimed at the optimiser, on the random programs of tests/props/gen.py
(nested routines that reach their parents' locals, uncalled ones, leaf
routines -O inlines, tail recursion, aliased var parameters, pointers,
records, in-place set and string updates, division by constants, wide case
ranges, many live values). The interpreter of freshly lowered Quad is the
oracle (``--interp`` runs the same interpreter); doc/16-props.md §2.7.

(e) end to end: -O and -O0 on riscv64, aarch64 and x86_64 (each target whose
    tools are installed), at the target's largest K and at K=9 (and at a
    random K under the thorough profile), print what the interpreter prints
    and exit with its code (slow);
(i) the three implementations: Python's and SableOCaml's .s are byte for
    byte the same at -O and -O0, on riscv64, aarch64 and x86_64; the Lean
    sablec (riscv64 only) need not write Python's instructions, so its
    program, at -O and -O0, prints what the interpreter prints and exits with
    its code (each binary is skipped if it is not built);

The per-pass property (every pass of the middle end keeps the meaning) and
the certificates (accepted by the Lean checker at -O, at K=25 and K=9) are
test_props_programs.py's, on the same programs.
"""

from __future__ import annotations

import subprocess
import tempfile
from pathlib import Path

import pytest
from hypothesis import given, note, settings
from hypothesis import strategies as st

from sable.asm import assemble, link
from sable.compiler import Options, TargetName, run_exe
from sable.target import get
from tests.props import PROFILE, examples
from tests.props.build import compile_parts, executable, merged, parts_of, warm
from tests.props.gen import Program, programs
from tests.props.oracle import reference

ROOT = Path(__file__).resolve().parent.parent
OCAML = ROOT.parent / "SableOCaml" / "_build" / "default" / "bin" / "sablec.exe"
LEAN = ROOT / "lean" / ".lake" / "build" / "bin" / "sablec"
MACHINES: list[TargetName] = ["riscv64", "aarch64", "x86_64"]
TARGETS = [t for t in MACHINES if get(t).available()]


def configs(target: TargetName, k: int | None) -> dict[str, Options]:
    """-O and -O0 at the largest K and at K=9; at K=``k`` too, if given."""
    tg = get(target)
    ks = {tg.kmax, max(9, tg.kmin)} | ({min(max(k, tg.kmin), tg.kmax)} if k is not None else set())
    return {f"{o}-K{n}": Options(optimize=o == "O", k=n, target=target)
            for n in sorted(ks, reverse=True) for o in ("O", "O0")}


def random_k() -> st.SearchStrategy[int | None]:
    return st.integers(9, 27) if PROFILE == "thorough" else st.none()


@pytest.fixture(scope="module", autouse=True)
def compiled_real_unit() -> None:
    """SysReal for every configuration below, before the examples are timed (tests/props/build.py)."""
    warm(opt for t in MACHINES for opt in configs(t, None).values())
    warm(Options(optimize=o, k=get(t).kmax, target=t) for t in MACHINES for o in (True, False))


@pytest.mark.slow
@pytest.mark.skipif(not TARGETS, reason="no toolchain")
@settings(max_examples=examples(8))
@given(programs(), random_k())
def test_every_target_agrees_with_interpreter(p: Program, k: int | None) -> None:
    """As the command line builds it: the program's module and SysReal's (when
    it uses Real) compiled and assembled each on its own, then linked with the
    runtime by Sable's linker."""
    with tempfile.TemporaryDirectory() as tmp:
        parts = parts_of(p.pascal(), Path(tmp))
        want = reference(merged(parts))
        note(f"interpreter: exit {want[1]}, output {want[0]!r}")
        for t in TARGETS:
            tg = get(t)
            for name, opt in configs(t, k).items():
                exe = Path(tmp) / f"{t}-{name}"
                executable(parts, opt, exe)
                got = run_exe(exe, b"") if t == "riscv64" else tg.run(exe, b"")
                assert got == want, f"{t} {name}"
                exe.unlink()


# each implementation and the targets it has
IMPLS = [(n, b, ts) for n, b, ts in [("OCaml", OCAML, ["riscv64", "aarch64", "x86_64"]),
                                     ] if b.exists()]


@pytest.mark.skipif(not IMPLS, reason="SableOCaml's sablec.exe is not built")
@settings(max_examples=examples(10))
@given(programs())
def test_three_implementations_agree(p: Program) -> None:
    with tempfile.TemporaryDirectory() as tmp:
        parts = parts_of(p.pascal(), Path(tmp))
        pas = Path(tmp) / "gen.pas"
        for t in MACHINES:
            for flag in ("-O", "-O0"):
                impls = [(n, b) for n, b, ts in IMPLS if t in ts]
                if not impls:
                    continue
                # as the command line compiles it: a program that uses Real and SysReal
                # (doc/23-real.md §3) each to its own .s
                opts = Options(optimize=flag == "-O", k=get(t).kmax, target=t)   # sablec's K
                outs = compile_parts(parts, opts)
                for name, exe in impls:
                    out = Path(tmp) / name / "a.s"
                    out.parent.mkdir(exist_ok=True)
                    r = subprocess.run([str(exe), str(pas), flag, "--target", t, "-o", str(out)],
                                       stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=300)
                    assert r.returncode == 0, f"{name} {t} {flag}: {r.stderr}"
                    assert out.read_text() == outs[0].asm, f"{name} {t} {flag}: the .s differs from Python's"
                    for q, o in zip(parts[1:], outs[1:]):
                        unit = out.parent / (q.name.lower() + ".s")
                        assert unit.read_text() == o.program, f"{name} {t} {flag}: {unit.name} differs from Python's"
                        unit.unlink()
                    out.unlink()


@pytest.mark.skipif(not LEAN.exists() or "riscv64" not in TARGETS, reason="the Lean sablec is not built, or no riscv64 tools")
@settings(max_examples=examples(10))
@given(programs())
def test_lean_sablec_agrees_with_interpreter(p: Program) -> None:
    """The Lean sablec's program and SysReal's .s (when it uses Real, doc/23-real.md §3), linked by
    Sable's linker, print what the interpreter prints and exit with its code, at -O and -O0."""
    with tempfile.TemporaryDirectory() as tmp:
        parts = parts_of(p.pascal(), Path(tmp))
        want = reference(merged(parts))
        pas = Path(tmp) / "gen.pas"
        for flag in ("-O", "-O0"):
            out = Path(tmp) / f"lean{flag}" / "a.s"
            out.parent.mkdir()
            r = subprocess.run([str(LEAN), str(pas), flag, "-o", str(out)],
                               stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=300)
            assert r.returncode == 0, f"Lean {flag}: {r.stderr}"
            exe = out.parent / "a.out"
            exe.write_bytes(link([assemble(s.read_text()) for s in [out, *sorted(set(out.parent.glob("*.s")) - {out})]]))
            exe.chmod(0o755)
            assert run_exe(exe, b"") == want, f"Lean {flag}"
