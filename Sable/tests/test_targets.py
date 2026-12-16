"""The other targets (sable/target/): AArch64 and x86-64.

Every example, and every program in examples/units/ with its units, is
compiled for each target at -O and -O0, with IRC at every register (the
target's largest K) and at the smallest K, and with the naive allocator; it
is assembled and linked with Sable's own assembler and linker (sable/asm, the
program, each unit, crt0.s and rt.s as separate objects, as ``--exe`` does),
and at -O also with GNU as and ld; it is run (under qemu-aarch64, and directly
on an x86-64 host), and must print the expected .out and exit with the
expected .code. (tests/test_asm_targets.py compares the encodings with GNU as.) Every certificate goes through the Python checks, and
through the Lean checker when it is built: the checker knows registers only
as numbers below 32, so it checks every target.

The slow property runs random programs (tests/props/gen.py) on all three
targets and requires the same output as the interpreter.
"""

from __future__ import annotations

import json
import subprocess
import tempfile
from pathlib import Path
from typing import Any

import pytest

from sable import assem as R
from sable.compiler import Options, checker, compile_module, compile_program
from sable.target import get
from sable.target.aarch64 import logical_imm, mov_imm
from tests.certcheck import check_regalloc

EX = Path(__file__).resolve().parent.parent / "examples"
TARGETS = ["aarch64", "x86_64"]
PROGRAMS = sorted(str(p.relative_to(EX)) for p in EX.glob("*.pas")) + \
    sorted(str(p.relative_to(EX)) for p in (EX / "units").glob("*.pas") if p.with_suffix(".out").exists())


def configs(t: str) -> dict[str, Options]:
    tg = get(t)
    return {"O": Options(k=tg.kmax, target=t), "O0": Options(optimize=False, k=tg.kmax, target=t),
            "O-Kmin": Options(k=tg.kmin, target=t), "O0-Kmin": Options(optimize=False, k=tg.kmin, target=t),
            "O-naive": Options(regalloc="naive", target=t), "O0-naive": Options(optimize=False, regalloc="naive", target=t)}


def expected(src: Path) -> tuple[bytes, bytes, int]:
    inp, out, code = src.with_suffix(".in"), src.with_suffix(".out"), src.with_suffix(".code")
    return ((inp.read_bytes() if inp.exists() else b""), out.read_bytes(),
            int(code.read_text()) if code.exists() else 0)


def lean_accepts(cert: dict[str, object], tmp: Path) -> None:
    chk = checker()
    if chk is None:
        return
    c = tmp / "cert.json"
    c.write_text(json.dumps(cert))
    p = subprocess.run([str(chk), str(c)], capture_output=True, text=True)
    assert p.returncode == 0, p.stdout


@pytest.mark.parametrize("config", ["O", "O0", "O-Kmin", "O0-Kmin", "O-naive", "O0-naive"])
@pytest.mark.parametrize("name", PROGRAMS)
@pytest.mark.parametrize("target", TARGETS)
def test_examples(target: str, name: str, config: str, tmp_path: Path) -> None:
    tg = get(target)
    src = EX / name
    stdin, out, code = expected(src)
    res = [o for _, o in compile_program(src, configs(target)[config])]
    for o in res:
        for fn in o.cert["functions"]:
            check_regalloc(fn["regalloc"])
    if config.endswith("Kmin") or config == "O":
        lean_accepts({**res[0].cert, "functions": [f for o in res for f in o.cert["functions"]]}, tmp_path)
    if not tg.available():
        pytest.skip(f"cannot run {target} executables")
    from sable.compiler import link_units
    exe = tmp_path / "prog"
    exe.write_bytes(link_units([o.program for o in res], target))
    exe.chmod(0o755)
    assert tg.run(exe, stdin) == (out, code)
    if config == "O" and tg.available("gnu"):
        tg.link_exe([res[0].asm] + [o.program for o in res[1:]], exe, "gnu")
        assert tg.run(exe, stdin) == (out, code)


# ------------------------------------------------------------ the targets alone

def test_riscv_is_the_old_description() -> None:
    t = get("riscv64")
    for k in range(9, 30):
        assert t.colours(k) == R.colours(k)
    assert t.allocatable == R.ALLOCATABLE and t.caller == R.CALLER and t.callee == R.CALLEE


@pytest.mark.parametrize("target", ["riscv64", *TARGETS])
def test_registers(target: str) -> None:
    t = get(target)
    assert len(t.regs) == 32
    regs = t.allocatable
    assert len(set(regs)) == len(regs) and all(0 < r < 32 for r in regs)      # the Lean checker's rule
    assert t.fp not in regs and t.ret in t.caller and t.link in t.caller
    assert not set(t.callee) & set(t.caller)
    assert all(t.args[:8])
    for k in range(t.kmin, t.kmax + 1):
        assert len(t.colours(k)) == k and set(t.args) <= set(t.colours(k))
    with pytest.raises(ValueError):
        t.colours(t.kmin - 1)
    assert {"riscv64": 25, "aarch64": 27, "x86_64": 14}[target] == t.kmax


def test_aarch64_immediates() -> None:
    assert logical_imm(0xFF) and logical_imm(-8) and logical_imm(0x5555555555555555)
    assert logical_imm(0x00FF00FF00FF00FF) and logical_imm(1 << 63)
    assert not logical_imm(0) and not logical_imm(-1) and not logical_imm(5) and not logical_imm(0x1234)
    assert mov_imm(5) == ["mov `d0, #5"] and mov_imm(-5) == ["mov `d0, #-5"]
    assert mov_imm(0x12345678) == ["movz `d0, #22136", "movk `d0, #4660, lsl #16"]
    assert mov_imm(-0x12345678)[0].startswith("movn")
    assert len(mov_imm(-(1 << 63))) == 1


def test_division_keeps_rv64_semantics() -> None:
    """INT_MIN div -1 is INT_MIN and INT_MIN mod -1 is 0 (idiv would trap on
    x86-64), with the divisor a constant and in a register, on every target;
    and shifts take their amount modulo 64. (A zero divisor never reaches the
    division: the check before it stops with run-time error 200, divzero.pas.)"""
    src = """program D;
var a, m: Integer;
function Dv(a, b: Integer): Integer; begin Dv := a div b end;
function Md(a, b: Integer): Integer; begin Md := a mod b end;
function Sh(a, b: Integer): Integer; begin Sh := (a shl b) + (a shr b) end;
begin
  a := -9223372036854775807 - 1; m := 7;
  WriteLn(Dv(a, -1), ' ', Md(a, -1), ' ', a div (-1), ' ', a mod (-1), ' ', Dv(a, 1), ' ', Md(a, 3));
  WriteLn(Dv(m, 2), ' ', Dv(-m, 2), ' ', Md(m, -3), ' ', Md(-m, 3), ' ', Dv(m, -1), ' ', m div (-2), ' ', -m mod 4);
  WriteLn(Sh(m, 63), ' ', Sh(-m, 60), ' ', Sh(m, 64 + 3), ' ', Sh(m, -1))
end."""
    from sable.driver import front
    from sable.quadinterp import run
    _, m = front(src)
    want = run(m, b"")
    assert want.output.startswith(b"-9223372036854775808 0 -9223372036854775808 0 -9223372036854775808 -2\n")
    for target in ["riscv64", *TARGETS]:
        tg = get(target)
        if not tg.available():
            continue
        for opt in (True, False):
            _, m = front(src)
            o = compile_module(m, Options(optimize=opt, target=target))
            with tempfile.TemporaryDirectory() as tmp:
                exe = Path(tmp) / "d"
                tg.link_exe([o.asm], exe)
                assert tg.run(exe, b"") == (want.output, want.code), (target, opt)


def run_everywhere(src: str, opts: dict[str, object]) -> list[tuple[str, tuple[bytes, int]]]:
    """``src`` compiled for each target that can run here (``opts`` for Options),
    linked with Sable's own assembler and linker, run."""
    from sable.compiler import link_own, run_exe
    from sable.driver import front
    got = []
    for target in ["riscv64", *TARGETS]:
        tg = get(target)
        if not tg.available():
            continue
        _, m = front(src)
        o = compile_module(m, Options(target=target, **opts))  # type: ignore[arg-type]
        with tempfile.TemporaryDirectory() as tmp:
            exe = Path(tmp) / "p"
            if target == "riscv64":
                exe.write_bytes(link_own(o.program))
                exe.chmod(0o755)
                got.append((target, run_exe(exe, b"")))
            else:
                tg.link_exe([o.asm], exe)
                got.append((target, tg.run(exe, b"")))
    return got


@pytest.mark.parametrize("target", ["riscv64", *TARGETS])
def test_tail_loops_return_early_without_a_frame(target: str) -> None:
    """A routine whose tail recursion became a loop gets the loop's test in its
    entry (cfg.peel_entry, doc/21-backopt.md §9): the early return comes before
    the frame is set up."""
    [(_, o)] = compile_program(EX / "peel.pas", Options(target=target), full=False)
    for name in ("Depth", "Count", "Steps"):
        code = o.program[o.program.index(f"P.{name}:"):]
        code = code[:code.index(f".LP.{name}.frame:")]
        assert "ret" in code, name


def test_write_width_far_below_the_length() -> None:
    """A field width so negative that width - length overflows: no padding (the runtime's
    __rt_pad compares instead of subtracting first; it used to pad for ever)."""
    src = """program W;
var small: Integer;
begin
  small := -9223372036854775807 - 1;
  WriteLn(5:small, '|', 'ab':small + 1, '|', 'c':small, '|', True:small, '|');
  WriteLn(5:3, '|', 'ab':4, '|', 'c':0, '|', False:-3, '|', 123:2, '|')
end."""
    from sable.driver import front
    from sable.quadinterp import run
    _, m = front(src)
    want = run(m, b"")
    assert (want.output, want.code) == (b"5|ab|c|TRUE|\n  5|  ab|c|FALSE|123|\n", 0)
    for target, got in run_everywhere(src, {}):
        assert got == (want.output, want.code), target


@pytest.mark.slow
def test_runtime_checks_reach_past_a_mebibyte() -> None:
    """More than 1 MiB of text before the runtime: a failing check must still reach
    __rt_error201 (RISC-V's `j` and AArch64's `b.cond` reach only ±1 MiB, so checks use
    `call` and `b`)."""
    lines = ["program Huge;", "{$R+}", "var a: array[0..9] of Integer; g: Integer;"]
    for p in range(9):
        lines += [f"procedure p{p}(i: Integer);", "begin"]
        lines += [f"  a[i] := a[(i + {s}) mod 10] + {s};" for s in range(700)]
        lines += ["end;"]
    lines += ["begin", "  " + " ".join(f"p{p}({p});" for p in range(9)),
              "  WriteLn(a[0] + a[5]); g := 11; a[g] := 1; WriteLn('unreached')", "end."]
    got = run_everywhere("\n".join(lines) + "\n", {"optimize": False, "regalloc": "naive"})
    assert got and all(r == (b"4893\nRuntime error 201\n", 201) for _, r in got), got


# ------------------------------------------------------------ rematerialisation

# Values the -O allocator builds again at their uses (doc/08-regalloc.md §12), in
# the forms the three targets have: Walk's local array, a frame address live across
# the recursive calls; P's z, x mod -1, a zero (x86-64's xor), and its loop's 32-
# and 64-bit masks (mov r32, movabs); Q's loop, with more constants than registers
# at the smallest K; Move's tail loop, which compares with constants that take two
# AArch64 instructions and keeps global and string addresses across its calls.
REMAT_SRC = """program T;
var g, moves, big: Integer;
function F(x: Integer): Integer;
begin
  if x > 100 then F := F(x mod 100) else F := x + g;
  g := g + 1
end;
procedure P(n: Integer);
var i, s, z: Integer;
begin
  s := 0;
  z := F(n) mod (-1);
  for i := 1 to n do
    s := s + (F(i) and 4294967295) + (F(s) xor 12345678901) + z;
  WriteLn(s, ' ', z)
end;
procedure Q(n: Integer);
var i, s, t, u: Integer;
begin
  s := 1; t := 2; u := 3;
  for i := 1 to n do
  begin
    s := (s xor 12345678901) * 1000003 + i * 77777;
    t := (t xor 22345678901) * 1000033 + s * (-77771) + (t and 4294967295);
    u := (u xor 32345678901) * 1000037 + t * 77773 + (u and 4294967294) + (s and 4294967293);
    s := s - u * 91 + t * (-93) + (s or 98765432101) - (t or 98765432103)
  end;
  WriteLn(s, ' ', t, ' ', u)
end;
procedure Move(n: Integer; from, to_, via: Char);
begin
  if n = 0 then Exit;
  Move(n - 1, from, via, to_);
  Inc(moves);
  if moves >= 1000000 then WriteLn('far ', n);
  if moves <= -1000000 then WriteLn('below ', n);
  if big = 1311768467463790320 then Inc(big);
  Move(n - 1, via, to_, from)
end;
procedure Walk(n, depth: Integer);
var buf: array[1..4] of Integer;
    i: Integer;
begin
  if n <= 0 then Exit;
  for i := 1 to 4 do buf[i] := n * i + depth;
  Walk(n - 1, depth + 1);
  g := (g * 7 + buf[1] + buf[4]) mod 1000003;
  Walk(n - 2, depth + 1)
end;
begin
  Walk(9, 0); WriteLn(g);
  g := 3; moves := 0; big := 0;
  P(10); Q(50);
  Move(6, 'A', 'C', 'B');
  WriteLn(moves, ' moves ', big)
end.
"""
# (mnemonic, lines, from fp) of each form REMAT_SRC must rematerialise somewhere
REMAT_FORMS = {
    "riscv64": {("li", 1, False), ("la", 1, False), ("addi", 1, True)},
    "aarch64": {("mov", 1, False), ("movz", 2, False), ("adrp", 2, False), ("add", 1, True)},
    "x86_64": {("mov", 1, False), ("xor", 1, False), ("movabs", 1, False), ("lea", 1, False), ("lea", 1, True)},
}


class Spy:
    """Records what the allocator is given (``allocate``) and what it builds
    again (``rewrite``), for the duration of a ``with``."""

    def __init__(self) -> None:
        self.selected: list[R.Instr] = []
        self.rebuilt: set[tuple[str, str, int, bool]] = set()

    def __enter__(self) -> Spy:
        import sable.regalloc as RA
        self.allocate, self.rewrite = RA.allocate, RA.rewrite
        allocate, rewrite = self.allocate, self.rewrite

        def spy_allocate(f: Any, instrs: list[R.Instr], *a: Any, **kw: Any) -> Any:
            self.selected.extend(instrs)
            return allocate(f, instrs, *a, **kw)

        def spy_rewrite(f: Any, code: list[R.Instr], spilled: list[int], fresh: set[int], target: Any = None,
                        remat: dict[int, R.Oper] | None = None, cheap: set[int] | None = None,
                        rebuilt: Any = None, removed: Any = None) -> list[R.Instr]:
            for t in spilled:
                if cheap and remat and t in cheap and t in remat:
                    i = remat[t]
                    self.rebuilt.add((target.name, i.asm.split()[0], i.asm.count("\n") + 1, bool(i.src)))
            return rewrite(f, code, spilled, fresh, target, remat, cheap, rebuilt, removed)

        RA.allocate, RA.rewrite = spy_allocate, spy_rewrite  # type: ignore[assignment]
        return self

    def __exit__(self, *exc: object) -> None:
        import sable.regalloc as RA
        RA.allocate, RA.rewrite = self.allocate, self.rewrite


def test_rematerialisation_reaches_every_form(tmp_path: Path) -> None:
    """Every form of ``Target.remat`` is built again somewhere in REMAT_SRC at the
    largest and the smallest K, and the program prints what the interpreter does."""
    from sable.compiler import link_own, run_exe
    from sable.driver import front
    from sable.quadinterp import run
    _, m = front(REMAT_SRC)
    want = run(m, b"")
    assert want.code == 0
    with Spy() as spy:
        for target in REMAT_FORMS:
            tg = get(target)
            for k in (tg.kmax, tg.kmin):
                _, m = front(REMAT_SRC)
                o = compile_module(m, Options(k=k, target=target))
                for fn in o.cert["functions"]:
                    check_regalloc(fn["regalloc"])
                if not tg.available():
                    continue
                exe = tmp_path / f"{target}-{k}"
                if target == "riscv64":
                    exe.write_bytes(link_own(o.program))
                    exe.chmod(0o755)
                    assert run_exe(exe, b"") == (want.output, want.code), (target, k)
                else:
                    tg.link_exe([o.asm], exe)
                    assert tg.run(exe, b"") == (want.output, want.code), (target, k)
    for target, forms in REMAT_FORMS.items():
        got = {x[1:] for x in spy.rebuilt if x[0] == target}
        assert forms <= got, (target, sorted(forms - got))


SYM = r"[\w.$]+"
# What builds a constant or a symbol's address from nothing, and a frame address from fp
REMAT_SHAPES = {
    "riscv64": ([r"li `d0, -?\d+", rf"la `d0, {SYM}", r"li t6, -?\d+\n    fmv\.d\.x `d0, t6",
                 r"la t6, __sable_real_[0-9a-f]{16}\n    fld `d0, 0\(t6\)"],
                [r"addi `d0, `s0, (\{off\}|-?\d+)"]),
    "aarch64": ([r"(mov `d0, #-?\d+|movz `d0, #\d+(, lsl #\d+)?|movn `d0, #\d+(, lsl #\d+)?)"
                 r"(\n    movk `d0, #\d+, lsl #\d+)*",
                 rf"adrp `d0, ({SYM})\n    add `d0, `d0, :lo12:\1",
                 r"adrp x16, (__sable_real_[0-9a-f]+)\n    ldr `d0, \[x16, :lo12:\1\]"],
                [r"add `d0, `s0, (\{off\}|#\d+)"]),
    "x86_64": ([r"mov `d0(\.d)?, -?\d+", r"xor `d0\.d, `d0\.d", r"movabs `d0, -?\d+", rf"lea `d0, \[rip \+ {SYM}\]",
                r"xorpd `d0, `d0", r"movsd `d0, qword ptr \[rip \+ __sable_real_[0-9a-f]+\]"],
               [r"lea `d0, \[`s0(\{off\})?\]"]),
}


def selected(target: str) -> list[R.Instr]:
    """The instructions -O selects for every example and REMAT_SRC."""
    from sable.compiler import compile_source
    with Spy() as spy:
        for src in [p.read_text() for p in sorted(EX.glob("*.pas"))] + [REMAT_SRC]:
            compile_source(src, Options(k=get(target).kmax, target=target))
    return spy.selected


@pytest.mark.parametrize("target", ["riscv64", *TARGETS])
def test_remat_accepts_exactly_constants_and_addresses(target: str) -> None:
    """``Target.remat`` accepts an instruction selection gives exactly when it builds
    one temp from a constant or a symbol's address alone, or a frame address from
    fp alone (the shapes above, written apart from the targets' own lists); never a
    load (x86-64's ``mov .. ptr [rip + ..]`` has no register source either) except
    of a real constant from the read-only literal pool (doc/23-real.md)."""
    import re
    tg = get(target)
    plain, framed = REMAT_SHAPES[target]
    count = 0
    for i in selected(target):
        if not isinstance(i, R.Oper) or i.jumps is not None or len(i.dst) != 1 or i.dst[0] < 32:
            assert not tg.remat(i), getattr(i, "asm", i)
            continue
        shapes = plain if not i.src else framed if i.src == [tg.fp] else []
        want = any(re.fullmatch(s, i.asm) for s in shapes)
        assert tg.remat(i) == want, i.asm
        count += want
    assert count > 0
    load = {"riscv64": ("ld `d0, 0(`s0)", [tg.fp]), "aarch64": ("ldr `d0, [`s0, #0]", [tg.fp]),
            "x86_64": ("mov `d0, qword ptr [rip + G.x]", [])}[target]
    assert not tg.remat(R.Oper(load[0], [100], load[1]))


def test_x86_flags_consumers_carry_their_compare() -> None:
    """x86-64 rebuilds a zero as ``xor r32, r32``, which writes the flags, and the
    allocator puts rebuilt values (and spill code) between two selected
    instructions. That is safe only while every instruction that reads the flags
    (jcc, setcc, cmovcc, adc, sbb) is in the same ``Oper`` as, and after, the one
    that sets them: then nothing is ever put between the two. A selection that
    splits them must first stop rematerialising ``xor`` (x86_64.py remat_ops)."""
    import re
    reads = re.compile(r"(j(?!mp\b)[a-z]+|set[a-z]+|cmov[a-z]+|adc|sbb)\b")
    sets = re.compile(r"(cmp|test|add|sub|and|or|xor|neg|inc|dec|sar|shr|shl|imul)\b")
    with Spy() as spy:
        from sable.compiler import compile_source
        for src in [p.read_text() for p in sorted(EX.glob("*.pas"))] + [REMAT_SRC]:
            for k in (9, 14):
                compile_source(src, Options(k=k, target="x86_64"))
    readers = 0
    for i in spy.selected:
        if not isinstance(i, R.Oper):
            continue
        lines = [ln.split(":", 1)[-1].strip() for ln in i.asm.split("\n")]
        for k, ln in enumerate(lines):
            if reads.match(ln):
                readers += 1
                assert any(sets.match(x) for x in lines[:k]), i.asm
    assert readers > 0


# ------------------------------------------------------------- random programs

@pytest.mark.slow
def test_random_programs_agree_on_every_target() -> None:
    from hypothesis import given, settings
    from tests.props import examples
    from tests.props.build import executable, merged, parts_of, warm
    from tests.props.gen import Program, programs
    from tests.props.oracle import reference

    live = [t for t in ["riscv64", *TARGETS] if get(t).available()]
    if not live:
        pytest.skip("no toolchain")
    configs = {t: {"O": Options(k=get(t).kmax, target=t), "O-Kmin": Options(k=get(t).kmin, target=t),
                   "O0-naive": Options(optimize=False, regalloc="naive", target=t)} for t in live}
    warm(opt for cs in configs.values() for opt in cs.values())     # SysReal, outside the deadline

    @settings(max_examples=examples(30))
    @given(programs())
    def prop(p: Program) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            parts = parts_of(p.pascal(), Path(tmp))
            want = reference(merged(parts))
            for t in live:
                tg = get(t)
                for name, opt in configs[t].items():
                    exe = Path(tmp) / f"{t}-{name}"
                    executable(parts, opt, exe)
                    assert tg.run(exe, b"") == want, f"{t} {name}"
    prop()
