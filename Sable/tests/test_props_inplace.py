"""In-place updates of strings and sets (sable/opt/inplace.py, doc/21-backopt.md §6)
on random programs over 32-byte sets and short strings: the interpreter gives
the same output after the rewrite, and after the whole of -O, as on freshly
lowered code; and (slow) the machine code of -O on every target with its tools
gives it too.

The places updated are global variables, record fields and array elements,
sets and strings on the heap (through pointers), ``var`` parameters (the same
variable may be passed for two of them, or be a global the routine also
updates by name), and the locals of a routine updated by the routine nested in
it (through the static link). Elements are computed at run time and may be
outside 0..255; a function may change a set while an expression that updates
it is being evaluated; strings are appended past their maximum length."""

from __future__ import annotations

import tempfile
from pathlib import Path

import pytest
from hypothesis import given, note, settings
from hypothesis import strategies as st

from sable.compiler import Options, compile_module, link_own, run_exe
from sable.driver import front
from sable.opt.inplace import inplace_module
from sable.target import get
from tests.props import examples
from tests.props.oracle import interp, optimise, reference

GLOBAL_SETS = ["a", "b", "c", "pa^", "r.fs", "arr[2]"]
GLOBAL_STRS = ["s", "t", "pt^", "r.st"]
ELEMS = ["x", "y", "x + y", "x - 300", "y * 3"]


@st.composite
def stmt(draw: st.DrawFn, sets: list[str], strs: list[str], elems: list[str],
         indexable: list[str]) -> str:
    """One statement over the set places ``sets`` and the string places
    ``strs``; ``indexable`` are the strings whose first character may be read
    (globals: zero-filled, so the same on every run)."""
    v, w, u = draw(st.sampled_from(sets)), draw(st.sampled_from(sets)), draw(st.sampled_from(sets))
    e1, e2 = draw(st.sampled_from(elems)), draw(st.sampled_from(elems))
    s = draw(st.sampled_from(strs))
    s2 = draw(st.sampled_from(strs))
    forms = [
        f"{v} := {v} + [{e1}]",
        f"{v} := {v} - [{e1}]",
        f"{v} := {v} + [{e1}, {e2}]",
        f"{v} := {v} - [{e1}, {e2}]",
        f"{v} := {v} + [{e1}..{e2}]",
        f"{v} := [{e1}, {e2}]",
        f"{v} := [{e1}..{e2}]",
        f"{v} := []",
        f"{v} := {w} * {u}",
        f"{v} := {w} + {u} - {v}",
        f"{v} := {v} * [{e1}..{e2}]",
        f"{v} := [{e1}] + {v}",
        f"if {e1} in {v} then x := x + 1",
        f"{s} := {s} + Chr(({e1}) and 63 + 48)",
        f"{s} := {s} + 'q'",
        f"{s} := {s2} + {s}",
        "x := (x * 7 + 3) mod 401 - 100",
        f"y := y + ({draw(st.integers(-260, 260))})",
    ]
    if indexable:
        forms.append(f"{s} := {s} + {draw(st.sampled_from(indexable))}[1]")
    return draw(st.sampled_from(forms))


def stmts(draw: st.DrawFn, n: int, *args: list[str]) -> str:
    return ";\n    ".join(draw(st.lists(stmt(*args), min_size=1, max_size=n)))


@st.composite
def program(draw: st.DrawFn) -> str:
    n = draw(st.integers(1, 12))
    # Work: var parameters, and the globals a and t by name
    work = stmts(draw, 8, ["z", "w", "a"], ["u", "t"], ["e", "x", "e + 200"], ["t"])
    # Outer's locals, updated by Outer and by Inner (through the static link)
    outer = stmts(draw, 6, ["la", "lb"], ["ls"], ["e", "x - e"], [])
    inner = stmts(draw, 6, ["la", "lb", "a"], ["ls", "s"], ["k", "k * 5", "y"], ["s"])
    calls = ["Work(a, b, t, x)", "Work(c, c, t, y)", "Work(b, a, r.st, x + 1)", "Work(pa^, arr[2], pt^, 7)",
             "Outer(x)", "Outer(y - 3)"]
    main = draw(st.lists(st.one_of(stmt(GLOBAL_SETS, GLOBAL_STRS, ELEMS + ["Side"], ["s", "t"]),
                                   st.sampled_from(calls)), min_size=1, max_size=25))
    return f"""program P;
type TS = set of 0..255;
     Short = string[{n}];
     Str = string;
     PS = ^TS;
     PStr = ^Str;
     Rec = record fs: TS; st: string end;
var a, b, c: TS; s: Short; t: string; x, y: Integer;
    pa: PS; pt: PStr; r: Rec; arr: array[1..3] of TS;
function Side: Integer;
begin
  a := a + [y and 255]; b := b - [x];
  Side := x + 1
end;
procedure Show(const z: TS);
var k: Integer;
begin
  for k := 0 to 255 do if k in z then Write(k, ' ');
  WriteLn
end;
procedure Work(var z, w: TS; var u: string; e: Integer);
begin
    {work}
end;
procedure Outer(e: Integer);
var la, lb: TS; ls: string;
  procedure Inner(k: Integer);
  begin
    {inner}
  end;
begin
    la := []; lb := [e and 255]; ls := '';
    {outer};
    Inner(e); Inner(e + 1);
    a := a + la - lb; t := t + ls
end;
begin
  x := {draw(st.integers(-300, 300))}; y := {draw(st.integers(-300, 300))};
  New(pa); New(pt); pa^ := []; pt^ := 'p'; r.fs := []; r.st := '';
  arr[1] := []; arr[2] := []; arr[3] := [];
  {';\n  '.join(main)};
  Show(a); Show(b); Show(c); Show(pa^); Show(r.fs); Show(arr[2]);
  WriteLn(s, '|', Length(s), '|', t, '|', Length(t), '|', x);
  WriteLn(pt^, '|', r.st)
end.
"""


@settings(max_examples=examples(80))
@given(program())
def test_in_place_keeps_the_meaning(src: str) -> None:
    note(src)
    _, m = front(src)
    want = reference(m)
    inplace_module(m)
    assert interp(m) == want, "after inplace"
    _, m2 = front(src)
    optimise(m2)
    assert interp(m2) == want, "-O against -O0"


@pytest.mark.slow
@settings(max_examples=examples(15))
@given(program())
def test_in_place_machine_code(src: str) -> None:
    """-O on RISC-V (Sable's linker), AArch64 and x86-64 (GNU as and ld), where
    the tools are there, and at the smallest K: the interpreter's output."""
    note(src)
    _, m = front(src)
    want = reference(m)
    live = [t for t in ["riscv64", "aarch64", "x86_64"] if get(t).available()]
    if not live:
        pytest.skip("no toolchain")
    with tempfile.TemporaryDirectory() as tmp:
        for target in live:
            tg = get(target)
            for k in (tg.kmax, tg.kmin):
                _, m = front(src)
                o = compile_module(m, Options(target=target, k=k))
                exe = Path(tmp) / f"{target}-{k}"
                if target == "riscv64":
                    exe.write_bytes(link_own(o.program))
                    exe.chmod(0o755)
                    got = run_exe(exe, b"")
                else:
                    tg.link_exe([o.asm], exe)
                    got = tg.run(exe, b"")
                assert got == want, f"{target} K={k}"
