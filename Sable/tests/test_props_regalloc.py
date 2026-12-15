"""Iterated register coalescing on random machine code.

The random code is in the shape instruction selection gives the allocator:
virtual temps, machine registers where the calling convention puts them,
moves, calls that clobber the caller-saved registers, forward branches and
one counted loop. Properties, at K = 25, 16 and 9:

* the colouring is valid: the certificate passes the Python checks of
  tests/certcheck.py and the Lean checker (two temps that interfere never
  share a register; liveness is a post-fixpoint; every temp is coloured);
* the allocated code computes the same thing: an interpreter of this little
  instruction set runs the code before allocation (temps as unbounded
  registers) and after (registers, and spill slots in memory) and sees the
  same calls with the same arguments and the same result;
* it terminates, also at K = 9 with far more live temps than registers.

Each is also run as -O allocates (``tuned``): there a spilled temp that holds a
constant, a symbol's address or a frame address (``li``, ``la``, ``addi t, s0,
{off}`` with a slot, or a move from such a temp) is built again before each use
instead of going to a slot (doc/08-regalloc.md §12), and colours are biased
towards the other ends of moves, never at the price of a costlier spill than the
first free colour gives. The other targets' forms of a constant (AArch64's
movz/movk lines, x86-64's mov/xor/movabs) are checked against ``Target.remat``
and ``remat_size`` as their selectors build them; every form selected for the
examples, against the shapes in tests/test_targets.py.
"""

from __future__ import annotations

from typing import Any, Callable

from hypothesis import given, settings
from hypothesis import strategies as st

from sable import assem as R
from sable import quad as Q
from sable.assem import Instr, LabelI, MoveI, Oper
from sable.regalloc import IRC, allocate, apply_colour
from sable.target import get
from tests.certcheck import REMAT, check_regalloc, shape_ok
from tests.props import examples
from tests.props.certs import check_lean

OPS: dict[str, Callable[[int, int], int]] = {"add": lambda a, b: a + b, "sub": lambda a, b: a - b, "mul": lambda a, b: a * b,
       "xor": lambda a, b: a ^ b, "and": lambda a, b: a & b, "or": lambda a, b: a | b,
       "slt": lambda a, b: int(a < b)}
MASK = (1 << 64) - 1


def s64(v: int) -> int:
    v &= MASK
    return v - (1 << 64) if v >> 63 else v


@st.composite
def programs(draw: st.DrawFn) -> list[Instr]:
    """A function of 4 parameters (a0..a3) returning a0."""
    nv = draw(st.integers(1, 30))
    temps = list(range(100, 100 + nv))
    code: list[Instr] = [LabelI("f:", "f")]
    params = [200, 201, 202, 203]
    for p, a in zip(params, R.ARGS):
        code.append(MoveI("mv `d0, `s0", p, a))
    for t in temps:                    # every temp defined before any branch: no use is undefined
        c = draw(st.integers(0, 4))
        if c == 0:
            code.append(Oper(f"li `d0, {draw(st.integers(-9, 9))}", [t], []))
        elif c == 1:
            code.append(Oper(f"la `d0, G.{draw(st.sampled_from('xyz'))}", [t], []))
        elif c == 2:                    # a frame address: fp plus a slot's offset
            code.append(Oper("addi `d0, `s0, {off}", [t], [R.FP], slot=draw(st.integers(1, 3))))
        else:
            code.append(MoveI("mv `d0, `s0", t, draw(st.sampled_from(params + temps[:temps.index(t)]))))
    pool = temps + params
    labels = 0
    pending: list[tuple[int, str]] = []          # (instructions to go, label) of forward branches
    loop = draw(st.booleans())
    counter = 300
    if loop:
        code.append(Oper(f"li `d0, {draw(st.integers(1, 3))}", [counter], []))
        code.append(LabelI(".Ltop:", ".Ltop"))
    n = draw(st.integers(1, 40))
    for k in range(n):
        while pending and pending[0][0] <= k:
            code.append(LabelI(pending[0][1] + ":", pending.pop(0)[1]))
        c = draw(st.integers(0, 9))
        d, a, b = draw(st.sampled_from(pool)), draw(st.sampled_from(pool)), draw(st.sampled_from(pool))
        if c <= 3:
            code.append(Oper(f"{draw(st.sampled_from(sorted(OPS)))} `d0, `s0, `s1", [d], [a, b]))
        elif c == 4:
            code.append(Oper(f"addi `d0, `s0, {draw(st.integers(-5, 5))}", [d], [a]))
        elif c <= 6:
            code.append(MoveI("mv `d0, `s0", d, a))
        elif c == 7:
            nargs = draw(st.integers(0, 3))
            for i in range(nargs):
                code.append(MoveI("mv `d0, `s0", R.ARGS[i], draw(st.sampled_from(pool))))
            code.append(Oper("call g", list(R.CALLER), R.ARGS[:nargs]))
            code.append(MoveI("mv `d0, `s0", d, R.ARGS[0]))
        else:
            labels += 1
            lab, nxt = f".Lf{labels}", f".Ln{labels}"
            code.append(Oper(f"blt `s0, `s1, {lab}", [], [a, b], [lab, nxt]))
            code.append(LabelI(nxt + ":", nxt))
            pending.append((draw(st.integers(k + 1, n)), lab))
            pending.sort()
    for _, lab in pending:
        code.append(LabelI(lab + ":", lab))
    if loop:
        code.append(Oper("addi `d0, `s0, -1", [counter], [counter]))
        code.append(Oper("blt `s0, `s1, .Ltop", [], [R.ZERO, counter], [".Ltop", ".Lout"]))
        code.append(LabelI(".Lout:", ".Lout"))
    code.append(MoveI("mv `d0, `s0", R.ARGS[0], draw(st.sampled_from(pool))))
    code.append(Oper("ret", [], [R.ARGS[0]], []))
    return code


def interpret(code: list[Instr], colour: dict[int, int] | None) -> tuple[list[tuple[int, ...]], int]:
    """Run the code; with ``colour``, on machine registers (and spill slots)."""
    if colour is not None:
        code = apply_colour(code, colour)
    where = {i.label: k for k, i in enumerate(code) if isinstance(i, LabelI)}
    reg: dict[int, int] = {r: 1000 + r for r in range(32)}       # junk in every register
    reg[R.ZERO] = 0
    for k, a in enumerate(R.ARGS[:4]):
        reg[a] = 7 * k - 5
    mem: dict[int, int] = {}
    calls: list[tuple[int, ...]] = []

    def get(t: int) -> int:
        return reg.get(t, 0)

    pc, steps = 0, 0
    while True:
        steps += 1
        assert steps < 100_000
        i = code[pc]
        pc += 1
        if isinstance(i, LabelI):
            continue
        if isinstance(i, MoveI):
            reg[i.dst] = get(i.src)
            continue
        op = i.asm.split()[0]
        s = [get(t) for t in i.src]
        if op in OPS:
            reg[i.dst[0]] = s64(OPS[op](s[0], s[1]))
        elif op == "addi" and i.asm.endswith("{off}"):
            assert i.slot is not None
            reg[i.dst[0]] = s64(s[0] - 16 * i.slot)                  # below fp
        elif op == "addi":
            reg[i.dst[0]] = s64(s[0] + int(i.asm.split()[-1]))
        elif op == "li":
            reg[i.dst[0]] = int(i.asm.split()[-1])
        elif op == "la":
            reg[i.dst[0]] = 1 << 20 | ord(i.asm.split()[-1][-1])      # a symbol's address
        elif op == "ld":
            assert i.slot is not None
            reg[i.dst[0]] = mem[i.slot]
        elif op == "sd":
            assert i.slot is not None
            mem[i.slot] = s[0]
        elif op == "call":
            calls.append(tuple(s))
            for r in R.CALLER:
                reg[r] = 5000 + r + len(calls)                     # clobbered
            reg[R.ARGS[0]] = s64(sum((k + 3) * v for k, v in enumerate(s)) + 1)
        elif op == "blt":
            pc = where[i.jumps[0]] if s[0] < s[1] else where[i.jumps[1]]   # type: ignore[index]
        elif op == "ret":
            return calls, s[0]
        else:
            raise AssertionError(i.asm)


def dummy() -> Q.Function:
    return Q.Function("f", [], None, 0, {}, {}, 1000, 0)


def run_allocator(code: list[Instr], k: int, tuned: bool = False) -> Any:
    res = allocate(dummy(), list(code), k, snapshots=False, tuned=tuned)
    check_regalloc(res.cert)
    return res


@settings(max_examples=examples(150))
@given(programs(), st.sampled_from([25, 16, 9]), st.booleans())
def test_colouring_is_valid_and_keeps_meaning(code: list[Instr], k: int, tuned: bool) -> None:
    want = interpret(code, None)
    res = run_allocator(code, k, tuned)
    assert all(r in R.colours(k) for r in res.colour.values())
    assert interpret(res.code, res.colour) == want, "\n".join(R.format_instr(i, res.colour) for i in res.code)


@settings(max_examples=examples(20))
@given(programs())
def test_lean_accepts_the_colouring(code: list[Instr]) -> None:
    for k, tuned in ((25, False), (9, False), (25, True), (9, True)):
        res = run_allocator(code, k, tuned)
        failed = check_lean({"version": 1, "functions": [{"name": "f", "regalloc": res.cert}]})
        assert failed is None, failed


@settings(max_examples=examples(30))
@given(st.integers(20, 60), st.randoms(use_true_random=False))
def test_k9_terminates_under_pressure(n: int, rnd: Any) -> None:
    """n temps all live at once, then summed pairwise: far more than 9 registers."""
    temps = list(range(100, 100 + n))
    code: list[Instr] = [LabelI("f:", "f")]
    code += [Oper(f"li `d0, {k}", [t], []) for k, t in enumerate(temps)]
    order = list(temps)
    rnd.shuffle(order)
    acc = 500
    code.append(Oper("li `d0, 0", [acc], []))
    for t in order:
        code.append(Oper("add `d0, `s0, `s1", [acc], [acc, t]))
        if rnd.random() < 0.2:
            code.append(Oper("call g", list(R.CALLER), []))
    code.append(MoveI("mv `d0, `s0", R.ARGS[0], acc))
    code.append(Oper("ret", [], [R.ARGS[0]], []))
    for tuned in (False, True):          # tuned: the constants are built again, not spilled
        res = run_allocator(code, 9, tuned)
        assert res.rounds <= 20
        assert interpret(res.code, res.colour)[1] == n * (n - 1) // 2


class Plain(IRC):
    """IRC whose AssignColors always takes the first free colour."""

    def biased(self, n: int, ok: list[int]) -> int:
        return ok[0]


@settings(max_examples=examples(100))
@given(programs(), st.sampled_from([16, 9]))
def test_biased_colouring_spills_no_more(code: list[Instr], k: int) -> None:
    """-O's biased colouring is kept only when its spills cost no more (§12)."""
    def lost(cls: type[IRC]) -> float:
        irc = cls(list(code), R.colours(k), set(), [], snapshots=False, tuned=True)
        irc.run()
        return sum(irc.cost[n] for n in irc.spilled)
    assert lost(IRC) <= lost(Plain)


def built(target: str, v: int) -> Oper:
    """The instruction that ``target``'s selector builds ``v`` with."""
    if target == "riscv64":
        return Oper(f"li `d0, {v}", [100], [])
    from sable.target.aarch64 import Selector as A64
    from sable.target.x86_64 import Selector as X64
    sel = (A64 if target == "aarch64" else X64)(get(target), dummy(), [])
    sel.li(100, v)
    [i] = sel.out
    assert isinstance(i, Oper)
    return i


@settings(max_examples=examples(200))
@given(st.one_of(st.integers(-(1 << 63), (1 << 63) - 1), st.sampled_from([0, 1, -1, 4095, 4096, 65535, 65536,
                                                                          (1 << 31) - 1, 1 << 31, (1 << 32) - 1, 1 << 32])),
       st.sampled_from(["riscv64", "aarch64", "x86_64"]))
def test_every_constant_is_rematerialisable(v: int, target: str) -> None:
    """However a target builds a constant (RISC-V li; AArch64 mov or movz/movn and
    movk lines; x86-64 xor, mov r32, mov, movabs), ``Target.remat`` takes it, and
    ``remat_size`` counts its machine instructions; a load or an instruction with a
    register source never."""
    tg = get(target)
    i = built(target, v)
    assert tg.remat(i), i.asm
    from sable.emit import fits12
    from sable.target.aarch64 import mov_imm
    want = {"riscv64": 1 if fits12(v) else 2 if -(1 << 31) <= v < 1 << 31 else 8,
            "aarch64": len(mov_imm(v)), "x86_64": 1}[target]
    assert tg.remat_size(i) == want
    # the checker's table of pure shapes (lean/SableProof/Remat.lean, tests/certcheck.py) has it
    assert any(shape_ok(s, i.asm) for s in REMAT[target][1]), i.asm
    assert not tg.remat(Oper(i.asm, [100], [101]))
    assert not tg.remat(Oper(i.asm, [100, 102], []))
    assert not tg.remat(Oper(i.asm, [100], [], [".L1"]))
    assert not tg.remat(Oper(i.asm, [5], []))                  # a machine register
