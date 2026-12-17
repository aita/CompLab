"""Calls in -O code: inlining routines that call others (doc/21-backopt.md §5),
and splitting reals around calls on x86-64 (doc/08-regalloc.md §13).

* ``recursive`` finds exactly the routines on a cycle of the call graph, and
  ``inline_module`` inlines a routine that calls others only when it is on
  none, keeps the meaning (the Quad interpreter is the oracle), and checks the
  size bound on the body it copies, not on the one the round started with.
* ``split_around_calls`` puts a move before and after the calls a real is live
  across, only where there is no callee-saved floating-point register and
  where that costs less than spilling the real; the code it gives is still
  accepted by the certificate checks, and random real programs print at -O
  on x86-64 what the interpreter prints.
"""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
from pathlib import Path
from unittest import mock

import pytest
from hypothesis import given, settings
from hypothesis import strategies as st

from sable import assem as R
from sable import quad as Q
from sable.assem import LabelI, MoveI, Oper
from sable.cfg import tidy
from sable.compiler import Options, checker, compile_program
from sable.driver import front
from sable.opt import inline
from sable.opt.inline import SMALL, inline_call, inline_module, recursive, size
from sable.quadinterp import run
from sable.regalloc import split_around_calls
from sable.target import get
from tests.certcheck import check_regalloc

ROOT = Path(__file__).resolve().parent.parent
EX = ROOT / "examples"


def module(src: str) -> Q.Module:
    """A program, lowered, with tidy blocks (as -O has them before inlining)."""
    _, m = front(src)
    for f in m.functions:
        tidy(f)
    return m


def calls_in(m: Q.Module, name: str) -> list[str]:
    """The routines of ``m`` that the routine ``name`` still calls."""
    f = next(f for f in m.functions if f.name == name)
    mine = {g.name for g in m.functions}
    return [q.fn for b in f.blocks.values() for q in b.body if isinstance(q, Q.Call) and q.fn in mine]


# ---------------------------------------------------------------- inlining

CYCLES = """program C;
var n: Integer;
function A(x: Integer): Integer; forward;
function B(x: Integer): Integer;
begin if x > 0 then B := A(x - 1) + 1 else B := 0 end;
function A(x: Integer): Integer;
begin if x > 0 then A := B(x - 1) * 2 else A := 1 end;
function Self(x: Integer): Integer;
begin if x > 0 then Self := Self(x - 1) + x else Self := 0 end;
function Wrap(x: Integer): Integer;
begin Wrap := A(x) + Self(x) end;
function Leaf(x: Integer): Integer;
begin Leaf := x * 3 end;
begin
  n := Wrap(5) + Leaf(2);
  WriteLn(n)
end.
"""


def test_recursive_is_the_cycles() -> None:
    """A and B call each other, Self calls itself; Wrap calls them but is on no cycle."""
    m = module(CYCLES)
    assert recursive(m) == {"P.A", "P.B", "P.Self"}


def test_a_routine_with_calls_is_inlined_and_the_recursive_ones_are_not() -> None:
    m = module(CYCLES)
    before = run(m).output
    counts = inline_module(m)
    assert run(m).output == before
    assert counts["sable_main"][1] == 2                  # Wrap and Leaf
    assert sorted(calls_in(m, "sable_main")) == ["P.A", "P.Self"]
    assert calls_in(m, "P.A") == ["P.B"] and calls_in(m, "P.B") == ["P.A"]


def test_the_bound_is_checked_on_the_body_that_is_copied() -> None:
    """Outer is small when the round starts, but its calls of a leaf are inlined
    before Top's call of it, in the same round: it is then past SMALL, and
    stays a call."""
    adds = "; ".join(f"y := y * {k} + x" for k in range(3, 9))
    src = f"""program B;
function Leaf(x: Integer): Integer;
var y: Integer;
begin y := x; {adds}; Leaf := y end;
function Outer(x: Integer): Integer;
begin Outer := Leaf(x) + Leaf(x + 1) end;
procedure Top(x: Integer);
begin WriteLn(Outer(x)) end;
begin Top(2); Top(3) end.
"""
    m = module(src)
    leaf = next(f for f in m.functions if f.name == "P.Leaf")
    outer = next(f for f in m.functions if f.name == "P.Outer")
    assert size(leaf) <= SMALL and size(outer) <= SMALL < size(outer) + 2 * size(leaf)
    before = run(m).output
    inline_module(m)
    assert run(m).output == before
    assert calls_in(m, "P.Top") == ["P.Outer"]
    assert calls_in(m, "P.Outer") == []


# Random call graphs: routine Fi may call any Fj, before or after it (forward
# declarations), so some are on cycles; a fuel argument that goes down by one
# on every call makes every run end.
@st.composite
def call_graphs(draw: st.DrawFn) -> str:
    n = draw(st.integers(2, 6))
    lines = ["program G;", "var hits: Integer;"]
    lines += [f"function F{i}(d, x: Integer): Integer; forward;" for i in range(n)]
    for i in range(n):
        callees = draw(st.lists(st.integers(0, n - 1), max_size=3))
        terms = [f"x * ({draw(st.integers(-3, 5))})"]
        terms += [f"F{j}(d - 1, x + ({draw(st.integers(-2, 2))}))" for j in callees]
        lines += [f"function F{i}(d, x: Integer): Integer;", "begin",
                  "  hits := hits + 1;",
                  f"  if d <= 0 then F{i} := x else F{i} := {' + '.join(terms)}", "end;"]
    lines += ["begin", "  hits := 0;"]
    lines += [f"  WriteLn(F{i}(4, {i}))" + ";" for i in range(n)]
    lines += ["  WriteLn(hits)", "end."]
    return "\n".join(lines)


@settings(max_examples=60, deadline=None)
@given(call_graphs())
def test_inlining_random_call_graphs(src: str) -> None:
    """Whatever the call graph, inlining ends, keeps the output, never copies a
    routine of a cycle, and leaves every routine of a cycle in place."""
    m = module(src)
    before = run(m)
    cycles = recursive(m)
    copied: list[str] = []

    def record(f: Q.Function, blk: Q.Block, k: int, g: Q.Function, lslot: int | None = None) -> Q.Block:
        copied.append(g.name)
        return inline_call(f, blk, k, g, lslot)

    with mock.patch.object(inline, "inline_call", record):
        inline_module(m)
    after = run(m)
    assert (after.output, after.code) == (before.output, before.code)
    assert not cycles & set(copied)
    assert cycles <= {f.name for f in m.functions}


# ---------------------------------------------------------------- splitting

def real_function(code: list[R.Instr], reals: set[int]) -> Q.Function:
    """A routine that has the real temps ``reals``, for code written by hand."""
    return Q.Function("P.T", [], None, 0, {}, {}, 200, 0, fregs=True, freal=set(reals))


def hand_code(target: str, uses_after: int, in_loop: bool) -> tuple[list[R.Instr], int]:
    """t := a constant-free value; [loop:] call; then ``uses_after`` uses of t."""
    tg = get(target)
    t = 100
    call = Oper("bl P.X" if target == "aarch64" else "call P.X", list(tg.caller) + tg.fcaller, [])
    code: list[R.Instr] = [LabelI("P.T:", "P.T"), MoveI(tg.fmove_asm, t, tg.fargs[0])]
    if in_loop:
        code.append(LabelI(".LP.T.B1:", ".LP.T.B1"))
    code.append(call)
    for _ in range(uses_after):
        code.append(Oper("use `s0", [], [t]))
    if in_loop:
        code.append(Oper("jne .LP.T.B1", [], [], [".LP.T.B1", ".LP.T.B2"]))
        code.append(LabelI(".LP.T.B2:", ".LP.T.B2"))
    code.append(MoveI(tg.fmove_asm, tg.fargs[0], t))
    code.append(Oper("ret", [], [tg.fargs[0]], []))
    return code, t


def test_split_puts_a_move_around_the_call() -> None:
    code, t = hand_code("x86_64", 3, False)
    f = real_function(code, {t})
    out = split_around_calls(f, code, get("x86_64"))
    k = next(n for n, i in enumerate(out) if isinstance(i, Oper) and i.asm.startswith("call"))
    save, restore = out[k - 1], out[k + 1]
    assert isinstance(save, MoveI) and isinstance(restore, MoveI)
    assert save.src == t and restore.dst == t and save.dst == restore.src and save.dst in f.freal
    assert len(out) == len(code) + 2


@pytest.mark.parametrize("target", ["riscv64", "aarch64"])
def test_no_split_with_callee_saved_registers(target: str) -> None:
    """RISC-V and AArch64 keep a real across a call in a callee-saved register."""
    code, t = hand_code(target, 3, False)
    assert split_around_calls(real_function(code, {t}), code, get(target)) == code


def test_no_split_when_spilling_costs_no_more() -> None:
    """Used once after a call in a loop: a store and a load each time round would
    cost more than the store once and the load each time round."""
    code, t = hand_code("x86_64", 1, True)
    assert split_around_calls(real_function(code, {t}), code, get("x86_64")) == code


def test_calls_in_a_row_share_one_save() -> None:
    """realcalls.pas's Row: three calls with nothing between them, one store and one load."""
    out = compile_program(EX / "realcalls.pas", Options(target="x86_64"), full=False)[0][1]
    asm = out.program.split("\nP.Row:\n", 1)[1].split("\n    ret", 1)[0].splitlines()
    calls = [n for n, ln in enumerate(asm) if ln.strip().startswith("call ")]
    assert len(calls) == 3
    between = asm[calls[0]:calls[-1]]
    assert not any("rbp" in ln for ln in between)
    assert sum("movsd qword ptr [rbp" in ln for ln in asm) == 1
    assert sum(ln.strip().startswith("movsd xmm") and "[rbp" in ln for ln in asm) == 1


@pytest.mark.parametrize("opt", [True, False])
def test_split_code_is_certified(opt: bool, tmp_path: Path) -> None:
    """The moves are input to the allocator: Python's mirror and the Lean checker accept the result."""
    parts = compile_program(EX / "realcalls.pas", Options(optimize=opt, target="x86_64"), full=False)
    for _, out in parts:
        for f in out.cert["functions"]:
            check_regalloc(f["regalloc"])
        chk = checker()
        assert chk is not None, "sable-check is not built (lake build in lean/)"
        c = tmp_path / "cert.json"
        c.write_text(json.dumps(out.cert))
        p = subprocess.run([str(chk), str(c)], capture_output=True, text=True, stdin=subprocess.DEVNULL)
        assert p.returncode == 0, p.stdout


@st.composite
def real_programs(draw: st.DrawFn) -> str:
    """Reals computed around calls of a routine that is never inlined (it recurses,
    and not in tail position), in loops and branches."""
    names = ["a", "b", "c", "d"]
    consts = st.sampled_from(["0.5", "1.25", "-3.0", "1.0e-300", "7.0e300", "0.1", "2.0"])

    def expr() -> str:
        x, y = draw(st.sampled_from(names)), draw(st.sampled_from(names))
        op = draw(st.sampled_from(["+", "-", "*", "/"]))
        return f"{x} {op} {draw(consts)}" if draw(st.booleans()) else f"{x} {op} {y}"

    body: list[str] = []
    for _ in range(draw(st.integers(1, 8))):
        k = draw(st.integers(0, 4))
        v = draw(st.sampled_from(names))
        if k == 0:
            body.append(f"{v} := {expr()};")
        elif k == 1:
            body.append(f"{v} := Down({expr()}, {draw(st.integers(0, 2))});")
        elif k == 2:
            body.append(f"for i := 1 to {draw(st.integers(1, 3))} do begin {v} := {expr()} + Down({expr()}, 1) end;")
        elif k == 3:
            body.append(f"if {expr()} > {draw(consts)} then {v} := Down({v}, 1) * {expr()} else {v} := {expr()};")
        else:
            body.append(f"{v} := {v} + Down({draw(consts)}, 0) * {expr()};")
    body.append("WriteLn(a, ' ', b, ' ', c, ' ', d);")
    return "\n".join([
        "program R;",
        "var n: Integer;",
        "function Down(x: Real; k: Integer): Real;",
        "begin n := n + 1; if k <= 0 then Down := x else Down := Down(x, k - 1) * 0.5 end;",
        "procedure Run(a, b: Real);",
        "var c, d: Real; i: Integer;",
        "begin",
        "  c := a - b; d := b * 0.25;",
        *("  " + s for s in body),
        "end;",
        "begin n := 0; Run(1.5, -2.75); Run(1.0e300, 3.0e-310); WriteLn(n) end.",
    ])


@pytest.mark.skipif(not get("x86_64").available(), reason="x86-64 cannot run here")
@settings(max_examples=25, deadline=None)
@given(real_programs())
def test_real_programs_around_calls_on_x86(src: str) -> None:
    """-O on x86-64 prints, bit for bit, what the interpreter of Quad IR prints."""
    with tempfile.TemporaryDirectory() as tmp:
        p = Path(tmp) / "r.pas"
        p.write_text(src)
        ref = subprocess.run([sys.executable, "-m", "sable", str(p), "--interp"], cwd=ROOT,
                             capture_output=True, stdin=subprocess.DEVNULL, timeout=120)
        got = subprocess.run([sys.executable, "-m", "sable", str(p), "--target", "x86_64", "-o",
                              str(Path(tmp) / "r.s"), "--run"], cwd=ROOT,
                             capture_output=True, stdin=subprocess.DEVNULL, timeout=120)
        assert (got.stdout, got.returncode) == (ref.stdout, ref.returncode), src
