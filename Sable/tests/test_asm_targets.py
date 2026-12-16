"""Sable's assembler and linker for AArch64 and x86-64 (sable/asm/a64.py, x64.py, twopass.py).

* Every example (and every program of examples/units/ with its units), compiled
  for each target at -O and -O0, at the largest and the smallest K and with the
  naive allocator, assembles to the same .text as GNU as: byte for byte, except
  the fields that refer to a symbol (the relocations, which GNU as fills in
  only for some), which are compared once both linkers have filled them in.
  The program's assembly is one file there (with the runtime), as GNU as gets it.
* objdump disassembles Sable's executables to the same instructions as GNU's.
* The encodings of the tricky cases: bitmask immediates, the ``mov`` aliases,
  jumps at the edge of rel8, branch ranges in the linker.
"""

from __future__ import annotations

import re
import shutil
import subprocess
from pathlib import Path

import pytest

from sable.asm import AsmError, LinkError, Object, assemble, link
from sable.asm import a64, x64
from sable.asm.linker import layout_and_relocate
from sable.compiler import Options, compile_program
from sable.target import get
from sable.target.aarch64 import logical_imm

EX = Path(__file__).resolve().parent.parent / "examples"
PROGRAMS = sorted(str(p.relative_to(EX)) for p in EX.glob("*.pas")) + \
    sorted(str(p.relative_to(EX)) for p in (EX / "units").glob("*.pas") if p.with_suffix(".out").exists())
GNU = {"aarch64": "aarch64-linux-gnu-", "x86_64": ""}


def gnu(target: str, tool: str) -> str:
    return GNU[target] + tool


def have_gnu(target: str) -> bool:
    return all(shutil.which(gnu(target, t)) for t in ("as", "ld", "objcopy", "objdump"))


def configs(t: str) -> list[Options]:
    tg = get(t)
    return [Options(k=tg.kmax, target=t), Options(optimize=False, k=tg.kmax, target=t),
            Options(k=tg.kmin, target=t), Options(optimize=False, k=tg.kmin, target=t),
            Options(regalloc="naive", target=t), Options(optimize=False, regalloc="naive", target=t)]


def text_of(target: str, path: Path, tmp: Path) -> bytes:
    b = tmp / "text.bin"
    subprocess.run([gnu(target, "objcopy"), "-O", "binary", "--only-section=.text", str(path), str(b)], check=True)
    return b.read_bytes()


def reloc_bytes(obj: Object, only_data: bool) -> set[int]:
    """The bytes of .text that a relocation fills in (only those that refer to data:
    where the two linkers put the data differs)."""
    texts = {n for n, s in obj.symbols.items() if s.section == ".text"}
    width = {"PC8": 1}
    return {r.offset + k for r in obj.relocs if r.section == ".text" and not (only_data and r.symbol in texts)
            for k in range(width.get(r.kind, 4))}


def same_as_gnu(target: str, asm: str, tmp: Path, linked: bool) -> None:
    s, o, x = tmp / "p.s", tmp / "p.o", tmp / "p"
    s.write_text(asm)
    subprocess.run([gnu(target, "as"), "-o", str(o), str(s)], check=True)
    obj = assemble(asm, target)
    ours, theirs = bytes(obj.sections[".text"]), text_of(target, o, tmp)
    assert len(ours) == len(theirs), "the jumps were relaxed differently"
    skip = reloc_bytes(obj, False)
    bad = [i for i in range(len(ours)) if i not in skip and ours[i] != theirs[i]]
    assert not bad, f"object: first difference at .text+{bad[0]:#x}"
    if not linked:
        return
    subprocess.run([gnu(target, "ld"), "-o", str(x), str(o)], check=True)
    ours = bytes(layout_and_relocate([obj], "_start").data[".text"])
    theirs = text_of(target, x, tmp)
    skip = reloc_bytes(obj, True)
    bad = [i for i in range(len(ours)) if i not in skip and ours[i] != theirs[i]]
    assert len(ours) == len(theirs) and not bad, f"linked: first difference at .text+{bad[0]:#x}"


@pytest.mark.parametrize("name", PROGRAMS)
@pytest.mark.parametrize("target", ["aarch64", "x86_64"])
def test_same_encoding_as_gnu(target: str, name: str, tmp_path: Path) -> None:
    if not have_gnu(target):
        pytest.skip(f"no GNU binutils for {target}")
    for opt in configs(target):
        res = [o for _, o in compile_program(EX / name, opt)]
        same_as_gnu(target, res[0].asm, tmp_path, linked=len(res) == 1)   # with units: not alone
        for o in res[1:]:                    # a unit alone: its references to the program stay relocations
            same_as_gnu(target, o.program, tmp_path, linked=False)


def instructions(target: str, exe: Path) -> list[str]:
    """objdump's disassembly of .text: the mnemonics and the operands that are not addresses."""
    out = subprocess.run([gnu(target, "objdump"), "-d", "-j", ".text", *(["-M", "intel"] if target == "x86_64" else []),
                          str(exe)], check=True, capture_output=True, text=True).stdout
    got = []
    for line in out.splitlines():
        parts = line.split("\t")
        if len(parts) >= 3 and re.match(r"\s*[0-9a-f]+:$", parts[0]):
            ins = re.sub(r"\s+", " ", parts[2].split("//")[0].split("#")[0]).strip()
            ins = re.sub(r"rip[+-]0x[0-9a-f]+", "rip+D", ins)                 # where the data is
            got.append(re.sub(r"\b(0x)?[0-9a-f]{4,}\b.*", "ADDR", ins))      # addresses and what follows
    return got


@pytest.mark.parametrize("target", ["aarch64", "x86_64"])
@pytest.mark.parametrize("name", ["queens.pas", "words.pas", "units/adt.pas"])
def test_objdump_reads_the_same_instructions(target: str, name: str, tmp_path: Path) -> None:
    """The executable Sable links (program, units, crt0.s and rt.s as separate
    objects) disassembles to GNU's instructions, in GNU's order."""
    if not have_gnu(target) or not (EX / name).exists():
        pytest.skip("no GNU binutils or no such example")
    from sable.compiler import link_units
    res = [o for _, o in compile_program(EX / name, Options(target=target))]
    ours, theirs = tmp_path / "ours", tmp_path / "theirs"
    ours.write_bytes(link_units([o.program for o in res], target))
    tg = get(target)
    rt = [tg.runtime_source("crt0.s"), tg.runtime_source("rt.s")]
    tg.link_exe([o.program for o in res] + rt, theirs, "gnu")
    a, b = instructions(target, ours), instructions(target, theirs)
    assert len(a) > 100 and a == b


# --------------------------------------------------------------- AArch64

def word(text: str) -> int:
    obj = assemble(text, "aarch64")
    return int.from_bytes(obj.sections[".text"][:4], "little")


@pytest.mark.parametrize("v", [0x5555555555555555, 0xFF, 0xFFFFFFFFFFFFFFF0, 1 << 63, 0x00FF00FF00FF00FF,
                               0x0F0F0F0F0F0F0F0F, 0x7FFFFFFFFFFFFFFF, 0xFFFF0000FFFF0000, 3, 6 << 60])
def test_bitmask_immediates(v: int) -> None:
    enc = a64.bitmask(v)
    assert enc is not None
    n, immr, imms = enc
    # decode N:imms: 64 bits, or the element size is 2**p for the highest p in 5..1 where imms has a 0
    size = 64 if n else 1 << next(p for p in range(5, 0, -1) if not (imms >> p) & 1)
    ones = (imms & (size - 1)) + 1
    run = (1 << ones) - 1
    e = ((run >> immr) | (run << (size - immr))) & ((1 << size) - 1)
    full = 0
    for i in range(0, 64, size):
        full |= e << i
    assert full == v


def test_bitmask_agrees_with_the_selector() -> None:
    """a64.bitmask encodes exactly what the instruction selector calls a logical immediate."""
    import random
    rng = random.Random(7)
    vals = [rng.getrandbits(64) for _ in range(2000)]
    for size in (2, 4, 8, 16, 32, 64):
        for ones in range(1, size):
            for r in range(0, size, max(1, size // 7)):
                run = (1 << ones) - 1
                e = ((run >> r) | (run << (size - r))) & ((1 << size) - 1)
                vals.append(sum(e << i for i in range(0, 64, size)))
    for v in vals + [0, (1 << 64) - 1]:
        assert (a64.bitmask(v) is not None) == logical_imm(v), hex(v)


def test_every_bitmask_immediate() -> None:
    """All 5334 logical immediates (every element size, run length and rotation)
    encode, and their encodings are all different."""
    vals = set()
    for size in (2, 4, 8, 16, 32, 64):
        for ones in range(1, size):
            for r in range(size):
                run = (1 << ones) - 1
                e = ((run >> r) | (run << (size - r))) & ((1 << size) - 1)
                vals.add(sum(e << i for i in range(0, 64, size)))
    assert len(vals) == 5334
    encs = {a64.bitmask(v) for v in vals}
    assert None not in encs and len(encs) == 5334


@pytest.mark.parametrize("text, want", [
    ("mov x0, #-1", 0x92800000), ("mov x0, #0", 0xD2800000), ("mov x0, #65535", 0xD29FFFE0),
    ("mov x0, #-65536", 0x929FFFE0), ("mov x0, #0xffff0000", 0xD2BFFFE0), ("mov x0, sp", 0x910003E0),
    ("mov sp, x29", 0x910003BF), ("mov x1, x2", 0xAA0203E1), ("mov x0, #0x5555555555555555", 0xB200F3E0),
    ("ldr x0, [x1, #-8]", 0xF85F8020), ("ldrb w0, [x1, #-1]", 0x385FF020), ("add x16, sp, x16", 0x8B3063F0),
    ("sub sp, sp, x16", 0xCB3063FF), ("add x0, x1, #-5", 0xD1001420), ("cmp x0, #-3", 0xB1000C1F),
    ("add x0, x1, #4096", 0x91400420), ("cset x0, eq", 0x9A9F17E0), ("lsl x0, x1, #3", 0xD37DF020),
    ("asr x0, x1, #63", 0x937FFC20), ("stp x29, x30, [sp, #-16]!", 0xA9BF7BFD), ("ldp x29, x30, [sp], #16", 0xA8C17BFD),
    ("str x0, [sp, #-16]!", 0xF81F0FE0), ("ldr x0, [sp], #16", 0xF84107E0), ("ldr x0, [x1, x2]", 0xF8626820),
    ("strb w0, [x1, x2]", 0x38226820), ("svc #0", 0xD4000001), ("movk x0, #5, lsl #16", 0xF2A000A0),
    ("ldrb w0, [x1, x2, lsl #0]", 0x38627820), ("ldr x0, [x1, x2, lsl #0]", 0xF8626820), ("ret", 0xD65F03C0),
    ("mov x0, #0xffffffffffffffff", 0x92800000),
    # the reals' instructions (doc/23-real.md)
    ("fadd d0, d1, d2", 0x1E622820), ("fsub d31, d30, d29", 0x1E7D3BDF), ("fmul d8, d9, d10", 0x1E6A0928),
    ("fdiv d3, d4, d5", 0x1E651883), ("fcmp d1, d2", 0x1E622020), ("fneg d3, d4", 0x1E614083),
    ("fabs d5, d6", 0x1E60C0C5), ("fsqrt d7, d8", 0x1E61C107), ("scvtf d0, x1", 0x9E620020),
    ("fcvtzs x2, d3", 0x9E780062), ("fmov d4, x5", 0x9E6700A4), ("fmov x6, d7", 0x9E6600E6),
    ("fmov d8, d9", 0x1E604128), ("fmov d10, xzr", 0x9E6703EA), ("ldr d1, [x29, #-24]", 0xFC5E83A1),
    ("ldr d1, [x29, #24]", 0xFD400FA1), ("ldr d1, [sp, #32760]", 0xFD7FFFE1), ("ldr d1, [x2, x3]", 0xFC636841),
    ("ldr d1, [x2, x3, lsl #3]", 0xFC637841), ("str d2, [x29, #-24]", 0xFC1E83A2),
    ("str d2, [x29, #24]", 0xFD000FA2), ("str d2, [x2, x3, lsl #3]", 0xFC237842), ("ldur d1, [x2, #3]", 0xFC403041)])
def test_aarch64_encodings(text: str, want: int) -> None:
    """Checked against GNU as 2.42."""
    assert word(text) == want, f"{word(text):#010x}"


@pytest.mark.parametrize("text, msg", [
    ("and x0, x1, #5", "not a bitmask"), ("mov x0, #0x12345", "not one instruction"),
    ("add x0, x1, #5000", "does not fit"), ("ldrb x0, [x1]", "takes a w register"), ("frob x0", "unknown"),
    ("ldr x0, [x1, #300]!", "does not fit"), ("stp x0, x1, [sp, #4]", "multiple of 8"),
    # GNU as rejects these too: none is quietly turned into another instruction
    ("mov x0, #0x1ffffffffffffffff", "does not fit in 64 bits"), ("mov x0, #0x10000000000000000", "64 bits"),
    ("and x0, x1, #0x10000000000000001", "64 bits"), ("mov x0, #-0x8000000000000001", "64 bits"),
    ("br", "unknown"), ("blr", "unknown"), ("tst x0", "unknown"),
    ("add x0, x0, :lo12:foo, lsl #12", "only for add"), ("sub x0, x0, :lo12:foo", "only for add"),
    ("adds x0, x0, :lo12:foo", "only for add"), ("cset x0, al", "other than al and nv"),
    ("csetm x0, nv", "other than al and nv"), ("ldur x0, [x1, x2]", r"\[base, #imm\] only"),
    ("ldur x0, [x1, #8]!", "only"), ("ldur x0, [x1], #8", "only"), ("ldr x0, [x1, x2, lsl #64]", "bad memory"),
    ("fadd d0, d1, x2", "d register expected"), ("add x0, x1, d2", "x register is wanted"),
    ("ldrb d0, [x1]", "takes a w register"), ("ldr x0, [x1, d2]", "bad memory"),
    ("ldrb w0, [x1, :lo12:foo]", "for 8 bytes")])
def test_aarch64_errors(text: str, msg: str) -> None:
    with pytest.raises(AsmError, match=msg):
        assemble(text, "aarch64")


def test_aarch64_objects_start_on_a_word() -> None:
    """An object whose .text is not whole words still puts the next one's code on
    a word (as GNU ld does: GNU as aligns AArch64 .text to 4)."""
    odd = assemble("    .text\n    .byte 1\n", "aarch64")
    main = assemble("    .globl _start\n_start:\n    mov x0, #7\n    mov x8, #93\n    svc #0\n", "aarch64")
    im = layout_and_relocate([odd, main], "_start")
    assert im.entry % 4 == 0 and bytes(im.data[".text"])[im.entry - im.addr[".text"] - 3:][:3] == bytes(3)


def test_aarch64_pads_as_gnu() -> None:
    """Zeros up to a word, then nops (GNU as 2.42)."""
    text = bytes(assemble("    ret\n    .byte 1\n    .p2align 4\n    ret\n", "aarch64").sections[".text"])
    assert text.hex() == "c0035fd6" "01000000" "1f2003d5" "1f2003d5" "c0035fd6"


def test_aarch64_branch_ranges() -> None:
    """b.cond and cbz reach ±1 MiB, b and bl ±128 MiB: the linker checks."""
    far = "    .globl _start\n_start:\n    b.eq far\n    .zero 1048576\nfar:\n    ret\n"
    with pytest.raises(LinkError, match="out of reach"):
        link([assemble(far, "aarch64")])
    link([assemble(far.replace("b.eq far", "b far"), "aarch64")])
    near = far.replace(".zero 1048576", ".zero 1048568")
    link([assemble(near, "aarch64")])


def test_macros() -> None:
    src = ".macro la reg, sym\n    adrp \\reg, \\sym\n    add \\reg, \\reg, :lo12:\\sym\n.endm\n" \
          "    .globl _start\n_start:\n    la x9, v\n    ret\n    .data\nv:  .byte 1\n"
    obj = assemble(src, "aarch64")
    assert [r.kind for r in obj.relocs] == ["ADR_PAGE", "ADD_LO12"]
    with pytest.raises(AsmError, match="without .endm"):
        assemble(".macro m\n    ret\n", "aarch64")


# ---------------------------------------------------------------- x86-64

def x86(text: str) -> bytes:
    return bytes(assemble("    .intel_syntax noprefix\n" + text, "x86_64").sections[".text"])


@pytest.mark.parametrize("text, want", [
    ("mov rax, 5", "48c7c005000000"), ("mov eax, 5", "b805000000"), ("mov r8d, 5", "41b805000000"),
    ("mov rax, 0x80000000", "48b80000008000000000"), ("movabs rax, 5", "48b80500000000000000"),
    ("add rax, 1000", "4805e8030000"), ("add rax, 100", "4883c064"), ("add rcx, 1000", "4881c1e8030000"),
    ("and eax, 255", "25ff000000"), ("and edi, 255", "81e7ff000000"), ("shl rax, 1", "48d1e0"),
    ("shl rax, 2", "48c1e002"), ("shl rax, cl", "48d3e0"), ("mov rax, rbx", "4889d8"), ("xor eax, eax", "31c0"),
    ("mov byte ptr [rbp], 0", "c6450000"), ("mov qword ptr [r13], 1", "49c7450001000000"),
    ("mov qword ptr [rsp], rax", "48890424"), ("mov qword ptr [r12+8], rax", "4989442408"),
    ("lea r11, [r10 + r8 - 1]", "4f8d5c02ff"), ("movzx eax, byte ptr [rdi + rcx + 1]", "0fb6440f01"),
    ("movzx eax, sil", "400fb6c6"), ("sete sil", "400f94c6"), ("imul rax, rbx, 10", "486bc30a"),
    ("imul rax, rbx, 1000", "4869c3e8030000"), ("mov byte ptr [rcx + rax], dil", "40883c01"),
    ("lea rax, [r13 + rbx]", "498d441d00"), ("mov rax, qword ptr [rbx + r13]", "4a8b042b"),
    ("push r12", "4154"), ("pop rbx", "5b"), ("cqo", "4899"), ("idiv r9", "49f7f9"), ("cmp al, 5", "3c05"),
    ("test rax, 5", "48a905000000"), ("lea rax, [rax + rcx*8 + 16]", "488d44c810"),
    ("mov al, 5", "b005"), ("mov sil, 1", "40b601"), ("mov r9b, 255", "41b1ff"), ("mov byte ptr [rax], 3", "c60003"),
    # the reals' SSE2 instructions (doc/23-real.md)
    ("addsd xmm0, xmm1", "f20f58c1"), ("subsd xmm8, xmm15", "f2450f5cc7"), ("mulsd xmm3, xmm9", "f2410f59d9"),
    ("divsd xmm12, xmm2", "f2440f5ee2"), ("sqrtsd xmm1, xmm2", "f20f51ca"), ("cmpeqsd xmm0, xmm1", "f20fc2c100"),
    ("cmpltsd xmm9, xmm10", "f2450fc2ca01"), ("cmplesd xmm2, xmm11", "f2410fc2d302"), ("movq rax, xmm0", "66480f7ec0"),
    ("movq r9, xmm12", "664d0f7ee1"), ("movq xmm13, r10", "664d0f6eea"), ("xorpd xmm9, xmm9", "66450f57c9"),
    ("movapd xmm9, xmm2", "66440f28ca"), ("cvtsi2sd xmm10, r11", "f24d0f2ad3"), ("cvttsd2si r12, xmm14", "f24d0f2ce6"),
    ("movsd xmm1, qword ptr [rbp-24]", "f20f104de8"), ("movsd xmm9, qword ptr [rax+rcx]", "f2440f100c08"),
    ("movsd xmm9, qword ptr [r12+8]", "f2450f104c2408"), ("movsd qword ptr [rax+1000], xmm15", "f2440f11b8e8030000"),
    ("addsd xmm0, qword ptr [rbp-8]", "f20f5845f8")])
def test_x86_encodings(text: str, want: str) -> None:
    """Checked against GNU as 2.42."""
    assert x86(f"    {text}\n").hex() == want


def test_x86_jumps_relax_at_the_edge_of_rel8() -> None:
    """A jump 127 bytes ahead is two bytes; 128 bytes ahead, five. Backwards: -128 and -129."""
    for n, size in ((127, 2), (128, 5)):
        code = x86(f"    jmp 1f\n    .zero {n}\n1:  ret\n")
        assert len(code) == size + n + 1, n
    for n, size in ((126, 2), (127, 5)):          # from the end of the jump: -(n + 2)
        code = x86(f"1:  .zero {n}\n    jmp 1b\n")
        assert len(code) == n + size, n
    # a jump that grows pushes another out of reach: both long
    code = x86("    jmp 2f\n    je 1f\n    .zero 125\n2:  .zero 3\n1:  ret\n")
    assert len(code) == 11 + 129 and code[0] == 0xE9 and code[5:7] == b"\x0f\x84"     # as GNU as 2.42


RELAX_LARGER = """\
_start:
    jne L1
    .p2align 3
    jb L1
    je L1
    jmp L0
L0:
    je L1
    .zero 115
    jg L1
    .p2align 4
L1:
"""
RELAX_SMALLER = """\
_start:
L7:
L4:
L2:
L3:
    .zero 127
    jg L2
    .zero 122
    nop
    jmp L6
L1:
    .p2align 3
    je L2
    .zero 105
    nop
    jb L4
    jmp L2
    jne L1
    je L3
    jmp L6
    .zero 3
    nop
    jmp L7
    jmp L3
L6:
"""


@pytest.mark.parametrize("src, size, sha", [
    (RELAX_LARGER, 144, "b61a622e9a65fbac1a6b5fb2afd2f705fed46f699d408e9455eb08b62f583cd1"),
    (RELAX_SMALLER, 415, "116ab767d137bbc5cc00157336ccc9c1e1fdae3f004fa562d61a516c26607fed")])
def test_x86_relaxation_across_alignments_as_gnu(src: str, size: int, sha: str) -> None:
    """An alignment between a jump and its label: the jumps that end up long are
    the ones GNU as 2.42 makes long (sizes and bytes of as + ld --no-relax), neither
    more (the first) nor fewer (the second)."""
    import hashlib
    im = layout_and_relocate([assemble("    .intel_syntax noprefix\n    .globl _start\n" + src, "x86_64")], "_start")
    text = bytes(im.data[".text"])
    assert len(text) == size and hashlib.sha256(text).hexdigest() == sha


def test_x86_tab_then_space_after_the_mnemonic() -> None:
    assert x86("    add\t rax, 1\n    .byte\t 1\n").hex() == "4883c00101"


def test_huge_bss_is_only_counted() -> None:
    obj = assemble("    .globl _start\n_start:\n    ret\n    .bss\n    .zero 0x10000000000\n", "x86_64")
    assert obj.bss_size == 1 << 40


# What GNU as 2.42 pads with, n bytes after an instruction
GNU_PAD = ["", "90", "6690", "0f1f00", "0f1f4000", "0f1f440000", "660f1f440000", "0f1f8000000000",
           "0f1f840000000000", "660f1f840000000000", "662e0f1f840000000000", "66662e0f1f840000000000",
           "66662e0f1f84000000000090", "66662e0f1f8400000000006690", "66662e0f1f8400000000000f1f00",
           "66662e0f1f8400000000000f1f4000"]


def test_x86_alignment_pads_with_gnus_nops() -> None:
    for n in range(1, 16):
        code = x86("    nop\n" * (16 - n) + "    .p2align 4\n    ret\n")
        assert code.hex() == "90" * (16 - n) + GNU_PAD[n] + "c3", n


NOP11 = "66662e0f1f840000000000"


@pytest.mark.parametrize("src, want", [
    ("push rcx\n.zero 5\n.p2align 3", "51" "0000000000" "9090"),
    ("push rcx\n.byte 1\n.p2align 4", "51" "01" "90" + NOP11 + "6690"),
    ("push rcx\n.zero 0\n.p2align 2", "51" "906690"),
    ('push rcx\n.ascii ""\n.p2align 2', "51" "906690"),
    ("push rcx\n.byte\n.p2align 2", "51" "0f1f00"),
    ("push rcx\nL:\n.p2align 2", "51" "0f1f00"),
    ("push rcx\n.byte 1\n.p2align 1\n.p2align 3", "51" "01" "90" "0f1f440000"),
    ("nop\n" * 40 + ".p2align 7", "90" * 40 + "eb56" + NOP11 * 7 + "660f1f840000000000"),
    ("nop\n" * 127 + ".p2align 8", "90" * 127 + "eb7f" + NOP11 * 11 + "660f1f440000"),
    ("nop\n" * 126 + ".p2align 8", "90" * 126 + "e97d000000" + NOP11 * 11 + "0f1f4000"),
    ("nop\n" * 28 + ".byte 1\n.p2align 7", "90" * 28 + "01" + "90" + "eb60" + NOP11 * 8 + "0f1f840000000000")])
def test_x86_alignment_after_data_and_far(src: str, want: str) -> None:
    """As GNU as 2.42 pads: after data (even .zero 0 or .ascii ""), a one-byte nop
    first; from 88 bytes on, a jump over the rest."""
    assert x86(src + "\nret\n").hex() == want + "c3"


AMBIGUOUS = "ambiguous operand size for {}: give the memory operand a size (byte ptr, dword ptr, qword ptr)"


@pytest.mark.parametrize("text, msg", [
    ("mov rax, [rbx + rsp*2]", "bad memory"), ("frob rax", "unknown instruction"), ("add rax, ebx", "no form"),
    ("mov eax, 0x100000000", "immediate 4294967296 out of range for mov"), ("lea rax, [rip + 5]", "bad memory"),
    ("addsd xmm0, rax", "no form"), ("mov rax, xmm0", "no form"), ("movsd xmm0, byte ptr [rax]", "no form"),
    # a memory operand with no size, and no register to give it one: ambiguous, as GNU as says
    *((f"{op} [rax]", AMBIGUOUS.format(op)) for op in ("inc", "dec", "not", "neg", "mul", "div", "idiv", "imul")),
    ("mov [rax], 1", AMBIGUOUS.format("mov")), ("add [rbx+8], 5", AMBIGUOUS.format("add")),
    ("mov [rax], 0x80000000", AMBIGUOUS.format("mov")), ("test [rax], 5", AMBIGUOUS.format("test")),
    ("shl [rax], 1", AMBIGUOUS.format("shl")), ("sar [rax], cl", AMBIGUOUS.format("sar")),
    ("movzx eax, [rax]", AMBIGUOUS.format("movzx")), ("cvtsi2sd xmm0, [rax]", AMBIGUOUS.format("cvtsi2sd")),
    # immediates out of their field's range
    ("shl rax, -1", "immediate -1 out of range for shl"), ("shr eax, -128", "immediate -128 out of range for shr"),
    ("sar qword ptr [rax], 256", "immediate 256 out of range for sar"), ("rol rax, -129", "immediate -129"),
    ("ret 65536", "immediate 65536 out of range for ret"), ("ret -32769", "immediate -32769 out of range for ret"),
    ("add rax, 0x80000000", "immediate 2147483648 out of range for add"),
    ("imul rax, rbx, -0x80000001", "immediate -2147483649 out of range for imul"),
    ("mov qword ptr [rax], 0x80000000", "immediate 2147483648 out of range for mov"),
    ("mov al, 256", "immediate 256 out of range for mov"), ("cmp byte ptr [rax], -129", "immediate -129"),
    ("mov rax, 0x10000000000000000", "immediate 18446744073709551616 out of range for mov"),
    ("call 5", "no form"), ("push [rax]", "no form")])
def test_x86_errors(text: str, msg: str) -> None:
    with pytest.raises(AsmError, match=re.escape(msg)):
        x86(f"    {text}\n")


# Each line, with the bytes GNU as 2.42 writes for it, or None where it refuses
# it (an error). Sable must give the same bytes, or refuse it too.
GNU_TABLE: list[tuple[str, str | None]] = [
    ("inc [rax]", None), ("dec [rbx+8]", None), ("neg [rax]", None), ("not [rax]", None), ("mul [rax]", None),
    ("div [rax]", None), ("idiv [rax]", None), ("imul [rax]", None), ("mov [rax], 1", None),
    ("add [rbx+8], 5", None), ("cmp [rax], -1", None), ("test [rax], 5", None), ("shl [rax], 1", None),
    ("shr [rax], cl", None), ("sar [rax], 3", None), ("movzx eax, [rax]", None), ("movzx rax, [rax]", None),
    ("cvtsi2sd xmm0, [rax]", None),
    # the size from a register operand, or from the instruction
    ("mov [rax], rbx", "488918"), ("mov rbx, [rax]", "488b18"), ("mov [rax], bl", "8818"), ("mov [rax], ebx", "8918"),
    ("add [rbx], rax", "480103"), ("cmp [rbx], al", "3803"), ("test [rax], rax", "488500"),
    ("imul rax, [rbx], 5", "486b0305"), ("imul rax, [rbx]", "480faf03"), ("jmp [rax]", "ff20"), ("call [rax]", "ff10"),
    ("sete [rax]", "0f9400"), ("movsd xmm0, [rax]", "f20f1000"), ("movsd [rax], xmm0", "f20f1100"),
    ("xorpd xmm0, [rax]", "660f5700"), ("cvttsd2si rax, [rax]", "f2480f2c00"), ("lea rax, [rax]", "488d00"),
    ("inc qword ptr [rax]", "48ff00"), ("inc byte ptr [rax]", "fe00"), ("mov dword ptr [rax], 1", "c70001000000"),
    # shift counts: shl, shr, sar 0 to 255; rol and ror -128 to 255
    ("shl rax, -1", None), ("shl rax, -128", None), ("shr eax, -1", None), ("sar qword ptr [rax], -1", None),
    ("sal rax, -1", None), ("shl rax, 256", None), ("rol rax, -129", None), ("ror eax, 256", None),
    ("shl rax, 255", "48c1e0ff"), ("shr eax, 64", "c1e840"), ("sar qword ptr [rax], 3", "48c13803"),
    ("rol rax, -1", "48c1c0ff"), ("ror eax, -128", "c1c880"), ("rol qword ptr [rax], 255", "48c100ff"),
    # ret imm16
    ("ret", "c3"), ("ret 0", "c20000"), ("ret 5", "c20500"), ("ret 65535", "c2ffff"), ("ret -1", "c2ffff"),
    ("ret -32768", "c20080"), ("ret 65536", None), ("ret -32769", None),
    # 32-bit and 64-bit immediates
    ("add rax, 0x80000000", None), ("add rax, -0x80000001", None), ("add rax, 0xffffffff80000000", "480500000080"),
    ("add rax, 0xffffffff7fffffff", None), ("imul rax, rbx, 0x80000000", None), ("test rax, 0x80000000", None),
    ("mov qword ptr [rax], 0x80000000", None), ("mov qword ptr [rax], -0x80000001", None),
    ("add eax, 0xffffffff", "83c0ff"), ("mov rax, 0x10000000000000000", None),
    ("mov rax, [rbx + 0x80000000]", None), ("mov rax, [rbx - 0x80000000]", "488b8300000080"),
]


@pytest.mark.parametrize("text, want", GNU_TABLE)
def test_x86_as_gnu_table(text: str, want: str | None) -> None:
    """The bytes of the table, or an error where GNU as refuses the line."""
    if want is None:
        with pytest.raises(AsmError):
            x86(f"    {text}\n")
    else:
        assert x86(f"    {text}\n").hex() == want


@pytest.mark.skipif(not have_gnu("x86_64"), reason="no GNU binutils for x86-64")
def test_x86_gnu_table_is_gnus(tmp_path: Path) -> None:
    """GNU_TABLE is what GNU as says: each line assembled alone."""
    for text, want in GNU_TABLE:
        (tmp_path / "a.s").write_text(f"    .intel_syntax noprefix\n    {text}\n")
        r = subprocess.run([gnu("x86_64", "as"), "-o", str(tmp_path / "a.o"), str(tmp_path / "a.s")],
                           capture_output=True, text=True, stdin=subprocess.DEVNULL)
        if want is None:
            assert r.returncode != 0, text
            continue
        assert r.returncode == 0, (text, r.stderr)
        subprocess.run([gnu("x86_64", "objcopy"), "-O", "binary", "-j", ".text", str(tmp_path / "a.o"),
                        str(tmp_path / "a.bin")], check=True, stdin=subprocess.DEVNULL)
        assert (tmp_path / "a.bin").read_bytes().hex() == want, text


def test_x86_rip_relative_displacement() -> None:
    """[rip + sym + disp] reaches sym + disp: the linker adds disp to the PC32 addend
    (an immediate after the field moves the end of the instruction further)."""
    src = ("    .intel_syntax noprefix\n    .globl _start\n_start:\n    lea rax, [rip + x + 8]\n"
           "    mov qword ptr [rip + x - 4], 5\n    ret\n    .data\nx:  .quad 0\n")
    im = layout_and_relocate([assemble(src, "x86_64")], "_start")
    text, at, x = bytes(im.data[".text"]), im.addr[".text"], im.addr[".data"]
    assert at + 7 + int.from_bytes(text[3:7], "little", signed=True) == x + 8           # 48 8d 05 disp32
    assert at + 18 + int.from_bytes(text[10:14], "little", signed=True) == x - 4    # 48 c7 05 disp32 imm32
    with pytest.raises(AsmError, match="displacement 2147483648 does not fit in 32 bits"):
        x86("    lea rax, [rip + x + 0x80000000]\n")


def test_link_checks_the_machine() -> None:
    with pytest.raises(LinkError, match="different machines"):
        link([assemble("    ret\n", "aarch64"), assemble("    ret\n", "x86_64")])
    from sable.asm.dynamic import Dynamic
    with pytest.raises(LinkError, match="RISC-V only"):
        link([assemble("    .globl _start\n_start:\n    ret\n", "x86_64")], dyn=Dynamic())


@pytest.mark.parametrize("target, em", [("aarch64", 183), ("x86_64", 62)])
def test_elf_header(target: str, em: int) -> None:
    from sable.compiler import link_own
    res = [o for _, o in compile_program(EX / "gcd.pas", Options(target=target))]
    exe = link_own(res[0].program, target)
    assert exe[:4] == b"\x7fELF" and int.from_bytes(exe[18:20], "little") == em
    assert int.from_bytes(exe[16:18], "little") == 2            # ET_EXEC


@pytest.mark.parametrize("target,ins", [("riscv64", "fadd.d fa0, fa1, fa2"), ("aarch64", "add x0, x1, x2"),
                                        ("x86_64", "add rax, rbx")])
@pytest.mark.parametrize("tail", [",", ", ", ",,"])
def test_missing_operand(target: str, ins: str, tail: str) -> None:
    """A comma with no operand after it is an error, as in GNU as (review 8)."""
    with pytest.raises(AsmError, match="missing operand"):
        assemble(f"    .text\nf:\n    {ins}{tail}\n", target)
    with pytest.raises(AsmError, match="missing operand"):
        assemble(f"    .data\n    .byte 1,{tail}2\n" if tail == ",," else f"    .data\n    .byte 1{tail}\n", target)
