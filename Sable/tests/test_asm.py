"""The assembler and linker: against GNU as/ld where they are installed, and
the ``li`` expansion against a model of the four instructions it uses."""

from __future__ import annotations

import random
import shutil
import subprocess
from pathlib import Path

import pytest

from sable.asm import AsmError, LinkError, assemble, link
from sable.asm.isa import li_sequence, sext
from sable.asm.linker import layout_and_relocate
from sable.compiler import Options, compile_source, link_own, run_exe

EX = Path(__file__).resolve().parent.parent / "examples"
GNU = shutil.which("riscv64-linux-gnu-as") is not None and shutil.which("riscv64-linux-gnu-objcopy") is not None
QEMU = shutil.which("qemu-riscv64") is not None


def run_li(words: list[int]) -> int:
    """Execute lui / addi / addiw / slli on one register."""
    x = 0
    for w in words:
        op, f3, imm = w & 0x7F, (w >> 12) & 7, sext(w >> 20, 12)
        if op == 0x37:
            x = sext(w & 0xFFFFF000, 32)
        elif op == 0x13 and f3 == 0:
            x = sext((0 if (w >> 15) & 31 == 0 else x) + imm, 64)
        elif op == 0x1B:
            x = sext((0 if (w >> 15) & 31 == 0 else x) + imm, 32)
        elif op == 0x13 and f3 == 1:
            x = sext(x << ((w >> 20) & 63), 64)
        else:
            raise AssertionError(hex(w))
    return x


@pytest.mark.parametrize("seed", range(20))
def test_li_loads_every_value(seed: int) -> None:
    rng = random.Random(seed)
    vals = [0, 1, -1, 2047, -2048, 2048, -2049, 0x7FFFFFFF, -0x80000000, 0x80000000, 1 << 63, (1 << 63) - 1]
    vals += [sext(rng.getrandbits(64), 64) for _ in range(200)] + [rng.randrange(-1 << 33, 1 << 33) for _ in range(200)]
    for v in vals:
        assert run_li(li_sequence(5, v)) == sext(v, 64), hex(v)


def test_errors() -> None:
    with pytest.raises(AsmError):
        assemble("    addi t0, t0, 5000\n")
    with pytest.raises(AsmError):
        assemble("    frob t0\n")
    with pytest.raises(LinkError, match="undefined"):
        link([assemble("    .globl _start\n_start:\n    call nowhere\n")])
    far = "    .globl _start\n_start:\n    beqz a0, far\n" + "    nop\n" * 1100 + "far:\n    ret\n"
    with pytest.raises(LinkError, match="out of reach"):
        link([assemble(far)])


@pytest.mark.skipif(not GNU, reason="no GNU RISC-V binutils")
@pytest.mark.parametrize("name", sorted(p.stem for p in EX.glob("*.pas")))
def test_same_bytes_as_gnu(name: str, tmp_path: Path) -> None:
    asm = compile_source((EX / f"{name}.pas").read_text(), Options()).asm
    s, o, x, t = (tmp_path / n for n in ("p.s", "p.o", "p", "p.text"))
    s.write_text(asm)
    subprocess.run(["riscv64-linux-gnu-as", "-march=rv64imd", "-mno-relax", "-o", o, s], check=True)
    subprocess.run(["riscv64-linux-gnu-ld", "--no-relax", "-o", x, o], check=True)
    subprocess.run(["riscv64-linux-gnu-objcopy", "-O", "binary", "--only-section=.text", x, t], check=True)
    obj = assemble(asm)
    ours = bytes(layout_and_relocate([obj], "_start").data[".text"])
    gnu = t.read_bytes()
    assert len(ours) == len(gnu)
    # la's auipc/addi pair depends on where each linker puts the data: skip it
    skip = {r.offset + k for r in obj.relocs if r.kind == "PCREL" for k in range(8)}
    bad = [i for i in range(0, len(ours), 4) if i not in skip and ours[i:i + 4] != gnu[i:i + 4]]
    assert not bad, f"first difference at .text+{bad[0]:#x}"


@pytest.mark.skipif(not QEMU, reason="no qemu-riscv64")
def test_runs_with_own_toolchain(tmp_path: Path) -> None:
    out = compile_source((EX / "words.pas").read_text(), Options())
    exe = tmp_path / "words"
    exe.write_bytes(link_own(out.program))
    exe.chmod(0o755)
    assert run_exe(exe, b"") == ((EX / "words.out").read_bytes(), 0)


@pytest.mark.parametrize("line, msg", [
    (".align -1", "bad alignment: -1"), (".align 64", "bad alignment: 64"), (".align 99", "bad alignment: 99"),
    (".balign 0", "bad alignment: 0"), (".balign 3", "bad alignment: 3"),
    (".zero -1", "bad size: -1"), (".zero 99999999999999999999", "bad size: 99999999999999999999"),
    (".zero 268435457", "bad size: 268435457"), (".bss\n.zero 1099511627777", "bad size: 1099511627777")])
def test_absurd_directives_are_errors(line: str, msg: str) -> None:
    """No OverflowError or MemoryError: an AsmError with the line."""
    with pytest.raises(AsmError, match=msg):
        assemble(".data\n" + line + "\n")


# (line, word) as GNU as encodes them: a rounding mode in funct3, 7 (dynamic) if none is written
FP_ROUNDED = [("fadd.d fa0, fa1, fa2, rtz", 0x02C59553), ("fsub.d ft0, ft1, ft2, rne", 0x0A208053),
              ("fmul.d fa0, fa1, fa2, rmm", 0x12C5C553), ("fdiv.d fa0, fa1, fa2, dyn", 0x1AC5F553),
              ("fadd.d fa0, fa1, fa2", 0x02C5F553), ("fsqrt.d fa0, fa1, rup", 0x5A05B553),
              ("fcvt.l.d a0, fa0, rtz", 0xC2251553)]


@pytest.mark.parametrize("line, word", FP_ROUNDED)
def test_fp_rounding_mode(line: str, word: int) -> None:
    assert bytes(assemble(f"    {line}\n").sections[".text"]) == word.to_bytes(4, "little")


@pytest.mark.parametrize("line, msg", [
    ("fadd.d fa0, fa1, fa2, xyz", "not a rounding mode: xyz"),
    ("fmv.d fa0, fa1, fa2", "too many operands: fmv.d takes 2$"),
    ("fsgnj.d fa0, fa1, fa2, rtz", "too many operands: fsgnj.d takes 3$"),
    ("feq.d a0, fa1, fa2, rtz", "too many operands: feq.d takes 3$"),
    ("fmv.x.d a0, fa0, rtz", "too many operands: fmv.x.d takes 2$"),
    ("fld fa0, 0(sp), 5", "too many operands: fld takes 2$"),
    ("fadd.d fa0, fa1, fa2, rtz, rne", "too many operands: fadd.d takes 3 and a rounding mode"),
    ("fsqrt.d fa0, fa1, rup, rtz", "too many operands: fsqrt.d takes 2 and a rounding mode")])
def test_fp_operands_gnu_rejects(line: str, msg: str) -> None:
    """What GNU as rejects: a rounding mode where none is taken, or one operand too many."""
    with pytest.raises(AsmError, match=msg):
        assemble(f"    {line}\n")


def test_directive_limits_accepted() -> None:
    obj = assemble(".data\n.align 16\n.balign 65536\n.zero 16\n.bss\n.zero 1099511627776\n")
    assert obj.align[".data"] == 65536 and obj.bss_size == 1 << 40
