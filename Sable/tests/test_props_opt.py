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
(i) the three implementations: Python's, SableOCaml's and the Lean sablec's
    .s are byte for byte the same at -O and -O0, on riscv64, and on aarch64
    and x86_64 for SableOCaml (the Lean sablec has riscv64 only; each binary
    is skipped if it is not built);

The per-pass property (every pass of the middle end keeps the meaning) and
the certificates (accepted by the Lean checker at -O, at K=25 and K=9) are
test_props_programs.py's, on the same programs.
"""

from __future__ import annotations

import copy
import functools
import subprocess
import tempfile
from pathlib import Path

import pytest
from hypothesis import given, note, settings
from hypothesis import strategies as st

from sable import driver
from sable.asm import Object, assemble, link
from sable.compiler import Options, Output, TargetName, compile_module, run_exe, runtime_object
from sable.driver import front_file
from sable.semant import REAL_UNIT
from sable.target import get
from tests.props import PROFILE, examples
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


@functools.cache
def real_unit(target: TargetName, optimize: bool, k: int) -> tuple[Output, Object]:
    """SysReal compiled and assembled at one configuration.

    SysReal is the same unit in every compilation (lowered on its own, with
    labels of its own: doc/23-real.md §3), so it is compiled once per run
    rather than once per example and configuration. It is most of the code of
    a small program that uses Real: compiled twelve times per example, as when
    the program was merged with it, it alone put such an example past the 5 s
    deadline."""
    part = driver.real_unit(driver.Units())
    out = compile_module(part.module, Options(optimize=optimize, k=k, target=target))
    return out, assemble(out.program, target)


@pytest.fixture(scope="module", autouse=True)
def compiled_real_unit() -> None:
    """Fills ``real_unit`` before the properties run: the first example that
    uses Real would otherwise pay for it inside its deadline."""
    for t in MACHINES:
        for opt in configs(t, None).values():
            real_unit(t, opt.optimize, opt.k)


@pytest.mark.slow
@pytest.mark.skipif(not TARGETS, reason="no toolchain")
@settings(max_examples=examples(8))
@given(programs(), random_k())
def test_every_target_agrees_with_interpreter(p: Program, k: int | None) -> None:
    """As the command line builds it: the program's module and SysReal's
    (when it uses Real) compiled and assembled each on its own, then linked
    with the runtime by Sable's linker."""
    with tempfile.TemporaryDirectory() as tmp:
        pas = Path(tmp) / "gen.pas"
        pas.write_text(p.pascal())
        parts = front_file(pas, [])
        want = reference(driver.merge([q.module for q in parts]))
        note(f"interpreter: exit {want[1]}, output {want[0]!r}")
        for t in TARGETS:
            tg = get(t)
            for name, opt in configs(t, k).items():
                o = compile_module(copy.deepcopy(parts[0].module), opt)   # compiling changes the module
                objs = [assemble(o.program, t)]
                if len(parts) > 1:
                    assert [q.name for q in parts[1:]] == [REAL_UNIT]
                    objs.append(real_unit(t, opt.optimize, opt.k)[1])
                exe = Path(tmp) / f"{t}-{name}"
                exe.write_bytes(link(objs + [runtime_object("crt0.s", t), runtime_object("rt.s", t)]))
                exe.chmod(0o755)
                got = run_exe(exe, b"") if t == "riscv64" else tg.run(exe, b"")
                assert got == want, f"{t} {name}"
                exe.unlink()


# each implementation and the targets it has
IMPLS = [(n, b, ts) for n, b, ts in [("OCaml", OCAML, ["riscv64", "aarch64", "x86_64"]),
                                     ("Lean", LEAN, ["riscv64"])] if b.exists()]


@pytest.mark.skipif(not IMPLS, reason="neither SableOCaml's sablec.exe nor the Lean sablec is built")
@settings(max_examples=examples(10))
@given(programs())
def test_three_implementations_agree(p: Program) -> None:
    src = p.pascal()
    with tempfile.TemporaryDirectory() as tmp:
        pas = Path(tmp) / "gen.pas"
        pas.write_text(src)
        parts = front_file(pas, [])
        assert [q.name for q in parts[1:]] in ([], [REAL_UNIT])
        for t in MACHINES:
            for flag in ("-O", "-O0"):
                impls = [(n, b) for n, b, ts in IMPLS if t in ts]
                if not impls:
                    continue
                # as the command line compiles it: a program that uses Real and SysReal
                # (doc/23-real.md §3) each to its own .s
                opts = Options(optimize=flag == "-O", k=get(t).kmax, target=t)   # sablec's K
                outs = [compile_module(copy.deepcopy(parts[0].module), opts)]
                outs += [real_unit(t, opts.optimize, opts.k)[0] for _ in parts[1:]]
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
