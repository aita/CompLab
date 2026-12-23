"""Units: a program split into files (appendix B §1).

Every program in examples/units runs in the interpreter (the modules merged)
and as machine code (each module assembled on its own, linked statically),
and prints what the same program written into one file prints. A unit
compiled alone gives the same assembly as when compiled with a program.
The error messages are the appendix's, word for word.
"""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

from sable import ast as A
from sable.cfg import tidy
from sable.compiler import Options, checker, compile_program, link_units, run_exe
from sable.driver import front_file, merge
from sable.parser import parse_comp_unit
from sable.pipeline import (adce, addrfold, copyprop, dce, divchecks, divconst, dse, gvn, loadvn, loops, pre, reassoc,
                            sccp)
from sable.quadinterp import run
from sable.source import CompileError
from sable.ssa.build import build, check_ssa
from sable.ssa.destruct import destruct

ROOT = Path(__file__).resolve().parent.parent
EX = ROOT / "examples" / "units"
FLAT = EX / "flat"


def is_program(p: Path) -> bool:
    return isinstance(parse_comp_unit(p.read_text(), iface_only=True), A.Program)


PROGRAMS = sorted(p.stem for p in EX.glob("*.pas") if is_program(p))
UNITS = sorted(p.stem for p in EX.glob("*.pas") if not is_program(p))
HAVE_QEMU = shutil.which("qemu-riscv64") is not None


def expected(name: str) -> tuple[bytes, bytes, int]:
    inp, code = EX / f"{name}.in", EX / f"{name}.code"
    return ((inp.read_bytes() if inp.exists() else b""), (EX / f"{name}.out").read_bytes(),
            int(code.read_text()) if code.exists() else 0)


def test_there_are_enough_examples() -> None:
    assert len(PROGRAMS) >= 4 and len(UNITS) >= 6


# ------------------------------------------------------------------ running

@pytest.mark.parametrize("name", PROGRAMS)
def test_interp(name: str) -> None:
    stdin, out, code = expected(name)
    parts = front_file(EX / f"{name}.pas")
    assert len(parts) > 1 and not parts[0].is_unit and all(p.is_unit for p in parts[1:])
    r = run(merge([p.module for p in parts]), stdin)
    assert (r.output, r.code) == (out, code)


@pytest.mark.parametrize("name", PROGRAMS)
def test_each_pass_keeps_meaning(name: str) -> None:
    stdin, out, code = expected(name)
    m = merge([p.module for p in front_file(EX / f"{name}.pas")])
    for f in m.functions:
        tidy(f)
        build(f)
        check_ssa(f)
    for p in [sccp, copyprop, reassoc, gvn, loadvn, divconst, divchecks, pre, copyprop, dce, adce, dse, loops,
              sccp, copyprop, reassoc, gvn, loadvn, divconst, divchecks, pre, copyprop, dce, adce, dse, addrfold, dce]:
        for f in m.functions:
            p(f)
            check_ssa(f)
    for f in m.functions:
        destruct(f)
        tidy(f)
    r = run(m, stdin)
    assert (r.output, r.code) == (out, code)


@pytest.mark.parametrize("name", PROGRAMS)
def test_flat_version_prints_the_same(name: str) -> None:
    stdin, out, code = expected(name)
    parts = front_file(FLAT / f"{name}.pas")
    assert len(parts) == 1
    r = run(parts[0].module, stdin)
    assert (r.output, r.code) == (out, code)


CONFIGS = {"O": Options(), "O0": Options(optimize=False), "K9": Options(k=9)}


@pytest.mark.parametrize("config", sorted(CONFIGS))
@pytest.mark.parametrize("name", PROGRAMS)
def test_machine_code(name: str, config: str, tmp_path: Path) -> None:
    stdin, out, code = expected(name)
    res = compile_program(EX / f"{name}.pas", CONFIGS[config])
    from tests.certcheck import check_regalloc
    for _, o in res:
        for fn in o.cert["functions"]:
            check_regalloc(fn["regalloc"])
    chk = checker()
    if chk is not None:
        c = tmp_path / "cert.json"
        c.write_text(json.dumps({"version": 1, "functions": [f for _, o in res for f in o.cert["functions"]]}))
        p = subprocess.run([str(chk), str(c)], capture_output=True, text=True)
        assert p.returncode == 0, p.stdout
    if not HAVE_QEMU:
        pytest.skip("no qemu-riscv64")
    exe = tmp_path / "prog"
    exe.write_bytes(link_units([o.program for _, o in res]))
    exe.chmod(0o755)
    assert run_exe(exe, stdin) == (out, code)


@pytest.mark.skipif(shutil.which("riscv64-linux-gnu-as") is None or not HAVE_QEMU, reason="no GNU toolchain")
def test_gnu_toolchain(tmp_path: Path) -> None:
    from sable.compiler import link_many
    stdin, out, code = expected("rects")
    res = compile_program(EX / "rects.pas", Options())
    link_many([res[0][1].asm] + [o.program for _, o in res[1:]], tmp_path / "prog")
    assert run_exe(tmp_path / "prog", stdin) == (out, code)


def sable(*args: str, stdin: bytes = b"", cwd: Path | None = None) -> subprocess.CompletedProcess[bytes]:
    return subprocess.run([sys.executable, "-m", "sable", *args], input=stdin, capture_output=True,
                          cwd=cwd, env={"PYTHONPATH": str(ROOT), "PATH": "/usr/bin:/bin"}, timeout=120)


def test_command_line(tmp_path: Path) -> None:
    stdin, out, code = expected("adt")
    p = sable(str(EX / "adt.pas"), "--interp", stdin=stdin)
    assert (p.stdout, p.returncode) == (out, code)
    if HAVE_QEMU:
        p = sable(str(EX / "adt.pas"), "-o", str(tmp_path / "adt.s"), "--run", stdin=stdin)
        assert (p.stdout, p.returncode) == (out, code), p.stderr
        # one .s per module, the units' next to the program's
        assert sorted(x.name for x in tmp_path.glob("*.s")) == ["adt.s", "intqueue.s", "intstack.s"]


# ------------------------------------------------------- separate compilation

def test_unit_alone_compiles_to_the_same_assembly(tmp_path: Path) -> None:
    """For each unit of each program, at -O and at -O0: -c gives the .s the
    whole compilation gives (also with the units it uses read only up to
    'implementation')."""
    for opt in (Options(), Options(optimize=False)):
        seen: dict[str, str] = {}
        for name in PROGRAMS:
            for part, o in compile_program(EX / f"{name}.pas", opt)[1:]:
                if part.name in seen:
                    assert seen[part.name] == o.program
                    continue
                seen[part.name] = o.program
                [(alone, a)] = compile_program(part.path, opt, full=False)
                assert alone.is_unit and alone.name == part.name
                assert a.program == o.program, part.name
        assert len(seen) == len(UNITS)
    p = sable("-c", str(EX / "shapes.pas"), "-o", str(tmp_path / "shapes.s"))
    assert p.returncode == 0, p.stderr
    [(_, o)] = compile_program(EX / "shapes.pas", Options(), full=False)
    assert (tmp_path / "shapes.s").read_text() == o.program


def test_labels_and_exports() -> None:
    """§1.5: U$ labels; .globl for the interface's routines and variables
    and U$.init only; the flag U$.inited and the strings local."""
    [(_, o)] = compile_program(EX / "geometry.pas", Options(), full=False)
    globl = sorted(re.findall(r"\.globl (\S+)", o.program))
    assert globl == sorted(["Geometry$.init", "Geometry$Move", "Geometry$Manhattan", "Geometry$Show",
                            "Geometry$origin", "Geometry$moves", "Geometry$.C.dx", "Geometry$.C.dy"])
    labels = set(re.findall(r"^([^\s.][^\s:]*):", o.program, re.M))
    assert {"Geometry$.inited", "Geometry$S.0"} <= labels
    assert all(lab.startswith("Geometry$") for lab in labels)
    [(_, p)] = compile_program(EX / "records.pas", Options(), full=False)
    assert re.findall(r"\.globl (\S+)", p.program) == ["sable_main"]
    assert "call Geometry$.init" in p.program and "Geometry$origin" in p.program


def write(d: Path, files: dict[str, str]) -> None:
    for name, text in files.items():
        (d / name).write_text(text)


def test_nested_routines_typed_constants_and_globals_in_memory(tmp_path: Path) -> None:
    write(tmp_path, {
        "u.pas": """unit U;
interface
var x: Integer;
function F(n: Integer): Integer;
implementation
const j: Integer = 3;
var y: Integer;
function F(n: Integer): Integer;
  const k: Integer = 4;
  function G: Integer; begin G := n * k end;
begin F := G + j end;
begin x := 1; y := 2 end.""",
        "main.pas": "program M; uses U; begin WriteLn(F(5), ' ', x) end.",
    })
    parts = front_file(tmp_path / "main.pas")
    assert run(merge([p.module for p in parts])).output == b"23 1\n"
    [(_, o)] = compile_program(tmp_path / "u.pas", Options(optimize=False), full=False)
    labels = set(re.findall(r"^([^\s.][^\s:]*):", o.program, re.M))
    assert {"U$.init", "U$F", "U$F.G", "U$x", "U$y", "U$.C.j", "U$.C.F.k", "U$.inited"} <= labels
    # with -O the nested G is expanded into F and then dropped (21-backopt §8)
    [(_, o)] = compile_program(tmp_path / "u.pas", Options(), full=False)
    labels = set(re.findall(r"^([^\s.][^\s:]*):", o.program, re.M))
    assert {"U$.init", "U$F", "U$x", "U$y", "U$.C.j", "U$.C.F.k", "U$.inited"} <= labels
    assert "U$F.G" not in labels
    # x and y are in memory even though only the unit's own routines use them
    assert {d.label for d in parts[1].module.data} >= {"U$x", "U$y"}


def test_no_label_collisions(tmp_path: Path) -> None:
    """Names that clashed under the first draft of §1.5: variables init and
    inited (U$init, U$inited against U$.init, U$.inited), and routine C's
    nested routine k (U$C.k) against the top-level typed constant k (U$.C.k);
    typed constants in routines and nested routines too."""
    write(tmp_path, {
        "u.pas": """unit U;
interface
var init, inited: Integer;
procedure Setup;
procedure C;
procedure D;
implementation
const k: Integer = 1;
procedure Setup; begin init := 5; inited := 6 end;
procedure C;
  { recursive (not in tail position), so -O keeps them as routines with labels }
  procedure Q;
    const k: Integer = 3;
  begin WriteLn(k); if k < 0 then begin Q; WriteLn end end;
  procedure k;
  begin WriteLn('k'); if init < 0 then begin k; WriteLn end end;
begin Q; k end;
procedure D;
  const k: Integer = 2;
begin WriteLn(k) end;
begin WriteLn(k) end.""",
        "main.pas": "program M; uses U; begin Setup; C; D; WriteLn(init, inited) end.",
    })
    want = b"1\n3\nk\n2\n56\n"
    parts = front_file(tmp_path / "main.pas")
    assert run(merge([p.module for p in parts])).output == want
    res = compile_program(tmp_path / "main.pas", Options())
    [(_, o)] = compile_program(tmp_path / "u.pas", Options(), full=False)
    labels = re.findall(r"^([^\s.][^\s:]*):", o.program, re.M)
    assert len(labels) == len(set(labels))
    assert {"U$.init", "U$.inited", "U$init", "U$inited", "U$Setup", "U$C", "U$C.Q", "U$C.k", "U$D",
            "U$.C.k", "U$.C.C.Q.k", "U$.C.D.k"} <= set(labels)
    if HAVE_QEMU:
        exe = tmp_path / "prog"
        exe.write_bytes(link_units([x.program for _, x in res]))
        exe.chmod(0o755)
        assert run_exe(exe, b"") == (want, 0)


def test_qualified_name_in_own_unit_is_not_declared(tmp_path: Path) -> None:
    write(tmp_path, {"u.pas": "unit U; interface implementation begin WriteLn(U.z) end."})
    with pytest.raises(CompileError):
        front_file(tmp_path / "u.pas")


def test_init_runs_once_in_written_order(tmp_path: Path) -> None:
    write(tmp_path, {
        "a.pas": "unit A; interface implementation begin Write('A') end.",
        "b.pas": "unit B; interface uses A; implementation begin Write('B') end.",
        "c.pas": "unit C; interface uses A; implementation begin Write('C') end.",
        "d.pas": "unit D; interface uses C, B; implementation begin Write('D') end.",
        "main.pas": "program M; uses B, D, A; begin WriteLn('M') end.",
    })
    parts = front_file(tmp_path / "main.pas")
    assert [p.name for p in parts] == ["M", "A", "B", "C", "D"]
    assert parts[0].uses == ["B", "D", "A"] and parts[4].uses == ["C", "B"]
    assert run(merge([p.module for p in parts])).output == b"ABCDM\n"


def test_later_unit_hides_earlier_and_own_names_hide_both(tmp_path: Path) -> None:
    write(tmp_path, {
        "a.pas": "unit A; interface const n = 1; type T = Integer; implementation end.",
        "b.pas": "unit B; interface const n = 2; implementation end.",
        "m1.pas": "program M; uses A, B; begin WriteLn(n, A.n, B.n) end.",
        "m2.pas": "program M; uses B, A; var x: T; begin x := n; WriteLn(x) end.",
        "m3.pas": "program M; uses A, B; const n = 3; begin WriteLn(n, A.n) end.",
        "m4.pas": "program M; uses A; var A: Integer; begin A := 5; WriteLn(A) end.",
    })
    for name, out in [("m1", b"212\n"), ("m2", b"1\n"), ("m3", b"31\n"), ("m4", b"5\n")]:
        parts = front_file(tmp_path / f"{name}.pas")
        assert run(merge([p.module for p in parts])).output == out, name


def test_include_directories(tmp_path: Path) -> None:
    (tmp_path / "lib1").mkdir()
    (tmp_path / "lib2").mkdir()
    (tmp_path / "src").mkdir()
    write(tmp_path / "lib1", {"x.pas": "unit X; interface const v = 1; implementation end."})
    write(tmp_path / "lib2", {"x.pas": "unit X; interface const v = 2; implementation end.",
                              "y.pas": "unit Y; interface uses X; const w = X.v; implementation end."})
    write(tmp_path / "src", {"main.pas": "program M; uses Y; begin WriteLn(w) end."})
    with pytest.raises(CompileError, match="unit 'Y' not found"):
        front_file(tmp_path / "src" / "main.pas")
    # Y is found in lib2; its X in its own directory, lib2, before lib1
    parts = front_file(tmp_path / "src" / "main.pas", [tmp_path / "lib1", tmp_path / "lib2"])
    assert run(merge([p.module for p in parts])).output == b"2\n"
    p = sable(str(tmp_path / "src" / "main.pas"), "-I", str(tmp_path / "lib2"), "--interp")
    assert p.stdout == b"2\n"


def test_interface_only_is_parsed_for_a_user(tmp_path: Path) -> None:
    write(tmp_path, {
        "u.pas": "unit U; interface const v = 7; implementation this is not Pascal",
        "main.pas": "program M; uses U; begin WriteLn(v) end.",
    })
    [(part, _)] = compile_program(tmp_path / "main.pas", Options(), full=False)
    assert part.name == "M"
    with pytest.raises(CompileError) as e:
        front_file(tmp_path / "main.pas")
    assert e.value.path == str(tmp_path / "u.pas")


# -------------------------------------------------------------------- errors

def error_of(tmp_path: Path, files: dict[str, str], root: str = "main.pas") -> tuple[str, str]:
    write(tmp_path, files)
    with pytest.raises(CompileError) as e:
        front_file(tmp_path / root)
    path = Path(e.value.path).name if e.value.path else root
    return path, e.value.diags[0][1]


def test_error_not_implemented(tmp_path: Path) -> None:
    assert error_of(tmp_path, {
        "stack.pas": "unit Stack; interface procedure Push(x: Integer); implementation end.",
        "main.pas": "program M; uses Stack; begin Push(1) end.",
    }) == ("stack.pas", "'Push' is declared in the interface but not implemented")


def test_error_circular(tmp_path: Path) -> None:
    files = {
        "a.pas": "unit A; interface uses B; implementation end.",
        "b.pas": "unit B; interface uses A; implementation end.",
        "main.pas": "program M; uses A; begin end.",
    }
    assert error_of(tmp_path, files) == ("b.pas", "circular unit reference: A -> B -> A")


def test_error_circular_indirect_and_self(tmp_path: Path) -> None:
    files = {
        "a.pas": "unit A; interface uses B; implementation end.",
        "b.pas": "unit B; interface uses C; implementation end.",
        "c.pas": "unit C; interface uses A; implementation end.",
        "s.pas": "unit S; interface uses S; implementation end.",
        "main.pas": "program M; uses A; begin end.",
    }
    assert error_of(tmp_path, files) == ("c.pas", "circular unit reference: A -> B -> C -> A")
    assert error_of(tmp_path, {}, "s.pas") == ("s.pas", "circular unit reference: S -> S")
    assert error_of(tmp_path, {}, "b.pas") == ("a.pas", "circular unit reference: B -> C -> A -> B")


def test_error_not_found(tmp_path: Path) -> None:
    assert error_of(tmp_path, {"main.pas": "program M; uses Stack; begin end."}) \
        == ("main.pas", "unit 'Stack' not found")


def test_error_wrong_unit_name(tmp_path: Path) -> None:
    assert error_of(tmp_path, {
        "stack.pas": "unit Foo; interface implementation end.",
        "main.pas": "program M; uses Stack; begin end.",
    }) == ("main.pas", "stack.pas declares unit 'Foo', not 'Stack'")


def test_error_heading_differs(tmp_path: Path) -> None:
    assert error_of(tmp_path, {
        "u.pas": "unit U; interface procedure P(a: Integer); implementation "
                 "procedure P(var a: Integer); begin end; end.",
    }, "u.pas") == ("u.pas", "'P' does not match its heading in the interface")


def test_implementation_is_hidden(tmp_path: Path) -> None:
    assert error_of(tmp_path, {
        "u.pas": "unit U; interface implementation var secret: Integer; end.",
        "main.pas": "program M; uses U; begin WriteLn(U.secret, secret) end.",
    }) == ("main.pas", "'U.secret' is not declared")


def test_uses_is_not_transitive(tmp_path: Path) -> None:
    assert error_of(tmp_path, {
        "a.pas": "unit A; interface const v = 1; implementation end.",
        "b.pas": "unit B; interface uses A; const w = v; implementation end.",
        "main.pas": "program M; uses B; begin WriteLn(w, v) end.",
    }) == ("main.pas", "'v' is not declared")


def test_command_line_errors(tmp_path: Path) -> None:
    write(tmp_path, {
        "stack.pas": "unit Stack; interface procedure Push(x: Integer); implementation end.",
        "main.pas": "program M; uses Stack; begin Push(1) end.",
    })
    p = sable(str(tmp_path / "main.pas"), "--interp")
    assert p.returncode == 1
    assert p.stderr.decode() == f"{tmp_path / 'stack.pas'}:1:33: 'Push' is declared in the interface but not implemented\n"
    write(tmp_path, {"ok.pas": "unit Ok; interface implementation end."})
    p = sable(str(tmp_path / "ok.pas"), "--run")
    assert p.returncode == 2 and b"is a unit" in p.stderr
    p = sable("-c", str(tmp_path / "main.pas"), "--run")
    assert p.returncode == 2 and b"-c compiles to assembly only" in p.stderr
