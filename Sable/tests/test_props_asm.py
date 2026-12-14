"""The assembler, on random instructions.

* ``li_sequence`` loads every 64-bit value (run on the interpreter in
  tests/props/rv64.py);
* random instructions, every form Sable's assembler accepts, assemble to the
  same bytes as GNU ``as`` and ``ld`` (when installed), many per call;
* a random valid instruction word, decoded (tests/props/rv64.py) and
  assembled again, gives the same word.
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
from sable.asm.isa import li_sequence
from sable.asm.linker import layout_and_relocate
from tests.props import examples
from tests.props.rv64 import BRANCHES, I, LOADS, REGS, R, SH, STORES, decode, execute

GNU = all(shutil.which(t) for t in ("riscv64-linux-gnu-as", "riscv64-linux-gnu-ld", "riscv64-linux-gnu-objcopy"))

MIN, MAX = -(1 << 63), (1 << 63) - 1
values = st.one_of(st.integers(MIN, MAX), st.integers(-(1 << 33), 1 << 33), st.integers(-5000, 5000),
                   st.sampled_from([0, -1, 2047, 2048, -2048, -2049, (1 << 31) - 1, 1 << 31, -(1 << 31),
                                    (1 << 31) - 2048, (1 << 31) + 2047, (1 << 32) - 1, 1 << 32, MAX - 2048, MAX - 2047, MAX, MIN]))


@settings(max_examples=examples(2000))
@given(values, st.integers(1, 31))
def test_li_loads_the_value(v: int, rd: int) -> None:
    words = li_sequence(rd, v)
    assert 1 <= len(words) <= 8
    regs = execute(words, [0] + [0x5555 * k for k in range(1, 32)])
    assert regs[rd] == v
    assert all(regs[k] == 0x5555 * k for k in range(1, 32) if k != rd), "li writes only its register"


# ------------------------------------------------------------ against GNU as

reg = st.sampled_from(REGS)
imm12 = st.integers(-2048, 2047)


@st.composite
def instruction(draw: st.DrawFn, labels: list[str]) -> str:
    k = draw(st.integers(0, 13))
    r1, r2, r3 = draw(reg), draw(reg), draw(reg)
    lab = draw(st.sampled_from(labels))
    match k:
        case 0:
            return f"{draw(st.sampled_from(sorted(R.values())))} {r1}, {r2}, {r3}"
        case 1:
            return f"{draw(st.sampled_from(sorted(I.values())))} {r1}, {r2}, {draw(imm12)}"
        case 2:
            name = draw(st.sampled_from(sorted(SH.values())))
            return f"{name} {r1}, {r2}, {draw(st.integers(0, 31 if name.endswith('w') else 63))}"
        case 3:
            return f"{draw(st.sampled_from(sorted(LOADS.values())))} {r1}, {draw(imm12)}({r2})"
        case 4:
            return f"{draw(st.sampled_from(sorted(STORES.values())))} {r1}, {draw(imm12)}({r2})"
        case 5:
            return f"{draw(st.sampled_from(['lui', 'auipc']))} {r1}, {draw(st.integers(0, (1 << 20) - 1))}"
        case 6:
            v = draw(values)
            if r1 == "zero" and -(1 << 31) <= v < (1 << 31) and v & 0xFFF == 0 and not -2048 <= v < 2048:
                r1 = "t0"                   # GNU adds a sext.w here; see test_li_zero_as_gnu
            return f"li {r1}, {v}"
        case 7:
            name = draw(st.sampled_from(sorted(BRANCHES.values()) + ["bgt", "ble", "bgtu", "bleu"]))
            return f"{name} {r1}, {r2}, {lab}"
        case 8:
            name = draw(st.sampled_from(["beqz", "bnez", "bltz", "bgez", "blez", "bgtz"]))
            return f"{name} {r1}, {lab}"
        case 9:
            return draw(st.sampled_from([f"j {lab}", f"jal {lab}", f"jal {r1}, {lab}", f"call {lab}",
                                         f"tail {lab}"]))
        case 10:
            return draw(st.sampled_from([f"jalr {r1}", f"jalr {r1}, {draw(imm12)}({r2})", "ret", "nop",
                                         "ecall", "ebreak"]))
        case _:
            return f"{draw(st.sampled_from(['mv', 'not', 'neg', 'seqz', 'snez', 'sltz', 'sgtz']))} {r1}, {r2}"


@st.composite
def listings(draw: st.DrawFn) -> str:
    labels = [f".L{i}" for i in range(draw(st.integers(1, 6)))]
    body = draw(st.lists(instruction(labels), min_size=1, max_size=150))
    for lab in labels:
        body.insert(draw(st.integers(0, len(body))), f"{lab}:")
    return "    .text\n    .globl _start\n_start:\n" + "".join(
        (ln if ln.endswith(":") else "    " + ln) + "\n" for ln in body)


def gnu_text(src: str, tmp: Path) -> bytes:
    s, o, x, t = (tmp / n for n in ("p.s", "p.o", "p", "p.text"))
    s.write_text(src)
    subprocess.run(["riscv64-linux-gnu-as", "-march=rv64im", "-mno-relax", "-o", str(o), str(s)], check=True)
    subprocess.run(["riscv64-linux-gnu-ld", "--no-relax", "-o", str(x), str(o)], check=True)
    subprocess.run(["riscv64-linux-gnu-objcopy", "-O", "binary", "--only-section=.text", str(x), str(t)], check=True)
    return t.read_bytes()


def own_text(src: str) -> bytes:
    return bytes(layout_and_relocate([assemble(src)], "_start").data[".text"])


@pytest.mark.skipif(not GNU, reason="no GNU RISC-V binutils")
@settings(max_examples=examples(25))
@given(listings())
def test_same_words_as_gnu(src: str) -> None:
    ours = own_text(src)
    with tempfile.TemporaryDirectory() as tmp:
        gnu = gnu_text(src, Path(tmp))
    assert len(ours) == len(gnu)
    lines = [ln.strip() for ln in src.splitlines()]
    for i in range(0, len(ours), 4):
        assert ours[i:i + 4] == gnu[i:i + 4], (
            f".text+{i:#x}: ours {int.from_bytes(ours[i:i + 4], 'little'):08x} "
            f"gnu {int.from_bytes(gnu[i:i + 4], 'little'):08x}\n" + "\n".join(lines))


# ------------------------------------------------------- decode, then encode

def place(w: int, **fields: int) -> int:
    """Put field values at the manual's bit positions."""
    pos = {"op": 0, "rd": 7, "f3": 12, "rs1": 15, "rs2": 20, "f7": 25}
    for k, v in fields.items():
        w |= v << pos[k]
    return w


@st.composite
def valid_words(draw: st.DrawFn) -> int:
    rd, rs1, rs2 = draw(st.integers(0, 31)), draw(st.integers(0, 31)), draw(st.integers(0, 31))
    k = draw(st.integers(0, 9))
    if k == 0:
        op, f3, f7 = draw(st.sampled_from(sorted(R)))
        return place(0, op=op, f3=f3, f7=f7, rd=rd, rs1=rs1, rs2=rs2)
    if k == 1:
        op, f3 = draw(st.sampled_from(sorted(I)))
        return place(draw(st.integers(0, 4095)) << 20, op=op, f3=f3, rd=rd, rs1=rs1)
    if k == 2:
        op, f3, hi = draw(st.sampled_from(sorted(SH)))
        if op == 0x13:
            return (hi << 26) | (draw(st.integers(0, 63)) << 20) | place(0, op=op, f3=f3, rd=rd, rs1=rs1)
        return (hi << 25) | (draw(st.integers(0, 31)) << 20) | place(0, op=op, f3=f3, rd=rd, rs1=rs1)
    if k == 3:
        return place(draw(st.integers(0, 4095)) << 20, op=0x03, f3=draw(st.sampled_from(sorted(LOADS))), rd=rd, rs1=rs1)
    if k == 4:
        imm = draw(st.integers(0, 4095))
        return place(0, op=0x23, f3=draw(st.sampled_from(sorted(STORES))), rd=imm & 31, rs1=rs1, rs2=rs2, f7=imm >> 5)
    if k == 5:
        return (draw(st.integers(0, (1 << 20) - 1)) << 12) | place(0, op=draw(st.sampled_from([0x37, 0x17])), rd=rd)
    if k == 6:
        return place(draw(st.integers(0, 4095)) << 20, op=0x67, rd=rd, rs1=rs1)
    if k == 7:
        # every bit of the offset random, except imm[1] (bit 8): a target must be a whole instruction away
        w = place(0, op=0x63, f3=draw(st.sampled_from(sorted(BRANCHES))), rs1=rs1, rs2=rs2)
        return w | (draw(st.integers(0, 1)) << 7) | (draw(st.integers(0, 7)) << 9) \
            | (draw(st.integers(0, 63)) << 25) | (draw(st.integers(0, 1)) << 31)
    if k == 8:
        rest = draw(st.integers(0, (1 << 20) - 1)) & ~(1 << 9)       # bit 21 of the word is imm[1]
        return (rest << 12) | place(0, op=0x6F, rd=rd)
    return draw(st.sampled_from([0x00000073, 0x00100073]))


def reassemble(w: int) -> int:
    d = decode(w)
    assert d is not None, f"{w:08x} should decode"
    if d.kind not in ("B", "J"):
        obj = assemble(f"    {d.text()}\n")
        return int.from_bytes(obj.sections[".text"][:4], "little")
    # a branch: put its target label the decoded offset away, and link
    n = d.imm // 4
    assert d.imm % 4 == 0
    if n <= 0:
        src = "_start:\n.Lt:\n" + (f"    .zero {-4 * n}\n" if n else "") + f"    {d.text('.Lt')}\n"
        at = -n
    else:
        src = "_start:\n" + f"    {d.text('.Lt')}\n" + f"    .zero {4 * (n - 1)}\n" + ".Lt:\n    nop\n"
        at = 0
    text = bytes(layout_and_relocate([assemble("    .globl _start\n" + src)], "_start").data[".text"])
    return int.from_bytes(text[4 * at:4 * at + 4], "little")


@settings(max_examples=examples(1500))
@given(valid_words())
def test_decode_then_encode(w: int) -> None:
    assert reassemble(w) == w


@pytest.mark.skipif(not GNU, reason="no GNU RISC-V binutils")
def test_li_near_maxint_as_gnu(tmp_path: Path) -> None:
    src = "    .globl _start\n_start:\n    li a0, 9223372036854773760\n"
    assert own_text(src) == gnu_text(src, tmp_path)


@pytest.mark.skipif(not GNU, reason="no GNU RISC-V binutils")
@pytest.mark.xfail(strict=True, reason="GNU as follows 'lui zero, hi' with 'addiw zero, zero, 0' (doc/13-asm.md)")
def test_li_zero_as_gnu(tmp_path: Path) -> None:
    src = "    .globl _start\n_start:\n    li zero, -2147483648\n    li zero, 4096\n"
    assert own_text(src) == gnu_text(src, tmp_path)
