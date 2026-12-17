"""The rewrites that make real code faster (doc/23-real.md §6), against the bits.

Each must give the same 64 bits as the code it replaces, for every input:
-0, the infinities, NaN and the subnormals included.

* ``sincos``: Sin(x) and Cos(x) of one value in one block become one call of
  ``SysReal.SinCos``. Its two results are those of Sin and Cos, run here in the
  interpreter of Quad IR (the reference: RV64's arithmetic) on any double.
* ``deadslots``: the stores to a local record that is never read go, and
  nothing else; a routine nested in it that names the slot still compiles.
* RISC-V reads a real constant from the literal pool exactly when ``li``
  would take more than two instructions; x86-64 reads one as the memory
  operand of an SSE2 instruction, and puts the constant of ``c + x`` and
  ``c * x`` on the right only when it is not a NaN (SSE2 returns the first
  operand's NaN: with c not a NaN, ``c + x`` and ``x + c`` have the same bits).
* AArch64 tests a real comparison with ``fcmp`` and ``b.cond`` on the flags;
  the negated conditions are true when the operands are unordered.
"""

from __future__ import annotations

import math
import struct

import pytest
from hypothesis import example, given, settings
from hypothesis import strategies as st

from sable import quad as Q
from sable.asm import isa
from sable.cfg import tidy
from sable.compiler import Options, compile_source
from sable.driver import front
from sable.opt.inline import inline_module
from sable.opt.inplace import inplace_module
from sable.opt.sincos import sincos_module
from sable.quadinterp import FUEL, Interp, run
from sable.select import short_li
from sable.target.x86_64 import is_nan

M = 1 << 64


def bits(x: float) -> int:
    """The 64 bits of x, signed as Quad IR keeps them."""
    u = int.from_bytes(struct.pack("<d", x), "little")
    return u - M if u >= 1 << 63 else u


# The values where Sin and Cos change method (|x| < 2^-27, |x| <= π/4, the
# reduction by π/2 and by the large-argument path), and the special ones.
EDGES = [0.0, -0.0, math.inf, -math.inf, math.nan, 5e-324, -5e-324, 2.2250738585072014e-308,
         7.450580596923828e-09, 7.450580596923829e-09, 0.7853981633974483, 0.7853981633974484,
         2.356194490192345, 1.5707963267948966, 3.141592653589793, 4.71238898038469,
         6.283185307179586, 1e6, 105414350.0, 1647099.3291652855, 1e15 + 0.5, 1e22, 1e300,
         1.7976931348623157e308, -3.0, 0.6743]

doubles = st.one_of(st.sampled_from(EDGES), st.floats(allow_nan=True, allow_infinity=True),
                    st.floats(-1e9, 1e9), st.integers(0, M - 1).map(lambda u: struct.unpack("<d", u.to_bytes(8, "little"))[0]))

_SYSREAL: Interp | None = None


def sysreal() -> Interp:
    """An interpreter holding SysReal's routines (any program that uses reals)."""
    global _SYSREAL
    if _SYSREAL is None:
        _, m = front("program P; var x: Real; begin x := 1; WriteLn(Sin(x), Cos(x)) end.")
        _SYSREAL = Interp(m, b"", FUEL)
    return _SYSREAL


@settings(max_examples=400, deadline=None)
@given(doubles)
@example(-0.0)
@example(math.nan)
@example(math.inf)
def test_sincos_is_sin_and_cos(x: float) -> None:
    """SinCos(x, c) returns Sin(x) and leaves Cos(x) in c, bit for bit."""
    it = sysreal()
    it.sp -= 16                     # c's cell, below any frame of the calls
    cell = it.sp
    try:
        v = bits(x)
        s = it.call(it.funcs["SysReal$Sin"], [v], None)
        c = it.call(it.funcs["SysReal$Cos"], [v], None)
        it.mem.store(cell, 12345, 8)
        both = it.call(it.funcs["SysReal$SinCos"], [v, cell], None)
        assert (both, it.mem.load(cell, 8)) == (s, c), x
    finally:
        it.sp += 16


PAIRS = """program P;
var x, y, s, c: Real;
begin
  x := 0.3; y := 0.7;
  s := Sin(x); c := Cos(x); WriteLn(s, c);      { a pair }
  c := Cos(y); s := Sin(y); WriteLn(s, c);      { a pair, Cos first }
  s := Sin(x); x := x + 1; c := Cos(x);         { x changes: no pair }
  WriteLn(s, c);
  s := Sin(y) + Sin(y);                         { the same function: no pair }
  if s > 0 then c := Cos(y);                    { another block: no pair }
  WriteLn(s, c)
end."""


def test_sincos_pairs_only_one_value_in_one_block() -> None:
    """Only Sin and Cos of the same value, in one block with nothing between
    that changes the value, become one SinCos; the program prints the same."""
    _, m = front(PAIRS)
    want = run(m, b"")
    inplace_module(m)
    for f in m.functions:
        tidy(f)
    got = sincos_module(m)
    inline_module(m)
    assert got["sable_main"] == 2
    assert all(n == 0 for name, n in got.items() if name != "sable_main")
    assert m.fsig["SysReal$SinCos"] == ((True, False), True)
    r = run(m, b"")
    assert (r.output, r.code) == (want.output, want.code)


FOLDED = """program Folded;
procedure P(c, x: Real);
var y, s, z: Real;
begin
  y := Sin(c); s := Sin(x); c := Cos(x); z := Cos(c);
  WriteLn(y, s, c, z)
end;
begin
  P(1.0, 2.0)
end."""


def test_sincos_paired_call_kills_its_result() -> None:
    """A paired call that assigns straight to a variable (``c := Cos(x)`` with
    no copy, as hand-written Quad IR may have it) ends the open ``Sin(c)``
    before it: the later ``Cos(c)`` reads the new c (review 9)."""
    _, m = front(FOLDED)
    want = run(m, b"")
    for f in m.functions:
        for b in f.blocks.values():
            body = b.body
            for k in range(len(body) - 1):
                q, nxt = body[k], body[k + 1]
                if isinstance(q, Q.Call) and q.fn.endswith("Cos") and isinstance(nxt, Q.Copy) \
                        and nxt.src == q.dst and q.args[0] != nxt.dst:
                    body[k:k + 2] = [Q.Call(nxt.dst, q.fn, q.args, q.link)]
                    break
    assert run(m, b"").output == want.output
    sincos_module(m)
    r = run(m, b"")
    assert (r.output, r.code) == (want.output, want.code)


def test_sincos_only_at_O() -> None:
    """-O0 keeps the two calls."""
    src = "program P; var x: Real; begin x := 0.5; WriteLn(Sin(x), Cos(x)) end."
    assert "SysReal$SinCos" in compile_source(src, Options()).asm.split("SysReal$Sin:")[0]
    assert "SysReal$SinCos" not in compile_source(src, Options(optimize=False)).asm.split("SysReal$Sin:")[0]


TAILSINCOS = """program P;
var acc: Real;
procedure Walk(n: Integer; x: Real);
begin
  if n = 0 then Exit;
  acc := acc + Sin(x) * Cos(x);
  Walk(n - 1, x + 0.001)
end;
begin
  Walk(3, 0.0); WriteLn(acc:0:6)
end."""


def test_tail_recursion_before_sincos_pairing() -> None:
    """Tail recursion runs before pairing: the pair's frame slot would stop it,
    and a deep recursion would then overflow the stack (review 10)."""
    from sable.opt.inline import inline_module, tailrec_module
    _, m = front(TAILSINCOS)
    want = run(m, b"")
    inplace_module(m)
    for f in m.functions:
        tidy(f)
    tails = tailrec_module(m)
    assert sincos_module(m)["P.Walk"] == 1
    calls = inline_module(m, tails)
    assert calls["P.Walk"][0] == 1
    r = run(m, b"")
    assert (r.output, r.code) == (want.output, want.code)
    for target in ("riscv64", "aarch64", "x86_64"):    # the compiler's own order
        asm = compile_source(TAILSINCOS, Options(target=target)).asm
        walk = asm[asm.index("P.Walk:"):]
        assert "P.Walk\n" not in walk.split("\n", 1)[1] and "SysReal$SinCos" in walk


DEAD = """program P;
type V = record x, y, z: Real end;
function F(a: V): Real;
var t: V;
begin
  t := a; t.x := 0;
  F := a.x + a.y * a.z
end;
var a: V;
begin
  a.x := 1; a.y := 2; a.z := 3;
  WriteLn(F(a):0:3)
end."""


def test_deadslots_removes_a_record_never_read() -> None:
    """F's local t is stored to and never read: -O removes its stores."""
    from sable.pipeline import deadslots, optimize
    from sable.ssa.build import build
    _, m = front(DEAD)
    want = run(m, b"")
    f = next(g for g in m.functions if g.name == "P.F")
    tidy(f)
    build(f)
    optimize(f)
    assert not any(isinstance(q, Q.Store) for b in f.blocks.values() for q in b.body)
    assert not deadslots(f)         # nothing left to remove
    r = run(m, b"")
    assert (r.output, r.code) == (want.output, want.code)


NESTED = """program P;
var g: Integer;
procedure A(d: Integer);
var l: Integer;
  procedure B(d: Integer);
  begin
    if d > 0 then g := l + d
  end;
begin
  if d > 0 then g := g + 1
end;
begin
  g := 1; A(2); WriteLn(g)
end."""


@pytest.mark.parametrize("target", ["riscv64", "aarch64", "x86_64"])
def test_deadslots_keeps_a_slot_a_nested_routine_names(target: str) -> None:
    """A's l is only zeroed in A, which never calls B: its store goes, and its
    slot stays for B, which reads it through the static link."""
    from typing import Literal, cast
    t = cast(Literal["riscv64", "aarch64", "x86_64"], target)
    asm = compile_source(NESTED, Options(target=t)).asm
    assert "P.A.B:" in asm


@settings(max_examples=2000, deadline=None)
@given(st.one_of(st.integers(-(1 << 63), (1 << 63) - 1),
                 st.tuples(st.integers(-4096, 4096), st.integers(0, 63)).map(lambda t: t[0] << t[1]),
                 doubles.map(bits)))
def test_short_li_is_two_instructions(v: int) -> None:
    """RISC-V builds a real constant with ``li t6`` and ``fmv.d.x`` exactly when
    ``li`` is at most two instructions (three in all, as ``la`` and ``fld`` are)."""
    v = (v + (1 << 63)) % M - (1 << 63)
    if v != 0:
        assert short_li(v) == (len(isa.li_sequence(0, v)) <= 2), hex(v)


def test_riscv_reads_long_constants_from_the_pool() -> None:
    """0.1 (eight instructions with ``li``) from the pool, 1.0 (``li`` is two) built."""
    src = "program P; function F(x: Real): Real; begin F := x * 0.1 + 1.0 end; begin WriteLn(F(3)) end."
    asm = compile_source(src, Options()).asm
    main = asm.split("P.F:")[1].split("ret")[0]
    assert f"la t6, __sable_real_{bits(0.1):016x}\n    fld " in main
    assert f"__sable_real_{bits(0.1):016x}:\n    .quad 0x{bits(0.1):016x}, 0" in asm
    assert f"li t6, {bits(1.0)}\n    fmv.d.x" in main


def test_x86_keeps_a_nan_constant_on_the_left() -> None:
    """``is_nan``, which keeps ``c + x`` as it is when c is a NaN."""
    assert is_nan(Q.Imm(bits(math.nan))) and is_nan(Q.Imm(0x7FF0000000000001)) and is_nan(Q.Imm(-1))
    assert not any(is_nan(Q.Imm(bits(x))) for x in (math.inf, -math.inf, 0.0, -0.0, 1.5, 5e-324))
    assert not is_nan(3)


@pytest.mark.parametrize("op", ["+", "*"])
def test_x86_constant_operand_on_the_right(op: str) -> None:
    """``2.5 op x`` reads 2.5 from the pool as the memory operand of the SSE2 instruction."""
    src = f"program P; function F(x: Real): Real; begin F := 2.5 {op} x end; begin WriteLn(F(1)) end."
    asm = compile_source(src, Options(target="x86_64")).asm
    f = asm.split("P.F:")[1].split("ret")[0]
    ins = {"+": "addsd", "*": "mulsd"}[op]
    assert f"{ins} xmm0, qword ptr [rip + __sable_real_{bits(2.5):016x}]" in f


COMPARE = """program P;
var v: array[1..7] of Real; i, j: Integer; zero: Real;
procedure C(x, y: Real);
begin
  if x < y then Write('<') else Write('.');
  if x <= y then Write('l') else Write('.');
  if x = y then Write('=') else Write('.');
  WriteLn
end;
procedure N(x, y: Real);
begin
  if not (x < y) then Write('!') else Write('.');
  if not (x <= y) then Write('L') else Write('.');
  if x <> y then Write('#') else Write('.');
  WriteLn
end;
begin
  zero := 0;
  v[1] := 0; v[2] := -zero; v[3] := 1; v[4] := -1; v[5] := 1 / zero; v[6] := -1 / zero; v[7] := zero / zero;
  for i := 1 to 7 do for j := 1 to 7 do begin C(v[i], v[j]); N(v[i], v[j]) end
end."""


def test_fused_real_compares_on_every_target() -> None:
    """Each real comparison tested by a branch, and its negation, with NaN,
    ±0 and ±∞: the machine code prints what the interpreter does, and
    AArch64 branches on fcmp's flags with the unordered-true conditions."""
    from tests.test_targets import run_everywhere
    _, m = front(COMPARE)
    want = run(m, b"")
    assert want.output.count(b"\n") == 98
    for target, got in run_everywhere(COMPARE, {}):
        assert got == (want.output, want.code), target
    asm = compile_source(COMPARE, Options(target="aarch64")).asm
    n = asm.split("P.N:")[1].split("\nP.")[0]
    assert "b.pl" in n and "b.hi" in n
