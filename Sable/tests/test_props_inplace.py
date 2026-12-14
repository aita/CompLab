"""In-place updates of strings and sets (sable/opt/inplace.py, doc/21-backopt.md §9)
on random straight-line programs over 32-byte sets and short strings: the
interpreter gives the same output after the rewrite, and after the whole of
-O, as on freshly lowered code. Elements are computed at run time and may be
outside 0..255; a function may change a set while an expression that updates
it is being evaluated; strings are appended past their maximum length."""

from __future__ import annotations

from hypothesis import given, note, settings
from hypothesis import strategies as st

from sable.driver import front
from sable.opt.inplace import inplace_module
from tests.props import examples
from tests.props.oracle import interp, optimise, reference

SETS = ["a", "b", "c"]
STRS = ["s", "t"]

elem = st.sampled_from(["x", "y", "x + y", "x - 300", "y * 3", "Side"])
sets = st.sampled_from(SETS)
strs = st.sampled_from(STRS)


@st.composite
def stmt(draw: st.DrawFn) -> str:
    v, w, u = draw(sets), draw(sets), draw(sets)
    e1, e2 = draw(elem), draw(elem)
    s, s2 = draw(strs), draw(strs)
    return draw(st.sampled_from([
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
        f"{s} := {s} + {s2}[1]",
        f"{s} := {s} + 'q'",
        f"{s} := {s2} + {s}",
        f"x := (x * 7 + 3) mod 401 - 100",
        f"y := y + ({draw(st.integers(-260, 260))})",
    ]))


@st.composite
def program(draw: st.DrawFn) -> str:
    n = draw(st.integers(1, 12))
    body = draw(st.lists(stmt(), min_size=1, max_size=25))
    return f"""program P;
type TS = set of 0..255;
var a, b, c: TS; s: string[{n}]; t: string; x, y: Integer;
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
begin
  x := {draw(st.integers(-300, 300))}; y := {draw(st.integers(-300, 300))};
  {';\n  '.join(body)};
  Show(a); Show(b); Show(c);
  WriteLn(s, '|', Length(s), '|', t, '|', Length(t), '|', x)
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
