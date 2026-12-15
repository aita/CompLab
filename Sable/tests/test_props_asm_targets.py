"""Sable's AArch64 and x86-64 assemblers and linker, on random input.

* Random instructions, of every form the encoders have (registers, memory
  operands with every base, index and displacement size, immediates at the
  edges of each size, jumps over random distances, calls, adrp/add pairs),
  assemble and link to the same .text as GNU as and ld (told to put .text where
  Sable's linker does), byte for byte.
* Random programs (tests/props/gen.py) compiled for each target and linked
  with both toolchains, Sable's (the program, crt0.s and rt.s as three objects)
  and GNU's (one file), print the same and exit the same as the interpreter.
"""

from __future__ import annotations

import shutil
import subprocess
import tempfile
from pathlib import Path

import pytest
from hypothesis import given, settings
from hypothesis import strategies as st

from sable.asm import assemble
from sable.asm.linker import layout_and_relocate
from sable.asm.x64 import CC, REG8, REG32, REG64
from tests.props import examples

PREFIX = {"aarch64": "aarch64-linux-gnu-", "x86_64": ""}


def have_gnu(t: str) -> bool:
    return all(shutil.which(PREFIX[t] + x) for x in ("as", "ld", "objcopy"))


def gnu_text(t: str, src: str, text_addr: int) -> bytes:
    with tempfile.TemporaryDirectory() as tmp:
        s, o, x, b = (Path(tmp) / n for n in ("p.s", "p.o", "p", "p.bin"))
        s.write_text(src)
        subprocess.run([PREFIX[t] + "as", "-o", str(o), str(s)], check=True)
        subprocess.run([PREFIX[t] + "ld", f"-Ttext={text_addr:#x}", "-o", str(x), str(o)], check=True,
                       capture_output=True)
        subprocess.run([PREFIX[t] + "objcopy", "-O", "binary", "--only-section=.text", str(x), str(b)], check=True)
        return b.read_bytes()


def check(t: str, body: list[str]) -> None:
    head = ["    .intel_syntax noprefix"] if t == "x86_64" else []
    src = "\n".join(head + ["    .text", "    .globl _start", "_start:"] + body) + "\n"
    im = layout_and_relocate([assemble(src, t)], "_start")
    ours = bytes(im.data[".text"])
    theirs = gnu_text(t, src, im.addr[".text"])         # at the same address: adrp's page is the same
    assert len(ours) == len(theirs), "sizes differ"
    bad = [i for i in range(len(ours)) if ours[i] != theirs[i]]
    assert not bad, f"first difference at .text+{bad[0]:#x}\n{src}"


LABELS = [f"L{k}" for k in range(4)]


def with_labels(draw: st.DrawFn, lines: list[str], pad: st.SearchStrategy[int]) -> list[str]:
    """The instructions, the labels L0..L3 among them, and padding and alignments between."""
    out = list(lines)
    for lab in LABELS:
        out.insert(draw(st.integers(0, len(out))), f"{lab}:")
    for _ in range(draw(st.integers(0, 3))):
        out.insert(draw(st.integers(0, len(out))), f"    .zero {draw(pad)}")
    for _ in range(draw(st.integers(0, 2))):                # alignments between jumps and labels
        out.insert(draw(st.integers(0, len(out))), f"    .p2align {draw(st.integers(1, 5))}")
    return out


# ---------------------------------------------------------------- x86-64

r64, r32, r8 = st.sampled_from(REG64), st.sampled_from(REG32), st.sampled_from(REG8)
xmm = st.sampled_from([f"xmm{i}" for i in range(16)])
disp = st.one_of(st.sampled_from([0, 1, -1, 127, 128, -128, -129, 4096, -(1 << 31), (1 << 31) - 1]),
                 st.integers(-300, 300))
imm = st.one_of(st.sampled_from([0, 1, -1, 127, 128, -128, -129, 255, 256, (1 << 31) - 1, -(1 << 31)]),
                st.integers(-(1 << 31), (1 << 31) - 1))
imm64 = st.one_of(imm, st.integers(-(1 << 63), (1 << 63) - 1), st.integers(0, (1 << 32) - 1))


@st.composite
def mem(draw: st.DrawFn, size: str = "") -> str:
    base = draw(r64)
    parts = [base]
    if draw(st.booleans()):
        idx = draw(st.sampled_from([r for r in REG64 if r != "rsp"]))
        sc = draw(st.sampled_from([1, 2, 4, 8]))
        parts.append(idx if sc == 1 else f"{idx}*{sc}")
    d = draw(disp)
    if draw(st.integers(0, 5)) == 0:
        d = d % (1 << 20) - (1 << 19)   # label + d must stay within rel32 of the instruction
        inner = f"rip + {draw(st.sampled_from(LABELS))}" + (f" + {d}" if d > 0 else f" - {-d}" if d < 0 else "")
    else:
        inner = " + ".join(parts) + (f" + {d}" if d > 0 else f" - {-d}" if d < 0 else "")
    return f"{size} ptr [{inner}]" if size else f"[{inner}]"


ALU = ["add", "or", "and", "sub", "xor", "cmp"]


@st.composite
def x86_instruction(draw: st.DrawFn) -> str:
    k = draw(st.integers(0, 26))
    a, b = draw(r64), draw(r64)
    match k:
        case 0:
            return f"{draw(st.sampled_from(ALU))} {a}, {draw(st.sampled_from([b, draw(mem('qword')), str(draw(imm))]))}"
        case 1:
            return f"{draw(st.sampled_from(ALU))} {draw(mem('qword'))}, {draw(st.sampled_from([b, str(draw(imm))]))}"
        case 2:
            return f"{draw(st.sampled_from(ALU))} {draw(r32)}, {draw(st.sampled_from([draw(r32), str(draw(st.integers(-(1 << 31), (1 << 32) - 1)))]))}"
        case 3:
            return f"mov {a}, {draw(st.sampled_from([b, draw(mem('qword')), str(draw(imm64))]))}"
        case 4:
            return f"mov {draw(mem('qword'))}, {draw(st.sampled_from([b, str(draw(imm))]))}"
        case 5:
            dest = draw(st.sampled_from([draw(mem('byte')), draw(r8)]))       # mov r8, imm8 is b0+r
            return f"mov {dest}, {draw(st.sampled_from([draw(r8), str(draw(st.integers(-128, 255)))]))}"
        case 6:
            return f"mov {draw(r32)}, {draw(st.sampled_from([draw(r32), str(draw(st.integers(-(1 << 31), (1 << 32) - 1)))]))}"
        case 7:
            return f"movabs {a}, {draw(imm64)}"
        case 8:
            return f"movzx {draw(r32)}, {draw(st.sampled_from([draw(r8), draw(mem('byte'))]))}"
        case 9:
            return f"lea {a}, {draw(mem())}"
        case 10:
            return f"test {a}, {draw(st.sampled_from([b, str(draw(imm))]))}"
        case 11:
            op = draw(st.sampled_from(["inc", "dec", "neg", "not", "idiv", "div", "imul"]))
            return f"{op} {draw(st.sampled_from([a, draw(mem('qword'))]))}"
        case 12:
            return f"imul {a}, {draw(st.sampled_from([b, draw(mem('qword'))]))}" + \
                (f", {draw(imm)}" if draw(st.booleans()) else "")
        case 13:
            op = draw(st.sampled_from(["shl", "shr", "sar"]))
            return f"{op} {draw(st.sampled_from([a, draw(r32)]))}, {draw(st.sampled_from(['cl', '1', str(draw(st.integers(0, 31)))]))}"
        case 14:
            return f"{draw(st.sampled_from(['push', 'pop']))} {a}"
        case 15:
            return f"set{draw(st.sampled_from(sorted(CC)))} {draw(r8)}"
        case 16:
            return draw(st.sampled_from(["cqo", "ret", "syscall", "nop"]))
        case 17 | 18:
            return f"{draw(st.sampled_from(['jmp', *('j' + c for c in sorted(CC))]))} {draw(st.sampled_from(LABELS))}"
        case 19:
            return f"call {draw(st.sampled_from(LABELS))}"
        # the reals' SSE2 instructions (doc/23-real.md)
        case 21 | 22:
            op = draw(st.sampled_from(["addsd", "subsd", "mulsd", "divsd", "sqrtsd", "cmpeqsd", "cmpltsd", "cmplesd"]))
            return f"{op} {draw(xmm)}, {draw(st.sampled_from([draw(xmm), draw(mem('qword'))]))}"
        case 23:
            op = draw(st.sampled_from(["xorpd", "andpd", "movapd"]))
            return f"{op} {draw(xmm)}, {draw(st.sampled_from([draw(xmm), draw(mem('xmmword'))]))}"
        case 24:
            x, m = draw(xmm), draw(mem("qword"))
            return draw(st.sampled_from([f"movsd {x}, {m}", f"movsd {m}, {x}"]))
        case 25:
            x = draw(xmm)
            return draw(st.sampled_from([f"movq {a}, {x}", f"movq {x}, {a}", f"cvtsi2sd {x}, {a}",
                                         f"cvtsi2sd {x}, {draw(mem('qword'))}", f"cvttsd2si {a}, {x}"]))
        case 26:
            return f"cvttsd2si {a}, {draw(mem('qword'))}"
        case _:
            return f"{draw(st.sampled_from(ALU))} {draw(mem('byte'))}, {draw(r8)}"


@pytest.mark.skipif(not have_gnu("x86_64"), reason="no GNU binutils for x86-64")
@settings(max_examples=examples(60))
@given(st.data())
def test_x86_instructions_as_gnu(data: st.DataObject) -> None:
    lines = [f"    {data.draw(x86_instruction())}" for _ in range(data.draw(st.integers(1, 40)))]
    check("x86_64", with_labels(data.draw, lines, st.integers(1, 200)))


# --------------------------------------------------------------- AArch64

xr = st.sampled_from([f"x{i}" for i in range(31)])
wr = st.sampled_from([f"w{i}" for i in range(31)] + ["wzr"])
xz = st.sampled_from([f"x{i}" for i in range(31)] + ["xzr"])
dr = st.sampled_from([f"d{i}" for i in range(32)])
conds = st.sampled_from(["eq", "ne", "hs", "lo", "mi", "pl", "vs", "vc", "hi", "ls", "ge", "lt", "gt", "le"])


@st.composite
def bitmask(draw: st.DrawFn) -> int:
    size = draw(st.sampled_from([2, 4, 8, 16, 32, 64]))
    ones = draw(st.integers(1, size - 1))
    r = draw(st.integers(0, size - 1))
    run = (1 << ones) - 1
    e = ((run >> r) | (run << (size - r))) & ((1 << size) - 1)
    return sum(e << i for i in range(0, 64, size))


@st.composite
def a64_instruction(draw: st.DrawFn) -> str:
    k = draw(st.integers(0, 24))
    d, n, m = draw(xr), draw(xr), draw(xz)
    match k:
        case 0:
            op = draw(st.sampled_from(["add", "sub", "adds", "subs"]))
            v = draw(st.one_of(st.integers(0, 4095), st.integers(1, 4095).map(lambda x: x << 12),
                               st.integers(-4095, -1)))
            sp = draw(st.booleans()) and op in ("add", "sub")
            return f"{op} {'sp' if sp and draw(st.booleans()) else d}, {'sp' if sp else n}, #{v}"
        case 1:
            op = draw(st.sampled_from(["add", "sub", "adds", "subs"]))
            sh = draw(st.integers(0, 63))
            return f"{op} {d}, {draw(xz)}, {m}" + (f", lsl #{sh}" if sh else "")
        case 2:
            return f"{draw(st.sampled_from(['add', 'sub']))} {draw(st.sampled_from([d, 'sp']))}, sp, {draw(xr)}"
        case 3:
            return f"{draw(st.sampled_from(['and', 'orr', 'eor', 'ands']))} {d}, {draw(xz)}, #{draw(bitmask()):#x}"
        case 4:
            op = draw(st.sampled_from(["and", "orr", "eor", "ands", "bic", "orn", "eon", "bics"]))
            return f"{op} {d}, {draw(xz)}, {m}"
        case 5:
            v = draw(st.one_of(st.integers(0, 0xFFFF).map(lambda x: x << draw(st.sampled_from([0, 16, 32, 48]))),
                               st.integers(0, 0xFFFF).map(lambda x: ~(x << 16)), bitmask(),
                               st.integers(-65536, 65535)))
            v = v - (1 << 64) if v >= 1 << 63 else v
            return f"mov {d}, #{v}"
        case 6:
            return f"{draw(st.sampled_from(['movz', 'movn', 'movk']))} {d}, #{draw(st.integers(0, 0xFFFF))}, " \
                f"lsl #{draw(st.sampled_from([0, 16, 32, 48]))}"
        case 7:
            return f"{draw(st.sampled_from(['lsl', 'lsr', 'asr']))} {d}, {n}, " \
                f"{draw(st.sampled_from([m, '#' + str(draw(st.integers(0, 63)))]))}"
        case 8:
            return f"{draw(st.sampled_from(['mul', 'sdiv', 'udiv']))} {d}, {draw(xz)}, {m}"
        case 9:
            return f"{draw(st.sampled_from(['madd', 'msub']))} {d}, {n}, {m}, {draw(xz)}"
        case 10:
            return f"{draw(st.sampled_from(['csel', 'csinc', 'csinv', 'csneg']))} {d}, {draw(xz)}, {m}, {draw(conds)}"
        case 11:
            return f"cset {d}, {draw(conds)}"
        case 12:
            v = draw(st.integers(0, 4095))
            return f"{draw(st.sampled_from(['cmp', 'cmn']))} {draw(st.sampled_from([n, 'sp']))}, " \
                f"{draw(st.sampled_from(['#' + str(v), '#-' + str(v), m]))}"
        case 13:
            op = draw(st.sampled_from(["ldr", "str", "ldrb", "strb"]))
            t = draw(xz) if op in ("ldr", "str") else draw(wr)
            base = draw(st.sampled_from([n, "sp"]))
            mode = draw(st.integers(0, 4))
            if mode == 0:
                return f"{op} {t}, [{base}, #{draw(st.integers(0, 4095)) * (8 if op in ('ldr', 'str') else 1)}]"
            if mode == 1:
                return f"{op} {t}, [{base}, #{draw(st.integers(-256, 255))}]"
            if mode == 2:
                return f"{op} {t}, [{base}, #{draw(st.integers(-256, 255))}]!"
            if mode == 3:
                return f"{op} {t}, [{base}], #{draw(st.integers(-256, 255))}"
            return f"{op} {t}, [{base}, {m}]"
        case 14:
            op = draw(st.sampled_from(["ldur", "stur"]))
            return f"{op} {draw(xz)}, [{n}, #{draw(st.integers(-256, 255))}]"
        case 15:
            op = draw(st.sampled_from(["ldp", "stp"]))
            off = draw(st.integers(-64, 63)) * 8
            form = draw(st.sampled_from([f"[sp, #{off}]", f"[sp, #{off}]!", f"[sp], #{off}", f"[{n}, #{off}]"]))
            return f"{op} {draw(xz)}, {draw(xz)}, {form}"
        case 16:
            return f"{draw(st.sampled_from(['b', 'bl', *('b.' + c for c in ['eq', 'ne', 'lt', 'ge', 'hi', 'ls'])]))} " \
                f"{draw(st.sampled_from(LABELS))}"
        case 17:
            return f"{draw(st.sampled_from(['cbz', 'cbnz']))} {d}, {draw(st.sampled_from(LABELS))}"
        case 18:
            lab = draw(st.sampled_from(LABELS))
            return f"adrp {d}, {lab}\n    add {d}, {d}, :lo12:{lab}"
        # the reals' instructions (doc/23-real.md)
        case 20:
            dd, dn, dm = draw(dr), draw(dr), draw(dr)
            return draw(st.sampled_from([f"{draw(st.sampled_from(['fadd', 'fsub', 'fmul', 'fdiv']))} {dd}, {dn}, {dm}",
                                         f"{draw(st.sampled_from(['fneg', 'fabs', 'fsqrt', 'fmov']))} {dd}, {dn}",
                                         f"fcmp {dn}, {dm}"]))
        case 21:
            return draw(st.sampled_from([f"scvtf {draw(dr)}, {m}", f"fcvtzs {d}, {draw(dr)}",
                                         f"fmov {draw(dr)}, {m}", f"fmov {draw(xz)}, {draw(dr)}"]))
        case 22 | 23:
            op = draw(st.sampled_from(["ldr", "str"]))
            t, base = draw(dr), draw(st.sampled_from([n, "sp"]))
            mode = draw(st.integers(0, 5))
            if mode == 0:
                return f"{op} {t}, [{base}, #{draw(st.integers(0, 4095)) * 8}]"
            if mode == 1:
                return f"{op} {t}, [{base}, #{draw(st.integers(-256, 255))}]"
            if mode == 2:
                return f"{op} {t}, [{base}, #{draw(st.integers(-256, 255))}]!"
            if mode == 3:
                return f"{op} {t}, [{base}], #{draw(st.integers(-256, 255))}"
            if mode == 4:
                return f"{op} {t}, [{base}, {draw(xr)}, lsl #{draw(st.sampled_from([0, 3]))}]"
            return f"{op} {t}, [{base}, {draw(xr)}]"
        case 24:
            return f"{draw(st.sampled_from(['ldur', 'stur']))} {draw(dr)}, [{n}, #{draw(st.integers(-256, 255))}]"
        case _:
            return draw(st.sampled_from(["ret", "nop", "svc #0", f"neg {d}, {m}", f"mov {d}, {m}", "ret x3"]))


@pytest.mark.skipif(not have_gnu("aarch64"), reason="no GNU binutils for AArch64")
@settings(max_examples=examples(60))
@given(st.data())
def test_aarch64_instructions_as_gnu(data: st.DataObject) -> None:
    lines = [f"    {data.draw(a64_instruction())}" for _ in range(data.draw(st.integers(1, 40)))]
    check("aarch64", with_labels(data.draw, lines, st.integers(1, 50).map(lambda x: 4 * x)))


# ------------------------------------------------------- programs, both toolchains

@pytest.mark.slow
@pytest.mark.parametrize("target", ["aarch64", "x86_64"])
def test_programs_same_with_both_toolchains(target: str) -> None:
    from sable.compiler import Options, compile_module, link_own
    from sable.driver import front
    from sable.target import get
    from tests.props.gen import Program, programs
    from tests.props.oracle import reference
    tg = get(target)
    if not tg.available("gnu"):
        pytest.skip(f"no GNU toolchain or runner for {target}")

    @settings(max_examples=examples(15))
    @given(programs(), st.sampled_from(["O", "O0", "Kmin"]))
    def prop(p: Program, cfg: str) -> None:
        src = p.pascal()
        _, m = front(src)
        want = reference(m)
        opt = {"O": Options(target=target, k=tg.kmax), "O0": Options(optimize=False, target=target, k=tg.kmax),
               "Kmin": Options(target=target, k=tg.kmin)}[cfg]
        _, m = front(src)
        o = compile_module(m, opt)
        with tempfile.TemporaryDirectory() as tmp:
            ours, theirs = Path(tmp) / "ours", Path(tmp) / "theirs"
            ours.write_bytes(link_own(o.program, target))
            ours.chmod(0o755)
            tg.link_exe([o.asm], theirs, "gnu")
            assert tg.run(ours, b"") == tg.run(theirs, b"") == want
    prop()
